import XCTest

/// Everything the outside UX review asked to change (agy/neon, 2026-12-08,
/// `releases/1.17/neon-ux/RESPOSTA-UX.md` in the private repository), checked on
/// the running app against the local stub (port 8778). Runs only with the stub
/// up: `TEST_RUNNER_OW_STUB=1`.
final class UXRoundOneUITests: XCTestCase {

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["OW_STUB"] == "1" else { throw XCTSkip("OW_STUB not set") }
        continueAfterFailure = true
    }

    private func launch(_ route: String, _ extra: [String] = []) {
        app = XCUIApplication()
        var args = ["-openwebui.baseURL", "http://127.0.0.1:8778", "-screenshotHost", "ai.example.com",
                    "-odysseus.theme.id", "openwebui", "-AppleLanguages", "(pt-BR)", "-AppleLocale", "pt_BR"]
        if route == "login" { args += ["-screenshotSignedOut", "YES"] }
        else { args += ["-screenshotToken", "stub-token", "-screenshotRoute", route] }
        app.launchArguments = args + extra
        app.launch()
        if route != "login" { _ = app.tabBars.firstMatch.waitForExistence(timeout: 30) }
    }

    private func any(_ label: String) -> XCUIElement {
        // Case-insensitive: list section headers reach VoiceOver in capitals.
        app.descendants(matching: .any).matching(NSPredicate(format: "label ==[c] %@", label)).firstMatch
    }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
    }

    // MARK: - Voz (V1–V3)

    /// One control: the orb is the button, and the old "Iniciar conversa"
    /// button under it is gone. The empty top half says what to do.
    func testTheVoiceTabHasOneStartControlAndAWelcome() {
        launch("voicetab")
        let orb = app.buttons["Iniciar conversa por voz"]
        XCTAssertTrue(orb.waitForExistence(timeout: 15), "the orb is not a button")
        XCTAssertFalse(app.buttons["Iniciar conversa"].exists, "the second start button is still there")
        XCTAssertGreaterThanOrEqual(orb.frame.height, 44)
        XCTAssertTrue(app.staticTexts["Fale normalmente — eu respondo em voz alta."].exists, "no welcome")
        XCTAssertTrue(app.buttons["voice.engine"].exists, "no shortcut to Voz e modelos")
        XCTAssertFalse(app.buttons["voice.end"].exists, "Encerrar shown before a call")
        // The title sits in the middle, like on the other tabs.
        let title = app.navigationBars.staticTexts["Voz"]
        XCTAssertTrue(title.exists)
        XCTAssertEqual(title.frame.midX, app.windows.firstMatch.frame.midX, accuracy: 12, "the title is pushed aside")
        let globe = app.buttons["voice.webSearch"]
        XCTAssertEqual(globe.value as? String, "Ligado")
        shot("voz-aba")
    }

    // MARK: - Workspace (K1–K3)

    func testWorkspaceSpeaksPortugueseAndItsPromptFillsTheComposer() {
        launch("workspace")
        XCTAssertTrue(any("Modelos (3)").waitForExistence(timeout: 20))
        // The last sections sit below the fold, and a List only builds what is on screen.
        for _ in 0..<4 where !any("Funções (1)").exists { app.swipeUp() }
        XCTAssertTrue(any("Ferramentas (2)").exists, "Tools not renamed")
        XCTAssertTrue(any("Funções (1)").exists, "Functions not renamed")
        XCTAssertFalse(any("Vazio").exists, "a section claims to be empty")
        let prompt = app.buttons["workspace.item./resumir"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5), "the prompt row does nothing")
        prompt.tap()
        XCTAssertTrue(app.staticTexts["Resumir um texto em tópicos"].waitForExistence(timeout: 5))
        shot("workspace-prompt")
        app.buttons["workspace.usePrompt"].tap()
        let composer = app.textViews["composer.field"].exists ? app.textViews["composer.field"] : app.textFields["composer.field"]
        XCTAssertTrue(composer.waitForExistence(timeout: 15), "no chat opened")
        XCTAssertEqual(composer.value as? String, "Resumir um texto em tópicos", "the composer is not filled")
    }

    func testAKnowledgeBaseListsItsDocuments() {
        launch("workspace")
        let kb = app.buttons["workspace.item.knowledge-0"]
        XCTAssertTrue(kb.waitForExistence(timeout: 20))
        kb.tap()
        XCTAssertTrue(app.staticTexts["manual-ferias.pdf"].waitForExistence(timeout: 10), "no documents")
        XCTAssertTrue(app.buttons["workspace.useKnowledge"].exists)
        shot("workspace-base")
    }

    // MARK: - Login (L1, L3) and the stub's error trigger

    func testTheServerIsAButtonAndTheFieldsHaveNames() {
        launch("login")
        let server = app.buttons["login.server"]
        XCTAssertTrue(server.waitForExistence(timeout: 30), "the server is not a button")
        XCTAssertGreaterThanOrEqual(server.frame.height, 44)
        XCTAssertEqual(app.textFields["login.email"].label, "E-mail")
        XCTAssertEqual(app.secureTextFields["login.pass"].label, "Senha")
        app.buttons["login.showPassword"].tap()
        XCTAssertTrue(app.textFields["login.pass"].waitForExistence(timeout: 3), "the eye does not show the password")
        shot("login")
        server.tap()
        let test = app.buttons["server.test"]
        XCTAssertTrue(test.waitForExistence(timeout: 10))
        test.tap()
        XCTAssertTrue(app.descendants(matching: .any)["server.test.ok"].waitForExistence(timeout: 15), "no answer to the test")
        shot("servidor-teste")
    }

    func testAWrongPasswordIsSaid() {
        launch("login")
        let email = app.textFields["login.email"]
        XCTAssertTrue(email.waitForExistence(timeout: 30))
        email.tap(); email.typeText("erro@example.com")
        let pass = app.secureTextFields["login.pass"]
        pass.tap(); pass.typeText("qualquer")
        app.buttons["login.submit"].tap()
        let said = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "incorrect")).firstMatch
        let saidPT = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "senha")).firstMatch
        XCTAssertTrue(said.waitForExistence(timeout: 15) || saidPT.exists, "the refusal is not shown")
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        shot("login-erro")
    }

    // MARK: - Imagem (I1–I3)

    func testTheImageScreenHasOnePromptAndShareBesideSave() {
        launch("image:um gato astronauta em aquarela")
        XCTAssertFalse(app.textFields["Descreva sua ideia em palavras simples…"].exists, "the second prompt field is back")
        XCTAssertTrue(app.buttons["image.improve"].waitForExistence(timeout: 10), "no Melhorar com IA")
        let result = app.buttons["image.result"]
        XCTAssertTrue(result.waitForExistence(timeout: 40), "no picture")
        XCTAssertTrue(app.buttons["Compartilhar"].exists, "no Compartilhar")
        XCTAssertTrue(app.buttons["Copiar"].exists, "no Copiar")
        XCTAssertTrue(app.buttons["Compartilhar"].isHittable, "the result was not scrolled to")
        shot("imagem-resultado")
    }

    // MARK: - Ajustes (A1–A3)

    func testSettingsAreGroupedAndThemesCarryNoOtherBrand() {
        launch("settings")
        XCTAssertTrue(any("GERAL").waitForExistence(timeout: 15), "no Geral group")
        XCTAssertTrue(any("CONTA E SERVIDOR").exists)
        XCTAssertFalse(any("DIAGNÓSTICO").exists, "one-row sections are back")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "🌐")).firstMatch.exists,
                       "two globes on the Idioma row")
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Tema")).firstMatch.tap()
        XCTAssertTrue(any("Indigo").waitForExistence(timeout: 10))
        for brand in ["Claude", "ChatGPT", "Codex", "Gemini", "Hermes", "Odysseus Midnight", "Anthropic Sans"] {
            XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", brand)).firstMatch.exists,
                           "\(brand) on the theme screen")
        }
        shot("tema")
    }

    // MARK: - Chat: reading aloud (V4) and a dropped stream (S2)

    /// The 🔊 on a reply: a bar says it is speaking, with Parar; and when the
    /// voice ends by itself the bar goes away — the review saw the 🔊 still lit
    /// 13.5 s in, on a reply that takes longer than that to read.
    func testReadingAReplyShowsABarThatEndsWithTheVoice() {
        launch("chat:c-voz")
        let speak = app.buttons.matching(identifier: "message.speak").firstMatch
        XCTAssertTrue(speak.waitForExistence(timeout: 20))
        speak.tap()
        let bar = app.descendants(matching: .any)["chat.playback"]
        XCTAssertTrue(bar.waitForExistence(timeout: 20), "no playback bar")
        shot("lendo-em-voz-alta")
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: bar)
        waitForExpectations(timeout: 60)
        // Stop on demand, too.
        speak.tap()
        XCTAssertTrue(bar.waitForExistence(timeout: 20))
        app.buttons["chat.playback.stop"].tap()
        expectation(for: gone, evaluatedWith: bar)
        waitForExpectations(timeout: 5)
    }

    func testADroppedReplyOffersARetry() {
        launch("ask:Teste erro-rede: me explique algo")
        XCTAssertTrue(app.buttons["chat.retry"].waitForExistence(timeout: 40), "no Tentar novamente after the drop")
        shot("queda-de-rede")
    }
}
