import Foundation
import PrivateTerminal

public protocol TerminalIO: Sendable {
    func writeStdout(_ text: String)
    func writeStderr(_ text: String)
    func readVisibleLine(prompt: String) -> String?
    var hasPrivateTerminal: Bool { get }
    func readHiddenLine(prompt: String) -> String?
}

public extension TerminalIO {
    var hasPrivateTerminal: Bool { false }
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

    public var hasPrivateTerminal: Bool { xyz_has_private_terminal() != 0 }

    public func readHiddenLine(prompt: String) -> String? {
        var bytes = [CChar](repeating: 0, count: 4096)
        let count = xyz_read_secret(prompt, &bytes, bytes.count)
        guard count >= 0 else { return nil }
        return bytes.withUnsafeBytes { String(bytes: $0.prefix(count), encoding: .utf8) }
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
    enum Invocation {
        case command(CLICommand)
        case offlineQR
    }

    public static func parse(arguments: [String]) throws -> CLICommand {
        switch try parse(arguments: arguments, qrAvailable: false) {
        case .command(let command): return command
        case .offlineQR: throw ExporterError.invalidArguments("unsupported login option")
        }
    }

    static func parse(arguments: [String], qrAvailable: Bool) throws -> Invocation {
        let args = Array(arguments.dropFirst())
        guard let sub = args.first else {
            return .command(.help)
        }
        switch sub {
        case "-h", "--help", "help":
            return .command(.help)
        case "-v", "--version", "version":
            return .command(.version)
        case "login":
            var areaCode = "+86"
            var useAppCode = false
            var didSetAreaCode = false
            var useQR = false
            var showHelp = false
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
                    guard !didSetAreaCode, SMSInput.isAreaCode(value) else {
                        throw ExporterError.invalidArguments("--area-code requires a country calling code such as +86")
                    }
                    didSetAreaCode = true
                    areaCode = value
                case "--use-app-code":
                    useAppCode = true
                case "--qr" where qrAvailable && !useQR:
                    useQR = true
                case "-h", "--help":
                    showHelp = true
                default:
                    throw ExporterError.invalidArguments("unsupported login option")
                }
                index += 1
            }
            if useQR && (useAppCode || didSetAreaCode) {
                throw ExporterError.invalidArguments("--qr cannot be combined with --use-app-code or --area-code")
            }
            if showHelp { return .command(.help) }
            if useQR { return .offlineQR }
            return .command(useAppCode ? .loginWithAppCode(areaCode: areaCode) : .login(areaCode: areaCode))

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
                    return .command(.help)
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
            return .command(.export(outputPath: resolvedPath, maxPages: maxPages))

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
      - `login` requires a local interactive terminal and hides your phone number and SMS code.
        It stores access/refresh tokens only in a non-synchronizable macOS Keychain item.
      - `login --use-app-code` verifies a code requested in the Xiaoyuzhou app without sending another SMS.
      - `export` reuses saved Keychain credentials (never triggering SMS), enforces fixed
        read-only Xiaoyuzhou HTTPS endpoints without proxies or redirects, and writes
        versioned JSON atomically (0600) without overwriting existing files.
      - `--max-pages` defaults to \(ExportEngine.defaultMaxPages) (max \(ExportEngine.hardMaxPages)).
    """

    private let io: TerminalIO
    private let client: XiaoyuzhouClient
    private let engine: ExportEngine
    private let credentialStore: CredentialStore
    private let qr: (QRLogin, QRLoginPresentation)?

    public convenience init(
        io: TerminalIO = StandardTerminalIO(),
        transport: HTTPTransport = URLSessionTransport(),
        credentialStore: CredentialStore = KeychainCredentialStore(),
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(io: io, transport: transport, credentialStore: credentialStore, clock: clock, qr: nil)
    }

    init(
        io: TerminalIO,
        transport: HTTPTransport,
        credentialStore: CredentialStore,
        clock: @escaping @Sendable () -> Date = { Date() },
        qr: (QRLogin, QRLoginPresentation)?
    ) {
        self.credentialStore = credentialStore
        self.qr = qr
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
        let invocation: CLIParser.Invocation
        do {
            invocation = try CLIParser.parse(arguments: arguments, qrAvailable: qr != nil)
        } catch let err as ExporterError {
            io.writeStderr("Error: \(err.description)\n")
            return 2
        } catch {
            io.writeStderr("Error: invalid arguments\n")
            return 2
        }

        guard case .command(let command) = invocation else {
            return await runQRLogin()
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

    private func runQRLogin() async -> Int32 {
        guard let (login, presentation) = qr, io.hasPrivateTerminal else {
            return loginError("login requires a local interactive terminal")
        }
        do {
            try await login.run(store: credentialStore, presentation: presentation)
            return loginSaved()
        } catch let err as QRLogin.Failure {
            return loginError("QR login stopped (\(err.rawValue))")
        } catch is CancellationError {
            return loginError("login cancelled")
        } catch {
            return loginError("QR login failed")
        }
    }

    private func runLogin(areaCode: String, requestSMS: Bool) async -> Int32 {
        guard io.hasPrivateTerminal else {
            return loginError("login requires a local interactive terminal")
        }
        guard !Task.isCancelled,
              let rawPhone = io.readHiddenLine(prompt: "Phone number (\(areaCode), hidden): ") else {
            return loginError("phone number input cancelled or unavailable")
        }
        let phone = rawPhone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SMSInput.isPhoneNumber(phone, areaCode: areaCode) else {
            return loginError("enter the phone number with digits only, without the country calling code")
        }
        if requestSMS {
            do {
                try await client.sendSMSCode(phone: phone, areaCode: areaCode)
            } catch let err as ExporterError {
                let result = loginError(err.description)
                if err == .smsSliderRequired {
                    io.writeStderr("Complete the slider in the Xiaoyuzhou app and request a code, then run `xyz-export login --use-app-code` with the same area code.\n")
                }
                return result
            } catch is CancellationError {
                return loginError("login cancelled")
            } catch {
                return loginError("auth.send_code failed")
            }
            io.writeStderr("SMS verification code requested.\n")
        }
        guard !Task.isCancelled,
              let rawCode = io.readHiddenLine(prompt: "SMS verification code (hidden): ") else {
            return loginError("verification code input cancelled or unavailable")
        }
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await client.loginWithSMS(phone: phone, verifyCode: code, areaCode: areaCode)
            return loginSaved()
        } catch let err as ExporterError {
            return loginError(err.description)
        } catch is CancellationError {
            return loginError("login cancelled")
        } catch {
            return loginError("auth.login_with_sms failed")
        }
    }

    private func loginError(_ message: String) -> Int32 {
        io.writeStderr("Error: \(message)\n")
        return 1
    }

    private func loginSaved() -> Int32 {
        io.writeStdout("Login succeeded; credentials saved to non-synchronizable local Keychain item.\n")
        return 0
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
