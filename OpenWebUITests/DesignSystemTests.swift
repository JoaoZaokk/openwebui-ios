import XCTest
@testable import OpenWebUI

/// Colours a UX review measured (agy/neon, 2026-12-08): a filled primary button
/// read black on blue at 4.68:1 — legible, but heavy — and white on that blue
/// would have been 3.86:1. Filled controls now use `accentFill`, the accent
/// darkened just enough for white text where that stays close to the brand.
final class DesignSystemTests: XCTestCase {

    func testTextOnEveryFilledControlReadsAtAA() {
        for t in Theme.all {
            let text = t.onAccentIsWhite ? "ffffff" : "1a1a1a"
            XCTAssertGreaterThanOrEqual(Theme.contrast(t.hex.accentFill, text), 4.5,
                                        "\(t.id): \(t.hex.accentFill) with \(text)")
        }
    }

    func testTheDefaultThemeHasWhiteTextOnItsButtons() {
        let t = Theme.named("openwebui")
        XCTAssertTrue(t.onAccentIsWhite, "black on blue on the default theme")
        XCTAssertNotEqual(t.hex.accentFill, t.hex.accent, "the fill was not darkened for white text")
    }

    /// The accent itself — links, icons, tinted text on the background — keeps
    /// its brightness: only fills get the darker tone.
    func testTheAccentItselfIsUntouched() {
        XCTAssertEqual(Theme.named("openwebui").hex.accent, "4d7cff")
    }

    /// A light accent (Hermes' lavender) cannot take white text without turning
    /// into another colour: it keeps dark text instead.
    func testALightAccentKeepsDarkText() {
        let t = Theme.named("hermes")
        XCTAssertFalse(t.onAccentIsWhite)
        XCTAssertEqual(t.hex.accentFill, t.hex.accent)
    }
}

/// What the Settings screens may not show (UX review, 2026-12-08): other
/// companies' names in the theme list, and a Whisper catalogue hidden behind
/// "Escolha um idioma".
final class SettingsCopyTests: XCTestCase {

    func testNoThemeIsNamedAfterAnotherCompany() {
        let brands = ["claude", "chatgpt", "gpt", "openai", "codex", "gemini", "google",
                      "anthropic", "hermes", "odysseus"]
        for t in Theme.all {
            for b in brands {
                XCTAssertFalse(t.name.lowercased().contains(b), "\(t.id) is called \(t.name)")
            }
        }
        for f in AppFontFamily.allCases {
            XCTAssertFalse(f.label.lowercased().contains("anthropic"), f.label)
        }
    }

    func testTheWhisperCatalogueOpensOnTheAppLanguage() {
        XCTAssertEqual(VoiceSettingsView.defaultFilter(appLanguage: "pt-BR"), VoiceLang.portuguese.rawValue)
        XCTAssertEqual(VoiceSettingsView.defaultFilter(appLanguage: "en"), VoiceLang.english.rawValue)
        XCTAssertEqual(VoiceSettingsView.defaultFilter(appLanguage: "zh-Hans"), VoiceLang.chinese.rawValue)
        // No tuned model for Dutch: the universal ones.
        XCTAssertEqual(VoiceSettingsView.defaultFilter(appLanguage: "nl"), VoiceLang.universal.rawValue)
    }
}
