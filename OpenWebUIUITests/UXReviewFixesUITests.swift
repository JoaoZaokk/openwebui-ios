import XCTest

/// Bugs an outside UX review found by using the app (agy/neon, 2026-12-08),
/// against the local stub (port 8778) with the Debug launch arguments that sign
/// in without the login screen, as `ExportTourUITests`. Runs only with the stub
/// up: `TEST_RUNNER_OW_STUB=1`.
final class UXReviewFixesUITests: XCTestCase {

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["OW_STUB"] == "1" else { throw XCTSkip("OW_STUB not set") }
        continueAfterFailure = true
    }

    private func launch(_ route: String) {
        app = XCUIApplication()
        app.launchArguments = [
            "-openwebui.baseURL", "http://127.0.0.1:8778", "-screenshotToken", "stub-token",
            "-screenshotHost", "ai.example.com", "-odysseus.theme.id", "openwebui",
            "-screenshotRoute", route, "-AppleLanguages", "(pt-BR)", "-AppleLocale", "pt_BR",
        ]
        app.launch()
        _ = app.tabBars.firstMatch.waitForExistence(timeout: 30)
    }

    /// Opening the search card listed nothing: the card came from the search
    /// entry alone, and the pages read were dropped.
    func testOpeningTheSearchCardListsThePagesRead() {
        launch("chat:c-foto")
        let card = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "fotossíntese explicação simples")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 20), "no search card")
        card.tap()
        let page = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Fotossíntese")).firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 5), "the opened card lists no page")
    }

    /// The language chip and the copy button sat on top of the first line of code.
    func testTheCodeBlockControlsDoNotCoverTheCode() {
        launch("chat:c-codigo")
        let copy = app.buttons["code.copy"]
        XCTAssertTrue(copy.waitForExistence(timeout: 20), "no copy button on the code block")
        let code = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "import csv")).firstMatch
        XCTAssertTrue(code.waitForExistence(timeout: 5), "no code text")
        XCTAssertLessThanOrEqual(copy.frame.maxY, code.frame.minY + 1,
                                 "the copy button covers the code: \(copy.frame) over \(code.frame)")
    }

    /// The paragraph after a code block sat on the block's bottom edge (owner,
    /// 2026-12-08: "adiciona um espaco separador aqui"). The code text ends 12
    /// pt above the block's edge; the paragraph must start a paragraph's gap
    /// further down.
    func testTheParagraphAfterACodeBlockHasRoom() {
        launch("chat:c-codigo")
        let code = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "import csv")).firstMatch
        let after = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Se o arquivo")).firstMatch
        XCTAssertTrue(code.waitForExistence(timeout: 20) && after.waitForExistence(timeout: 5))
        let gap = after.frame.minY - code.frame.maxY
        XCTAssertGreaterThanOrEqual(gap, 24, "the paragraph sits \(gap) pt under the code")
    }

    /// Two "Concluído" at once — one in the bar, one over the keyboard, on top
    /// of the model picker.
    func testTheImageScreenHasOneDoneButton() {
        launch("list")
        app.tabBars.firstMatch.buttons["Imagem"].tap()
        let field = app.textViews.firstMatch.exists ? app.textViews.firstMatch : app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        sleep(2)
        let done = app.buttons.matching(NSPredicate(format: "label == %@", "Concluído"))
        XCTAssertEqual(done.count, 1, "\(done.count) Concluído with the keyboard up")
    }
}
