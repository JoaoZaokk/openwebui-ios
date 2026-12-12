import XCTest
@testable import OpenWebUIKit

/// Code in a reply was one colour (UX review, 2026-12-08). The split behind the
/// colours: keywords, strings, comments and numbers of the common languages,
/// and nothing lost or reordered on the way.
final class CodeHighlightTests: XCTestCase {

    private func kinds(_ code: String, _ lang: String?) -> [(String, CodeHighlight.Kind)] {
        CodeHighlight.segments(code, language: lang).map { (String(code[$0.range]), $0.kind) }
    }

    func testPythonKeywordsStringsCommentsAndNumbers() {
        let code = "import csv\n# soma\ntotal = sum(float(x) for x in f if x != \"\")\nprint(total, 20)"
        let k = kinds(code, "python")
        XCTAssertTrue(k.contains { $0 == ("import", .keyword) })
        XCTAssertTrue(k.contains { $0 == ("for", .keyword) })
        XCTAssertTrue(k.contains { $0 == ("# soma", .comment) })
        XCTAssertTrue(k.contains { $0 == ("\"\"", .string) })
        XCTAssertTrue(k.contains { $0 == ("20", .number) })
        XCTAssertFalse(k.contains { $0.0 == "total" && $0.1 == .keyword })
    }

    func testTheSegmentsAreTheWholeCodeInOrder() {
        let code = "let s = \"a // not a comment\" // real\nvar n = 3.5"
        let segs = CodeHighlight.segments(code, language: "swift")
        XCTAssertEqual(segs.map { String(code[$0.range]) }.joined(), code)
        let k = kinds(code, "swift")
        XCTAssertTrue(k.contains { $0 == ("\"a // not a comment\"", .string) }, "a comment inside a string")
        XCTAssertTrue(k.contains { $0 == ("// real", .comment) })
        XCTAssertTrue(k.contains { $0 == ("3.5", .number) })
    }

    func testJSONAndShell() {
        XCTAssertTrue(kinds(#"{"a": 1, "b": true}"#, "json").contains { $0 == ("true", .keyword) })
        XCTAssertTrue(kinds(#"{"a": 1}"#, "json").contains { $0 == ("\"a\"", .string) })
        let sh = kinds("if [ -f x ]; then echo 'ok' # done\nfi", "bash")
        XCTAssertTrue(sh.contains { $0 == ("then", .keyword) })
        XCTAssertTrue(sh.contains { $0 == ("'ok'", .string) })
        XCTAssertTrue(sh.contains { $0 == ("# done", .comment) })
    }

    func testAnUnknownLanguageStillGetsStringsAndNumbersButNoKeywords() {
        let k = kinds("foo \"bar\" 42 if", "cobol")
        XCTAssertTrue(k.contains { $0 == ("\"bar\"", .string) })
        XCTAssertTrue(k.contains { $0 == ("42", .number) })
        XCTAssertFalse(k.contains { $0.1 == .keyword })
    }

    func testIdentifiersWithDigitsAreNotNumbers() {
        XCTAssertFalse(kinds("x2 = v1", "python").contains { $0.1 == .number })
    }
}
