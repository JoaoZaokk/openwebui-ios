import XCTest

/// Every request the app sends, per flow, as a user produces them.
///
/// Drives the app through the flows whose traffic is worth counting — first
/// launch, sign-in, a signed-in cold launch, opening a chat, one message, the
/// tabs, Ajustes, a trip to the background and back, one voice turn — and
/// before each one tells a recording proxy which flow the next requests belong
/// to. The proxy sits between the app and the server and writes one line per
/// request (method, path, status, bytes, time); the test itself asserts only
/// that each flow got where it was going.
///
/// The fixture is the owner's, typed in like the walkthrough's: server, email,
/// Senha. Its `server` is the proxy's local address, so nothing here needs the
/// cleartext consent.
///
///     TEST_RUNNER_OW_FIXTURE=…/ledger-login TEST_RUNNER_OW_LEDGER_MARK=http://127.0.0.1:8899 \
///       xcodebuild test -scheme OpenWebUI-UI -only-testing:OpenWebUIUITests/NetworkLedgerUITests …
///
/// Start from an uninstalled app: the first flow is a first launch.
final class NetworkLedgerUITests: XCTestCase {

    private struct Fixture { let server, email, senha: String }

    private func fixture() throws -> Fixture {
        let env = ProcessInfo.processInfo.environment
        let path = try XCTUnwrap(env["OW_FIXTURE"], "set TEST_RUNNER_OW_FIXTURE")
        var fields: [String: String] = [:]
        for line in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 { fields[parts[0]] = parts[1] }
        }
        return Fixture(server: try XCTUnwrap(fields["server"]), email: try XCTUnwrap(fields["email"]),
                       senha: try XCTUnwrap(fields["senha"]))
    }

    /// Tells the proxy that what follows belongs to `flow`. Synchronous, so no
    /// request of the previous flow can be counted under the new label.
    private func mark(_ flow: String) {
        guard let base = ProcessInfo.processInfo.environment["OW_LEDGER_MARK"],
              let url = URL(string: base + "/__ledger/mark?flow=" + flow) else { return }
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: url) { _, _, _ in done.signal() }.resume()
        _ = done.wait(timeout: .now() + 5)
    }

    private func snap(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = name; a.lifetime = .keepAlways
        add(a)
    }

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(pt-BR)", "-AppleLocale", "pt_BR"] + extra
        addUIInterruptionMonitor(withDescription: "permissions") { alert in
            for label in ["Agora Não", "Not Now", "Permitir", "Allow", "OK"] where alert.buttons[label].exists {
                alert.buttons[label].tap(); return true
            }
            return false
        }
        app.launch()
        return app
    }

    private func dismissSystemAlert(wait: TimeInterval = 0.5) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for label in ["Permitir", "Allow", "Agora Não", "Not Now"] {
            let b = springboard.buttons[label]
            if b.waitForExistence(timeout: wait) { b.tap(); return }
        }
    }

    /// iOS 27's floating tab bar sometimes drops a tap: tap until it is selected.
    private func select(_ app: XCUIApplication, tab label: String) {
        let tab = app.tabBars.firstMatch.buttons[label]
        XCTAssertTrue(tab.waitForExistence(timeout: 10), "no \(label) tab")
        for _ in 0..<4 where !tab.isSelected {
            tab.tap()
            _ = tab.waitForSelection(timeout: 3)
        }
    }

    func testEveryFlowThroughTheLedger() throws {
        // A step that did not get where it was going makes every later count wrong.
        continueAfterFailure = false
        let f = try fixture()
        let tabBar: (XCUIApplication) -> XCUIElement = { $0.tabBars.firstMatch }

        // 1. First launch: the server sheet, then the login screen reads the server.
        mark("01-first-launch")
        var app = launch()
        let url = app.textFields["server.url"]
        let email = app.textFields["login.email"]
        let deadline = Date().addingTimeInterval(90)
        while Date() < deadline, !url.exists, !email.exists, !tabBar(app).exists { usleep(300_000) }
        XCTAssertFalse(tabBar(app).exists, "start from an uninstalled app: this one is already signed in")
        if url.exists {
            url.tap()
            url.typeText(f.server)
            app.buttons["server.save"].tap()
        }
        XCTAssertTrue(email.waitForExistence(timeout: 60), "no login screen")
        sleep(5)
        snap(app, "login")

        // 2. Sign-in: email, Senha, Entrar, until the list has settled.
        mark("02-sign-in")
        email.tap()
        email.typeText(f.email)
        let pass = app.secureTextFields["login.pass"]
        XCTAssertTrue(pass.waitForExistence(timeout: 5))
        pass.tap()
        pass.typeText(f.senha)
        app.buttons["login.submit"].tap()
        XCTAssertTrue(tabBar(app).waitForExistence(timeout: 90), "no tab bar after Entrar")
        XCTAssertTrue(app.collectionViews.cells.firstMatch.waitForExistence(timeout: 30), "no chat in the list")
        sleep(8)
        dismissSystemAlert()
        snap(app, "conversas")

        // 3. Cold launch, signed in.
        mark("03-cold-launch-signed-in")
        app.terminate()
        app = launch()
        XCTAssertTrue(tabBar(app).waitForExistence(timeout: 60))
        XCTAssertTrue(app.collectionViews.cells.firstMatch.waitForExistence(timeout: 30))
        sleep(8)

        // 4. Open the most recent chat.
        mark("04-open-chat")
        app.collectionViews.cells.firstMatch.tap()
        let field = app.descendants(matching: .any)["composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 30))
        sleep(6)
        snap(app, "conversa-aberta")

        // 4b. The chat left on screen, untouched, for three minutes: what the
        // quiet refresh costs while nothing changes.
        mark("04b-chat-idle-3min")
        sleep(180)

        // 5. One message, until the reply, its title and suggestions have settled.
        mark("05-send-message")
        field.tap()
        field.typeText("Responda só: ok.")
        app.buttons["composer.send"].tap()
        let stop = app.buttons["composer.stop"]
        _ = stop.waitForExistence(timeout: 30)
        let ended = NSPredicate { _, _ in !stop.exists && app.buttons["composer.send"].exists }
        expectation(for: ended, evaluatedWith: NSObject())
        waitForExpectations(timeout: 180)
        dismissSystemAlert(wait: 3)
        _ = app.buttons.matching(identifier: "chat.followUp").firstMatch.waitForExistence(timeout: 60)
        sleep(6)
        snap(app, "respondida")

        // 6. Back to the list.
        mark("06-back-to-list")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["chats.new"].waitForExistence(timeout: 10))
        sleep(6)

        // 7–10. Each tab, first visit.
        mark("07-tab-notes");     select(app, tab: "Notas");     sleep(6)
        mark("08-tab-image");     select(app, tab: "Imagem");    sleep(5)
        mark("09-tab-voice");     select(app, tab: "Voz");       sleep(5)
        mark("10-tab-workspace"); select(app, tab: "Workspace"); sleep(6)
        snap(app, "workspace")

        // 11. The same tabs again: what a second visit costs.
        mark("11-tabs-again")
        for label in ["Conversas", "Notas", "Workspace", "Conversas"] { select(app, tab: label); sleep(4) }

        // 12. Ajustes.
        mark("12-settings")
        let gear = app.buttons["Ajustes"]
        XCTAssertTrue(gear.waitForExistence(timeout: 10))
        gear.tap()
        sleep(6)
        snap(app, "ajustes")
        app.swipeDown(velocity: .fast)
        sleep(2)
        if !gear.isHittable { app.swipeDown(velocity: .fast); sleep(1) }

        // 13. Background and back.
        mark("13-background-return")
        XCUIDevice.shared.press(.home)
        sleep(6)
        app.activate()
        XCTAssertTrue(tabBar(app).waitForExistence(timeout: 20))
        sleep(8)

        // 14. One voice turn. `-voiceSay` stands in for the microphone, so the
        // relaunch it needs is counted on its own first.
        mark("14a-relaunch-for-voice")
        app.terminate()
        app = launch(["-voiceSay", "Responda só: ok.", "-voice.bargein.enabled", "NO"])
        XCTAssertTrue(tabBar(app).waitForExistence(timeout: 60))
        sleep(8)
        mark("14b-voice-turn")
        select(app, tab: "Voz")
        let start = app.buttons["Iniciar conversa por voz"]
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        start.tap()
        let running = NSPredicate { _, _ in !start.exists }
        expectation(for: running, evaluatedWith: NSObject())
        waitForExpectations(timeout: 20)
        XCTAssertTrue(start.waitForExistence(timeout: 240), "the scripted voice turn did not end")
        sleep(5)
        snap(app, "voz")
        mark("99-end")
    }
}

private extension XCUIElement {
    func waitForSelection(timeout: TimeInterval) -> Bool {
        let until = Date().addingTimeInterval(timeout)
        while Date() < until { if isSelected { return true }; usleep(200_000) }
        return isSelected
    }
}
