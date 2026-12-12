import XCTest
import Combine
import OpenWebUIKit
@testable import OpenWebUI

/// The chat list asks `isShared` for every row while it draws. It used to
/// reload the set into a `@Published` property whenever the set was empty —
/// which it is on any account that shares nothing — so each row published a
/// change, the list redrew, and the main thread spun at 100 % (UI tests:
/// "main thread busy for 30 s", 2026-12-08).
@MainActor
final class ChatListRenderTests: XCTestCase {

    func testAskingWhetherAChatIsSharedDoesNotRedrawTheList() {
        let tokens = OWKeychainStore(service: "tests.chatlist")
        let client = OpenWebUIClient(config: OWConfig(baseURL: URL(string: "https://list.test")!), tokens: tokens)
        let store = ChatStore(client: client, cache: ServerChatCache())
        var changes = 0
        let sub = store.objectWillChange.sink { changes += 1 }
        let chat = OWChatSummary(id: "c1", title: "Uma conversa")
        for _ in 0..<5 { _ = store.isShared(chat) }
        XCTAssertEqual(changes, 0, "isShared published \(changes) changes while the list was drawing")
        sub.cancel()
    }
}
