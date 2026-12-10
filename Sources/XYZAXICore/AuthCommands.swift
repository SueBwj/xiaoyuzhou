import Foundation
import XiaoyuzhouExporterCore

public struct AuthServiceDependencies: @unchecked Sendable {
    public let io: TerminalIO
    public let transport: XYZAXITransport
    public let transcriptCDNTransport: TranscriptCDNTransport
    public let keychainOperations: KeychainItemOperations
    public let coordinationDirectory: URL?
    public let environment: [String: String]
    public let deviceIdGenerator: @Sendable () -> String
    public let clock: @Sendable () -> Date
    public let monotonicNow: @Sendable () -> ContinuousClock.Instant
    public let monotonicSleep: @Sendable (ContinuousClock.Instant) async throws -> Void

    public init(
        io: TerminalIO = StandardTerminalIO(),
        transport: XYZAXITransport = XYZAXIURLSessionTransport(),
        transcriptCDNTransport: TranscriptCDNTransport = XYZAXITranscriptCDNClient(),
        keychainOperations: KeychainItemOperations = SystemKeychainOperations(),
        coordinationDirectory: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        deviceIdGenerator: @escaping @Sendable () -> String = { UUID().uuidString },
        clock: @escaping @Sendable () -> Date = { Date() },
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        monotonicSleep: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
            try await ContinuousClock().sleep(until: $0)
        }
    ) {
        self.io = io
        self.transport = transport
        self.transcriptCDNTransport = transcriptCDNTransport
        self.keychainOperations = keychainOperations
        self.coordinationDirectory = coordinationDirectory
        self.environment = environment
        self.deviceIdGenerator = deviceIdGenerator
        self.clock = clock
        self.monotonicNow = monotonicNow
        self.monotonicSleep = monotonicSleep
    }
}

enum AuthCommands {
    static func helpValue(subcommand: String?) -> Value {
        let usage: String
        let description: String
        let options: [String]
        let examples: [String]

        switch subcommand {
        case "login":
            usage = "xyz-axi auth login [--offline] [--format toon|json]"
            description = "Sign in via Xiaoyuzhou official app QR code in a local interactive terminal, or exercise a synthetic session with --offline"
            options = [
                "--offline: run a single-invocation synthetic offline session without Keychain or network",
                "--format toon|json: select output format",
            ]
            examples = [
                "xyz-axi auth login",
                "xyz-axi auth login --offline",
                "xyz-axi auth login --offline --format json",
            ]
        case "status":
            usage = "xyz-axi auth status [--format toon|json]"
            description = "Check local Keychain credentials and run a sanitized read-only profile probe when logged in"
            options = ["--format toon|json: select output format"]
            examples = ["xyz-axi auth status", "xyz-axi auth status --format json"]
        case "logout":
            usage = "xyz-axi auth logout [--format toon|json]"
            description = "Delete local Keychain credentials (local_only; no server-side token revocation)"
            options = ["--format toon|json: select output format"]
            examples = ["xyz-axi auth logout", "xyz-axi auth logout --format json"]
        default:
            usage = "xyz-axi auth <login|status|logout> [options]"
            description = "Manage Xiaoyuzhou authentication credentials in the non-synchronizable local macOS Keychain"
            options = [
                "login [--offline]: interactive QR login (requires local TTY) or synthetic offline login",
                "status: sanitized credential and minimal read-only profile verification",
                "logout: clear local Keychain credentials (revocation: local_only)",
                "--format toon|json: select output format",
            ]
            examples = [
                "xyz-axi auth login --help",
                "xyz-axi auth status --help",
                "xyz-axi auth logout --help",
            ]
        }

        return .object([
            ("usage", .string(usage)),
            ("description", .string(description)),
            ("options", .array(options.map(Value.string))),
            ("examples", .array(examples.map(Value.string))),
        ])
    }

