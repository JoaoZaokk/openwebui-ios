import XCTest

/// Drives the app from a list of steps in a JSON file, for a reviewer (person
/// or agent) who cannot tap a simulator: every screen can be opened, used and
/// photographed without writing a test. Not a test of behaviour — a step that
/// finds nothing is logged and the flow goes on.
///
/// Runs only with `TEST_RUNNER_OW_FLOW=<steps.json>` and `TEST_RUNNER_OW_FLOW_OUT=<dir>`,
/// against the local stub (port 8778) with the Debug launch arguments that
/// sign in without the login screen — the same setup as `ExportTourUITests`.
///
/// Steps, one object each:
///
///     {"launch": "list"}          open the app on a screenshot route (list, notes,
///                                 voicetab, workspace, settings, chat:<id>,
///                                 ask:<question>, image:<prompt>, note:<id>, login)
///     {"tap": "Ajustes"}          the first element with this label or identifier
///     {"tapAt": [0.5, 0.3]}       a point, as fractions of the screen
///     {"type": "olá", "into": "composer.field"}   (into is optional)
///     {"swipe": "up"}             up, down, left or right
///     {"wait": 2}                 seconds
///     {"snap": "nome"}            a PNG of the screen
///     {"tree": "nome"}            the accessibility tree, to find labels
///     {"back": true}              the navigation bar's first button
///
/// `OW_LANG` (pt-BR by default, or any of the store's languages: en-US, es-ES,
/// de-DE, fr-FR, it, ja, ko, nl-NL, ru, zh-Hans, zh-Hant) and `OW_THEME`
/// (default openwebui) as in the tour.
/// `OW_VOICE_IN=<wav>` makes the voice screen's first turn that file, heard by
/// the real endpointer and STT engine; `OW_VOICE_OUT=<wav>` writes what the app
/// says (see `TestVoiceWAV`). `type` also reaches search fields.
final class ScriptedFlowUITests: XCTestCase {

    private var app: XCUIApplication!
    private var out: URL!
    private var log: [String] = []

