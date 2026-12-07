import Foundation
import Testing
import XiaoyuzhouExporterCore

struct SMSVerificationDiagnosticsTests {
    @Test("SMS verification failures preserve both the actual HTTP status and numeric service code", arguments: [
        Rejection(status: 400, body: #"{"code":1003,"message":"验证码错误"}"#,
                  diagnostic: "failed (HTTP 400, service code 1003)"),
        Rejection(status: 200, body: #"{"code":1003,"message":"验证码错误"}"#,
                  diagnostic: "failed (HTTP 200, service code 1003)"),
        Rejection(status: 400, body: #"{"code":401,"message":"Unauthorized"}"#,
                  diagnostic: "failed (HTTP 400, service code 401)"),
        Rejection(status: 400, body: #"{"code":403,"message":"Forbidden"}"#,
                  diagnostic: "stopped: forbidden (HTTP 400, service code 403); run login explicitly if needed"),
        Rejection(status: 429, body: #"{"code":1003,"error":"captcha_required"}"#,
                  diagnostic: "stopped: verification challenge required (HTTP 429, service code 1003)"),
    ])
    func showsServiceCodeAndStatus(_ rejection: Rejection) async {
        await checkDiagnostic(rejection)
    }

    @Test("SMS verification diagnostics never print response text or personal fields", arguments: [
        Rejection(status: 400, body: #"{"message":"验证码错误 (2025550142 / 654321)","data":{"user":{"uid":"fixture-user"},"x-jike-access-token":"fixture-access"}}"#,
                  diagnostic: "failed with HTTP 400"),
        Rejection(status: 400, body: #"{"code":"654321","message":"验证码错误"}"#,
                  diagnostic: "failed with HTTP 400"),
        Rejection(status: 400, body: #"{"code":true,"message":"验证码错误"}"#,
                  diagnostic: "failed with HTTP 400"),
        Rejection(status: 400, body: #"{"code":200,"message":"验证码错误"}"#,
                  diagnostic: "failed with HTTP 400"),
        Rejection(status: 502, body: "<html>Bad Gateway</html>",
                  diagnostic: "failed with HTTP 502"),
    ])
    func omitsUnsafeDiagnostics(_ rejection: Rejection) async {
        await checkDiagnostic(rejection)
    }

    private func checkDiagnostic(_ rejection: Rejection) async {
        let io = FakeTerminalIO(visibleInputs: ["2025550142"], hiddenInputs: ["654321"])
        let store = KeychainCredentialStore(operations: FakeSecItemClient())
        let cli = ExporterCLI(io: io, transport: rejection, credentialStore: store)

        let result = await cli.run(arguments: ["xyz-export", "login", "--use-app-code", "--area-code", "+1"])

        #expect(result == 1)
        #expect(io.stdoutText.isEmpty)
        #expect(io.stderrText == "Phone number (+1): SMS verification code (hidden): Error: auth.login_with_sms \(rejection.diagnostic)\n")
    }

    struct Rejection: HTTPTransport {
        let status: Int
        let body: String
        let diagnostic: String

        func send(operation: AllowedOperation, headers: [String: String], body: Data?) async throws -> HTTPResponseData {
            HTTPResponseData(statusCode: status, headers: ["x-jike-refresh-token": "fixture-refresh"], body: Data(self.body.utf8))
        }
    }
}
