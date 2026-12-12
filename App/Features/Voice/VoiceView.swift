import SwiftUI
import MarkdownUI
import OpenWebUIKit

/// An existing chat to resume in voice mode (passed from a chat's voice button).
struct VoiceSeed: Identifiable {
    let id = UUID()
    let chatID: String?
    let messages: [OWMessage]
    var model: String? = nil
    /// The workspace tools armed in that chat — the call uses exactly these.
    var toolIDs: Set<String> = []
    /// A temporary chat: the call must not save it to the server.
    var temporary = false
}

/// Voice-first conversation screen — a hands-free "talk to it" companion.
/// Tap the orb to start; it then loops listen → think → speak on its own.
///
/// Two entry points: the **Voz tab** (always a fresh conversation) and a chat's
/// voice button (`seed` set → resumes that conversation, saving back to it).
struct VoiceView: View {
    let app: AppState
    let seed: VoiceSeed?
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @StateObject private var convo: VoiceConversation
    @ObservedObject private var speech = SpeechManager.shared
    @State private var pulse = false
    /// Same switch as Ajustes › Voz › Buscar na web, at hand during a call
    /// (report on build 27: a model swapped mid-call went searching before he
    /// could reach the setting). Each turn reads it, so a tap counts from the
    /// next question.
    @AppStorage(VoiceConversation.webSearchKey) private var webSearch = true

    init(app: AppState, seed: VoiceSeed? = nil) {
        self.app = app
        self.seed = seed
        _convo = StateObject(wrappedValue: VoiceConversation(client: app.client,
                                                             completions: app.completions,
                                                             models: app.chatModels,
                                                             defaultModel: app.defaultModel,
                                                             serverSearches: { [weak app] in
            app?.serverFeatures?.webSearchAvailable ?? true
        }, sendsMemory: { [weak app] in
            app?.sendsMemory() ?? false
        }, offersNotes: { [weak app] ids in
            app?.offersNotes(toolIDs: ids) ?? false
        }, pluginsAvailable: { [weak app] in
            app?.serverFeatures?.pluginsAvailable ?? true
        }, toolsScope: { [weak app] in
            guard let app else { return "" }
            return OpenWebUIClient.cacheOwner(origin: app.client.config.baseURL, userID: app.user?.id ?? "")
        }))
    }

