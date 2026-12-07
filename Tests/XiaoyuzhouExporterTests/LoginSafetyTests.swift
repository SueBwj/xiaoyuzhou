import Foundation
import Security
import Testing
@testable import XiaoyuzhouExporterCore

struct LoginSafetyTests {
    @Test("XIAO-13: redirected or cancelled SMS input never starts authentication", arguments: [false, true])
    func cancelledOrRedirectedInput(startsOnTerminal: Bool) async throws {
        let io = FakeTerminalIO(hiddenInputs: startsOnTerminal ? ["2025550142"] : ["2025550142", "054321"],
                               hasPrivateTerminal: startsOnTerminal)
        let wire = SMSWire()
        let store = KeychainCredentialStore(operations: FakeSecItemClient())
        let cli = ExporterCLI(io: io, transport: wire, credentialStore: store)
        let arguments = startsOnTerminal ? ["login", "--use-app-code", "--area-code", "+1"] : ["login"]
        let result = await cli.run(arguments: ["xyz-export"] + arguments)
        #expect(result == 1)
        #expect(await wire.operations.isEmpty)
        #expect(io.stderrText.contains(startsOnTerminal ? "input cancelled or unavailable" : "requires a local interactive terminal"))
        #expect(try store.load() == nil)
    }

    @Test("XIAO-13: malformed calling codes, numbers and codes never leave the CLI", arguments: [
        InvalidSMS(args: ["--area-code", "+01"], inputs: ["2025550142", "054321"], exit: 2),
        InvalidSMS(args: ["--area-code", "+1"], inputs: ["202-555-0142", "054321"], exit: 1),
        InvalidSMS(args: ["--area-code", "+1"], inputs: ["2025550142", "０54321"], exit: 1),
    ])
    func invalidSMSInput(input: InvalidSMS) async {
        let io = FakeTerminalIO(hiddenInputs: input.inputs)
        let wire = SMSWire()
        let cli = ExporterCLI(io: io, transport: wire, credentialStore: KeychainCredentialStore(operations: FakeSecItemClient()))
        let result = await cli.run(arguments: ["xyz-export", "login", "--use-app-code"] + input.args)
        #expect(result == input.exit)
        #expect(await wire.operations.isEmpty)
        #expect(!io.stderrText.contains(input.inputs[0]))
        #expect(!io.stderrText.contains(input.inputs[1]))
    }

    @Test("XIAO-13: unreadable credentials block SMS and a conflicting token pair never replaces a stored session")
    func preservesStoredSession() async throws {
        let secItem = FakeSecItemClient()
        let store = KeychainCredentialStore(operations: secItem)
        try store.save(fixtureSession)
        let wire = SMSWire()
        let direct = ExporterCLI(io: FakeTerminalIO(hiddenInputs: ["2025550142"]), transport: wire, credentialStore: store)
        secItem.forcedReadStatus = errSecIO
        let cannotRead = await direct.run(arguments: ["xyz-export", "login", "--area-code", "+1"])
        #expect(cannotRead == 1)
        #expect(await wire.operations.isEmpty)
        secItem.forcedReadStatus = nil

        let io = FakeTerminalIO(hiddenInputs: ["2025550142", "054321"])
        let fromApp = ExporterCLI(io: io, transport: wire, credentialStore: store)
        let conflict = await fromApp.run(arguments: ["xyz-export", "login", "--use-app-code", "--area-code", "+1"])
        #expect(conflict == 1)
        #expect(await wire.operations == [.loginWithSMS])
        #expect(io.stdoutText.isEmpty)
        #expect(try store.load() == fixtureSession)
    }

    struct InvalidSMS: Sendable {
        let args: [String]
        let inputs: [String]
        let exit: Int32
    }
}

private actor SMSWire: HTTPTransport {
    private(set) var operations: [AllowedOperation] = []

    func send(operation: AllowedOperation, headers: [String: String], body: Data?) async throws -> HTTPResponseData {
        operations.append(operation)
        return HTTPResponseData(statusCode: 200, headers: [
            "X-Jike-Access-Token": "response-header-access",
            "X-Jike-Refresh-Token": "response-header-refresh",
        ], body: Data(#"{"data":{"x-jike-access-token":"different-body-access"}}"#.utf8))
    }
}

private let fixtureSession = StoredCredentials(accessToken: "previous-access", refreshToken: "previous-refresh",
                                               deviceId: "previous-device", savedAt: "2026-12-07T00:00:00Z")
