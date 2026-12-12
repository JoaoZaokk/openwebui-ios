import XCTest
import OpenWebUIKit
@testable import OpenWebUI

/// The report on 1.16 (30): in a call the model could not be given the
/// workspace tools the chat offers, so it could only talk.
final class Build30ReportTests: XCTestCase {

    /// The tools picked for the call go out as `tool_ids`. The server resolves
    /// those only for a request without a `tools` key of its own, so the app's
    /// own search and notes are not declared next to them — the search still
    /// runs if the model writes the call out.
    func testToolsPickedForACallGoOutAndNothingIsDeclaredNextToThem() {
        let r = VoiceConversation.turnRequest(webSearch: true, memory: true, toolIDs: ["weather", "calc"],
                                              notesAllowed: { $0.isEmpty })
        XCTAssertEqual(r.options.toolIDs, ["weather", "calc"])
        XCTAssertTrue(r.options.memory)
        XCTAssertFalse(r.search.offer, "a declared search turns the server's tool_ids off")
        XCTAssertTrue(r.search.mayRun)
        XCTAssertFalse(r.notes, "declared notes turn the server's tool_ids off")
    }

    /// No tools picked: the call works as before — search and notes offered.
    func testWithoutToolsTheCallOffersSearchAndNotesAsBefore() {
        let r = VoiceConversation.turnRequest(webSearch: true, memory: false, toolIDs: [],
                                              notesAllowed: { $0.isEmpty })
        XCTAssertEqual(r.options.toolIDs, [])
        XCTAssertTrue(r.search.offer)
        XCTAssertTrue(r.search.mayRun)
        XCTAssertTrue(r.notes)

        let off = VoiceConversation.turnRequest(webSearch: false, memory: false, toolIDs: [],
                                                notesAllowed: { _ in false })
        XCTAssertFalse(off.search.offer)
        XCTAssertFalse(off.search.mayRun)
        XCTAssertFalse(off.notes)
    }

    /// Only ids the server listed for this account are sent: a pick remembered
    /// from another server, or one this account lost, would be refused.
    func testOnlyToolsTheServerListedAreSent() {
        let listed = [OWNamedItem(id: "weather", name: "Weather"), OWNamedItem(id: "calc", name: "Calc")]
        XCTAssertEqual(VoiceConversation.sendableTools(picked: ["calc", "gone"], listed: listed), ["calc"])
        XCTAssertEqual(VoiceConversation.sendableTools(picked: ["calc"], listed: []), [],
                       "nothing is sent before the list has arrived")
    }
}
