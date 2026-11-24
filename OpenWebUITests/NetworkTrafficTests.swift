import XCTest
import OpenWebUIKit
@testable import OpenWebUI

/// Requests per flow, counted at the transport (1.17).
///
/// Measured against the real server through a recording proxy (private repo,
/// testing/net-ledger), three habits cost the most for nothing:
///
/// - every tab (Conversas, Notas, Workspace) asked for its whole list again each
///   time it was shown: SwiftUI restarts a `.task` on every appearance, so going
///   back to the chat list or hopping between tabs re-ran 3 to 5 requests;
/// - an open chat was downloaded whole every 15 s for as long as it stayed on
///   screen, changed or not: 40 full copies in ten idle minutes.
///
/// Explicit reloads — pull to refresh, a save, the editor closing — still ask
/// every time; only showing the screen again inside a minute is free.
@MainActor
final class NetworkTrafficTests: XCTestCase {

    private let store = OWKeychainStore(service: "tests.traffic")

    override func setUp() { super.setUp(); StubTransport.reset(); store.clear() }
    override func tearDown() { StubTransport.reset(); store.clear(); super.tearDown() }

    private func client() -> OpenWebUIClient {
        store.save(token: "t")
        return OpenWebUIClient(config: OWConfig(baseURL: URL(string: "https://traffic.test")!),
                               tokens: store, protocolClasses: [StubTransport.self])
    }

    /// `URL.path` drops a trailing slash, so `/api/v1/notes/` is seen (and routed)
    /// as `/api/v1/notes`.
    private func count(_ path: String) -> Int { StubTransport.seen.filter { $0 == path }.count }

    // MARK: - Chat list

