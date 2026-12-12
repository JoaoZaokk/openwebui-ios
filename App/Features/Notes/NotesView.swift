import SwiftUI
import MarkdownUI
import OpenWebUIKit
#if os(iOS)
import UIKit
#endif

@MainActor
final class NotesStore: ObservableObject {
    @Published var notes: [OWNote] = []
    @Published var loading = false
    @Published var error: String?
    /// True once a load has answered; "no notes" is only a fact after that.
    @Published private(set) var loaded = false

    private let client: OpenWebUIClient
    init(client: OpenWebUIClient) { self.client = client }
    /// The clock `appeared()` reads; a test moves it.
    var now: () -> Date = Date.init

    private var freshness = Freshness()

    /// The tab's `.task`, restarted by SwiftUI every time the tab is shown: free
    /// inside `Freshness.maxAge` of the last answer. `load()` always asks.
    func appeared() async {
        guard !freshness.isFresh(at: now()) else { return }
        await load()
    }

    func load() async {
        loading = true
        defer { loading = false }
        do {
            notes = try await client.notes().sorted { ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0) }
            error = nil
            loaded = true
            freshness.answered(at: now())
        } catch is CancellationError {
        } catch {
            self.error = OWFailure.msg(error)
        }
    }

    func delete(_ note: OWNote) async {
        do {
            try await client.deleteNote(note.id)
            notes.removeAll { $0.id == note.id }
        } catch {
            self.error = OWFailure.msg(error)
        }
    }
}

struct NotesView: View {
    let app: AppState
    @Environment(\.theme) private var theme
    @StateObject private var store: NotesStore
    @State private var editing: NoteEdit?
    @State private var query = ""
    /// Held so the ✕ can put the field away (report on build 27: on an unfolded
    /// iPhone Duo the ✕ emptied the search and the keyboard stayed).
    @State private var searchPresented = false

    init(app: AppState) {
        self.app = app
        _store = StateObject(wrappedValue: NotesStore(client: app.client))
    }

