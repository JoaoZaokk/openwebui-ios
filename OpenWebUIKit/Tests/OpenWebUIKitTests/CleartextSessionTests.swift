import XCTest
@testable import OpenWebUIKit

/// The app turns ATS off and gates every request itself (`permit`): plain HTTP
/// only to a local address or a server the person confirmed. The session calls
/// went through their own `post`, which skipped the gate — the browser sign-in,
/// the MFA code, the session refresh and the PKCE verifier could leave in clear
/// text to an unconfirmed `http://` server. Found by an adversarial review on
/// 2026-12-07 (G12).
final class CleartextSessionTests: XCTestCase {

    private let store = OWKeychainStore(service: "tests.cleartextsessions")
    override func setUp() { super.setUp(); StubTransport.reset(); store.clear() }
    override func tearDown() { StubTransport.reset(); store.clear(); super.tearDown() }

    private func unconfirmed() -> OpenWebUIClient {
        // Answered if it ever leaves: the test is that it never does.
        for p in ["/api/v1/auths/sessions/requests", "/api/v1/auths/sessions/exchange",
                  "/api/v1/auths/", "/api/v1/auths/mfa/verify"] {
            StubTransport.route(p, .json(#"{"session_id":"00000000-0000-4000-8000-000000000000"}"#))
        }
        return OpenWebUIClient(config: OWConfig(baseURL: URL(string: "http://openwebui.example.com")!),
                               tokens: store, protocolClasses: [StubTransport.self])
    }

    private func assertRefusedWithoutSending(_ what: String, _ call: () async throws -> Void) async {
        do {
            try await call()
            XCTFail("\(what) went out over plain HTTP to an unconfirmed server")
        } catch {
            XCTAssertTrue(OWFailure.msg(error).contains("openwebui.example.com"), "\(what): \(OWFailure.msg(error))")
        }
        XCTAssertTrue(StubTransport.seen.isEmpty, "\(what) reached the network: \(StubTransport.seen)")
    }

    func testTheBrowserSignInDoesNotLeaveInClearText() async {
        let c = unconfirmed()
        await assertRefusedWithoutSending("createBrowserRequest") {
            _ = try await c.createBrowserRequest(name: "x", redirectURI: "http://127.0.0.1:1/cb",
                                                 state: "s", codeChallenge: "c")
        }
        await assertRefusedWithoutSending("exchangeBrowserSession (PKCE verifier)") {
            _ = try await c.exchangeBrowserSession(sessionID: "00000000-0000-4000-8000-000000000000",
                                                   code: "code", codeVerifier: "verifier",
                                                   redirectURI: "http://127.0.0.1:1/cb")
        }
        await assertRefusedWithoutSending("adopt(credentials:)") {
            _ = try await c.adopt(credentials: OWAuthSessionCredentials(
                sessionID: "00000000-0000-4000-8000-000000000000", token: "t", expiresAt: nil,
                refreshToken: "r", refreshExpiresAt: nil))
        }
    }

    func testTheMFACodeDoesNotLeaveInClearText() async {
        let c = unconfirmed()
        await assertRefusedWithoutSending("verifyMFA") {
            _ = try await c.verifyMFA(challenge: OWMFAChallenge(kind: .verify, challengeToken: "ct"),
                                      code: "123456", recovery: false)
        }
    }

    func testAConfirmedServerStillGetsThem() async {
        StubTransport.route("/api/v1/auths/sessions/requests",
                            .json(#"{"session_id":"00000000-0000-4000-8000-000000000000"}"#))
        let c = OpenWebUIClient(config: OWConfig(baseURL: URL(string: "http://openwebui.example.com")!,
                                                 allowsCleartext: true),
                                tokens: store, protocolClasses: [StubTransport.self])
        let id = try? await c.createBrowserRequest(name: "x", redirectURI: "http://127.0.0.1:1/cb",
                                                   state: "s", codeChallenge: "c")
        XCTAssertEqual(id, "00000000-0000-4000-8000-000000000000")
    }
}
