import XCTest
@testable import OpenWebUIKit

/// A reply that searched the web, read back from the server: the search is a
/// `statusHistory` entry with the query and `urls`, and the pages read are in
/// `sources`. The card was built from the entry alone — it had no sources, and
/// the pages in `sources` were dropped because a card already existed. Opening
/// it showed nothing (UX review by agy/neon, 2026-12-08).
final class SearchCardSourcesTests: XCTestCase {

    private let reply = #"""
    {"id":"r1","role":"assistant","content":"A fotossíntese é como as plantas fabricam o próprio alimento.",
     "sources":[
       {"source":{"name":"Fotossíntese","id":"https://pt.wikipedia.org/wiki/Fotoss%C3%ADntese"},
        "document":["A fotossíntese é como as plantas fabricam o próprio alimento usando luz."],
        "metadata":[{"source":"https://pt.wikipedia.org/wiki/Fotoss%C3%ADntese"}]},
       {"source":{"name":"Photosynthesis","id":"https://www.khanacademy.org/science/biology/photosynthesis-in-plants"},
        "document":["Photosynthesis is the process by which plants make food."],
        "metadata":[{"source":"https://www.khanacademy.org/science/biology/photosynthesis-in-plants"}]}],
     "statusHistory":[{"action":"web_search","description":"","query":"fotossíntese explicação simples","done":true,
       "urls":["https://pt.wikipedia.org/wiki/Fotoss%C3%ADntese",
               "https://www.khanacademy.org/science/biology/photosynthesis-in-plants"]}]}
    """#

    func testTheSearchCardListsThePagesItRead() throws {
        let m = try JSONDecoder().decode(OWMessage.self, from: Data(reply.utf8))
        XCTAssertEqual(m.toolUses.count, 1, "one search, one card")
        let card = try XCTUnwrap(m.toolUses.first)
        XCTAssertEqual(card.action, "web_search")
        XCTAssertEqual(card.query, "fotossíntese explicação simples")
        XCTAssertEqual(card.sources.map(\.title), ["Fotossíntese", "Photosynthesis"], "the card opens empty")
        XCTAssertEqual(card.sources.map(\.url), ["https://pt.wikipedia.org/wiki/Fotoss%C3%ADntese",
                                                 "https://www.khanacademy.org/science/biology/photosynthesis-in-plants"])
        XCTAssertFalse(card.results.isEmpty, "what the model read is not in the card")
    }

    /// Without `sources`, the entry's own `urls` are still the pages.
    func testOnlyUrlsStillListThePages() throws {
        let json = #"""
        {"id":"r2","role":"assistant","content":"x",
         "statusHistory":[{"action":"web_search","query":"q","done":true,"urls":["https://a.example/x","https://b.example/y"]}]}
        """#
        let m = try JSONDecoder().decode(OWMessage.self, from: Data(json.utf8))
        XCTAssertEqual(m.toolUses.first?.sources.map(\.url), ["https://a.example/x", "https://b.example/y"])
        XCTAssertEqual(m.toolUses.first?.sources.map(\.title), ["a.example", "b.example"])
    }
}
