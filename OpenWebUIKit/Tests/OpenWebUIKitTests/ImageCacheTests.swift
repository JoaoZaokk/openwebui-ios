import XCTest
@testable import OpenWebUIKit

/// Pictures in a conversation (`/api/v1/files/{id}/content`, generated images)
/// were fetched again every time their bubble was rebuilt: opening the chat,
/// scrolling a lazy list past them and back, the 15 s refresh redrawing the
/// screen. Both sessions ignore the HTTP cache on purpose (JSON must never be
/// served stale), and the image view kept the bytes only in its own `@State`.
/// A file's content does not change under the same id, so the client keeps
/// what it fetched, in memory, for as long as the session it was fetched with.
final class ImageCacheTests: XCTestCase {

    private static let file = "/api/v1/files/f1/content"
    private let store = OWKeychainStore(service: "tests.imagecache")
    private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])
    private var picture: StubTransport.Reply { StubTransport.Reply(200, png, headers: ["Content-Type": "image/png"]) }

    override func setUp() { StubTransport.reset(); store.clear() }
    override func tearDown() { StubTransport.reset(); store.clear() }

    private func client() -> OpenWebUIClient {
        store.save(token: "t")
        return OpenWebUIClient(config: OWConfig(baseURL: URL(string: "https://images.test")!),
                               tokens: store, protocolClasses: [StubTransport.self])
    }

    private func fetches(_ path: String = file) -> Int { StubTransport.seen.filter { $0 == path }.count }

    func testAPictureIsFetchedOnceAndThenServedFromMemory() async throws {
        StubTransport.route(Self.file, picture)
        let c = client()
        for _ in 0..<3 {
            let data = try await c.fetchImage(path: "f1")
            XCTAssertEqual(data, png)
        }
        // The same picture by its other spellings resolves to the same URL.
        _ = try await c.fetchImage(path: "/api/v1/files/f1")
        _ = await c.imageData(path: "/api/v1/files/f1/content")
        XCTAssertEqual(fetches(), 1)
    }

    /// A refusal or a missing file is not a picture: asking again must reach the
    /// server, so the retry button can work.
    func testAFailureIsNotRemembered() async throws {
        StubTransport.routeSequence(Self.file, [.json(#"{"detail":"Not found"}"#, status: 404),
                                                picture])
        let c = client()
        do { _ = try await c.fetchImage(path: "f1"); XCTFail("a 404 answered with data") } catch {}
        let data = try await c.fetchImage(path: "f1")
        XCTAssertEqual(data, png)
        XCTAssertEqual(fetches(), 2)
    }

    /// What one account fetched is not shown to the next one on this phone.
    func testSigningOutForgetsThePictures() async throws {
        StubTransport.route(Self.file, picture)
        StubTransport.route("/api/v1/auths/signout", .json("{}"))
        let c = client()
        _ = try await c.fetchImage(path: "f1")
        await c.signOut()
        _ = c.adoptLegacyToken("t2")
        _ = try await c.fetchImage(path: "f1")
        XCTAssertEqual(fetches(), 2)
    }

    /// Nor does a different server get the old one's pictures.
    func testSwitchingServerForgetsThePictures() async throws {
        StubTransport.route(Self.file, picture)
        let c = client()
        _ = try await c.fetchImage(path: "f1")
        c.updateConfig(OWConfig(baseURL: URL(string: "https://other.test")!))
        _ = c.adoptLegacyToken("t2")
        c.updateConfig(OWConfig(baseURL: URL(string: "https://images.test")!))
        _ = c.adoptLegacyToken("t3")
        _ = try await c.fetchImage(path: "f1")
        XCTAssertEqual(fetches(), 2)
    }

    /// A 200 that is not a picture — a proxy's login page — is not kept: the
    /// retry button must reach the server again.
    func testAnAnswerThatIsNotAPictureIsNotKept() async throws {
        StubTransport.routeSequence(Self.file, [.text("<html>sign in</html>"), picture])
        let c = client()
        _ = try await c.fetchImage(path: "f1")
        let data = try await c.fetchImage(path: "f1")
        XCTAssertEqual(data, png)
        XCTAssertEqual(fetches(), 2)
    }
}
