import SwiftUI
import OpenWebUIKit

/// Minimal settings: appearance, account, server — fully themed (rows use
/// theme.panel, headers/text use theme colors) + the Hermes-style backdrop.
struct SettingsView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var lang: LanguageManager
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var showServer = false
    @State private var showBugReport = false
    @State private var confirmingSignOut = false
    @AppStorage(ChatViewModel.followUpsKey) private var followUps = true
    @AppStorage(OWPersonalContext.memorySettingKey) private var useMemory = true
    @AppStorage(OWPersonalContext.notesSettingKey) private var useNotes = true

    var body: some View {
        NavigationStack {
            ZStack {
                theme.bg.ignoresSafeArea()
                if theme.backdrop { ThemeBackdrop(theme: theme) }
                List {
                    // Four groups instead of seven one-row sections (UX review,
                    // 2026-12-08): Geral, Conversa e voz, Conta e servidor, Suporte.
                    section("GERAL") {
                        NavigationLink {
                            LanguagePickerView()
                        } label: {
                            Label {
                                HStack {
                                    Text("Idioma").font(.ody(.body)).foregroundStyle(theme.fg)
                                    Spacer(minLength: 8)
                                    // `current`, not a fresh `deviceLanguage()`: in automatic mode the row has
                                    // to name the language actually in effect, which is the one resolved at
                                    // launch — the two disagree the moment the device language changes.
                                    // No 🌐 here: the row's icon is already the globe.
                                    Text(verbatim: lang.isAutomatic
                                         ? L("Automático (%@)", lang.current.endonym)
                                         : "\(lang.current.flag) \(lang.current.endonym)")
                                        .font(.ody(.subheadline))
                                        .foregroundStyle(theme.secondaryText).lineLimit(1)
                                }
                            } icon: { Image(systemName: "globe").foregroundStyle(theme.accent) }
                        }
                        .listRowBackground(theme.panel)
                        NavigationLink {
                            ThemePickerView(inSheet: false).environmentObject(themes)
                        } label: {
                            Label { Text("Tema").font(.ody(.body)).foregroundStyle(theme.fg) }
                            icon: { Image(systemName: "paintpalette").foregroundStyle(theme.accent) }
                        }
                        .listRowBackground(theme.panel)
                        ChatWallpaperRow()
                        ReplyStylePicker()
                            .listRowBackground(theme.panel)
                        NavigationLink {
                            ModelNamesView(models: app.models)
                        } label: {
                            Label { Text("Nomes dos modelos").font(.ody(.body)).foregroundStyle(theme.fg) }
                            icon: { Image(systemName: "text.badge.star").foregroundStyle(theme.accent) }
                        }
                        .listRowBackground(theme.panel)
                    }

                    section("CONVERSA E VOZ") {
                        Toggle(isOn: $followUps) {
                            Label { Text("Sugestões de continuação").font(.ody(.body)).foregroundStyle(theme.fg) }
                            icon: { Image(systemName: "arrow.turn.down.right").foregroundStyle(theme.accent) }
                        }
                        .tint(theme.accent)
                        .accessibilityIdentifier("settings.followUps")
                        .listRowBackground(theme.panel)
                        // 1.13 — shown only when the server has the feature and this
                        // account may use it; otherwise the switch would promise
                        // something the app cannot do.
                        if app.memoryAvailable {
                            Toggle(isOn: $useMemory) {
                                Label { Text("Usar memória").font(.ody(.body)).foregroundStyle(theme.fg) }
                                icon: { Image(systemName: "brain.head.profile").foregroundStyle(theme.accent) }
                            }
                            .tint(theme.accent)
                            .accessibilityIdentifier("settings.memory")
                            .listRowBackground(theme.panel)
                        }
                        if app.notesAvailable {
                            Toggle(isOn: $useNotes) {
                                Label { Text("Consultar notas").font(.ody(.body)).foregroundStyle(theme.fg) }
                                icon: { Image(systemName: "note.text").foregroundStyle(theme.accent) }
                            }
                            .tint(theme.accent)
                            .accessibilityIdentifier("settings.notes")
                            .listRowBackground(theme.panel)
                        }
                        NavigationLink {
                            VoiceSettingsView()
                        } label: {
                            Label { Text("Voz e modelos").font(.ody(.body)).foregroundStyle(theme.fg) }
                            icon: { Image(systemName: "waveform").foregroundStyle(theme.accent) }
                        }
                        .listRowBackground(theme.panel)
                    } footer: {
                        if app.memoryAvailable || app.notesAvailable {
                            Text("O modelo pode usar o que você guardou no servidor (memória e notas) para responder, como na versão web. Desligue para conversar sem isso.")
                                .font(.ody(size: 10)).foregroundStyle(theme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    #if os(iOS)
                    AppLockSettingsSection()
                    #endif

                    section("CONTA E SERVIDOR") {
                        if let u = app.user {
                            labeled("Usuário", u.name ?? u.email ?? "—").listRowBackground(theme.panel)
                            if let email = u.email { labeled("E-mail", email).listRowBackground(theme.panel) }
                        }
                        // A chevron: it opens the server sheet, and without one the
                        // row read as a plain value.
                        Button { showServer = true } label: {
                            HStack {
                                labeled("Endereço", app.serverConfig.displayHost)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(theme.secondaryText.opacity(0.7))
                                    .accessibilityHidden(true)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("settings.server")
                        .listRowBackground(theme.panel)
                        // Asked first, icon and text in red: one tap signed out at
                        // once, under a blue icon (UX review, 2026-12-08).
                        Button(role: .destructive) { confirmingSignOut = true } label: {
                            Label("Sair", systemImage: "rectangle.portrait.and.arrow.right")
                                .font(.ody(.body))
                                .foregroundStyle(.red)
                        }
                        .tint(.red)
                        .listRowBackground(theme.panel)
                        .accessibilityIdentifier("settings.signOut")
                        .confirmationDialog("Sair da conta?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
                            Button("Sair", role: .destructive) { Task { await app.logout(); dismiss() } }
                            Button("Cancelar", role: .cancel) {}
                        }
                    }

                    section("SUPORTE") {
                        NavigationLink {
                            DiagnosticsView()
                        } label: {
                            Label { Text("Diagnóstico").font(.ody(.body)).foregroundStyle(theme.fg) }
                            icon: { Image(systemName: "waveform.path.ecg").foregroundStyle(theme.accent) }
                        }
                        .listRowBackground(theme.panel)
                        Button { showBugReport = true } label: {
                            Label { Text("Reportar bug").font(.ody(.body)).foregroundStyle(theme.fg) }
                            icon: { Image(systemName: "ladybug").foregroundStyle(theme.accent) }
                        }
                        .listRowBackground(theme.panel)
                        .sheet(isPresented: $showBugReport) { BugReportSheet() }
                        labeled("Versão", Self.versionString).listRowBackground(theme.panel)
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Ajustes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("OK") { dismiss() }.foregroundStyle(theme.accent)
                }
            }
            .sheet(isPresented: $showServer) { ServerSheet().environmentObject(app) }
        }
        // Ask again for what a launch without the server left unknown (see
        // `AppState.refreshAccountIfNeeded`): the memory and notes switches live here.
        .task { await app.refreshAccountIfNeeded() }
        .tint(theme.accent)
    }

    @ViewBuilder private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        Section {
            content()
        } header: {
            Text(LocalizedStringKey(title)).font(.ody(size: 11)).foregroundStyle(theme.secondaryText)
        }
    }

    /// `section` with a footer (the explanation under a switch).
    @ViewBuilder private func section<C: View, F: View>(_ title: String, @ViewBuilder _ content: () -> C,
                                                       @ViewBuilder footer: () -> F) -> some View {
        Section {
            content()
        } header: {
            Text(LocalizedStringKey(title)).font(.ody(size: 11)).foregroundStyle(theme.secondaryText)
        } footer: {
            footer()
        }
    }

    private func labeled(_ key: String, _ value: String) -> some View {
        HStack {
            Text(LocalizedStringKey(key)).font(.ody(.body)).foregroundStyle(theme.fg)
            Spacer(minLength: 8)
            Text(value).font(.ody(.subheadline))
                .foregroundStyle(theme.secondaryText).lineLimit(1)
        }
    }

    static var versionString: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }
}

/// Server picker — shown from Settings and from the login screen.
struct ServerSheet: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    /// "I understand the risk" for the address in the field, when it needs one.
    @State private var acceptsCleartext = false
    @State private var probe: Probe = .idle
    enum Probe: Equatable { case idle, running, ok(String), failed(String) }

    /// Asks the typed address for its public `/api/config` with a client of its
    /// own — no token, nothing saved — so the answer is about that server alone.
    private func testConnection() async {
        guard let url = typedURL else { return }
        probe = .running
        let tokens = OWKeychainStore(service: "server.probe")
        tokens.clear()
        let client = OpenWebUIClient(config: OWConfig(baseURL: url,
                                                      allowsCleartext: cleartext.needsConsent && acceptsCleartext),
                                     tokens: tokens)
        do {
            let cfg = try await client.serverConfig()
            let name = cfg.name ?? "Open WebUI"
            probe = .ok(cfg.version.map { L("Conectado: %@ %@", name, $0) } ?? L("Conectado: %@", name))
        } catch is CancellationError {
            probe = .idle
        } catch {
            probe = .failed(OWFailure.msg(error))
        }
    }

    private var typedURL: URL? { ServerConfig.normalize(text) }
    private var cleartext: OWConfig.Cleartext { typedURL.map(OWConfig.cleartext) ?? .none }
    /// Save waits for the switch whenever the address asks for it.
    private var canSave: Bool { typedURL != nil && (!cleartext.needsConsent || acceptsCleartext) }

    var body: some View {
        NavigationStack {
            ZStack {
                theme.bg.ignoresSafeArea()
                if theme.backdrop { ThemeBackdrop(theme: theme) }
                Form {
                    Section {
                        TextField("http://localhost:3000", text: $text)
                            .accessibilityIdentifier("server.url")
                            .font(.ody(.body))
                            .foregroundStyle(theme.fg)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .listRowBackground(theme.panel)
                    } header: {
                        Text("ENDEREÇO DO SERVIDOR OPEN WEBUI")
                            .font(.ody(size: 11)).foregroundStyle(theme.secondaryText)
                    } footer: {
                        // Verbatim: as a localized key the two examples were turned
                        // into blue links that opened Safari (UX review, 2026-12-08).
                        Text(verbatim: L("Ex.: http://localhost:3000  ou  https://meu-servidor.com\nSe você não digitar http(s)://, assumimos https."))
                            .font(.ody(size: 10)).foregroundStyle(theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Section {
                        Button { Task { await testConnection() } } label: {
                            HStack {
                                Label("Testar conexão", systemImage: "antenna.radiowaves.left.and.right")
                                    .font(.ody(.body))
                                Spacer()
                                if probe == .running { ProgressView().controlSize(.small) }
                            }
                        }
                        .disabled(typedURL == nil || probe == .running)
                        .accessibilityIdentifier("server.test")
                        .listRowBackground(theme.panel)
                        if case .ok(let what) = probe {
                            Label { Text(verbatim: what) } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                                .font(.ody(.subheadline)).foregroundStyle(theme.fg)
                                .accessibilityIdentifier("server.test.ok")
                                .listRowBackground(theme.panel)
                        } else if case .failed(let why) = probe {
                            Label { Text(verbatim: why) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                                .font(.ody(.subheadline)).foregroundStyle(theme.fg)
                                .accessibilityIdentifier("server.test.failed")
                                .listRowBackground(theme.panel)
                        }
                    }
                    if cleartext.needsConsent {
                        Section {
                            Toggle(isOn: $acceptsCleartext) {
                                Text("Estou ciente dos riscos e quero usar HTTP")
                                    .font(.ody(.body)).foregroundStyle(theme.fg)
                            }
                            .accessibilityIdentifier("server.cleartext")
                            .listRowBackground(theme.panel)
                        } header: {
                            Text("Conexão sem criptografia")
                                .font(.ody(size: 11)).foregroundStyle(.red)
                        } footer: {
                            // LocalizedStringKey on purpose: a ternary of literals is a
                            // String, and `Text(String)` is never looked up in the catalogue.
                            Text(LocalizedStringKey(cleartext == .tailnet
                                 ? "Este endereço usa http://. Dentro do Tailscale o tráfego já viaja criptografado, mas o iOS não consegue conferir isso. Continue só se você confia na sua rede."
                                 : "Este endereço usa http:// pela internet. Sua senha e suas conversas vão sem criptografia e qualquer pessoa no caminho pode lê-las. Prefira https://."))
                                .font(.ody(size: 11))
                                .foregroundStyle(cleartext == .open ? Color.red : theme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Servidor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Salvar") {
                        if let url = typedURL {
                            // Said for this address only; a Salvar without the switch
                            // on takes the consent back.
                            ServerConfig.setCleartextConsent(cleartext.needsConsent && acceptsCleartext, for: url)
                            app.updateServer(url)
                        }
                        dismiss()
                    }
                    .disabled(!canSave)
                    .accessibilityIdentifier("server.save")
                }
            }
        }
        .tint(theme.accent)
        // Start empty on first run (don't pre-fill the placeholder); keep the saved one otherwise.
        .onAppear {
            text = ServerConfig.isConfigured ? app.serverConfig.baseURL.absoluteString : ""
            acceptsCleartext = typedURL.map(ServerConfig.hasCleartextConsent) ?? false
        }
        // A switch answered for one address does not carry over to the next one typed.
        .onChange(of: text) { _, _ in
            acceptsCleartext = typedURL.map(ServerConfig.hasCleartextConsent) ?? false
            probe = .idle
        }
        #if os(macOS)
        // The iOS-shaped sheet comes up cramped on the Mac — give it a comfortable
        // fixed floor (same idiom as the fullScreenCover shim in PlatformCompat).
        .frame(minWidth: 480, minHeight: 320)
        #endif
    }
}
