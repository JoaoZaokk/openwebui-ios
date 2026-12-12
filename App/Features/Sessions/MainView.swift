import SwiftUI
import OpenWebUIKit

/// Main tabbed shell once logged in: Conversas + Notas. (Workspace tab next.)
struct MainView: View {
    let app: AppState
    @Environment(\.theme) private var theme
    @State private var tab = Self.firstTab

    private static var firstTab: Int {
        #if DEBUG
        ScreenshotRoute.tab
        #else
        0
        #endif
    }

    var body: some View {
        TabView(selection: $tab) {
            ChatListView(app: app)
                .tabItem { Label("Conversas", systemImage: "bubble.left.and.bubble.right") }
                .tag(0)
            NotesView(app: app)
                .tabItem { Label("Notas", systemImage: "note.text") }
                .tag(1)
            ImageGenView(app: app)
                .tabItem { Label("Imagem", systemImage: "photo.artframe") }
                .tag(2)
            VoiceView(app: app)
                .tabItem { Label("Voz", systemImage: "waveform") }
                .tag(3)
            WorkspaceView(app: app)
                .tabItem { Label("Workspace", systemImage: "square.grid.2x2") }
                .tag(4)
        }
        .tint(theme.accent)
        .onReceive(app.$chatRequest.compactMap { $0 }) { _ in tab = 0 }
    }
}

/// What a new conversation starts with when another screen opens it.
struct ChatRequest: Hashable, Identifiable {
    let id = UUID()
    var model: String?
    var noteID: String?
    var knowledge: OWNamedItem?
    var prompt: String?
    /// Workspace tools to arm in the new chat.
    var toolIDs: Set<String>? = nil
}

/// The chat list (Conversas tab).
struct ChatListView: View {
    let app: AppState
    @EnvironmentObject private var themes: ThemeStore
    @Environment(\.theme) private var theme
    @StateObject private var store: ChatStore
    @State private var path: [ChatRoute] = []
    @State private var showSettings = false
    @State private var showArchived = false
    @State private var search = ""
    /// Whether the search field is up. Held here so the app can put it away:
    /// on an unfolded iPhone Duo (regular width, the field sits in the bar) the
    /// ✕ only cleared the text and kept the keyboard, which then came back on
    /// returning from a chat or Settings (report from 1.14).
    @State private var searchPresented = false
    /// Bumped when the window changes shape, to rebuild the toolbar buttons: on
    /// the same device, folding and unfolding left the Settings and New chat
    /// buttons as empty circles until a rotation (report from 1.14).
    @State private var toolbarEpoch = 0
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @State private var renaming: OWChatSummary?
    @State private var renameText = ""
    @State private var shareItem: ShareableURL?
    @State private var searchTask: Task<Void, Never>?
    @State private var creatingFolder = false
    @State private var newFolderName = ""
    @State private var editingFolder: OWFolder?
    @State private var deletingFolder: OWFolder?

    init(app: AppState) {
        self.app = app
        _store = StateObject(wrappedValue: app.makeChatStore())
    }

    enum ChatRoute: Hashable {
        case existing(OWChatSummary)
        case new(temporary: Bool)
        case newIn(folderID: String)
        case requested(ChatRequest)
    }

    private var searching: Bool { !search.trimmingCharacters(in: .whitespaces).isEmpty }

    private var filtered: [OWChatSummary] {
        searching ? store.searchResults : store.chats
    }

