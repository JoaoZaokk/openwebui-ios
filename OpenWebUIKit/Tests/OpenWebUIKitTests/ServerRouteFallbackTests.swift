import XCTest
@testable import OpenWebUIKit

/// Routes Open WebUI renamed, and the app has to reach on both sides of the rename.
///
/// - 0.14.0 moved the background generation calls (chat titles, follow-up
///   questions) from `/api/v1/tasks/…` to `/api/v1/system_model/…`; the old path
///   answers 405 there (measured on the owner's server, 2026-12-16).
/// - 0.13.5 renamed terminal connections to machines: `/api/v1/terminals/` became
///   `/api/v1/machines/`, with the same proxy underneath (`/{id}/{path}` and the
///   shell socket `/{id}/api/terminals/{shell}`). On 0.14.0 a GET of the old list
///   is answered by the web app's HTML page with status 200.
///
/// The old route is tried first (every server before December 2026 has it); the
/// one that answered is remembered for that server, and forgotten when the app is
/// pointed at another one.
final class ServerRouteFallbackTests: XCTestCase {

    private let store = OWKeychainStore(service: "tests.routefallback")
    private let oldTitle = "/api/v1/tasks/title/completions"
    private let newTitle = "/api/v1/system_model/title/completions"
    private let oldFollow = "/api/v1/tasks/follow_up/completions"
    private let newFollow = "/api/v1/system_model/follow_up/completions"
    private let methodNotAllowed = StubTransport.Reply.json(#"{"detail":"Method Not Allowed"}"#, status: 405)
    private let spaPage = StubTransport.Reply.text("<!doctype html><html lang=\"en\"><head></head></html>")

    override func setUp() { StubTransport.reset(); store.clear(); store.save(token: "t") }
    override func tearDown() { StubTransport.reset(); store.clear() }

    private func client(_ host: String = "routes.test") -> OpenWebUIClient {
        OpenWebUIClient(config: OWConfig(baseURL: URL(string: "https://\(host)")!),
                        tokens: store, protocolClasses: [StubTransport.self])
    }

    private static func completion(_ content: String) -> StubTransport.Reply {
        let obj: [String: Any] = ["id": "task-1",
                                  "choices": [["index": 0, "message": ["role": "assistant", "content": content]]]]
        return .json(String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self))
    }

    private let turn = [OWChatMessageInput(role: "user", text: "oi"), OWChatMessageInput(role: "assistant", text: "olá")]

    private func count(_ path: String) -> Int { StubTransport.seen.filter { $0 == path }.count }

    // MARK: - Titles and follow-up questions