    /// Identifiable wrapper for the editor sheet (nil note = new).
    struct NoteEdit: Identifiable, Hashable {
        let id = UUID(); var note: OWNote?
        static func == (a: NoteEdit, b: NoteEdit) -> Bool { a.id == b.id }
        func hash(into h: inout Hasher) { h.combine(id) }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                ThemeCanvas()
                VStack(spacing: 0) {
                    if !store.notes.isEmpty {
                        list
                    } else if store.loading {
                        ProgressView().tint(theme.accent)
                    } else if store.loaded {
                        emptyState
                    } else {
                        // Failed, nothing to show: the banner says why. Not the
                        // empty state — that one invites a "Nova nota" over notes
                        // that may well exist.
                        ScrollView { Color.clear.frame(height: 1) }
                    }
                }
                .errorBanner(store.error) { store.error = nil }
            }
            .navigationTitle("Notas")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { open(nil) } label: { Image(systemName: "square.and.pencil") }
                        .accessibilityLabel(Text("Nova nota"))
                }
            }
            .task {
                await store.appeared()
                #if DEBUG
                if let id = ScreenshotRoute.value("note"), ScreenshotRoute.once("note"),
                   let note = store.notes.first(where: { $0.id == id }) {
                    editing = NoteEdit(note: note)
                }
                #endif
            }
            .refreshable { await store.load() }
            .searchable(text: $query, isPresented: $searchPresented, prompt: "Buscar notas")
            .searchClearPutsKeyboardAway(query, presented: $searchPresented)
            // Opened by push, read first, edited on demand — a modal Cancelar /
            // Salvar sheet was the only way into a note (UX review, 2026-12-08).
            .navigationDestination(item: $editing) { e in
                NoteEditorView(client: app.client, note: e.note, embedded: true,
                               onClose: { Task { await store.load() } },
                               useInChat: { id in app.chatRequest = ChatRequest(noteID: id) })
            }
        }
        .tint(theme.accent)
    }

    /// Opens the editor with the keyboard put away first. A search field that
    /// still holds the keyboard when the sheet comes up gets it back when the
    /// sheet goes (report on build 27: closing a note brought the keyboard back
    /// over the list). The query stays, so the filtered list is still there.
    private func open(_ note: OWNote?) {
        Keyboard.dismiss()
        editing = NoteEdit(note: note)
    }

    private var list: some View {
        let shown = store.notes.filter { $0.matches(query) }
        return List {
            ForEach(shown) { note in
                Button { open(note) } label: { row(note) }
                    .buttonStyle(.plain)
                    .listRowBackground(theme.bg)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { Task { await store.delete(note) } } label: {
                            Label("Excluir", systemImage: "trash")
                        }
                        .tint(.red)
                    }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .readableColumn()
        // A search with no match left a blank screen (UX review, 2026-12-08).
        .overlay {
            if shown.isEmpty && !query.trimmingCharacters(in: .whitespaces).isEmpty {
                Text("Nenhuma nota encontrada")
                    .font(.ody(.subheadline)).foregroundStyle(theme.secondaryText)
                    .accessibilityIdentifier("notes.noMatch")
            }
        }
    }

    private func row(_ note: OWNote) -> some View {
        HStack(spacing: 10) {
            if note.pinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(theme.accent) }
            VStack(alignment: .leading, spacing: 2) {
                Text(note.title).font(.ody(.subheadline))
                    .foregroundStyle(theme.fg).lineLimit(1)
                let preview = note.markdown.replacingOccurrences(of: "#", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !preview.isEmpty {
                    Text(preview).font(.ody(size: 11))
                        .foregroundStyle(theme.secondaryText).lineLimit(1)
                }
            }
            Spacer()
            if let ts = note.updatedAt {
                Text(RelativeDate.string(ts)).font(.ody(size: 9))
                    .foregroundStyle(theme.secondaryText)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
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
            Image(systemName: "note.text").font(.ody(size: 44)).foregroundStyle(theme.accent)
            Text("Nenhuma nota ainda")
                .font(.ody(.headline)).foregroundStyle(theme.fg)
            Button { open(nil) } label: {
                Label("Nova nota", systemImage: "square.and.pencil")
                    .font(.ody(.subheadline))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(theme.accentFill, in: Capsule()).foregroundStyle(theme.onAccent)
            }
        }
    }
}

/// Title + markdown editor. Creates a new note or updates an existing one.
///
/// The note the list hands over is a **preview**, not the note: `GET
/// /api/v1/notes/` runs every entry through `_truncate_note_data(data,
/// max_length=1000)` (backend routers/notes.py:42). The update route then
/// shallow-merges the incoming `data` over the stored one —
/// `note.data = {**(note.data or {}), **(form_data['data'] or {})}`
/// (models/notes.py:354) — so `content` is replaced whole. Seeding the editor
/// from the list and saving it back therefore wrote 1000 characters over the
/// real note and dropped everything after them: any note longer than that was
/// destroyed by being opened and saved.
///
/// So an existing note is fetched by id first, and **Salvar stays disabled until
/// that fetch succeeds**. Without the gate the fix would be worse than the bug —
/// an empty editor that saves is how you lose the whole note instead of its tail.
struct NoteEditorView: View {
    let client: OpenWebUIClient
    let note: OWNote?
    /// Pushed in the Notas stack (no stack of its own, no Cancelar: back saves).
    var embedded = false
    var onClose: () -> Void = {}
    var useInChat: ((String) -> Void)? = nil
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    @State private var title: String
    @State private var markdown = ""
    /// The note as `GET /api/v1/notes/{id}` returns it: the whole body, and the
    /// `access_grants` the list strips. This — never the list's copy — is what
    /// goes to `updateNote`, which hands those grants straight back so saving
    /// does not un-share the note. Nil until the fetch lands; a new note never
    /// has one, which is also what tells the two apart at save time.
    @State private var full: OWNote?
    @State private var fetching: Bool
    @State private var saving = false
    @State private var error: String?
    @FocusState private var bodyFocused: Bool
    /// An existing note opens to read, rendered; a new one to write.
    @State private var reading: Bool
    /// What the server has, to tell whether leaving should save.
    @State private var savedTitle = ""
    @State private var savedMarkdown = ""

    init(client: OpenWebUIClient, note: OWNote?, embedded: Bool = false,
         onClose: @escaping () -> Void = {}, useInChat: ((String) -> Void)? = nil) {
        self.client = client
        self.note = note
        self.embedded = embedded
        self.onClose = onClose
        self.useInChat = useInChat
        // Only the title is safe to carry over from the list; the body is cut.
        _title = State(initialValue: note?.title ?? "")
        _fetching = State(initialValue: note != nil)
        _reading = State(initialValue: note != nil)
    }

    private var changed: Bool { title != savedTitle || markdown != savedMarkdown }

    /// A new note is ready at once; an existing one only once its whole body has
    /// arrived. Nothing may be typed or saved before that.
    private var ready: Bool { note == nil || full != nil }

    private var canSave: Bool {
        ready && !(title.trimmingCharacters(in: .whitespaces).isEmpty
                   && markdown.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    var body: some View {
        if embedded {
            screen
                .onDisappear {
                    // Back saves, the way Notes apps do; nothing changed, nothing sent.
                    if changed && canSave { Task { await save(closing: false); onClose() } } else { onClose() }
                }
        } else {
            NavigationStack { screen }
        }
    }

    private var screen: some View {
            ZStack {
                ThemeCanvas()
                VStack(spacing: 0) {
                    if ready && reading {
                        readView
                    } else if ready {
                        fields
                    } else {
                        // Fetching, or the fetch failed — and then there is
                        // nothing safe to show, only the error line below.
                        Spacer()
                        if fetching { ProgressView().tint(theme.accent) }
                        Spacer()
                    }
                    if let error {
                        Text(error).font(.ody(size: 11))
                            .foregroundStyle(theme.danger)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    }
                }
            }
            .navigationTitle(LocalizedStringKey(note == nil ? "Nova nota" : (reading ? "Nota" : "Editar nota")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !embedded {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if ready, reading {
                        if let id = full?.id, let useInChat {
                            Button { useInChat(id) } label: { Image(systemName: "bubble.left.and.text.bubble.right") }
                                .accessibilityLabel(Text("Usar no chat"))
                                .accessibilityIdentifier("note.useInChat")
                        }
                        Button("Editar") { reading = false; bodyFocused = true }
                            .accessibilityIdentifier("note.edit")
                    } else {
                        if note != nil {
                            Button("Ler") { reading = true; bodyFocused = false }
                                .accessibilityIdentifier("note.read")
                        }
                        Button(LocalizedStringKey(saving ? "Salvando…" : "Salvar")) { Task { await save() } }
                            .disabled(!canSave || saving)
                    }
                }
                #if os(iOS)
                // Formatting at hand while writing, and find — away from Salvar,
                // and only with something to find (UX review, 2026-12-08).
                ToolbarItemGroup(placement: .keyboard) {
                    Button { insert("\n# ") } label: { Image(systemName: "textformat.size") }
                        .accessibilityLabel(Text("Título"))
                    Button { insert("\n- ") } label: { Image(systemName: "list.bullet") }
                        .accessibilityLabel(Text("Lista"))
                    Button { insert("\n- [ ] ") } label: { Image(systemName: "checklist") }
                        .accessibilityLabel(Text("Checklist"))
                    Button { insert("****", back: 2) } label: { Image(systemName: "bold") }
                        .accessibilityLabel(Text("Negrito"))
                    Spacer()
                    if !markdown.isEmpty {
                        Button { toggleFind() } label: { Image(systemName: "magnifyingglass") }
                            .accessibilityLabel(Text("Buscar na nota"))
                    }
                }
                #endif
            }
            .task { await fetch() }
            .background(theme.bg)
            .tint(theme.accent)
    }

    /// The note as it reads: title and rendered Markdown, selectable.
    private var readView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(title.isEmpty ? L("Sem título") : title)
                    .font(.ody(.title3).weight(.semibold))
                    .foregroundStyle(theme.fg)
                Markdown(markdown)
                    .markdownSoftBreakMode(.lineBreak)
                    .markdownTextStyle { ForegroundColor(theme.fg) }
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .accessibilityIdentifier("note.reader")
    }

    /// Adds a Markdown mark at the end of the body (SwiftUI's editor on iOS 17
    /// gives no cursor); `back` is how much of the mark goes after the caret.
    private func insert(_ mark: String, back: Int = 0) {
        markdown += (markdown.isEmpty ? String(mark.drop(while: { $0 == "\n" })) : mark)
        _ = back
        bodyFocused = true
    }

    private var fields: some View {
        VStack(spacing: 0) {
            TextField("Título", text: $title)
                .font(.ody(.title3).weight(.semibold))
                .foregroundStyle(theme.fg)
                .padding(.horizontal, 16).padding(.vertical, 12)
            Divider().overlay(theme.border)
            TextEditor(text: $markdown)
                .font(.ody(.body))
                .foregroundStyle(theme.fg)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 12)
                .focused($bodyFocused)
                .overlay(alignment: .topLeading) {
                    if markdown.isEmpty {
                        Text("Escreva em markdown…")
                            .font(.ody(.body))
                            .foregroundStyle(theme.secondaryText)
                            .padding(.horizontal, 17).padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                }
        }
    }

    /// The system find bar over the body (report from 1.14: no way to search
    /// inside the open note). `.findNavigator(isPresented:)` on the TextEditor
    /// never showed it — not with the body unfocused, not with it holding the
    /// keyboard (report on build 27, iPhone Duo and iPhone 16 Pro; reproduced on
    /// the simulator). The bar is asked for on the text view itself, once the
    /// focus has landed on it.
    private func toggleFind() {
        guard ready else { return }
        bodyFocused = true
        #if os(iOS)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { TextViewFind.presentOnFocusedTextView() }
        #endif
    }

    /// Reads the note whole. A new note has nothing to read.
    private func fetch() async {
        guard let note else { return }
        fetching = true
        defer { fetching = false }
        do {
            let whole = try await client.note(note.id)
            title = whole.title
            markdown = whole.markdown
            savedTitle = whole.title
            savedMarkdown = whole.markdown
            full = whole
            error = nil
        } catch is CancellationError {
            // The sheet was closed mid-fetch. Everything goes through `send()`,
            // which normalizes a cancelled request to this.
        } catch {
            self.error = OWFailure.msg(error)
        }
    }

    private func save(closing: Bool = true) async {
        guard canSave else { return }
        saving = true; error = nil
        defer { saving = false }
        let finalTitle = title.trimmingCharacters(in: .whitespaces).isEmpty
            ? String(markdown.prefix(40)) : title
        do {
            if let full {
                try await client.updateNote(full, title: finalTitle, markdown: markdown)
            } else {
                try await client.createNote(title: finalTitle, markdown: markdown)
            }
            savedTitle = title; savedMarkdown = markdown
            // Pushed, Salvar keeps the note open and goes back to reading it.
            if embedded && closing && note != nil { reading = true } else if closing { dismiss() }
        } catch {
            self.error = OWFailure.msg(error)
        }
    }
}

#if os(iOS)
/// The system find bar on whichever text view holds the keyboard.
@MainActor
enum TextViewFind {
    @discardableResult
    static func presentOnFocusedTextView() -> Bool {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        for w in windows {
            guard let tv = focusedTextView(in: w) else { continue }
            tv.isFindInteractionEnabled = true
            tv.findInteraction?.presentFindNavigator(showingReplace: false)
            return tv.findInteraction != nil
        }
        return false
    }

    private static func focusedTextView(in view: UIView) -> UITextView? {
        if let tv = view as? UITextView, tv.isFirstResponder { return tv }
        for sub in view.subviews { if let found = focusedTextView(in: sub) { return found } }
        return nil
    }
}
#endif
