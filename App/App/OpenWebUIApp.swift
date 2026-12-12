import SwiftUI
import OpenWebUIKit

@main
struct OpenWebUIApp: App {
    @StateObject private var app = AppState()
    @StateObject private var themes = ThemeStore()
    // Singleton, observed (not owned) — @ObservedObject is the correct wrapper.
    @ObservedObject private var lang = LanguageManager.shared
    @ObservedObject private var modelAliases = ModelAliases.shared
    #if DEBUG && os(macOS)
    @AppStorage("design.phoneMode") private var phoneMode = false
    #endif

    init() {
        FontLoader.registerBundledFonts()
        // Before anything can start a download: every partial in tmp now is a
        // leftover of an earlier run (see `sweepPartialDownloads`).
        ModelDownloadManager.sweepPartialDownloadsAtLaunch()
        #if os(iOS)
        // Before the first scene connects, so the cover window is up before the
        // first frame of a cold launch with the lock on.
        AppLock.shared.start()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
                .environmentObject(themes)
                .environmentObject(lang)
                .environmentObject(modelAliases)
                .environment(\.theme, themes.effectiveTheme)
                // Drives SwiftUI `Text("literal")` localization; the picker flips
                // this and `L(_:)`'s bundle together via LanguageManager.
                .environment(\.locale, lang.locale)
                .environment(\.layoutDirection, lang.layoutDirection)   // RTL for ar/fa/ur/ps
                .preferredColorScheme(themes.theme.isDark ? .dark : .light)
                .tint(themes.theme.accent)
                // Dynamic Type is honored up to XXL; the accessibility sizes
                // would overflow the composer/chips/toolbars. Appearance
                // .scaledSize applies the same clamp to point-sized fonts.
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                // Font family is read by the non-View `Font.ody` helper via a
                // global; bump identity so the whole tree re-renders on change.
                // The language code is folded in so a language switch rebuilds
                // the tree and re-resolves every localized string.
                .id("\(themes.fontFamily)#\(lang.current.rawValue)")
                #if os(macOS)
                // The app draws its own controls; suppress AppKit's default
                // bordered chrome, and give the window desktop-sized bounds.
                .buttonStyle(.plain)
                .textFieldStyle(.plain)
                .frame(minWidth: macMinWidth, minHeight: 560)
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1180, height: 760)
        .windowResizability(.contentMinSize)
        #endif
        #if DEBUG && os(macOS)
        .commands {
            // Design export (Debug only): menu bar items, so the shortcuts work
            // anywhere in the window. Portuguese only, for the owner: verbatim, out
            // of the string catalogue.
            CommandMenu("Design") {
                Button { DesignTools.shared.saveFull() } label: { Text(verbatim: "Salvar tela inteira (com rolagem)") }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                Button { DesignTools.shared.saveVisible() } label: { Text(verbatim: "Salvar só o que está visível") }
                    .keyboardShortcut("v", modifiers: [.command, .shift])
                Divider()
                Button { DesignTools.shared.togglePhoneMode() } label: {
                    Text(verbatim: phoneMode ? "Voltar ao modo Mac" : "Modo celular (iPhone 17)")
                }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                Button { DesignTools.shared.chooseFolder() } label: { Text(verbatim: "Escolher pasta…") }
            }
        }
        #endif
    }
}

#if os(macOS)
extension OpenWebUIApp {
    /// The desktop minimum, except in the Debug phone mode, which needs an
    /// iPhone-sized window.
    var macMinWidth: CGFloat {
        #if DEBUG
        return phoneMode ? 320 : 900
        #else
        return 900
        #endif
    }
}
#endif