    static func run(
        remaining: [String],
        format: Format,
        dependencies: AuthServiceDependencies,
        offlineLogin: @Sendable () async throws -> Void
    ) async -> Result {
        func validationError(_ message: String) -> Result {
            let value: Value = .object([
                ("error", .string(message)),
                ("code", .string("VALIDATION_ERROR")),
                ("help", .array([.string("Run `xyz-axi auth --help`")])),
            ])
            return Result(output: Renderer.render(value, format: format), exitCode: 2)
        }

        func failure(_ code: String, _ message: String, extra: [(String, Value)] = []) -> Result {
            var pairs: [(String, Value)] = extra
            pairs.append(("error", .string(message)))
            pairs.append(("code", .string(code)))
            pairs.append(("help", .array([.string("Run `xyz-axi auth --help`")])))
            return Result(output: Renderer.render(.object(pairs), format: format), exitCode: 1)
        }

        let args = Array(remaining.dropFirst())
        if args.contains("--help") || args.contains("-h") {
            let validHelp = args == ["--help"] || args == ["-h"]
                || (args.count == 2 && ["login", "status", "logout"].contains(args[0]) && (args[1] == "--help" || args[1] == "-h"))
            guard validHelp else {
                return validationError("Invalid help arguments")
            }
            let sub = args.count == 2 ? args[0] : nil
            return Result(output: Renderer.render(helpValue(subcommand: sub), format: format), exitCode: 0)
        }

        if args == ["login", "--offline"] {
            do {
                try await offlineLogin()
                let value: Value = .object([
                    ("mode", .string("offline")),
                    ("status", .string("session_established")),
                    ("scope", .string("invocation")),
                ])
                return Result(output: Renderer.render(value, format: format), exitCode: 0)
            } catch let failure as OfflineLoginInvocation.Failure {
                return Result(output: Renderer.render(.object([("code", .string(failure.rawValue))]), format: format), exitCode: 1)
            } catch {
                return Result(output: Renderer.render(.object([("code", .string("AUTH_FAILED"))]), format: format), exitCode: 1)
            }
        }

        guard let subcommand = args.first else {
            return validationError("Missing auth subcommand")
        }

        switch subcommand {
        case "login":
            guard args.count == 1 else {
                return validationError("Invalid auth login arguments")
            }
            guard dependencies.io.hasPrivateTerminal else {
                return failure("TTY_REQUIRED", "auth login requires a local interactive terminal")
            }
            let coordinator: KeychainSessionCoordinator
            do {
                coordinator = try makeCoordinator(dependencies: dependencies)
            } catch let err as ExporterError {
                if case .invalidArguments(let msg) = err {
                    return validationError(msg)
                }
                return failure(err.code.uppercased(), err.description)
            } catch {
                return failure("CREDENTIAL_UNREADABLE", "Failed to initialize Keychain session store")
            }

            let qrTransport = LiveQRAuthTransport(
                transport: dependencies.transport,
                deviceIdGenerator: dependencies.deviceIdGenerator,
                clock: dependencies.clock
            )
            let qrLogin = QRLogin(
                transport: qrTransport,
                now: dependencies.monotonicNow,
                sleep: dependencies.monotonicSleep,
                wallClock: dependencies.clock
            )
            let presentation = LiveQRPresentation(io: dependencies.io)
            do {
                try await qrLogin.run(
                    store: coordinator,
                    presentation: presentation,
                    conditionalStore: coordinator
                )
                let value: Value = .object([
                    ("mode", .string("qr")),
                    ("status", .string("session_established")),
                    ("scope", .string("persistent")),
                    ("keychain_synchronizable", .bool(false)),
                ])
                return Result(output: Renderer.render(value, format: format), exitCode: 0)
            } catch let qrFailure as QRLogin.Failure {
                return failure(mapQRFailureCode(qrFailure), "QR login stopped (\(qrFailure.rawValue))")
            } catch let err as ExporterError {
                return failure(err.code.uppercased(), err.description)
            } catch is CancellationError {
                return failure("AUTH_CANCELLED", "QR login cancelled")
            } catch {
                return failure("AUTH_FAILED", "QR login failed")
            }

        case "status":
            guard args.count == 1 else {
                return validationError("Invalid auth status arguments")
            }
            let coordinator: KeychainSessionCoordinator
            do {
                coordinator = try makeCoordinator(dependencies: dependencies)
            } catch let err as ExporterError {
                if case .invalidArguments(let msg) = err {
                    return validationError(msg)
                }
                return failure(err.code.uppercased(), err.description, extra: [("authenticated", .null)])
            } catch {
                return failure("CREDENTIAL_UNREADABLE", "Failed to initialize Keychain session store", extra: [("authenticated", .null)])
            }

            let snapshot: KeychainSessionCoordinator.Snapshot
            do {
                snapshot = try coordinator.sessionSnapshot()
            } catch let err as ExporterError {
                return failure(err.code.uppercased(), err.description, extra: [("authenticated", .null)])
            } catch {
                return failure("CREDENTIAL_UNREADABLE", "Failed to read Keychain session", extra: [("authenticated", .null)])
            }

            guard snapshot.credentials != nil else {
                let value: Value = .object([
                    ("authenticated", .bool(false)),
                    ("status", .string("not_logged_in")),
                    ("probe", .string("skipped")),
                    ("keychain_synchronizable", .bool(false)),
                    ("help", .array([.string("Run `xyz-axi auth login` in a local interactive terminal")])),
                ])
                return Result(output: Renderer.render(value, format: format), exitCode: 0)
            }

            let client = XYZAXIAccountClient(
                transport: dependencies.transport,
                coordinator: coordinator,
                initialSession: snapshot,
                clock: dependencies.clock
            )
            do {
                let probe = try await client.probeProfile()
                let value: Value = .object([
                    ("authenticated", .bool(true)),
                    ("status", .string("authenticated")),
                    ("probe", .string("ok")),
                    ("refreshed", .bool(probe.refreshed)),
                    ("uid_present", .bool(!probe.uid.isEmpty)),
                    ("keychain_synchronizable", .bool(false)),
                ])
                return Result(output: Renderer.render(value, format: format), exitCode: 0)
            } catch let err as ExporterError {
                let authState: Value = isConfirmedUnauthenticated(err) ? .bool(false) : .null
                return failure(err.code.uppercased(), err.description, extra: [("authenticated", authState)])
            } catch {
                return failure("AUTH_FAILED", "Account probe failed", extra: [("authenticated", .null)])
            }

        case "logout":
            guard args.count == 1 else {
                return validationError("Invalid auth logout arguments")
            }
            let coordinator: KeychainSessionCoordinator
            do {
                coordinator = try makeCoordinator(dependencies: dependencies)
            } catch let err as ExporterError {
                if case .invalidArguments(let msg) = err {
                    return validationError(msg)
                }
                return failure(err.code.uppercased(), err.description)
            } catch {
                return failure("CREDENTIAL_UNREADABLE", "Failed to initialize Keychain session store")
            }

            do {
                let hadSession = try coordinator.clearSession()
                let value: Value = .object([
                    ("authenticated", .bool(false)),
                    ("status", .string("logged_out")),
                    ("had_session", .bool(hadSession)),
                    ("revocation", .string("local_only")),
                ])
                return Result(output: Renderer.render(value, format: format), exitCode: 0)
            } catch let err as ExporterError {
                return failure(err.code.uppercased(), err.description)
            } catch {
                return failure("CREDENTIAL_SAVE_FAILED", "Failed to clear Keychain session")
            }

        default:
            return validationError("Unknown auth subcommand")
        }
    }

