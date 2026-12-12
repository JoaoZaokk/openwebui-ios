import SwiftUI
import QuickLook
import UniformTypeIdentifiers
import PhotosUI
import OpenWebUIKit

struct ChatScreen: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var aliases: ModelAliases
    @Environment(\.theme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var vm: ChatViewModel
    @StateObject private var voice = VoiceInputManager()
    /// The screen's width, for the title (see `titleWidth`).
    @State private var screenWidth: CGFloat = 0
    @ObservedObject private var speech = SpeechManager.shared
    @FocusState private var inputFocused: Bool
    @State private var photoItems: [PhotosPickerItem] = []
    /// A model from "Não conversam" waiting for a yes.
    @State private var nonChatPick: OWModel?
    @State private var showPhotos = false
    @State private var showCamera = false
    @State private var showDocPicker = false
    @State private var showNotePicker = false
    @State private var showChatPicker = false
    @State private var showKBPicker = false
    @State private var showWebInput = false
    @State private var webURL = ""
    @State private var comingSoon: String?
    @State private var showTools = false
    @State private var showTerminalPicker = false
    @State private var showTerminalFiles = false
    @State private var showTerminalShell = false
    @StateObject private var fileOpener = TerminalFileOpener()
    @State private var showVoice = false
    /// Whether the user is at (or near) the end of the transcript. Streaming only
    /// auto-scrolls while pinned, so scrolling up to re-read mid-reply sticks.
    @State private var pinnedToBottom = true
    @AppStorage(ReplyStyle.key) private var replyStyleRaw = ReplyStyle.auto.rawValue
    /// Set by the user's own drag, cleared when they are back at the end or
    /// send. Measuring the position alone was not enough: a reply that grows by
    /// a whole list item at once pushes the end past the threshold before the
    /// scroll that follows it lands, the transcript stopped following on its
    /// own, and the suggestions under the reply arrived off screen.
    @State private var userScrolledAway = false
    /// When a hardware Return was last handled by the composer.
    @State private var hardwareReturnAt = Date.distantPast
    private var followsEnd: Bool { pinnedToBottom || !userScrolledAway }
    /// Bumped on each send so `.sensoryFeedback` fires a light tap.
    @State private var sendFeedback = 0
    // Find in conversation (report from 1.14: no way to search inside a chat).
    @State private var finding = false
    @State private var findQuery = ""
    @State private var findIndex = 0
    @FocusState private var findFocused: Bool
    private var findMatches: [String] { ChatFind.matchingIDs(findQuery, in: vm.messages) }
    @AppStorage(ChatViewModel.followUpsKey) private var followUpsOn = true
    #if DEBUG
    @ObservedObject private var design = DesignTools.shared
    private var capturing: Bool { design.capturing }
    #else
    private var capturing: Bool { false }
    #endif

    /// What another screen asked this new chat to start with.
    private let request: ChatRequest?

    init(app: AppState, chat: OWChatSummary?, temporary: Bool = false, folderID: String? = nil,
         request: ChatRequest? = nil, onChanged: @escaping () -> Void) {
        let model = app.makeChatViewModel(chat: chat, temporary: temporary, folderID: folderID)
        model.onChanged = onChanged
        _vm = StateObject(wrappedValue: model)
        self.request = request
    }

    var body: some View {
        ZStack {
            ThemeCanvas()
            if (ReplyStyle(rawValue: replyStyleRaw) ?? .auto).resolved(for: theme) == .lane { ReadingLane() }
            ChatWallpaperLayer()
            VStack(spacing: 0) {
                if finding { findBar }
                messages
                    .environment(\.openTerminalFile) { [weak vm] ref in vm?.shownTerminalFile = ref }
                composer
            }
        }
        #if os(iOS)
        // Haptics: a light tap on send, a success tap when the reply finishes
        // (true→false only — not when a stream starts).
        .sensoryFeedback(.impact(weight: .light), trigger: sendFeedback)
        .sensoryFeedback(.success, trigger: vm.isStreaming) { old, new in old && !new }
        #endif
        .navigationBarTitleDisplayMode(.inline)
        // Inside a conversation the tab bar was a third bar under the chips and
        // the composer, 83 pt of the reading space (UX review, 2026-12-08).
        #if os(iOS)
        .toolbar(.hidden, for: .tabBar)
        #endif
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { screenWidth = $0 }
        .toolbar {
            // The title and the model under it are one control: the model line
            // alone was a 12.7 pt target (UX review, 2026-12-08).
            ToolbarItem(placement: .principal) { modelMenu }
            ToolbarItemGroup(placement: .topBarTrailing) {
                // Nothing to find in a chat with no messages yet.
                if !vm.messages.isEmpty {
                    Button {
                        finding.toggle()
                        if finding { findFocused = true } else { findQuery = ""; findIndex = 0 }
                    } label: {
                        Image(systemName: "magnifyingglass").foregroundStyle(theme.accent)
                    }
                    .accessibilityLabel(Text("Buscar na conversa"))
                    .accessibilityIdentifier("chat.find")
                }
                Button { showVoice = true } label: {
                    Image(systemName: "waveform").foregroundStyle(theme.accent)
                }
                .accessibilityLabel(Text("Conversa por voz"))
            }
        }
        .onAppear {
            vm.loadHistoryIfNeeded()
            voice.client = app.client
        }
        .task(id: request?.id) {
            guard let r = request else { return }
            if let m = r.model { vm.selectModel(m); app.rememberModel(m) }
            if let kb = r.knowledge { vm.attachKnowledge(kb) }
            if let p = r.prompt, vm.input.isEmpty { vm.input = p }
            if let t = r.toolIDs { vm.selectedToolIDs.formUnion(t) }
            if let id = r.noteID, let note = try? await app.client.note(id) { await vm.attachNote(note) }
        }
        .confirmationDialog("Este modelo não é de conversa. Usar mesmo assim?",
                            isPresented: Binding(get: { nonChatPick != nil }, set: { if !$0 { nonChatPick = nil } }),
                            titleVisibility: .visible, presenting: nonChatPick) { m in
            Button("Usar mesmo assim") { vm.selectModel(m.id); app.rememberModel(m.id) }
            Button("Cancelar", role: .cancel) {}
        }
        #if DEBUG
        .task { await openScreenshotRoute() }
        #endif
        // Coming back from the background: re-fetch so messages/images created
        // meanwhile on the web UI show up (unless we're mid-stream).
        .onChange(of: scenePhase) { _, phase in
            // First, so a reply cut off while away is asked again before the
            // reload below decides whether a stream is running.
            if phase == .background { vm.appWentToBackground() }
            if phase == .active { vm.appBecameActive() }
            if phase == .active, !vm.isStreaming, vm.chatID != nil {
                Task { await vm.reloadHistory() }
            }
        }
        // While the chat is on screen, poll quietly so replies generated on the
        // web UI appear without backgrounding or pull-to-refresh. Cancelled
        // automatically when the view goes away.
        .task(id: vm.chatID) {
            guard vm.chatID != nil else { return }
            await vm.pollRemote()
        }
        .fullScreenCover(isPresented: $showVoice) {
            VoiceView(app: app, seed: VoiceSeed(chatID: vm.chatID, messages: vm.messages, model: vm.selectedModel,
                                                  toolIDs: vm.selectedToolIDs, temporary: vm.temporary))
                .environment(\.theme, theme)
        }
    }

    #if DEBUG
    /// `voice:<id>` opens the voice mode over this chat once its history is in;
    /// `ask:<question>` sends the question in a new chat.
    private func openScreenshotRoute() async {
        if let id = ScreenshotRoute.value("voice"), id == vm.chatID, ScreenshotRoute.once("voice") {
            while vm.messages.isEmpty { try? await Task.sleep(for: .milliseconds(200)) }
            showVoice = true
        }
        if let q = ScreenshotRoute.value("ask"), vm.isNewChat, ScreenshotRoute.once("ask") {
            try? await Task.sleep(for: .milliseconds(600))
            vm.input = q
            vm.send()
        }
    }
    #endif

    /// The bar centres its title and gives it all the width it asks for, so a
    /// long one ran behind the back button and the buttons on the right
    /// (walkthrough print, 2026-12-08). Kept clear of the wider side: the
    /// search + voice pair (about 124 pt from the edge), or voice alone.
    private var titleWidth: CGFloat {
        guard screenWidth > 0 else { return .infinity }
        let side: CGFloat = vm.messages.isEmpty ? 76 : 132
        return max(140, screenWidth - 2 * side)
    }

    private var modelMenu: some View {
        Menu {
            ForEach(app.chatModels) { m in modelButton(m) }
            // What the server lists but cannot hold a conversation — a Gemini or
            // OpenAI key brings speech, image, video and embedding models along.
            // Kept apart, under what each is for, instead of mixed into the list
            // above where picking one could only end in a provider error. Still
            // pickable: the sorting is a guess from the id, and the user may know
            // better.
            let others = app.otherModels
            if !others.isEmpty {
                Section(L("Não conversam")) {
                    ForEach(others, id: \.kind) { group in
                        Menu {
                            ForEach(group.models) { m in modelButton(m, chats: false) }
                        } label: {
                            Label(L("%@ (%@)", group.kind.title, String(group.models.count)),
                                  systemImage: group.kind.symbol)
                        }
                    }
                }
            }
        } label: {
            VStack(spacing: 1) {
                HStack(spacing: 6) {
                    if vm.temporary {
                        Image(systemName: "clock.badge.xmark")
                            .font(.ody(size: 11)).foregroundStyle(theme.accent)
                    }
                    // Shrinks a little before it truncates: a long title was cut
                    // off flat. No width of its own — a fixed 260 pt kept the bar
                    // from fitting it between its buttons, and it ran under the
                    // back button (walkthrough, 2026-12-08).
                    Text(vm.title)
                        .font(.ody(.headline))
                        .foregroundStyle(theme.fg).lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .allowsTightening(true)
                }
                HStack(spacing: 3) {
                    Text(vm.selectedModelName).font(.ody(size: 11))
                    Image(systemName: "chevron.down").font(.system(size: 8))
                }
                .foregroundStyle(theme.secondaryText)
            }
            .frame(maxWidth: titleWidth)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("Escolher modelo"))
        .accessibilityIdentifier("chat.modelMenu")
        .accessibilityValue(Text(verbatim: vm.selectedModelName))
    }

    /// A model listed under "Não conversam" is asked about first: picking one
    /// silently ended in a provider error, or nothing (UX review, 2026-12-08).
    private func modelButton(_ m: OWModel, chats: Bool = true) -> some View {
        Button {
            if chats { vm.selectModel(m.id); app.rememberModel(m.id) } else { nonChatPick = m }
        } label: {
            if vm.selectedModel == m.id {
                Label(aliases.display(m), systemImage: "checkmark")
            } else {
                Text(verbatim: aliases.display(m))
            }
        }
    }

    // MARK: - Find in conversation

    private struct FindCursor: Equatable { var query: String; var index: Int }

    private var findBar: some View {
        let total = findMatches.count
        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(theme.secondaryText)
            TextField("Buscar na conversa", text: $findQuery)
                .focused($findFocused)
                .submitLabel(.search)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("chat.find.field")
                .onChange(of: findQuery) { _, _ in findIndex = 0 }
                .onSubmit { findIndex = ChatFind.step(from: findIndex, by: 1, count: total) }
            if !findQuery.trimmingCharacters(in: .whitespaces).isEmpty {
                Text(verbatim: total == 0 ? "0" : "\(min(findIndex, total - 1) + 1)/\(total)")
                    .font(.ody(size: 12)).foregroundStyle(theme.secondaryText)
                    .monospacedDigit()
            }
            Button { findIndex = ChatFind.step(from: findIndex, by: -1, count: total) } label: {
                Image(systemName: "chevron.up")
            }
            .disabled(total == 0)
            .accessibilityLabel(Text("Resultado anterior"))
            Button { findIndex = ChatFind.step(from: findIndex, by: 1, count: total) } label: {
                Image(systemName: "chevron.down")
            }
            .disabled(total == 0)
            .accessibilityLabel(Text("Próximo resultado"))
            Button {
                finding = false; findQuery = ""; findIndex = 0
            } label: { Image(systemName: "xmark.circle.fill") }
            .accessibilityLabel(Text("Fechar"))
        }
        .font(.ody(.subheadline))
        .foregroundStyle(theme.fg)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(theme.panel)
        .overlay(alignment: .bottom) { Rectangle().fill(theme.border).frame(height: 0.5) }
    }

    // MARK: - Messages

    private var messages: some View {
        GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    if vm.isLoadingHistory && vm.messages.isEmpty {
                        ProgressView().tint(theme.accent).padding(.top, 80)
                    } else if vm.messages.isEmpty {
                        welcome.padding(.top, 60).readableColumn()
                    }
                    LazyVStack(spacing: 16) {
                        ForEach(Array(vm.messages.enumerated()), id: \.element.id) { idx, msg in
                            daySeparator(idx)
                            MessageBubble(
                                message: msg,
                                isStreaming: vm.isStreaming && idx == vm.messages.count - 1 && msg.role == .assistant,
                                statusText: (idx == vm.messages.count - 1 && msg.role == .assistant)
                                    ? (vm.awaitingWebSearch ? L("Pesquisando na web…") : vm.toolStatus) : nil,
                                client: app.client,
                                branch: vm.branchInfo(for: msg.id),
                                models: msg.role == .assistant ? vm.models : [],
                                onEdit: msg.role == .user ? { vm.editUser(messageID: msg.id, newText: $0) } : nil,
                                onRegenerate: msg.role == .assistant ? { vm.regenerate(messageID: msg.id) } : nil,
                                onRetryModel: msg.role == .assistant ? { vm.regenerate(messageID: msg.id, model: $0) } : nil,
                                onBranch: { vm.switchBranch(messageID: msg.id, delta: $0) }
                            )
                            .equatable()
                            .overlay {
                                // Outside the equatable bubble, so a search does not
                                // re-render every message: the one on screen gets a ring,
                                // the other hits a faint one.
                                if finding, findMatches.contains(msg.id) {
                                    RoundedRectangle(cornerRadius: 14)
                                        .stroke(theme.accent.opacity(findMatches[safe: findIndex] == msg.id ? 0.9 : 0.25),
                                                lineWidth: findMatches[safe: findIndex] == msg.id ? 2 : 1)
                                        .allowsHitTesting(false)
                                }
                            }
                            .id(msg.id)
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 16)
                    .readableColumn()
                    // Outside the lazy stack on purpose: these appear when a reply
                    // ends, and on iOS 18 a child coming or going inside a
                    // LazyVStack re-placed every row by its estimated height — a
                    // long chat leapt back dozens of messages the moment a reply
                    // finished.
                    if !replyOptions.isEmpty || (followUpsOn && !vm.followUps.isEmpty) {
                    VStack(spacing: 16) {
                        if !replyOptions.isEmpty {
                            ReplyOptionsList(options: replyOptions) { option in
                                sendFeedback += 1
                                vm.sendFollowUp(option)
                            }
                            .transition(.opacity)
                        }
                        if followUpsOn, !vm.followUps.isEmpty {
                            FollowUpList(questions: vm.followUps) { q in
                                sendFeedback += 1
                                vm.sendFollowUp(q)
                            }
                            .transition(.opacity)
                        }
                    }
                    .animation(.easeOut(duration: 0.2), value: vm.followUps)
                    .padding(.horizontal, 14).padding(.bottom, 16)
                    .readableColumn()
                    }
                    // Bottom sentinel: its position inside the viewport tells us
                    // whether the user is pinned to the end of the transcript.
                    Color.clear.frame(height: 1).id("bottom")
                        .background(GeometryReader { geo in
                            Color.clear.preference(key: BottomEdgeKey.self,
                                                   value: geo.frame(in: .named("chatScroll")).minY)
                        })
                }
                .coordinateSpace(name: "chatScroll")
                .onPreferenceChange(BottomEdgeKey.self) { minY in
                    let pinned = minY < viewport.size.height + 60
                    if pinned != pinnedToBottom { pinnedToBottom = pinned }
                    if pinned { userScrolledAway = false }
                }
                .simultaneousGesture(DragGesture(minimumDistance: 8).onChanged { _ in
                    userScrolledAway = true
                })
                .scrollDismissesKeyboard(.interactively)
                .scrollEdgeFade()
                .refreshable { await vm.reloadHistory() }
                // Following a hit: the matches are recomputed as the query is typed,
                // so the cursor is clamped, then the bubble is brought to the middle.
                .onChange(of: FindCursor(query: findQuery, index: findIndex)) { _, _ in
                    guard finding, let id = findMatches[safe: min(findIndex, max(findMatches.count - 1, 0))] else { return }
                    userScrolledAway = true
                    withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
                }
                // Per-token updates: follow the stream only while pinned, and
                // without animation — animated per-token scrolls rubber-band.
                .onChange(of: vm.messages.last?.content) { _, _ in
                    // Token by token: the sentinel under the transcript. The rows
                    // near the end are measured by now, so it sits right; aiming at
                    // the growing last message instead made iOS 18 re-place the
                    // whole lazy stack and leap back dozens of messages.
                    if followsEnd { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                // When a reply ends, iOS 18 re-places a long lazy stack by its
                // estimated heights and the screen leapt back dozens of messages
                // (the same place every time). Settle back at the end, unless the
                // user had scrolled away while it streamed.
                .onChange(of: vm.isStreaming) { _, streaming in
                    if !streaming, !userScrolledAway { settleAtEnd(proxy) }
                }
                // The questions land a moment after the reply; keep them in view.
                .onChange(of: vm.followUps) { _, _ in
                    if followsEnd { scrollToBottom(proxy) }
                }
                // A new message (send/regenerate) is user-initiated — scroll
                // gently and re-pin. Same when the keyboard opens.
                .onChange(of: vm.messages.count) { old, new in
                    pinnedToBottom = true
                    userScrolledAway = false
                    // A whole history arriving at once is not a send: no
                    // animation, which is what left the screen blank.
                    if new - old > 2 { jumpToEnd(proxy) } else { settleAtEnd(proxy) }
                }
                .onChange(of: inputFocused) { _, focused in
                    if focused {
                        pinnedToBottom = true
                        userScrolledAway = false
                        scrollToBottom(proxy)
                    } else if Date().timeIntervalSince(hardwareReturnAt) < 1 {
                        // The keyboard given up because of a hardware Return:
                        // taken straight back (see `keepComposerFocused`).
                        inputFocused = true
                    }
                }
                // "Jump to latest" pill, shown only while scrolled up.
                .overlay(alignment: .bottomTrailing) {
                    if !pinnedToBottom && !capturing {
                        Button {
                            pinnedToBottom = true
                            userScrolledAway = false
                            scrollToBottom(proxy)
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.ody(size: 14, weight: .semibold))
                                .foregroundStyle(theme.fg)
                                .frame(width: 38, height: 38)
                                .background(theme.panel, in: Capsule())
                                .overlay(Capsule().stroke(theme.border, lineWidth: 1))
                                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, 14).padding(.bottom, 10)
                        .transition(.opacity.combined(with: .scale(scale: 0.85)))
                        .accessibilityLabel(Text("Ir para o fim"))
                    }
                }
                .animation(.easeInOut(duration: 0.15), value: pinnedToBottom)
            }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.15)) { followEnd(proxy) }
    }

    /// To the end of the transcript by the last message, which sits inside the
    /// lazy stack and is laid out for real, then the sentinel under it. The
    /// sentinel alone is placed by the rows' estimated heights: on iOS 18 a
    /// streaming reply grew below the screen while the scroll stopped short.
    /// After a send: the new rows have no measured height yet, and on iOS 18
    /// one jump landed short — above the question just sent. It is repeated
    /// while the rows are laid out.
    private func settleAtEnd(_ proxy: ScrollViewProxy) {
        followEnd(proxy)
        for delay in [0.15, 0.4, 0.8] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { followEnd(proxy) }
        }
    }

    private func followEnd(_ proxy: ScrollViewProxy) {
        guard let last = vm.messages.last?.id else { return }
        proxy.scrollTo(last, anchor: .bottom)
    }

    /// To the end of a history that just arrived. A long chat (report from
    /// 1.10, zh_CN) opened with its end above the screen and the screen blank:
    /// the jump aimed at a sentinel placed by the lazy rows' estimated heights.
    /// It aims at the last message, which the jump lays out for real, and once
    /// more after that layout settles. (A managed `scrollPosition` did this on
    /// iOS 27 but held the screen on the opening message on iOS 18.)
    private func jumpToEnd(_ proxy: ScrollViewProxy) {
        guard let last = vm.messages.last?.id else { return }
        proxy.scrollTo(last, anchor: .bottom)
        for delay in [0.15, 0.4] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { proxy.scrollTo(last, anchor: .bottom) }
        }
    }

    /// A centered "Hoje / Ontem / date" pill, shown above a message when the
    /// calendar day changes (and above the first message) — iMessage-style.
    @ViewBuilder private func daySeparator(_ idx: Int) -> some View {
        let cur = vm.messages[idx].timestamp
        let prev = idx > 0 ? vm.messages[idx - 1].timestamp : nil
        let newDay = prev == nil || (cur != nil && !Calendar.current.isDate(
            Date(timeIntervalSince1970: cur!), inSameDayAs: Date(timeIntervalSince1970: prev!)))
        if let cur, newDay {
            Text(Self.dayLabel(cur))
                .font(.ody(size: 11)).foregroundStyle(theme.secondaryText)
                .padding(.horizontal, 12).padding(.vertical, 4)
                .background(theme.panel, in: Capsule())
                .frame(maxWidth: .infinity).padding(.vertical, 2)
        }
    }

    private static func dayLabel(_ t: Double) -> String {
        let d = Date(timeIntervalSince1970: t), cal = Calendar.current
        if cal.isDateInToday(d) { return L("Hoje") }
        if cal.isDateInYesterday(d) { return L("Ontem") }
        return OWDates.day(d)
    }

    private var welcome: some View {
        VStack(spacing: 14) {
            BrandMark(size: 56)
            Text("Como posso ajudar?")
                .font(.ody(.title2).weight(.semibold))
                .foregroundStyle(theme.fg)
            Text(app.serverConfig.displayHost)
                .font(.ody(.footnote))
                .foregroundStyle(theme.secondaryText)
            // A temporary chat looked like any other (UX review, 2026-12-08).
            if vm.temporary {
                Label("Esta conversa não entra no histórico.", systemImage: "clock.badge.xmark")
                    .font(.ody(.footnote))
                    .foregroundStyle(theme.secondaryText)
                    .accessibilityIdentifier("chat.temporaryNote")
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Options the model wrote out under its last, finished reply.
    private var replyOptions: [String] {
        guard !vm.isStreaming, let last = vm.messages.last, last.role == .assistant else { return [] }
        return ReplyOptions.parse(last.content)
    }

    // MARK: - Composer

    /// Offered when the last turn failed for a conversation longer than the
    /// model's context (report from 1.10, zh_CN: the web could compress it, the
    /// app only showed the error).
    private var summarizeBar: some View {
        Button {
            Task { await vm.summarizeAndRetry() }
        } label: {
            HStack(spacing: 8) {
                if vm.summarizing {
                    ProgressView().controlSize(.small).tint(theme.onAccent)
                    Text("Resumindo a conversa…")
                } else {
                    Image(systemName: "text.badge.minus")
                    Text("Resumir conversa e continuar")
                }
            }
            .font(.ody(size: 14, weight: .semibold))
            .foregroundStyle(theme.onAccent)
            .padding(.horizontal, 16).padding(.vertical, 9)
            .background(theme.accentFill, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(vm.summarizing)
        .accessibilityIdentifier("chat.summarize")
        .transition(.opacity)
    }

    private var composer: some View {
        VStack(spacing: 8) {
            if vm.isStreaming { Divider().overlay(theme.border) }
            if vm.contextOverflow || vm.summarizing { summarizeBar }
            if let id = speech.speakingID ?? speech.preparingID, vm.messages.contains(where: { $0.id == id }) {
                playbackBar(preparing: speech.speakingID == nil)
            }
            HStack(spacing: 8) {
                toggleChip(system: "globe", label: "Buscar na web", on: $vm.webSearch)
                // 0.11 only registers workspace tools when the server has plugins
                // enabled — with them off the list is always empty and any tool id
                // sent is dropped without a word. Don't offer a picker that cannot
                // ever have contents. Unknown (config not read yet) means show it.
                if app.serverFeatures?.pluginsAvailable ?? true { toolsChip }
                if !app.terminals.isEmpty { terminalChip }
                Spacer()
            }
            .padding(.horizontal, 12)
            if let req = vm.pendingApproval {
                TerminalApprovalBar(request: req) { allow, always in vm.answerApproval(allow: allow, always: always) }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let err = vm.error ?? voice.error {
                errorBanner(err)
            } else if let failure = speech.playbackFailure {
                ErrorBanner(message: failure.banner) { speech.dismissPlaybackFailure() }
            }
            if !vm.pendingImageURLs.isEmpty || !vm.pendingDocuments.isEmpty || vm.uploading { pendingStrip }
            HStack(alignment: .bottom, spacing: 8) {
                attachButton
                micButton
                // The placeholder in the theme's secondary text (≥ 4.6:1): the
                // system's measured 2.45:1 (UX review, 2026-12-08).
                TextField(inputPrompt, text: inputBinding,
                          prompt: Text(inputPrompt).foregroundColor(theme.secondaryText), axis: .vertical)
                    .accessibilityIdentifier("composer.field")
                    .font(.ody(.body))
                    .foregroundStyle(theme.fg)
                    .focused($inputFocused)
                    .lineLimit(1...6)
                    .onKeyPress(.return, phases: .down) { press in returnKey(press) }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(theme.panel, in: RoundedRectangle(cornerRadius: Radius.card))
                    .overlay(RoundedRectangle(cornerRadius: Radius.card).stroke(theme.border, lineWidth: 1))
                sendButton
            }
            .padding(.horizontal, 12).padding(.bottom, 8)
        }
        .readableColumn()
        // No fill of its own: a solid band here cut the engraving and the
        // corner light off at the composer (a green slab on Hermes Teal, black
        // on Noir). The transcript already fades out before it.
        .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: 4, matching: .images)
        .onChange(of: photoItems) { _, items in loadPhotos(items) }
        #if os(iOS)
        .sheet(isPresented: $showCamera) { CameraPicker { data in vm.addImageData([data]) } }
        .sheet(isPresented: $showDocPicker) {
            DocumentPicker { data, name, mime in Task { await vm.addDocument(data: data, filename: name, mime: mime) } }
        }
        #else
        .fileImporter(isPresented: $showDocPicker,
                      allowedContentTypes: [.pdf, .plainText, .text, .rtf, .commaSeparatedText, .json, .data]) { result in
            guard case .success(let url) = result else { return }
            let ok = url.startAccessingSecurityScopedResource()
            defer { if ok { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { return }
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            Task { await vm.addDocument(data: data, filename: url.lastPathComponent, mime: mime) }
        }
        #endif
        .sheet(isPresented: $showNotePicker) {
            NotePickerSheet(client: app.client) { note in Task { await vm.attachNote(note) } }
        }
        .sheet(isPresented: $showChatPicker) {
            ChatPickerSheet(client: app.client) { c in Task { await vm.attachChatReference(c) } }
        }
        .sheet(isPresented: $showKBPicker) {
            KBPickerSheet(client: app.client) { kb in vm.attachKnowledge(kb) }
        }
        .sheet(isPresented: $showTools) { ToolPickerSheet(vm: vm) }
        .sheet(isPresented: $showTerminalPicker) {
            TerminalPickerSheet(vm: vm, terminals: app.terminals,
                                openFiles: { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { showTerminalFiles = true } },
                                openShell: { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { showTerminalShell = true } })
        }
        .sheet(isPresented: $showTerminalFiles) {
            if let t = vm.terminal {
                TerminalFilesView(client: app.client, terminal: t, session: vm.terminalSession)
            }
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showTerminalShell) { terminalShell }
        #else
        .sheet(isPresented: $showTerminalShell) { terminalShell.frame(minWidth: 640, minHeight: 420) }
        #endif
        .quickLookPreview($fileOpener.previewURL)
        .onChange(of: vm.shownTerminalFile) { _, ref in
            guard let ref else { return }
            vm.shownTerminalFile = nil
            fileOpener.open(ref.path, terminal: ref.terminalID, session: vm.terminalSession, client: app.client)
        }
        .onChange(of: fileOpener.error) { _, e in if let e { vm.error = e; fileOpener.error = nil } }
        .alert("Anexar Página Web", isPresented: $showWebInput) {
            TextField("https://…", text: $webURL)
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            Button("Anexar") { let u = webURL; webURL = ""; Task { await vm.attachWebPage(u) } }
            Button("Cancelar", role: .cancel) { webURL = "" }
        } message: { Text("A página é lida no servidor e anexada como contexto.") }
        .alert("Em breve", isPresented: Binding(get: { comingSoon != nil }, set: { if !$0 { comingSoon = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(comingSoon ?? "") }
    }

    /// The error, and — when a reply failed — a way to ask for it again right
    /// there (UX review, 2026-12-08: a reply cut mid-stream left only the error).
    /// A reply being read aloud: say so above the composer, with a stop that
    /// does not need finding the lit 🔊 in a long thread (UX review, 2026-12-08).
    private func playbackBar(preparing: Bool) -> some View {
        HStack(spacing: 10) {
            if preparing {
                ProgressView().controlSize(.small).tint(theme.accent)
            } else {
                Image(systemName: "speaker.wave.3.fill")
                    .symbolEffect(.variableColor.iterative)
                    .foregroundStyle(theme.accent)
                    .accessibilityHidden(true)
            }
            Text(preparing ? "Preparando voz…" : "Falando…")
                .font(.ody(.subheadline)).foregroundStyle(theme.fg)
            Spacer()
            Button { speech.stop() } label: {
                Label("Parar", systemImage: "stop.fill")
                    .font(.ody(.subheadline))
                    .padding(.horizontal, 14).frame(minHeight: 36)
                    .background(theme.panel, in: Capsule())
                    .overlay(Capsule().stroke(theme.border, lineWidth: 1))
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
            .foregroundStyle(theme.fg)
            .accessibilityIdentifier("chat.playback.stop")
        }
        .padding(.horizontal, 14)
        .background(theme.aiBubble, in: RoundedRectangle(cornerRadius: Radius.control))
        .overlay(RoundedRectangle(cornerRadius: Radius.control).stroke(theme.border, lineWidth: 1))
        .padding(.horizontal, 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.playback")
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func errorBanner(_ err: String) -> some View {
        VStack(spacing: 6) {
            ErrorBanner(message: err) { vm.error = nil; voice.error = nil }
            if vm.error != nil, !vm.isStreaming, let last = vm.messages.last, last.role == .assistant {
                Button {
                    vm.error = nil
                    vm.regenerate(messageID: last.id)
                } label: {
                    Label("Tentar novamente", systemImage: "arrow.clockwise")
                        .font(.ody(size: 13, weight: .semibold))
                        .padding(.horizontal, 14)
                        .frame(minHeight: 36)
                        .primaryFill(theme)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("chat.retry")
            }
        }
    }

    /// Return on a hardware keyboard sends (report from 1.12, iPad); Shift+Return
    /// is the newline. With a Chinese/Japanese/Korean keyboard enabled Return also
    /// confirms the characters being composed, so there ⌘Return is the key that
    /// sends — see `ReturnKey`. The on-screen keyboard never reaches this: its
    /// Return inserts text and stays a newline.
    private func returnKey(_ press: KeyPress) -> KeyPress.Result {
        #if os(iOS)
        let languages = UITextInputMode.activeInputModes.compactMap(\.primaryLanguage)
        #else
        let languages: [String] = []
        #endif
        var mods: ReturnKey.Modifiers = []
        if press.modifiers.contains(.shift) { mods.insert(.shift) }
        if press.modifiers.contains(.command) { mods.insert(.command) }
        if press.modifiers.contains(.option) { mods.insert(.option) }
        if press.modifiers.contains(.control) { mods.insert(.control) }
        switch ReturnKey.action(modifiers: mods, enabledInputLanguages: languages) {
        case .send:
            // Nothing to send, or a reply still arriving: the key is swallowed
            // all the same. Handed back, it made the field give up the keyboard.
            if canSend, !vm.isStreaming, !voice.isRecording { submitComposer() }
            keepComposerFocused()
            return .handled
        case .newline:
            // Plain Return on a composing keyboard is the system's to handle.
            guard !mods.isEmpty else { return .ignored }
            // Shift+Return handed back to the system did not break the line:
            // the field gave up the keyboard instead (measured in the
            // simulator). The line break is typed where the cursor is.
            #if os(iOS)
            guard let input = UIResponder.firstResponder as? UIKeyInput else { return .ignored }
            input.insertText("\n")
            keepComposerFocused()
            return .handled
            #else
            return .ignored
            #endif
        }
    }

    /// A hardware Return makes the multi-line field give up the keyboard, even
    /// when the key was handled here (measured: the cursor is gone and the next
    /// keys go nowhere). Someone typing on a keyboard would have to tap the
    /// field before every message, so the field takes the keyboard back.
    ///
    /// When it lets go is not fixed — one delayed attempt worked in one run and
    /// not in the next — so the loss itself is watched (`onChange` of the focus)
    /// and the field is checked again a few times after the key.
    private func keepComposerFocused() {
        #if os(iOS)
        hardwareReturnAt = Date()
        let field = UIResponder.firstResponder
        for delay in [0.05, 0.25, 0.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                if !inputFocused { inputFocused = true }
                if let field, !field.isFirstResponder { field.becomeFirstResponder() }
            }
        }
        #endif
    }

    private var inputPrompt: LocalizedStringKey {
        if voice.isRecording { return "Ouvindo…" }
        if voice.loadingModel { return "Carregando modelo… A primeira vez pode levar minutos." }
        return "Mensagem…"
    }
    private var inputBinding: Binding<String> {
        voice.isRecording ? .constant(voice.partialText) : $vm.input
    }

    /// The "+" attach menu (print 1).
    private var attachButton: some View {
        Menu {
            // Named for what each one opens, in sentence case: "Carregar Arquivos"
            // opened the photo library, next to "Anexar arquivos" (UX review, 2026-12-08).
            Button { showPhotos = true } label: { Label("Fotos", systemImage: "photo.on.rectangle") }
            #if os(iOS)
            Button { showCamera = true } label: { Label("Câmera", systemImage: "camera") }
            #endif
            Button { showDocPicker = true } label: { Label("Arquivos", systemImage: "doc") }
            Divider()
            Button { showWebInput = true } label: { Label("Página web", systemImage: "globe") }
            Button { showNotePicker = true } label: { Label("Notas", systemImage: "note.text") }
            Button { showKBPicker = true } label: { Label("Base de conhecimento", systemImage: "cylinder.split.1x2") }
            Button { showChatPicker = true } label: { Label("Conversa de referência", systemImage: "clock.arrow.circlepath") }
            Button { comingSoon = L("Google Drive — em breve.") } label: { Label("Google Drive", systemImage: "externaldrive") }
        } label: {
            Image(systemName: "plus")
                .font(.ody(size: 20))
                .foregroundStyle(theme.accent)
                .frame(width: 34, height: 42)
        }
        .accessibilityLabel(Text("Anexar"))
    }

    private var pendingStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // By offset, not by value: two attachments of the same photo are
                // byte-identical data: URLs, and identical ids made ForEach drop one
                // of the two thumbnails while both stayed queued for sending.
                ForEach(Array(vm.pendingImageURLs.enumerated()), id: \.offset) { i, url in
                    ZStack(alignment: .topTrailing) {
                        AttachmentThumb(url: url, size: 56)
                        Button { vm.removePendingImage(at: i) } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.white, .black.opacity(0.5))
                        }
                        .accessibilityLabel(Text("Remover anexo"))
                        .offset(x: 5, y: -5)
                    }
                }
                ForEach(vm.pendingDocuments) { doc in
                    HStack(spacing: 6) {
                        Image(systemName: "doc.fill").font(.ody(size: 12)).foregroundStyle(theme.accent)
                        Text(doc.displayName).font(.ody(size: 11))
                            .foregroundStyle(theme.fg).lineLimit(1)
                        Button { vm.removePendingDocument(doc) } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(theme.secondaryText)
                        }
                        .accessibilityLabel(Text("Remover anexo"))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .frame(maxWidth: 180)
                    .background(theme.panel, in: Capsule())
                    .overlay(Capsule().stroke(theme.border, lineWidth: 1))
                }
                if vm.uploading {
                    ProgressView().frame(width: 56, height: 56)
                        .background(theme.panel, in: RoundedRectangle(cornerRadius: Radius.thumb))
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private func loadPhotos(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        Task {
            var datas: [Data] = []
            for item in items {
                if let d = try? await item.loadTransferable(type: Data.self) { datas.append(d) }
            }
            vm.addImageData(datas)
            photoItems = []
        }
    }

    private var micButton: some View {
        Button { Task { await toggleMic() } } label: {
            ZStack {
                if voice.processing || voice.loadingModel {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: voice.isRecording ? "stop.circle.fill" : "mic")
                        .font(.ody(size: 20))
                        .foregroundStyle(voice.isRecording ? theme.accent : theme.secondaryText)
                        .symbolEffect(.pulse, isActive: voice.isRecording)
                }
            }
            .frame(width: 34, height: 42)
        }
        .disabled(voice.processing)
        .accessibilityLabel(Text(voice.isRecording ? "Parar ditado" : "Ditar mensagem"))
    }

    private func toggleMic() async {
        if voice.isRecording {
            appendTranscript(await stopVoiceCapturing())
            inputFocused = true
        } else {
            _ = await voice.start()
        }
    }

    /// Stop recording, falling back to the partial text if the final pass is empty
    /// (fixes the occasional lost-transcription).
    private func stopVoiceCapturing() async -> String {
        let partial = voice.partialText
        let text = await voice.stop()
        return text.isEmpty ? partial : text
    }

    private func appendTranscript(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        vm.input = vm.input.isEmpty ? t : vm.input + " " + t
    }

    private var sendButton: some View {
        Button {
            if voice.isRecording {
                Task { appendTranscript(await stopVoiceCapturing()); inputFocused = false; if canSend { submitComposer() } }
            } else if vm.isStreaming {
                vm.stop()
            } else {
                submitComposer(); inputFocused = false
            }
        } label: {
            let active = canSend || vm.isStreaming || voice.isRecording
            Image(systemName: vm.isStreaming ? "stop.fill" : "arrow.up")
                .font(.ody(size: 18, weight: .bold))
                .foregroundStyle(active ? theme.onAccent : theme.secondaryText)
                .frame(width: 42, height: 42)
                .background(active ? theme.accentFill : theme.border, in: Circle())
        }
        .accessibilityLabel(Text(vm.isStreaming ? "Parar resposta" : "Enviar mensagem"))
        .accessibilityIdentifier(vm.isStreaming ? "composer.stop" : "composer.send")
        .disabled(!voice.isRecording && !vm.isStreaming && !canSend)
    }

    /// Opens the workspace tool picker. Lights up like the web-search chip when
    /// at least one tool is armed, with the count so the state is readable
    /// without opening the sheet.
    private var toolsChip: some View {
        let count = vm.selectedToolIDs.count
        let on = count > 0
        return Button {
            vm.loadTools()
            showTools = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "wrench.and.screwdriver").font(.ody(size: 11))
                Text("Ferramentas").font(.ody(size: 12))
                if on { Text(verbatim: "\(count)").font(.ody(size: 11)) }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .foregroundStyle(on ? theme.onAccent : theme.secondaryText)
            .background(on ? theme.accentFill : theme.panel, in: Capsule())
            .overlay(Capsule().stroke(theme.border, lineWidth: on ? 0 : 1))
            .contentShape(Rectangle().inset(by: -8))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("composer.tools")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// The chat's terminal: lit with its name when one is on.
    private var terminalChip: some View {
        let t = vm.terminal
        let on = t != nil
        return Button { showTerminalPicker = true } label: {
            HStack(spacing: 5) {
                Image(systemName: "terminal").font(.ody(size: 11))
                if let t { Text(verbatim: t.name).font(.ody(size: 12)).lineLimit(1) }
                else { Text("Terminal").font(.ody(size: 12)) }
                if on && !vm.modelSupportsTerminal { Image(systemName: "exclamationmark.triangle").font(.ody(size: 10)) }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .foregroundStyle(on ? theme.onAccent : theme.secondaryText)
            .background(on ? theme.accentFill : theme.panel, in: Capsule())
            .overlay(Capsule().stroke(theme.border, lineWidth: on ? 0 : 1))
            .contentShape(Rectangle().inset(by: -8))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("composer.terminal")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    @ViewBuilder private var terminalShell: some View {
        if let t = vm.terminal {
            TerminalShellView(client: app.client, terminal: t, chatID: vm.terminalSession) { open in
                vm.terminalShellOpen = open
            }
        }
    }

    private func toggleChip(system: String, label: String, on: Binding<Bool>) -> some View {
        Button { on.wrappedValue.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: system).font(.ody(size: 11))
                Text(LocalizedStringKey(label)).font(.ody(size: 12))
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .foregroundStyle(on.wrappedValue ? theme.onAccent : theme.secondaryText)
            .background(on.wrappedValue ? theme.accentFill : theme.panel, in: Capsule())
            .overlay(Capsule().stroke(theme.border, lineWidth: on.wrappedValue ? 0 : 1))
            .contentShape(Rectangle().inset(by: -8))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on.wrappedValue ? .isSelected : [])
    }

    private var canSend: Bool {
        (!vm.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !vm.pendingImageURLs.isEmpty || !vm.pendingDocuments.isEmpty)
            && vm.selectedModel != nil
    }

    /// Send a chat turn, with a light haptic tap.
    private func submitComposer() {
        sendFeedback += 1
        vm.send()
    }
}

/// Where the bottom sentinel sits inside the scroll viewport (its minY in the
/// "chatScroll" coordinate space) — drives the pinned-to-bottom detection.
private struct BottomEdgeKey: PreferenceKey {
    static var defaultValue: CGFloat = .infinity
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

#if os(iOS)
extension UIResponder {
    private weak static var found: UIResponder?

    /// The view that has the keyboard, by the one public route there is: an
    /// action sent to nobody in particular goes to the first responder.
    static var firstResponder: UIResponder? {
        found = nil
        UIApplication.shared.sendAction(#selector(reportAsFirstResponder(_:)), to: nil, from: nil, for: nil)
        return found
    }

    @objc private func reportAsFirstResponder(_ sender: Any?) { UIResponder.found = self }
}
#endif

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