    private func routeList() {
        StubTransport.route("/api/v1/chats", .json(#"[{"id":"c1","title":"Um","updated_at":1}]"#))
        StubTransport.route("/api/v1/chats/pinned", .json("[]"))
        StubTransport.route("/api/v1/folders", .json("[]"))
    }

    func testComingBackToTheListInsideAMinuteAsksNothing() async {
        routeList()
        let list = ChatStore(client: client(), cache: ServerChatCache())
        var now = Date(timeIntervalSince1970: 1_000)
        list.now = { now }
        await list.appeared()                  // the tab, first time
        XCTAssertEqual(StubTransport.seen.count, 3, "chats, pinned, folders")
        now += 20; await list.appeared()       // back from a chat
        now += 20; await list.appeared()       // back from another tab
        XCTAssertEqual(StubTransport.seen.count, 3)
        XCTAssertEqual(list.chats.map(\.id), ["c1"])

        now += 61; await list.appeared()       // a minute later the server is asked again
        XCTAssertEqual(StubTransport.seen.count, 6)
    }

    func testPullToRefreshAndASaveAlwaysAsk() async {
        routeList()
        let list = ChatStore(client: client(), cache: ServerChatCache())
        await list.appeared()
        await list.load()                      // pull to refresh / `onChanged` after a save
        XCTAssertEqual(count("/api/v1/chats"), 2)
    }

    /// A list that never answered is not fresh: the next appearance tries again.
    func testAFailedLoadIsAskedAgainOnTheNextAppearance() async {
        StubTransport.route("/api/v1/chats", .failing(.notConnectedToInternet))
        let list = ChatStore(client: client(), cache: ServerChatCache())
        await list.appeared()
        await list.appeared()
        XCTAssertEqual(count("/api/v1/chats"), 2)
    }

    // MARK: - Notes and Workspace

    func testNotesAreNotFetchedAgainWhenTheTabIsShownAgain() async {
        StubTransport.route("/api/v1/notes", .json("[]"))
        let notes = NotesStore(client: client())
        var now = Date(timeIntervalSince1970: 1_000)
        notes.now = { now }
        await notes.appeared()
        now += 30; await notes.appeared()
        XCTAssertEqual(count("/api/v1/notes"), 1)
        await notes.load()                     // the editor closed: always asked
        XCTAssertEqual(count("/api/v1/notes"), 2)
        now += 61; await notes.appeared()
        XCTAssertEqual(count("/api/v1/notes"), 3)
    }

    func testWorkspaceIsNotFetchedAgainWhenTheTabIsShownAgain() async {
        StubTransport.route("/api/v1/models/list", .json(#"{"items":[],"total":0}"#))
        for p in ["/api/v1/knowledge", "/api/v1/prompts", "/api/v1/tools", "/api/v1/functions"] {
            StubTransport.route(p, .json("[]"))
        }
        let ws = WorkspaceStore(client: client())
        var now = Date(timeIntervalSince1970: 1_000)
        ws.now = { now }
        await ws.appeared()
        let first = StubTransport.seen.count
        XCTAssertGreaterThanOrEqual(first, 5)
        now += 30; await ws.appeared()
        XCTAssertEqual(StubTransport.seen.count, first)
        now += 61; await ws.appeared()
        XCTAssertEqual(StubTransport.seen.count, 2 * first)
    }

    // MARK: - An open chat

    private static let chatPath = "/api/v1/chats/c1"

    private func chatJSON(reply: String) -> StubTransport.Reply {
        .json("""
        {"id":"c1","title":"Um","chat":{"id":"c1","title":"Um","models":["m"],
          "history":{"messages":{
            "u1":{"id":"u1","role":"user","content":"oi","timestamp":1,"parentId":null,"childrenIds":["a1"]},
            "a1":{"id":"a1","role":"assistant","content":"\(reply)","timestamp":2,"parentId":"u1","childrenIds":[],"done":true}},
           "currentId":"a1"},
          "messages":[{"id":"u1","role":"user","content":"oi","timestamp":1},
                      {"id":"a1","role":"assistant","content":"\(reply)","timestamp":2}]}}
        """)
    }

    private func openChat() -> ChatViewModel {
        ChatViewModel(client: client(), completions: ChatCompletionsClient(client: client()),
                      chat: OWChatSummary(id: "c1", title: "Um"),
                      models: [OWModel(id: "m", name: "m")], defaultModel: "m")
    }

    /// Runs the on-screen refresh against a clock that only moves when it sleeps,
    /// for `seconds` of screen time.
    private func poll(_ vm: ChatViewModel, for seconds: TimeInterval) async -> [TimeInterval] {
        var clock: TimeInterval = 0
        var fetchedAt: [TimeInterval] = []
        StubTransport.onRequest = { req in
            if req.url?.path == Self.chatPath { fetchedAt.append(clock) }
        }
        await vm.pollRemote(sleep: { s in
            clock += s
            if clock > seconds { throw CancellationError() }
        })
        StubTransport.onRequest = nil
        return fetchedAt
    }

    func testAnIdleChatLeftOpenTenMinutesIsFetchedAFewTimesNotForty() async {
        StubTransport.route(Self.chatPath, chatJSON(reply: "olá"))
        let vm = openChat()
        let fetchedAt = await poll(vm, for: 600)
        XCTAssertLessThanOrEqual(fetchedAt.count, 8, "fetched at \(fetchedAt)")
        // Still looked at quickly at first, when a reply from the web is likeliest.
        XCTAssertEqual(fetchedAt.first, 15)
        XCTAssertEqual(vm.messages.last?.content, "olá")
    }

    /// Something new on the server — a reply streaming in on the web — brings the
    /// quick pace back, so the rest of it shows up as fast as before.
    func testAChangeOnTheServerBringsTheQuickPaceBack() async {
        let same = chatJSON(reply: "olá")
        StubTransport.routeSequence(Self.chatPath, [same, same, same, chatJSON(reply: "olá, de novo")])
        StubTransport.route(Self.chatPath, chatJSON(reply: "olá, de novo"))
        let vm = openChat()
        let fetchedAt = await poll(vm, for: 400)
        // 15, 45 (+30), 105 (+60), 225 (+120): changed → +15 → 240.
        XCTAssertEqual(Array(fetchedAt.prefix(5)), [15, 45, 105, 225, 240], "fetched at \(fetchedAt)")
        XCTAssertEqual(vm.messages.last?.content, "olá, de novo")
    }
}
