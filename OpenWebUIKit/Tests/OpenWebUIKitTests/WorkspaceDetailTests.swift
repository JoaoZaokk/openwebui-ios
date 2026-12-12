import XCTest
@testable import OpenWebUIKit

/// What the Workspace tab needs to make its rows do something (UX review,
/// 2026-12-08: "100% of the tab is read-only"): a prompt's text, a function's
/// type, and the documents in a knowledge base.
///
/// Shapes from open-webui `backend/open_webui/models/{prompts,knowledge,files}.py`:
/// a prompt is `{command, title, content}`; `GET /api/v1/knowledge/{id}/files`
/// answers `KnowledgeFileListResponse {items: [FileUserResponse], total}` with the
/// name in `meta.name` (falling back to `filename`); older servers only have
/// `GET /api/v1/knowledge/{id}`, whose `files` carry `meta.name`.
final class WorkspaceDetailTests: XCTestCase {

    private static let store = OWKeychainStore(service: "tests.workspace")

    override func setUp() { StubTransport.reset(); Self.store.clear() }
    override func tearDown() { StubTransport.reset(); Self.store.clear() }

    private func client() -> OpenWebUIClient {
        OpenWebUIClient(config: OWConfig(baseURL: URL(string: "https://ws.test")!),
                        tokens: Self.store, protocolClasses: [StubTransport.self])
    }

    func testAPromptCarriesItsText() async throws {
        StubTransport.route("/api/v1/prompts", .json("""
        [{"command":"/resumo","title":"Resumo","content":"Resuma o texto abaixo em 3 tópicos."}]
        """))
        let p = try await client().prompts()
        XCTAssertEqual(p.first?.name, "Resumo")
        XCTAssertEqual(p.first?.content, "Resuma o texto abaixo em 3 tópicos.")
    }

    func testAFunctionCarriesItsType() async throws {
        StubTransport.route("/api/v1/functions", .json("""
        [{"id":"f1","name":"Filtro","type":"filter","is_active":true,"meta":{"description":"d"}}]
        """))
        let f = try await client().functions()
        XCTAssertEqual(f.first?.type, "filter")
        XCTAssertEqual(f.first?.description, "d")
    }

    func testTheDocumentsOfAKnowledgeBase() async throws {
        StubTransport.route("/api/v1/knowledge/kb1/files", .json("""
        {"items":[{"id":"a","user_id":"u","filename":"manual.pdf","meta":{"name":"Manual da equipe.pdf","size":2048},"created_at":1},
                  {"id":"b","user_id":"u","filename":"faq.md","meta":null,"created_at":2}],
         "directories":[],"breadcrumbs":[],"total":2}
        """))
        let docs = try await client().knowledgeFiles("kb1")
        XCTAssertEqual(docs.map(\.name), ["Manual da equipe.pdf", "faq.md"])
        XCTAssertEqual(docs.first?.size, 2048)
    }

    /// A server without the `/files` route: the knowledge base's own record.
    func testOlderServersListTheDocumentsInTheBaseItself() async throws {
        StubTransport.route("/api/v1/knowledge/kb1/files", .json(#"{"detail":"Not Found"}"#, status: 404))
        StubTransport.route("/api/v1/knowledge/kb1", .json("""
        {"id":"kb1","name":"Base","files":[{"id":"a","meta":{"name":"velho.txt","size":10},"created_at":1,"updated_at":1}]}
        """))
        let docs = try await client().knowledgeFiles("kb1")
        XCTAssertEqual(docs.map(\.name), ["velho.txt"])
    }
}
