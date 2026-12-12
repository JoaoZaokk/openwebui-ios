import XCTest
@testable import OpenWebUIKit

/// A workspace tool the server ran (`tool_ids`) comes back as a citation named
/// `<tool id>/<function>` with no link. The reply showed it as "Busca na web"
/// with a magnifying glass, as if the model had searched — found on 2026-12-07
/// with the server's test tool.
final class CitationCardTests: XCTestCase {

    func testACitationWithoutALinkIsTheToolThatRanNotAWebSearch() {
        let cards = OWToolUse.cards(fromCitations: [OWWebSource(name: "teste_app_ios/palavra_secreta")])
        XCTAssertEqual(cards.count, 1)
        XCTAssertNotEqual(cards[0].action, "web_search")
        XCTAssertEqual(cards[0].title, "teste_app_ios/palavra_secreta")
        XCTAssertEqual(cards[0].icon, "wrench.and.screwdriver")
    }

    func testLinkedCitationsStayOneWebSearchCard() {
        let cards = OWToolUse.cards(fromCitations: [
            OWWebSource(name: "Site A", url: "https://a.example"),
            OWWebSource(name: "Site B", url: "https://b.example"),
        ])
        XCTAssertEqual(cards.map(\.action), ["web_search"])
        XCTAssertEqual(cards[0].sources.map(\.url), ["https://a.example", "https://b.example"])
    }

    func testASearchAndATool_TwoCardsToolFirst() {
        let cards = OWToolUse.cards(fromCitations: [
            OWWebSource(name: "Site A", url: "https://a.example"),
            OWWebSource(name: "weather/get_weather"),
        ])
        XCTAssertEqual(cards.map(\.title), ["weather/get_weather", "Busca na web"])
    }

    func testNoCitationsNoCards() {
        XCTAssertTrue(OWToolUse.cards(fromCitations: []).isEmpty)
    }

    /// The same reply read back from the server: its `sources` carry
    /// `tool_result` (Open WebUI 0.13, middleware `tool_result: True`). It came
    /// back as "arquivo" with a document icon.
    func testAToolResultReadBackFromTheServerIsTheToolNotAFile() throws {
        let json = #"""
        {"id":"r1","role":"assistant","content":"abacaxi-roxo-42",
         "sources":[{"source":{"name":"teste_app_ios/palavra_secreta"},
                     "document":["abacaxi-roxo-42"],
                     "metadata":[{"source":"teste_app_ios/palavra_secreta"}],
                     "tool_result":true}]}
        """#
        let m = try JSONDecoder().decode(OWMessage.self, from: Data(json.utf8))
        XCTAssertEqual(m.toolUses.map(\.action), ["tool"])
        XCTAssertEqual(m.toolUses.first?.title, "teste_app_ios/palavra_secreta")
        XCTAssertEqual(m.toolUses.first?.icon, "wrench.and.screwdriver")
    }

    /// A file the RAG read has no `tool_result`: still "arquivo".
    func testARetrievedFileReadBackIsStillAFile() throws {
        let json = #"""
        {"id":"r2","role":"assistant","content":"x",
         "sources":[{"source":{"name":"manual.pdf"},"document":["texto"],"metadata":[{"source":"manual.pdf"}]}]}
        """#
        let m = try JSONDecoder().decode(OWMessage.self, from: Data(json.utf8))
        XCTAssertEqual(m.toolUses.map(\.action), ["files"])
    }
}
