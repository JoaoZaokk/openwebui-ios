import XCTest
import OpenWebUIKit
@testable import OpenWebUI

/// The call's 🔧 against a review of the first version (2026-12-07): the pick
/// was one global list — it followed the person to another server or account,
/// a call opened from a chat rewrote it, ids the server no longer listed kept
/// the 🔧 lit with nothing to untick, the first turn could leave before the list
/// arrived, and a call opened from a temporary chat was saved to the server.
@MainActor
final class VoiceToolsTests: XCTestCase {

    private static let tools = "/api/v1/tools"   // URL.path drops the trailing slash
    private let store = OWKeychainStore(service: "tests.voicetools")
    private let scopeA = "tests.voicetools|server-a|user-1"
    private let scopeB = "tests.voicetools|server-b|user-2"

    override func setUp() {
        super.setUp()
        StubTransport.reset(); store.clear()
        VoiceConversation.forgetTools(scope: scopeA); VoiceConversation.forgetTools(scope: scopeB)
    }
    override func tearDown() {
        StubTransport.reset(); store.clear()
        VoiceConversation.forgetTools(scope: scopeA); VoiceConversation.forgetTools(scope: scopeB)
        super.tearDown()
    }

    private func convo(scope: String, plugins: Bool = true,
                       listed: String = #"[{"id":"weather","name":"Weather"},{"id":"calc","name":"Calc"}]"#) -> VoiceConversation {
        StubTransport.route(Self.tools, .json(listed))
        store.save(token: "t")
        let client = OpenWebUIClient(config: OWConfig(baseURL: URL(string: "https://voicetools.test")!),
                                     tokens: store, protocolClasses: [StubTransport.self])
        return VoiceConversation(client: client, completions: ChatCompletionsClient(client: client),
                                 models: [OWModel(id: "m", name: "m")], defaultModel: "m",
                                 pluginsAvailable: { plugins }, toolsScope: { scope })
    }

    func testThePickIsRememberedPerServerAndAccount() async {
        let a = convo(scope: scopeA)
        await a.refreshTools()
        a.toggleTool("weather")
        XCTAssertEqual(a.armedTools, ["weather"])

        let b = convo(scope: scopeB)
        await b.refreshTools()
        XCTAssertEqual(b.armedTools, [], "a pick made on another server or account came along")

        let a2 = convo(scope: scopeA)
        await a2.refreshTools()
        XCTAssertEqual(a2.armedTools, ["weather"], "the same account lost its pick")
    }

    func testACallFromAChatUsesThatChatsToolsAndLeavesTheVozTabPickAlone() async {
        let tab = convo(scope: scopeA)
        await tab.refreshTools()
        tab.toggleTool("calc")

        let fromChat = convo(scope: scopeA)
        fromChat.seedOnce(chatID: "c1", messages: [], model: "m", toolIDs: [])
        await fromChat.refreshTools()
        XCTAssertEqual(fromChat.armedTools, [], "a chat with no tools got the Voz tab's")
        fromChat.toggleTool("weather")

        let withTools = convo(scope: scopeA)
        withTools.seedOnce(chatID: "c2", messages: [], model: "m", toolIDs: ["weather"])
        await withTools.refreshTools()
        XCTAssertEqual(withTools.armedTools, ["weather"])

        let tabAgain = convo(scope: scopeA)
        await tabAgain.refreshTools()
        XCTAssertEqual(tabAgain.armedTools, ["calc"], "a call from a chat rewrote the Voz tab's pick")
    }

    func testIdsTheServerNoLongerListsDoNotLightTheWrench() async {
        let first = convo(scope: scopeA, listed: #"[{"id":"gone","name":"Gone"},{"id":"calc","name":"Calc"}]"#)
        await first.refreshTools()
        first.toggleTool("gone")

        let later = convo(scope: scopeA, listed: #"[{"id":"calc","name":"Calc"}]"#)
        await later.refreshTools()
        XCTAssertEqual(later.armedTools, [])
        XCTAssertTrue(later.toolIDs.isEmpty, "an id the server dropped is still picked, and nothing in the menu can untick it")
    }

    func testWithPluginsOffNoToolGoesOut() async {
        let c = convo(scope: scopeA, plugins: false)
        await c.refreshTools()
        c.toggleTool("weather")
        XCTAssertEqual(c.armedTools, [], "the server drops tool_ids with plugins off, and the menu is hidden")
    }

    func testACallFromATemporaryChatIsNeverSaved() {
        let c = convo(scope: scopeA)
        XCTAssertTrue(c.savesToServer)
        c.seedOnce(chatID: nil, messages: [], model: "m", temporary: true)
        XCTAssertFalse(c.savesToServer, "the temporary chat and the call would be written to the server")
    }
}