struct RootView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var themes: ThemeStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.theme) private var theme
    @State private var pendingAudio: PendingAudioStore.Pending?
    @State private var recovered: String?
    /// The take being transcribed right now: its file is still on disk, so a
    /// scene change mid-recovery must not offer it a second time.
    @State private var recoveringID: String?

    var body: some View {
        ZStack {
            if themes.transparency {
                Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
            }
            theme.bg.ignoresSafeArea()
            switch app.phase {
            case .launching: LaunchView()
            case .login:     LoginView()
            case .main:      MainView(app: app)
            }
        }
        .overlay {
            if themes.background != .none {
                AnimatedBackground(pattern: themes.background, tint: theme.accent)
            }
        }
        #if DEBUG
        .overlay(alignment: .topTrailing) {
            if DesignTools.isOn { DesignToolsOverlay() }
        }
        .task { if DesignTools.isOn { await DesignTools.shared.autoCaptureIfAsked() } }
        #endif
        .onChange(of: scenePhase) { _, p in
            if p == .active {
                Task { await app.refreshModelsIfNeeded() }
                DiagnosticsStore.shared.resumeSession()
                // A take left behind is offered at launch only (the `.task`
                // below), never on a return to the foreground. Raised here, the
                // alert came up on the root view underneath the voice screen
                // (or the lock cover) on the way back from Safari; SwiftUI then
                // refused every later sheet — Ajustes and the call button did
                // nothing until the app was relaunched (report on build 28).
            }
            if p == .background { DiagnosticsStore.shared.endSession() }
        }
        .task {
            // Reconcile the home-screen icon with the active (saved/default) theme.
            // After a clean install or update this fixes any icon↔theme drift; it's a
            // no-op (and shows no alert) when they already match.
            AppIconManager.apply(themeID: themes.theme.id)
            SpeechManager.shared.client = app.client   // enables server-side TTS
            let info = Bundle.main.infoDictionary
            DiagnosticsStore.shared.startSession(version: info?["CFBundleShortVersionString"] as? String ?? "?",
                                                 build: info?["CFBundleVersion"] as? String ?? "?")
            MetricKitCollector.shared.start()
            PendingAudioStore.purge()
            await app.bootstrap()
            pendingAudio = PendingAudioStore.list().last
        }
        // A recording that was saved but never transcribed (the process died
        // loading a model, or the network dropped). Never transcribed on its
        // own: the result has no chat to land in, and a model that just killed
        // the app must not be reloaded without the user choosing to.
        .alert(L("Há uma gravação de %@ que não foi transcrita.", pendingAudio.map { Self.seconds($0.seconds) } ?? ""),
               isPresented: Binding(get: { pendingAudio != nil }, set: { if !$0 { pendingAudio = nil } }),
               presenting: pendingAudio) { p in
            if p.attempts < 2 {
                Button("Transcrever") { Task { await recoverPending(p) } }
            }
            Button("Descartar", role: .destructive) { PendingAudioStore.delete(p); pendingAudio = nil }
            Button("Depois", role: .cancel) { pendingAudio = nil }
        } message: { p in
            Text(p.attempts >= 2
                 ? L("Duas tentativas de transcrever com este modelo terminaram com o app fechado. Troque o modelo em Ajustes › Voz e modelos antes de tentar de novo.")
                 : L("Motor: %@", STTEngine(rawValue: p.engine)?.label ?? p.engine))
        }
        .alert("Transcrição recuperada", isPresented: Binding(get: { recovered != nil }, set: { if !$0 { recovered = nil } }), presenting: recovered) { text in
            Button("Copiar") { owCopyToClipboard(text) }
            Button("OK", role: .cancel) {}
        } message: { text in Text(verbatim: text) }
    }

    private static func seconds(_ s: Double) -> String { String(format: "%.0f s", s) }

    private func recoverPending(_ p: PendingAudioStore.Pending) async {
        recoveringID = p.id
        defer { recoveringID = nil }
        let voice = VoiceInputManager()
        voice.client = app.client
        let text = await voice.transcribe(pending: p)
        pendingAudio = nil
        recovered = text ?? voice.error ?? L("Não captei nenhuma fala.")
    }
}

struct LaunchView: View {
    @Environment(\.theme) private var theme
    var body: some View {
        VStack(spacing: 20) {
            BrandMark(size: 72)
            ProgressView().tint(theme.accent)
        }
    }
}

/// The app's mark: the Open WebUI logo in the theme's foreground, with an "OI"
/// stamp at large sizes. The same on every theme — it once turned into other
/// companies' logos on the themes that copied them.
struct BrandMark: View {
    @Environment(\.theme) private var theme
    var size: CGFloat = 32
    var showOI: Bool = true

    var body: some View {
        ZStack {
            Image("OpenWebUILogo").renderingMode(.template).resizable().scaledToFit()
                .foregroundStyle(theme.fg).padding(size * 0.10)
            if showOI && size >= 40 { oiStamp }
        }
        .frame(width: size, height: size)
        // Decorative: the screen's title already says what it is, and VoiceOver
        // read the logo and then "OI" (UX review, 2026-12-08).
        .accessibilityHidden(true)
    }

    // "OI" sits exactly in the center, in the inverse (background) color, so it
    // always reads as knocked-out of the brand mark.
    private var oiStamp: some View {
        Text("OI")
            .font(.system(size: size * 0.34, weight: .heavy, design: .rounded))
            .foregroundStyle(theme.bg)
    }
}

