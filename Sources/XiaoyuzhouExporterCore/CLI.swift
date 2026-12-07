import Darwin
import Foundation

public protocol TerminalIO: Sendable {
    func writeStdout(_ text: String)
    func writeStderr(_ text: String)
    func readVisibleLine(prompt: String) -> String?
    func readHiddenLine(prompt: String) -> String?
}

public final class StandardTerminalIO: TerminalIO, @unchecked Sendable {
    public init() {}

    public func writeStdout(_ text: String) {
        if let data = text.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
        }
    }

    public func writeStderr(_ text: String) {
        if let data = text.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }

    public func readVisibleLine(prompt: String) -> String? {
        writeStderr(prompt)
        return Swift.readLine(strippingNewline: true)
    }

    public func readHiddenLine(prompt: String) -> String? {
        writeStderr(prompt)
        let fd = STDIN_FILENO
        guard isatty(fd) == 1 else {
            return Swift.readLine(strippingNewline: true)
        }

        var oldState = termios()
        guard tcgetattr(fd, &oldState) == 0 else {
            return nil
        }
        var newState = oldState
        newState.c_lflag &= ~tcflag_t(ECHO)
        guard tcsetattr(fd, TCSANOW, &newState) == 0 else {
            return nil
        }
        defer {
            _ = tcsetattr(fd, TCSANOW, &oldState)
            writeStderr("\n")
        }
        return Swift.readLine(strippingNewline: true)
    }
}

public enum CLICommand: Sendable, Equatable {
    case help
    case version
    case login(areaCode: String)
    case loginWithAppCode(areaCode: String)
    case export(outputPath: String, maxPages: Int)
}

public enum CLIParser {
    public static func parse(arguments: [String]) throws -> CLICommand {
        let args = Array(arguments.dropFirst())
        guard let sub = args.first else {
            return .help
        }
        switch sub {
        case "-h", "--help", "help":
            return .help
        case "-v", "--version", "version":
            return .version
        case "login":
            var areaCode = "+86"
            var useAppCode = false
            var index = 1
            while index < args.count {
                let flag = args[index]
                switch flag {
                case "--area-code":
                    index += 1
                    guard index < args.count else {
                        throw ExporterError.invalidArguments("--area-code requires a value")
                    }
                    let value = args[index].trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !value.isEmpty, !value.hasPrefix("-") else {
                        throw ExporterError.invalidArguments("--area-code requires a value")
                    }
                    areaCode = value
                case "--use-app-code":
                    useAppCode = true
                case "-h", "--help":
                    return .help
                default:
                    throw ExporterError.invalidArguments("unsupported login option: \(flag)")
                }
                index += 1
            }
            return useAppCode ? .loginWithAppCode(areaCode: areaCode) : .login(areaCode: areaCode)

        case "export":
            var outputPath: String?
            var maxPages = ExportEngine.defaultMaxPages
            var index = 1
            while index < args.count {
                let flag = args[index]
                switch flag {
                case "--output", "-o":
                    index += 1
                    guard index < args.count else {
                        throw ExporterError.invalidArguments("\(flag) requires a file path")
                    }
                    outputPath = args[index]
                case "--max-pages":
                    index += 1
                    guard index < args.count, let parsed = Int(args[index]),
                          (1...ExportEngine.hardMaxPages).contains(parsed)
                    else {
                        throw ExporterError.invalidArguments(
                            "--max-pages must be an integer between 1 and \(ExportEngine.hardMaxPages)"
                        )
                    }
                    maxPages = parsed
                case "-h", "--help":
                    return .help
                default:
                    throw ExporterError.invalidArguments("unsupported export option: \(flag)")
                }
                index += 1
            }
            guard let resolvedPath = outputPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !resolvedPath.isEmpty
            else {
                throw ExporterError.invalidArguments("export requires --output <path>")
            }
            return .export(outputPath: resolvedPath, maxPages: maxPages)

        default:
            throw ExporterError.invalidArguments("unknown command: \(sub)")
        }
    }
}

public final class ExporterCLI: Sendable {
    public static let versionString = "xyz-export 1.0.0"
    public static let helpText = """
    xyz-export - Read-only local Xiaoyuzhou personal record exporter (JSON)

    USAGE:
      xyz-export login [--area-code +86] [--use-app-code]
      xyz-export export --output <path> [--max-pages 20]
      xyz-export --help | --version

    NOTES:
      - `login` prompts interactively for your phone number and hidden SMS code,
        and stores access/refresh tokens only in a non-synchronizable macOS Keychain item.
      - `login --use-app-code` verifies a code requested in the Xiaoyuzhou app without sending another SMS.
      - `export` reuses saved Keychain credentials (never triggering SMS), enforces fixed
        read-only Xiaoyuzhou HTTPS endpoints without proxies or redirects, and writes
        versioned JSON atomically (0600) without overwriting existing files.
      - `--max-pages` defaults to \(ExportEngine.defaultMaxPages) (max \(ExportEngine.hardMaxPages)).
    """