    /// Debounce the full-text search so it doesn't run on every keystroke.
    private func runSearch(_ text: String) {
        searchTask?.cancel()
        guard searching else { store.clearSearch(); return }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await store.search(text)
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                ThemeCanvas()
                VStack(spacing: 0) {
                    if app.pendingChatCount > 0 { resendRow }
                    content.errorBanner(store.error ?? app.modelsError) {
                        store.error = nil; app.modelsError = nil
                    }
                }
            }
            .task { app.refreshPendingCount() }
            .navigationTitle("Open WebUI")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape").id(toolbarEpoch) }
                        .accessibilityLabel(Text("Ajustes"))
                }
                // The pencil starts a chat in one tap. It used to open a menu,
                // and Arquivadas hid inside it (UX review, 2026-12-08); the rest
                // lives under ⋯. A long press on the pencil still offers a
                // temporary chat.
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Button { path.append(.new(temporary: true)) } label: {
                            Label("Conversa temporária", systemImage: "clock.badge.xmark")
                        }
                        .accessibilityIdentifier("chats.temporary")
                        Button { newFolderName = ""; creatingFolder = true } label: {
                            Label("Nova pasta", systemImage: "folder.badge.plus")
                        }
                        .accessibilityIdentifier("chats.newFolder")
                        Divider()
                        Button { showArchived = true } label: {
                            Label("Arquivadas", systemImage: "archivebox")
                        }
                        .accessibilityIdentifier("chats.archived")
                    } label: {
                        Image(systemName: "ellipsis.circle").id(toolbarEpoch)
                    }
                    .accessibilityLabel(Text("Mais opções"))
                    .accessibilityIdentifier("chats.moreMenu")
                    Menu {
                        Button { path.append(.new(temporary: true)) } label: {
                            Label("Conversa temporária", systemImage: "clock.badge.xmark")
                        }
                    } label: {
                        Image(systemName: "square.and.pencil").id(toolbarEpoch)
                    } primaryAction: {
                        path.append(.new(temporary: false))
                    }
                    .accessibilityLabel(Text("Nova conversa"))
                    .accessibilityIdentifier("chats.new")
                }
            }
            .navigationDestination(for: ChatRoute.self) { route in
                switch route {
                case .existing(let c):
                    ChatScreen(app: app, chat: c, onChanged: { Task { await store.load() } })
                case .new(let temp):
                    ChatScreen(app: app, chat: nil, temporary: temp, onChanged: { Task { await store.load() } })
                case .requested(let r):
                    ChatScreen(app: app, chat: nil, request: r, onChanged: { Task { await store.load() } })
                case .newIn(let folderID):
                    ChatScreen(app: app, chat: nil, folderID: folderID, onChanged: { Task { await store.load() } })
                }
            }
            .task {
                await store.appeared()
                #if DEBUG
                openScreenshotRoute()
                #endif
            }
            .refreshable { await store.load(); await app.refreshModelsIfNeeded() }
        }
        .tint(theme.accent)
        .sheet(isPresented: $showSettings) {
            SettingsView().environmentObject(app).environmentObject(themes)
        }
        .sheet(isPresented: $showArchived) {
            ArchivedChatsView(app: app).environment(\.theme, theme)
        }
        .sheet(item: $shareItem) { item in ShareSheet(items: [item.url]) }
        .sheet(item: $editingFolder) { f in
            FolderEditorView(folder: f, store: store).environment(\.theme, theme)
        }
        .alert("Nova pasta", isPresented: $creatingFolder) {
            TextField("Nome da pasta", text: $newFolderName)
            Button("Cancelar", role: .cancel) {}
            Button("Salvar") { Task { await store.createFolder(name: newFolderName) } }
        }
        .confirmationDialog("Excluir pasta", isPresented: Binding(
            get: { deletingFolder != nil }, set: { if !$0 { deletingFolder = nil } }
        ), titleVisibility: .visible, presenting: deletingFolder) { f in
            Button("Excluir pasta", role: .destructive) { Task { await store.deleteFolder(f.id) } }
        } message: { _ in
            Text("As conversas voltam para a lista principal.")
        }
        .alert("Renomear conversa", isPresented: Binding(
            get: { renaming != nil },
            set: { if !$0 { renaming = nil } }
        )) {
            TextField("Título", text: $renameText)
            Button("Cancelar", role: .cancel) { renaming = nil }
            Button("Salvar") {
                if let c = renaming { Task { await store.rename(c, to: renameText) } }
                renaming = nil
            }
        }
    }

    #if DEBUG
    private func openScreenshotRoute() {
        guard ScreenshotRoute.once("list") else { return }
        if ScreenshotRoute.matches("settings") { showSettings = true }
        if ScreenshotRoute.value("ask") != nil { path.append(.new(temporary: false)) }
        if let id = ScreenshotRoute.value("chat") ?? ScreenshotRoute.value("voice"),
           let chat = store.chats.first(where: { $0.id == id }) {
            path.append(.existing(chat))
        }
    }
    #endif

    /// A conversation the server never took is kept on device — but keeping it
    /// silently is only half an answer. This says something is waiting and hands
    /// the user the button, instead of making them trust a retry they cannot see.
    private var resendRow: some View {
        Button {
            Task { await app.flushPendingChats() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.up.circle").font(.ody(size: 13))
                Text("Conversas não enviadas. Toque para reenviar.")
                    .font(.ody(size: 12))
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                if app.resendingPending { ProgressView().controlSize(.small) }
            }
            .foregroundStyle(theme.accent)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.panel)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(app.resendingPending)
    }

    @ViewBuilder private var content: some View {
        // A non-empty list always renders — it may be the offline cache standing
        // in for a failed load, and that is the whole point of the cache.
        if !store.chats.isEmpty {
            list
        } else if store.loading {
            ProgressView().tint(theme.accent)
        } else if store.loaded {
            emptyState
        } else {
            // The load failed and nothing is cached. The banner above says why;
            // this is only something to pull down on. Not the empty state: that
            // one says the account has no conversations, which is not known.
            ScrollView { BrandMark(size: 56).frame(maxWidth: .infinity).padding(.top, 80) }
        }
    }

    private var list: some View {
        List {
            if !searching && !store.folders.isEmpty { foldersSection }
            // Fixadas, then Recentes — one undivided list read the same all the
            // way down (UX review, 2026-12-08). A search stays one list.
            let pinned = searching ? [] : filtered.filter(\.pinned)
            if pinned.isEmpty {
                ForEach(filtered) { chat in chatRow(chat) }
            } else {
                Section { ForEach(pinned) { chat in chatRow(chat) } } header: { listHeader("Fixadas") }
                Section {
                    ForEach(filtered.filter { !$0.pinned }) { chat in chatRow(chat) }
                } header: { listHeader("Recentes") }
            }
            // A row of its own, not `onAppear` on the last chat: List recycles its
            // rows, so that callback also fires on the way back up. This one exists
            // only while there is another page, so it is both the trigger and the
            // spinner, and it disappears on its own at the end of the list. Hidden
            // during a search, which renders a different array entirely.
            if !searching && store.canLoadMore {
                HStack { Spacer(); ProgressView().tint(theme.accent); Spacer() }
                    .listRowBackground(theme.bg)
                    .listRowSeparator(.hidden)
                    .onAppear { Task { await store.loadMore() } }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .readableColumn()
        .searchable(text: $search, isPresented: $searchPresented, prompt: "Buscar conversas")
        .onChange(of: search) { _, new in runSearch(new) }
        // ✕ on the field: empty it AND put the field away.
        .searchClearPutsKeyboardAway(search, presented: $searchPresented)
        // Another screen asked for a conversation: open it here, then clear it.
        .onReceive(app.$chatRequest.compactMap { $0 }) { r in
            path = [.requested(r)]
            app.chatRequest = nil
        }
        .onChange(of: path) { _, p in
            if !p.isEmpty { searchPresented = false; Keyboard.dismiss() }
        }
        .onChange(of: sizeClass) { _, _ in toolbarEpoch &+= 1 }
        .onChange(of: scenePhase) { _, phase in if phase == .active { toolbarEpoch &+= 1 } }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            toolbarEpoch &+= 1
        }
        #endif
        // An overlay on the List rather than another branch of `content`:
        // swapping the List out would unmount `.searchable` and cancel the query.
        // The sentence names the scope, because the search is local (titles plus
        // conversations already opened on this device), so no match is normal.
        .overlay {
            if searching && filtered.isEmpty,
               store.query == search.trimmingCharacters(in: .whitespacesAndNewlines) {
                Text("Nenhum resultado — a busca cobre conversas já abertas neste aparelho.")
                    .font(.ody(.footnote)).foregroundStyle(theme.secondaryText)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
            }
        }
    }

    /// One conversation row with its swipe actions and long-press menu — used by
    /// the main list and by the chats inside an opened folder.
    @ViewBuilder private func chatRow(_ chat: OWChatSummary) -> some View {
        Button { path.append(.existing(chat)) } label: { row(chat) }
            .buttonStyle(.plain)
            .listRowBackground(theme.bg)
            .swipeActions(edge: .trailing) {
                // Red, by name and colour: the app's tint painted this blue,
                // the same as Renomear next to it (UX review, 2026-12-08).
                Button(role: .destructive) { Task { await store.delete(chat) } } label: {
                    Label("Excluir", systemImage: "trash")
                }
                .tint(.red)
                Button { startRename(chat) } label: {
                    Label("Renomear", systemImage: "pencil")
                }.tint(theme.accent)
            }
            .swipeActions(edge: .leading) {
                Button { Task { await store.pin(chat) } } label: {
                    Label(LocalizedStringKey(chat.pinned ? "Desafixar" : "Fixar"), systemImage: "pin")
                }.tint(.orange)
            }
            .contextMenu { chatActions(chat) }
    }

    private var foldersSection: some View {
        Section {
            ForEach(store.folderRows, id: \.folder.id) { entry in
                let f = entry.folder
                let open = store.expandedFolders.contains(f.id)
                Button { Task { await store.toggleFolder(f.id) } } label: {
                    HStack(spacing: 10) {
                        Image(systemName: open ? "folder.fill" : "folder")
                            .foregroundStyle(theme.accent)
                        Text(f.name).font(.ody(.subheadline)).foregroundStyle(theme.fg).lineLimit(1)
                        Spacer()
                        Image(systemName: open ? "chevron.down" : "chevron.right")
                            .font(.caption2).foregroundStyle(theme.secondaryText.opacity(0.5))
                    }
                    .padding(.leading, CGFloat(entry.depth) * 18)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(theme.bg)
                .accessibilityIdentifier("folder.row.\(f.name)")
                .contextMenu {
                    Button { path.append(.newIn(folderID: f.id)) } label: {
                        Label("Nova conversa nesta pasta", systemImage: "square.and.pencil")
                    }
                    Button { editingFolder = f } label: {
                        Label("Instruções da pasta", systemImage: "text.alignleft")
                    }
                    Divider()
                    Button(role: .destructive) { deletingFolder = f } label: {
                        Label("Excluir pasta", systemImage: "trash")
                    }
                    .tint(.red)
                }
                if open {
                    let inside = store.folderChats[f.id] ?? []
                    ForEach(inside) { chat in
                        chatRow(chat).padding(.leading, CGFloat(entry.depth + 1) * 18)
                    }
                    if inside.isEmpty && store.folderChats[f.id] != nil {
                        Text("Pasta vazia")
                            .font(.ody(size: 11)).foregroundStyle(theme.secondaryText)
                            .padding(.leading, CGFloat(entry.depth + 1) * 18)
                            .listRowBackground(theme.bg)
                    }
                }
            }
        } header: {
            Text("Pastas").font(.ody(size: 11)).foregroundStyle(theme.secondaryText)
        }
    }

    private func listHeader(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.ody(size: 12, weight: .semibold))
            .foregroundStyle(theme.secondaryText)
            .textCase(nil)
    }

    private func row(_ chat: OWChatSummary) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(chat.title).font(.ody(.subheadline))
                    .foregroundStyle(theme.fg).lineLimit(1)
                // Full-text match excerpt (only present in search results). A
                // match on the title came back as the title itself, shown twice
                // (UX review, 2026-12-08): then the date says more.
                if let snip = chat.snippet, !snip.isEmpty,
                   snip.trimmingCharacters(in: .whitespacesAndNewlines)
                       .caseInsensitiveCompare(chat.title.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame {
                    Text(snip).font(.ody(size: 10))
                        .foregroundStyle(theme.secondaryText).lineLimit(2)
                } else if let ts = chat.updatedAt {
                    Text(RelativeDate.string(ts))
                        .font(.ody(size: 10)).foregroundStyle(theme.secondaryText)
                }
            }
            Spacer()
            // On the right, so every title starts at the same margin; spoken.
            if chat.pinned {
                Image(systemName: "pin.fill").font(.caption2).foregroundStyle(theme.accent)
                    .accessibilityLabel(Text("Fixada"))
            }
            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(theme.secondaryText.opacity(0.5))
                .accessibilityHidden(true)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    /// Native Open WebUI chat actions (long-press menu).
    @ViewBuilder private func chatActions(_ chat: OWChatSummary) -> some View {
        Button { Task { await store.pin(chat) } } label: {
            Label(LocalizedStringKey(chat.pinned ? "Desafixar" : "Fixar"), systemImage: chat.pinned ? "pin.slash" : "pin")
        }
        Button { startRename(chat) } label: { Label("Renomear", systemImage: "pencil") }
        if !store.folders.isEmpty || chat.folderID != nil {
            Menu {
                ForEach(store.folderRows, id: \.folder.id) { entry in
                    Button { Task { await store.move(chat, to: entry.folder.id) } } label: {
                        Label(entry.folder.name, systemImage: chat.folderID == entry.folder.id ? "checkmark" : "folder")
                    }
                }
                if chat.folderID != nil {
                    Divider()
                    Button { Task { await store.move(chat, to: nil) } } label: {
                        Label("Tirar da pasta", systemImage: "folder.badge.minus")
                    }
                }
            } label: { Label("Mover para pasta", systemImage: "folder") }
        }
        Button { Task { await store.clone(chat) } } label: { Label("Clonar", systemImage: "doc.on.doc") }
        Button {
            Task { if let u = await store.shareLink(chat) { shareItem = ShareableURL(url: u) } }
        } label: { Label("Compartilhar", systemImage: "square.and.arrow.up") }
        if store.isShared(chat) {
            Button {
                Task { await store.unshare(chat) }
            } label: { Label("Remover link", systemImage: "xmark.circle") }
        }
        Button {
            Task { if let u = await store.export(chat) { shareItem = ShareableURL(url: u) } }
        } label: { Label("Baixar", systemImage: "arrow.down.doc") }
        Button { Task { await store.archive(chat) } } label: { Label("Arquivar", systemImage: "archivebox") }
        Divider()
        Button(role: .destructive) { Task { await store.delete(chat) } } label: {
            Label("Excluir", systemImage: "trash")
        }
        .tint(.red)
    }

    private func startRename(_ chat: OWChatSummary) {
        renameText = chat.title
        renaming = chat
    }

    private var emptyState: some View {
        // Inside a ScrollView so `.refreshable` has a gesture here too. As a bare
        // VStack this branch was a dead end: the load had already failed, the
        // `.task` does not re-fire on tab switch, and pull-to-refresh needs
        // something scrollable — the only way back was relaunching the app.
        ScrollView { emptyStateBody.frame(maxWidth: .infinity).padding(.top, 80) }
    }

    private var emptyStateBody: some View {
        VStack(spacing: 14) {
            BrandMark(size: 56)
            Text("Nenhuma conversa ainda")
                .font(.ody(.headline)).foregroundStyle(theme.fg)
            Button { path.append(.new(temporary: false)) } label: {
                Label("Nova conversa", systemImage: "square.and.pencil")
                    .font(.ody(.subheadline))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(theme.accentFill, in: Capsule()).foregroundStyle(theme.onAccent)
            }
        }
    }
}