    func testOnAnOldServerTheTitleComesFromTasksAsBefore() async throws {
        StubTransport.route(oldTitle, Self.completion(#"{"title":"Plano de viagem"}"#))
        let title = try await client().generateTitle(model: "m", messages: turn, chatID: "c1")
        XCTAssertEqual(title, "Plano de viagem")
        XCTAssertFalse(StubTransport.requested(newTitle))
    }

    func testOn014TheTitleFallsBackToSystemModelAndRemembersIt() async throws {
        StubTransport.route(oldTitle, methodNotAllowed)
        StubTransport.route(newTitle, Self.completion(#"{"title":"Plano de viagem"}"#))
        let c = client()
        let first = try await c.generateTitle(model: "m", messages: turn, chatID: "c1")
        XCTAssertEqual(first, "Plano de viagem")
        XCTAssertEqual(StubTransport.sentJSON(newTitle)?["chat_id"] as? String, "c1", "same body on the new route")
        let second = try await c.generateTitle(model: "m", messages: turn, chatID: "c2")
        XCTAssertEqual(second, "Plano de viagem")
        XCTAssertEqual(count(oldTitle), 1, "the old route is not asked again on this server")
        XCTAssertEqual(count(newTitle), 2)
    }

    func testOn014FollowUpsFallBackToSystemModel() async throws {
        StubTransport.route(oldFollow, methodNotAllowed)
        StubTransport.route(newFollow, Self.completion(#"{"follow_ups":["E depois?","Quanto custa?"]}"#))
        let list = try await client().generateFollowUps(model: "m", messages: turn, chatID: "c1")
        XCTAssertEqual(list, ["E depois?", "Quanto custa?"])
    }

    /// A server that learned the new route from the title call goes straight
    /// there for the questions too: both moved in the same release.
    func testTheTitleRouteTeachesTheFollowUpRoute() async throws {
        StubTransport.route(oldTitle, methodNotAllowed)
        StubTransport.route(newTitle, Self.completion(#"{"title":"X"}"#))
        StubTransport.route(newFollow, Self.completion(#"{"follow_ups":["Por quê?"]}"#))
        let c = client()
        _ = try await c.generateTitle(model: "m", messages: turn, chatID: "c1")
        let list = try await c.generateFollowUps(model: "m", messages: turn, chatID: "c1")
        XCTAssertEqual(list, ["Por quê?"])
        XCTAssertFalse(StubTransport.requested(oldFollow))
    }

    /// A 404 that carries the server's own sentence ("Model not found") is an
    /// answer from the right route, not a missing route: no second request.
    func testANotFoundAboutTheModelIsNotARouteToFallBackFrom() async {
        StubTransport.route(oldTitle, .json(#"{"detail":"Model not found"}"#, status: 404))
        StubTransport.route(newTitle, Self.completion(#"{"title":"X"}"#))
        do {
            _ = try await client().generateTitle(model: "gone", messages: turn, chatID: nil)
            XCTFail("expected the 404")
        } catch OWError.http(let code, _) {
            XCTAssertEqual(code, 404)
        } catch { XCTFail("\(error)") }
        XCTAssertFalse(StubTransport.requested(newTitle))
    }

    /// The same app pointed at another server starts again from the old route.
    func testAnotherServerIsAskedAfresh() async throws {
        StubTransport.route(oldTitle, methodNotAllowed)
        StubTransport.route(newTitle, Self.completion(#"{"title":"X"}"#))
        let c = client("new.test")
        _ = try await c.generateTitle(model: "m", messages: turn, chatID: nil)
        XCTAssertEqual(count(oldTitle), 1)
        // A changed address is another server to the client (same origin here, so
        // the session stays; request paths start at the host either way).
        c.updateConfig(OWConfig(baseURL: URL(string: "https://new.test/owi")!))
        StubTransport.route(oldTitle, Self.completion(#"{"title":"Y"}"#))
        let title = try await c.generateTitle(model: "m", messages: turn, chatID: nil)
        XCTAssertEqual(title, "Y")
        XCTAssertEqual(count(oldTitle), 2, "the old route is asked first again")
        XCTAssertEqual(count(newTitle), 1)
    }

    // MARK: - Terminals (machines)

    func testOn0135TheMachinesListIsUsedAndTheProxyFollowsIt() async throws {
        StubTransport.route("/api/v1/terminals", spaPage)
        StubTransport.route("/api/v1/machines", .json(#"""
        [{"id":"box","url":"","name":"Linux box","template_id":null,"scope":null,"config":{"chat_uploads":true}},
         {"id":"per","url":"","name":"Per chat","template_id":"t1","scope":"chat","config":{"chat_uploads":false}}]
        """#))
        let c = client()
        let list = try await c.terminalServers()
        XCTAssertEqual(list.map(\.id), ["box", "per"])
        XCTAssertEqual(list[0].chatScope, .shared)
        XCTAssertEqual(list[1].chatScope, .perChat, "scope \"chat\" is the old contexts.chat.context_id = chat_id")
        XCTAssertEqual(c.terminalURLRequest("box", "files/cwd", session: "s").url?.path, "/api/v1/machines/box/files/cwd")
        XCTAssertEqual(c.terminalShellSocketURL("box", id: "sh1")?.absoluteString,
                       "wss://routes.test/api/v1/machines/box/api/terminals/sh1")
    }

    func testOnAnOldServerTheTerminalsListAndProxyStayAsTheyWere() async throws {
        StubTransport.route("/api/v1/terminals", .json(#"[{"id":"box","name":"Linux box","contexts":{}}]"#))
        let c = client()
        let list = try await c.terminalServers()
        XCTAssertEqual(list.map(\.id), ["box"])
        XCTAssertFalse(StubTransport.requested("/api/v1/machines"))
        XCTAssertEqual(c.terminalURLRequest("box", "files/cwd", session: nil).url?.path, "/api/v1/terminals/box/files/cwd")
    }

    /// An old server with external tools turned off answers an empty list: that
    /// is an answer, not a reason to ask the new route.
    func testAnEmptyOldListIsAnAnswer() async throws {
        StubTransport.route("/api/v1/terminals", .json("[]"))
        let list = try await client().terminalServers()
        XCTAssertEqual(list, [])
        XCTAssertFalse(StubTransport.requested("/api/v1/machines"))
    }

    /// 0.14.0 reads a bare `X-Session-Id` as a saved chat and refuses a draft's
    /// id with 403 "Chat access denied"; `local:` is the server's own mark for an
    /// unsaved chat (utils/chat_id.py `NON_SAVED_CHAT_ID_PREFIXES`).
    func testADraftGoesToTheTerminalAsAnUnsavedChat() {
        let id = OpenWebUIClient.unsavedTerminalSession("2B0C-draft")
        XCTAssertEqual(id, "local:2B0C-draft")
        let req = client().terminalURLRequest("box", "files/cwd", session: id)
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Session-Id"), "local:2B0C-draft")
    }

    func testTheTerminalKeyRefusalIsRecognizedOnBothPrefixes() {
        XCTAssertTrue(OpenWebUIClient.isTerminalKeyRefusal(path: "/api/v1/terminals/box/files/cwd", detail: "Invalid API key"))
        XCTAssertTrue(OpenWebUIClient.isTerminalKeyRefusal(path: "/api/v1/machines/box/files/cwd", detail: "Invalid API key"))
        XCTAssertFalse(OpenWebUIClient.isTerminalKeyRefusal(path: "/api/v1/machines/", detail: "Invalid API key"))
    }
}