    private let io: TerminalIO
    private let client: XiaoyuzhouClient
    private let engine: ExportEngine

    public init(
        io: TerminalIO = StandardTerminalIO(),
        transport: HTTPTransport = URLSessionTransport(),
        credentialStore: CredentialStore = KeychainCredentialStore(),
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.io = io
        let client = XiaoyuzhouClient(
            transport: transport,
            credentialStore: credentialStore,
            clock: clock
        )
        self.client = client
        self.engine = ExportEngine(client: client, clock: clock)
    }

    public func run(arguments: [String]) async -> Int32 {
        let command: CLICommand
        do {
            command = try CLIParser.parse(arguments: arguments)
        } catch let err as ExporterError {
            io.writeStderr("Error: \(err.description)\n")
            return 2
        } catch {
            io.writeStderr("Error: invalid arguments\n")
            return 2
        }

        switch command {
        case .help:
            io.writeStdout(Self.helpText + "\n")
            return 0
        case .version:
            io.writeStdout(Self.versionString + "\n")
            return 0
        case .login(let areaCode):
            return await runLogin(areaCode: areaCode, requestSMS: true)
        case .loginWithAppCode(let areaCode):
            return await runLogin(areaCode: areaCode, requestSMS: false)
        case .export(let outputPath, let maxPages):
            return await runExport(outputPath: outputPath, maxPages: maxPages)
        }
    }

    private func runLogin(areaCode: String, requestSMS: Bool) async -> Int32 {
        guard let rawPhone = io.readVisibleLine(prompt: "Phone number (\(areaCode)): ") else {
            io.writeStderr("Error: failed to read phone number from input\n")
            return 1
        }
        let phone = rawPhone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phone.isEmpty else {
            io.writeStderr("Error: phone number must not be empty\n")
            return 1
        }

        if requestSMS {
            do {
                try await client.sendSMSCode(phone: phone, areaCode: areaCode)
            } catch let err as ExporterError {
                io.writeStderr("Error: \(err.description)\n")
                if err == .smsSliderRequired {
                    io.writeStderr("Complete the slider in the Xiaoyuzhou app and request an SMS code.\n")
                    io.writeStderr("Then run `xyz-export login --use-app-code` with the same area code.\n")
                }
                return 1
            } catch {
                io.writeStderr("Error: auth.send_code failed\n")
                return 1
            }
            io.writeStderr("SMS verification code requested.\n")
        }
        guard let rawCode = io.readHiddenLine(prompt: "SMS verification code (hidden): ") else {
            io.writeStderr("Error: failed to read verification code from input\n")
            return 1
        }
        let verifyCode = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !verifyCode.isEmpty else {
            io.writeStderr("Error: verification code must not be empty\n")
            return 1
        }

        do {
            try await client.loginWithSMS(phone: phone, verifyCode: verifyCode, areaCode: areaCode)
            io.writeStdout("Login succeeded; credentials saved to non-synchronizable local Keychain item.\n")
            return 0
        } catch let err as ExporterError {
            io.writeStderr("Error: \(err.description)\n")
            return 1
        } catch {
            io.writeStderr("Error: auth.login_with_sms failed\n")
            return 1
        }
    }

    private func runExport(outputPath: String, maxPages: Int) async -> Int32 {
        let outputURL = URL(fileURLWithPath: outputPath).standardizedFileURL
        do {
            try AtomicFileWriter.ensureDestinationAvailable(at: outputURL)
        } catch let err as ExporterError {
            io.writeStderr("Error: \(err.description)\n")
            return 1
        } catch {
            io.writeStderr("Error: destination path is unavailable\n")
            return 1
        }

        let result = await engine.runExport(maxPages: maxPages)
        guard result.shouldWriteDocument, let doc = result.document else {
            let msg = result.terminalError?.description ?? "export failed without retrievable records"
            io.writeStderr("Error: \(msg)\n")
            return 1
        }

        let encoded: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoded = try encoder.encode(doc)
        } catch {
            io.writeStderr("Error: failed to encode export JSON\n")
            return 1
        }

        do {
            try AtomicFileWriter.writeNewPrivateFile(data: encoded, to: outputURL)
        } catch let err as ExporterError {
            io.writeStderr("Error: \(err.description)\n")
            return 1
        } catch {
            io.writeStderr("Error: failed to write export file\n")
            return 1
        }

        let summaryLine =
            "Export written to \(outputURL.path) "
            + "(incomplete=\(doc.status.incomplete), "
            + "subscriptions=\(doc.records.subscriptions.count), "
            + "favoriteEpisodes=\(doc.records.favoriteEpisodes.count), "
            + "favoriteComments=\(doc.records.favoriteComments.count), "
            + "playHistory=\(doc.records.playHistory.count), "
            + "episodeProgress=\(doc.records.episodeProgress.count))\n"

        if let terminalError = result.terminalError {
            io.writeStderr("Warning: \(terminalError.description)\n")
            io.writeStderr(summaryLine)
            return 1
        }

        io.writeStdout(summaryLine)
        return 0
    }
}