    func testRunTheFlow() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["OW_FLOW"], !path.isEmpty else { throw XCTSkip("OW_FLOW not set") }
        out = URL(fileURLWithPath: env["OW_FLOW_OUT"] ?? NSTemporaryDirectory())
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        continueAfterFailure = true
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        guard let steps = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw XCTSkip("OW_FLOW is not a JSON array of objects")
        }
        if steps.first?["launch"] == nil { launch("list") }
        for (i, step) in steps.enumerated() { run(step, i + 1) }
        try? log.joined(separator: "\n").write(to: out.appendingPathComponent("flow-log.txt"),
                                               atomically: true, encoding: .utf8)
    }

    // MARK: - Steps

    private func run(_ step: [String: Any], _ n: Int) {
        if let route = step["launch"] as? String {
            launch(route); note(n, "launch \(route)")
        } else if let label = step["tap"] as? String {
            if let e = find(label) { e.tap(); note(n, "tap \(label)") } else { note(n, "tap \(label): NOT FOUND") }
            settle(0.8)
        } else if let at = step["tapAt"] as? [Double], at.count == 2 {
            app.coordinate(withNormalizedOffset: CGVector(dx: at[0], dy: at[1])).tap()
            note(n, "tapAt \(at)"); settle(0.8)
        } else if let text = step["type"] as? String {
            if let into = step["into"] as? String {
                if let e = find(into) { e.tap(); e.typeText(text); note(n, "type into \(into)") }
                else { note(n, "type into \(into): NOT FOUND") }
            } else {
                app.typeText(text); note(n, "type")
            }
        } else if let dir = step["swipe"] as? String {
            switch dir {
            case "up": app.swipeUp()
            case "down": app.swipeDown()
            case "left": app.swipeLeft()
            case "right": app.swipeRight()
            default: note(n, "swipe \(dir): unknown direction"); return
            }
            note(n, "swipe \(dir)"); settle(0.6)
        } else if let s = step["wait"] as? Double {
            settle(s); note(n, "wait \(s)")
        } else if let s = step["wait"] as? Int {
            settle(Double(s)); note(n, "wait \(s)")
        } else if let name = step["snap"] as? String {
            settle(0.6)
            let png = XCUIScreen.main.screenshot().pngRepresentation
            try? png.write(to: out.appendingPathComponent(safe(name) + ".png"))
            note(n, "snap \(name)")
        } else if let name = step["tree"] as? String {
            try? app.debugDescription.write(to: out.appendingPathComponent(safe(name) + ".txt"),
                                            atomically: true, encoding: .utf8)
            note(n, "tree \(name)")
        } else if step["back"] != nil {
            let b = app.navigationBars.buttons.element(boundBy: 0)
            if b.exists { b.tap(); note(n, "back") } else { note(n, "back: NO NAVIGATION BAR BUTTON") }
            settle(0.8)
        } else {
            note(n, "unknown step \(step)")
        }
    }

    // MARK: - Helpers

    /// `OW_LANG` → (-AppleLanguages, -AppleLocale): the store's languages.
    /// Anything else is pt-BR.
    static let storeLanguages: [String: (String, String)] = [
        "en-US": ("en", "en_US"), "es-ES": ("es", "es_ES"), "de-DE": ("de", "de_DE"),
        "fr-FR": ("fr", "fr_FR"), "it": ("it", "it_IT"), "ja": ("ja", "ja_JP"),
        "ko": ("ko", "ko_KR"), "nl-NL": ("nl", "nl_NL"), "ru": ("ru", "ru_RU"),
        "zh-Hans": ("zh-Hans", "zh_CN"), "zh-Hant": ("zh-Hant", "zh_TW"),
    ]

    private func launch(_ route: String) {
        app?.terminate()
        app = XCUIApplication()
        let env = ProcessInfo.processInfo.environment
        let (al, loc) = Self.storeLanguages[env["OW_LANG"] ?? "pt-BR"] ?? ("pt-BR", "pt_BR")
        var args = ["-openwebui.baseURL", "http://127.0.0.1:8778",
                    "-screenshotHost", "ai.example.com",
                    "-odysseus.theme.id", env["OW_THEME"] ?? "openwebui",
                    "-AppleLanguages", "(\(al))", "-AppleLocale", loc]
        // "login" opens the sign-in screen, signed out in a Keychain entry of
        // its own (the real session is not touched, and not reused either).
        if route == "login" { args += ["-screenshotSignedOut", "YES"] }
        else { args += ["-screenshotToken", "stub-token", "-screenshotRoute", route] }
        if let wav = env["OW_VOICE_IN"], !wav.isEmpty { args += ["-testVoiceInputWav", wav] }
        if let wav = env["OW_VOICE_OUT"], !wav.isEmpty { args += ["-testVoiceOutputWav", wav] }
        app.launchArguments = args
        app.launch()
        _ = app.tabBars.firstMatch.waitForExistence(timeout: route == "login" ? 5 : 30)
        settle(2)
    }

    private func find(_ label: String, timeout: Double = 5) -> XCUIElement? {
        let queries: [XCUIElementQuery] = [app.buttons, app.textFields, app.secureTextFields, app.textViews,
                                           app.searchFields, app.staticTexts, app.cells, app.menuItems,
                                           app.switches, app.images, app.otherElements]
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            for q in queries {
                let byID = q.matching(identifier: label).allElementsBoundByIndex
                if let e = byID.first(where: { $0.isHittable }) ?? byID.first { return e }
                let byLabel = q.matching(NSPredicate(format: "label == %@", label)).allElementsBoundByIndex
                if let e = byLabel.first(where: { $0.isHittable }) ?? byLabel.first { return e }
            }
            settle(0.3)
        } while Date() < deadline
        return nil
    }

    private func settle(_ s: Double) { usleep(useconds_t(s * 1_000_000)) }
    private func safe(_ s: String) -> String { s.replacingOccurrences(of: "/", with: "-") }
    private func note(_ n: Int, _ what: String) { log.append(String(format: "%02d %@", n, what)) }
}