    static func makeCoordinator(dependencies: AuthServiceDependencies) throws -> KeychainSessionCoordinator {
        let service = try KeychainConfiguration.resolveService(environment: dependencies.environment)
        let dir = dependencies.coordinationDirectory
            ?? KeychainConfiguration.defaultCoordinationDirectory(
                service: service,
                account: KeychainConfiguration.defaultAccount,
                environment: dependencies.environment
            )
        return KeychainSessionCoordinator(
            service: service,
            account: KeychainConfiguration.defaultAccount,
            operations: dependencies.keychainOperations,
            coordinationDirectory: dir
        )
    }

    static func makeAccountClient(dependencies: AuthServiceDependencies) throws -> XYZAXIAccountClient {
        let coordinator = try makeCoordinator(dependencies: dependencies)
        return XYZAXIAccountClient(
            transport: dependencies.transport,
            coordinator: coordinator,
            clock: dependencies.clock
        )
    }

    static func isConfirmedUnauthenticated(_ error: ExporterError) -> Bool {
        switch error {
        case .notLoggedIn, .authExpired, .refreshFailed, .forbidden:
            return true
        default:
            return false
        }
    }

    private static func mapQRFailureCode(_ failure: QRLogin.Failure) -> String {
        switch failure {
        case .challenge: return "AUTH_CHALLENGE"
        case .rateLimited: return "AUTH_RATE_LIMITED"
        case .expired: return "AUTH_EXPIRED"
        case .cancelled: return "AUTH_CANCELLED"
        case .used: return "AUTH_QR_USED"
        case .identityMismatch: return "AUTH_IDENTITY_MISMATCH"
        case .replacementDeclined: return "AUTH_REPLACEMENT_DECLINED"
        case .credentialsChanged: return "AUTH_CREDENTIALS_CHANGED"
        case .busy: return "AUTH_BUSY"
        case .invalidTicket, .stale, .unexpectedState, .invalidSession: return "AUTH_FAILED"
        }
    }
}