/// Browse archived chats like normal conversations — tap to open and read the
/// full thread, or swipe to restore (OWUI's archive is a toggle) / delete.
/// Presented as a sheet from the chat list's menu.
struct ArchivedChatsView: View {
    let app: AppState
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var chats: [OWChatSummary] = []
    @State private var loading = true
    @State private var loaded = false
    @State private var error: String?



    var body: some View {
        NavigationStack {
            ZStack {
                ThemeCanvas()
                if loading {
                    ProgressView().tint(theme.accent)
                } else if chats.isEmpty && loaded {
                    VStack(spacing: 10) {
                        Image(systemName: "archivebox").font(.system(size: 40)).foregroundStyle(theme.secondaryText)
                        Text("Nenhuma conversa arquivada.")
                            .font(.ody(.subheadline)).foregroundStyle(theme.secondaryText)
                    }
                } else {
                    List {
                        ForEach(chats) { c in
                            NavigationLink {
                                ChatScreen(app: app, chat: c, onChanged: {}).environment(\.theme, theme)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(c.title.isEmpty ? L("Sem título") : c.title)
                                        .font(.ody(.body)).foregroundStyle(theme.fg).lineLimit(1)
                                    if let t = c.updatedAt ?? c.createdAt {
                                        Text(OWDates.dayAndTime(Date(timeIntervalSince1970: t)))
                                            .font(.ody(.caption)).foregroundStyle(theme.secondaryText)
                                    }
                                }
                            }
                            .listRowBackground(theme.panel)
                            .swipeActions {
                                Button(role: .destructive) { remove(c, delete: true) } label: {
                                    Label("Excluir", systemImage: "trash")
                                }
                                .tint(.red)
                                Button { remove(c, delete: false) } label: {
                                    Label("Restaurar", systemImage: "tray.and.arrow.up")
                                }.tint(theme.accent)
                            }
                        }
                    }
                    .listStyle(.plain).scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("Conversas arquivadas")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("OK") { dismiss() }.foregroundStyle(theme.accent)
                }
            }
            .errorBanner(error) { error = nil }
            .task {
                loading = true
                do { chats = try await app.client.archivedChats(); loaded = true }
                catch is CancellationError {}
                catch { self.error = OWFailure.msg(error) }
                loading = false
            }
        }
        .tint(theme.accent)
    }

    /// Restore (unarchive, via the toggle endpoint) or delete, then drop the row.
    /// Removes the row optimistically, then puts it back if the server refused.
    ///
    /// It used to drop the row and fire a `try?` into a detached task: a failed
    /// restore or delete left the screen claiming the chat was gone while the
    /// server still had it, and reopening the sheet silently brought it back with
    /// no idea why.
    private func remove(_ c: OWChatSummary, delete: Bool) {
        guard let at = chats.firstIndex(where: { $0.id == c.id }) else { return }
        chats.remove(at: at)
        Task {
            do {
                if delete { try await app.client.deleteChat(c.id) }
                else { try await app.client.archiveChat(c.id) }
            } catch {
                chats.insert(c, at: min(at, chats.count))
                self.error = OWFailure.msg(error)
            }
        }
    }
}

/// Identifiable wrapper so a URL can drive a `.sheet(item:)`.
struct ShareableURL: Identifiable {
    let id = UUID()
    let url: URL
}

/// Bridges the platform share UI for share links / file export.
#if os(iOS)
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
#else
/// macOS: simple share via NSSharingServicePicker anchored to a plain view.
struct ShareSheet: View {
    let items: [Any]
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(spacing: 14) {
            Text("Compartilhar").font(.headline)
            if let url = items.first as? URL {
                Text(url.absoluteString).font(.caption).textSelection(.enabled)
                Button("Copiar link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                    dismiss()
                }
            }
            Button("Fechar") { dismiss() }
        }
        .padding(24)
        .frame(minWidth: 420)
    }
}
#endif

/// Relative-time text in the app's language. Was pinned to `pt_BR`, which showed
/// "há 3 h" to all 44 localizations.
@MainActor
enum RelativeDate {
    static func string(_ epochSeconds: Double) -> String { OWDates.relative(epochSeconds) }
}