    var body: some View {
        NavigationStack {
            ZStack {
                theme.bg.ignoresSafeArea()
                if theme.backdrop { ThemeBackdrop(theme: theme) }
                VStack(spacing: 0) {
                    if convo.turns.isEmpty && convo.liveText.isEmpty && !convo.active {
                        welcome
                    } else {
                        transcript
                    }
                    Spacer(minLength: 8)
                    pickers
                    orb.padding(.top, 10)
                    statusLine
                    Spacer(minLength: 8)
                    sessionControls
                }
                .padding(16)
                .readableColumn()
            }
            .navigationTitle("Voz")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if seed != nil {
                        Button("OK") { convo.stop(); dismiss() }.foregroundStyle(theme.accent)
                    } else if !convo.turns.isEmpty {
                        Button { convo.reset() } label: { Image(systemName: "square.and.pencil") }
                            .accessibilityLabel(Text("Nova conversa"))
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    webSearchToggle
                    toolsMenu
                }
            }
        }
        .tint(theme.accent)
        .task { if app.serverFeatures?.pluginsAvailable ?? true { await convo.refreshTools() } }
        .onChange(of: convo.phase) { _, p in pulse = Self.pulses(p) }
        .onAppear {
            // A few MB of CoreML that barge-in cannot arm without. Loaded when
            // the screen opens so the first reply doesn't wait for it — and so
            // the first sentence of the first turn can already be interrupted.
            Task { await BargeInMonitor.prepare() }
            if speech.useServer { Task { await speech.loadServerVoices() } }
            if let seed {
                convo.seedOnce(chatID: seed.chatID, messages: seed.messages, model: seed.model,
                               toolIDs: seed.toolIDs, temporary: seed.temporary)
            }
            else if !convo.active { convo.reset() }   // Voz tab → always a new conversation
            #if DEBUG
            if ScreenshotRoute.voiceAutoStart, ScreenshotRoute.once("voiceAutoStart") { convo.toggleSession() }
            #endif
        }
    }

    /// Phases the orb breathes in: the mic is open, or a reply is still playing —
    /// the handoff out of one included, so the animation doesn't blink between
    /// turns. A function rather than a third `||` inline: the body's type-check
    /// blew its time budget with the comparison written out in the modifier.
    private static func pulses(_ p: VoiceConversation.Phase) -> Bool {
        switch p {
        case .listening, .speaking, .finishing: return true
        case .idle, .thinking: return false
        }
    }

    /// The globe: lit = the model may search the web this call, struck = it may
    /// not. Shown only when the server has web search at all.
    @ViewBuilder private var webSearchToggle: some View {
        if app.serverFeatures?.webSearchAvailable ?? true {
            // On reads as a filled disc, like a selected chip; off as a struck
            // grey globe (UX review: lit and unlit looked the same).
            Button { webSearch.toggle() } label: {
                Image(systemName: "globe")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(webSearch ? theme.onAccent : theme.secondaryText)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(webSearch ? theme.accentFill : Color.clear))
                    .overlay {
                        if !webSearch {
                            Capsule().fill(theme.secondaryText)
                                .frame(width: 1.6, height: 22).rotationEffect(.degrees(-45))
                        }
                    }
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityIdentifier("voice.webSearch")
            .accessibilityLabel(Text("Buscar na web"))
            .accessibilityValue(webSearch ? Text("Ligado") : Text("Desligado"))
            .accessibilityAddTraits(webSearch ? .isSelected : [])
        }
    }

    /// The workspace tools the model may call this call — the same list as the
    /// chat's Ferramentas sheet. Lit when one is armed. A menu rather than a
    /// sheet: the call keeps running underneath, and it stays open between
    /// picks so several can be armed at once. Shown only when the server
    /// listed tools for this account (plugins on). Toggles, so each item says
    /// on or off to VoiceOver as well as with its checkmark; lit and counted from
    /// what will actually go out (`armedTools`), never from a stale pick.
    @ViewBuilder private var toolsMenu: some View {
        if !convo.availableTools.isEmpty, app.serverFeatures?.pluginsAvailable ?? true {
            let armed = convo.armedTools.count
            Menu {
                Section("Ferramentas") {
                    ForEach(convo.availableTools) { tool in
                        Toggle(isOn: Binding(get: { convo.toolIDs.contains(tool.id) },
                                             set: { _ in convo.toggleTool(tool.id) })) {
                            Text(verbatim: tool.name)
                        }
                    }
                }
            } label: {
                Image(systemName: "wrench.and.screwdriver")
                    .foregroundStyle(armed == 0 ? theme.secondaryText : theme.accent)
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .keepsMenuOpen()
            .accessibilityIdentifier("voice.tools")
            .accessibilityLabel(Text("Ferramentas"))
            .accessibilityValue(Text(verbatim: "\(armed)"))
            .accessibilityAddTraits(armed == 0 ? [] : .isSelected)
        }
    }

    /// Per-conversation TTS voice (only for the server engine, which advertises voices).
    @ViewBuilder private var voicePicker: some View {
        if speech.useServer && !speech.serverVoices.isEmpty {
            Menu {
                Button { convo.setVoice("") } label: {
                    if convo.ttsVoice.isEmpty { Label("Voz padrão", systemImage: "checkmark") } else { Text("Voz padrão") }
                }
                ForEach(speech.serverVoices) { v in
                    Button { convo.setVoice(v.id) } label: {
                        if convo.ttsVoice == v.id { Label(v.name, systemImage: "checkmark") } else { Text(verbatim: v.name) }
                    }
                }
            } label: {
                pill(icon: "person.wave.2",
                     Text(verbatim: speech.serverVoices.first { $0.id == convo.ttsVoice }?.name ?? L("Voz")))
            }
            .accessibilityLabel(Text("Voz"))
        }
    }

    // MARK: - Transcript

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(convo.turns) { turn in
                        bubble(turn).id(turn.id)
                    }
                    if !convo.liveText.isEmpty {
                        bubble(.init(role: "user", text: convo.liveText)).opacity(0.6)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            }
            // The oldest line fades out under the bar instead of being cut.
            .mask(VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 24)
                Color.black
            })
            .onChange(of: convo.turns.count) { _, _ in withAnimation { proxy.scrollTo("bottom") } }
            .onChange(of: convo.reply) { _, _ in proxy.scrollTo("bottom") }
        }
    }

    private func bubble(_ turn: VoiceConversation.Turn) -> some View {
        let isUser = turn.role == "user"
        return HStack {
            if isUser { Spacer(minLength: 40) }
            VStack(alignment: .leading, spacing: 6) {
                words(turn, isUser: isUser)
                if !turn.sources.isEmpty { sourcesLine(turn.sources) }
            }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(isUser ? theme.userBubble : theme.aiBubble,
                            in: RoundedRectangle(cornerRadius: Radius.card))
                .overlay(RoundedRectangle(cornerRadius: Radius.card).stroke(theme.border, lineWidth: 1))
            if !isUser { Spacer(minLength: 40) }
        }
    }

    /// The sites a searched reply was written from — the hosts, tappable. A
    /// citation without a link is a workspace tool the server ran: 🔧, not the
    /// globe, which said the model had searched the web.
    private func sourcesLine(_ sources: [OWWebSource]) -> some View {
        let searched = sources.contains { !($0.url ?? "").isEmpty }
        return HStack(spacing: 6) {
            Image(systemName: searched ? "globe" : "wrench.and.screwdriver").font(.system(size: 10))
            ForEach(Array(sources.prefix(3).enumerated()), id: \.offset) { _, src in
                if let url = src.url.flatMap(URL.init(string:)) {
                    Link(destination: url) {
                        Text(verbatim: src.name).lineLimit(1)
                    }
                } else {
                    Text(verbatim: src.name).lineLimit(1)
                }
            }
            if sources.count > 3 { Text(verbatim: "+\(sources.count - 3)") }
        }
        .font(.ody(size: 11))
        .foregroundStyle(theme.secondaryText)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(searched ? Text("Busca na web") : Text("Ferramentas"))
        .accessibilityIdentifier(searched ? "voice.sources" : "voice.toolSources")
    }

    /// A chat resumed here brings its written replies, markdown and all
    /// ("### Dia 1", "**Castelo**"): they render as in the chat, at the
    /// transcript's size. What the user said is plain speech.
    @ViewBuilder
    private func words(_ turn: VoiceConversation.Turn, isUser: Bool) -> some View {
        if isUser || turn.text.isEmpty {
            Text(turn.text.isEmpty ? "…" : turn.text)
                .font(.ody(.subheadline))
                .foregroundStyle(theme.fg)
        } else {
            // A searched reply cites its pages as "[2]": the sites are listed
            // under it instead, and a marker is noise in a spoken conversation
            // even where the list was not kept.
            Markdown(turn.text.replacingOccurrences(of: "\\s*\\[\\d+(?:\\s*,\\s*\\d+)*\\]",
                                                    with: "", options: .regularExpression))
                .markdownTextStyle {
                    FontSize(15)
                    ForegroundColor(theme.fg)
                }
                .markdownTextStyle(\.code) {
                    FontFamilyVariant(.monospaced)
                    BackgroundColor(theme.panel)
                }
        }
    }

    // MARK: - Orb

    private var orb: some View {
        ZStack {
            Circle()
                .fill(theme.accent.opacity(0.18))
                .frame(width: 190, height: 190)
                .scaleEffect(pulse ? 1.12 : 0.9)
                .animation(pulse ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true)
                                 : .easeOut(duration: 0.3), value: pulse)
            Circle()
                .fill(theme.accent.opacity(0.30))
                .frame(width: 140, height: 140)
            Circle()
                .fill(theme.accent)
                .frame(width: 104, height: 104)
            Group {
                switch convo.phase {
                case .thinking:
                    ProgressView().tint(theme.bg).controlSize(.large)
                default:
                    Image(systemName: orbIcon).font(.system(size: 40, weight: .semibold))
                        .foregroundStyle(theme.bg)
                        .symbolEffect(.variableColor.iterative, isActive: convo.phase == .speaking)
                }
            }
        }
        .contentShape(Circle())
        // The one control (UX review: an orb that did nothing at rest, and a
        // second "Iniciar conversa" button under it). At rest it starts the
        // call; listening it sends the turn; speaking it interrupts.
        .onTapGesture { convo.active ? convo.tapOrb() : convo.toggleSession() }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(Text(orbAction))
        .accessibilityIdentifier("voice.orb")
    }

    private var orbAction: String {
        guard convo.active else { return L("Iniciar conversa por voz") }
        switch convo.phase {
        case .listening:            return L("Enviar agora")
        case .speaking, .finishing: return L("Interromper")
        case .thinking:             return L("Pensando…")
        case .idle:                 return L("Conversa por voz")
        }
    }

    private var orbIcon: String {
        switch convo.phase {
        case .listening: return "waveform"
        case .speaking:  return "speaker.wave.3.fill"
        default:         return "mic.fill"
        }
    }

    private var statusLine: some View {
        Text(statusText)
            .font(.ody(.subheadline))
            .foregroundStyle(theme.secondaryText)
            .padding(.top, 14)
            .multilineTextAlignment(.center)
    }

    private var statusText: String {
        if let e = convo.error { return e }
        switch convo.phase {
        case .idle:      return convo.active ? "…" : L("Toque para conversar")
        case .listening: return L("Ouvindo…")
        case .thinking:  return convo.searching ? L("Pesquisando na web…") : L("Pensando…")
        // The handoff out of a reply still belongs to "Falando…": it lasts one
        // hop and reads as the tail of the sentence, not as a fourth state.
        case .speaking, .finishing: return L("Falando…")
        }
    }

    // MARK: - Controls

    /// Encerrar (and Silenciar while it speaks) only during a call; at rest the
    /// orb itself is the button. The row keeps its height so the orb does not
    /// jump when it appears.
    private var sessionControls: some View {
        HStack(spacing: 12) {
            if convo.active {
                if convo.phase == .speaking || convo.phase == .finishing {
                    Button { convo.tapOrb() } label: {
                        Label("Silenciar", systemImage: "speaker.slash.fill")
                            .font(.ody(.subheadline))
                            .padding(.horizontal, 18).frame(minHeight: 44)
                            .background(theme.panel, in: Capsule())
                            .overlay(Capsule().stroke(theme.border, lineWidth: 1))
                    }
                    .foregroundStyle(theme.fg)
                    .accessibilityIdentifier("voice.silence")
                }
                Button { convo.toggleSession() } label: {
                    Label("Encerrar", systemImage: "stop.fill")
                        .font(.ody(.subheadline))
                        .padding(.horizontal, 18).frame(minHeight: 44)
                        .background(theme.panel, in: Capsule())
                        .overlay(Capsule().stroke(Color.red.opacity(0.7), lineWidth: 1))
                }
                .foregroundStyle(.red)
                .accessibilityIdentifier("voice.end")
            }
        }
        .frame(minHeight: 48)
        .animation(.easeOut(duration: 0.2), value: convo.active)
    }

    // MARK: - Empty state and pickers

    /// The Voz tab at rest: what to do, which voice answers, where to change it
    /// (UX review: the top half of the tab was an empty black hole).
    private var welcome: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            Image(systemName: "waveform").font(.system(size: 28, weight: .semibold))
                .foregroundStyle(theme.accent)
                .accessibilityHidden(true)
            Text("Fale normalmente — eu respondo em voz alta.")
                .font(.ody(.title3)).foregroundStyle(theme.fg)
                .multilineTextAlignment(.center)
            Text("Toque no círculo para começar. Fale por cima da resposta para interromper.")
                .font(.ody(.subheadline)).foregroundStyle(theme.secondaryText)
                .multilineTextAlignment(.center)
            NavigationLink {
                VoiceSettingsView()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "speaker.wave.2").font(.system(size: 11))
                    Text(engineName).font(.ody(size: 13))
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                }
                .foregroundStyle(theme.accent)
                .padding(.horizontal, 14).frame(minHeight: 36)
                .background(theme.panel, in: Capsule())
                .overlay(Capsule().stroke(theme.border, lineWidth: 1))
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(Text("Voz e modelos"))
            .accessibilityValue(Text(engineName))
            .accessibilityIdentifier("voice.engine")
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var engineName: String {
        if speech.useServer { return L("Voz do servidor") }
        if speech.useNeural { return L("Voz neural") }
        return L("Voz nativa do iOS")
    }

    /// Model and voice as pills above the orb, so the title bar keeps only the
    /// two switches and the title stays centred like on the other tabs.
    private var pickers: some View {
        HStack(spacing: 8) {
            modelPicker
            voicePicker
        }
        .frame(maxWidth: .infinity)
    }

    private func pill(icon: String, _ text: Text) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 10))
            text.font(.ody(size: 12)).lineLimit(1)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 8))
        }
        .foregroundStyle(theme.accent)
        .padding(.horizontal, 12).frame(minHeight: 32)
        .background(theme.panel, in: Capsule())
        .overlay(Capsule().stroke(theme.border, lineWidth: 1))
        .frame(maxWidth: 220).frame(minHeight: 44).contentShape(Rectangle())
    }

    private var modelPicker: some View {
        Menu {
            ForEach(convo.models) { m in
                Button { convo.model = m.id; app.rememberModel(m.id) } label: {
                    if convo.model == m.id { Label(ModelAliases.shared.display(m), systemImage: "checkmark") }
                    else { Text(verbatim: ModelAliases.shared.display(m)) }
                }
            }
        } label: {
            pill(icon: "cpu", Text(verbatim: convo.models.first { $0.id == convo.model }
                        .map { ModelAliases.shared.display($0) } ?? L("Modelo")))
        }
        .accessibilityLabel(Text("Modelo"))
        .accessibilityIdentifier("voice.model")
    }
}

private extension View {
    /// A menu that stays open between picks. iOS only: macOS has no such mode
    /// (`.disabled` is unavailable there) and closes after each choice.
    @ViewBuilder func keepsMenuOpen() -> some View {
        #if os(iOS)
        menuActionDismissBehavior(.disabled)
        #else
        self
        #endif
    }
}
