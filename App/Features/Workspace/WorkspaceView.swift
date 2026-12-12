import SwiftUI
import OpenWebUIKit

@MainActor
final class WorkspaceStore: ObservableObject {
    @Published var models: [OWModel] = []
    @Published var knowledge: [OWNamedItem] = []
    @Published var prompts: [OWNamedItem] = []
    @Published var tools: [OWNamedItem] = []
    @Published var functions: [OWNamedItem] = []
    @Published var loading = false
    /// An answer arrived at least once — before that, the sections show
    /// placeholders instead of claiming "Vazio (0)".
    @Published var loaded = false
    @Published var error: String?

    private let client: OpenWebUIClient
    init(client: OpenWebUIClient) { self.client = client }
    /// The clock `appeared()` reads; a test moves it.
    var now: () -> Date = Date.init

    private var freshness = Freshness()

    /// The tab's `.task`, restarted by SwiftUI every time the tab is shown: free
    /// inside `Freshness.maxAge` of an answer with nothing missing. `load()`
    /// (pull to refresh) always asks.
    func appeared() async {
        guard !freshness.isFresh(at: now()) else { return }
        await load()
    }

    func load() async {
        loading = true
        defer { loading = false }
        error = nil
        // The Workspace page lists what was *made* there, not every model the
        // connections offer (report from 1.14: the browser showed one, the app all).
        models = await keep(models) { try await self.client.workspaceModels() }
        knowledge = await keep(knowledge) { try await self.client.knowledgeBases() }
        prompts = await keep(prompts) { try await self.client.prompts() }
        tools = await keep(tools) { try await self.client.tools() }
        functions = await keep(functions) { try await self.client.functions() }
        loaded = true
        if error == nil { freshness.answered(at: now()) }
    }

    /// Runs one section's fetch, keeping what is already on screen if it fails and
    /// recording the first reason. Five bare `try?`s used to turn a dropped
    /// connection into five sections all reading "Vazio (0)" — the screen claimed
    /// the server had nothing rather than admitting it never asked successfully.
    private func keep<T>(_ current: [T], _ fetch: () async throws -> [T]) async -> [T] {
        do { return try await fetch() }
        catch is CancellationError { return current }
        catch {
            if self.error == nil {
                self.error = OWFailure.msg(error)
            }
            return current
        }
    }
}

/// What a Workspace row opens.
enum WorkspaceRoute: Hashable {
    case knowledge(OWNamedItem)
    case prompt(OWNamedItem)
    case tool(OWNamedItem)
    case function(OWNamedItem)
}

/// Workspace: Models, Knowledge, Prompts, Tools, Functions — each row does
/// something (UX review, 2026-12-08: the whole tab was read-only). A chat model
/// opens a new chat with it; a knowledge base lists its documents and can start
/// a chat over them; a prompt shows its text and fills the composer; a tool can
/// start a chat with it armed. Editing stays on the web.
struct WorkspaceView: View {
    let app: AppState
    @Environment(\.theme) private var theme
    @StateObject private var store: WorkspaceStore
    @State private var query = ""

    init(app: AppState) {
        self.app = app
        _store = StateObject(wrappedValue: WorkspaceStore(client: app.client))
    }

    struct Row: Identifiable {
        let id: String
        let name: String
        let sub: String?
        var action: Action = .none
        enum Action { case none, chat(String), open(WorkspaceRoute) }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                ThemeCanvas()
                List {
                    // One section per kind of model: a Gemini or OpenAI key lists
                    // speech, image, video and embedding models next to the chat
                    // ones, and a single "Modelos" section mixed them all.
                    if modelKinds.isEmpty { sec(L("Modelos"), "cpu", []) }
                    ForEach(modelKinds, id: \.self) { kind in
                        sec(kind == .chat ? L("Modelos") : kind.title,
                            kind == .chat ? "cpu" : kind.symbol,
                            store.models.filter { $0.kind == kind }.map {
                                Row(id: $0.id, name: $0.shortName, sub: $0.ownedBy,
                                    action: kind == .chat ? .chat($0.id) : .none)
                            })
                    }
                    sec(L("Conhecimento"), "books.vertical", store.knowledge.map {
                        Row(id: $0.id, name: $0.name, sub: $0.description, action: .open(.knowledge($0))) })
                    sec(L("Prompts"), "text.quote", store.prompts.map {
                        Row(id: $0.id, name: $0.name, sub: $0.description ?? $0.content, action: .open(.prompt($0))) })
                    sec(L("Ferramentas"), "wrench.and.screwdriver", store.tools.map {
                        Row(id: $0.id, name: $0.name, sub: $0.description, action: .open(.tool($0))) })
                    sec(L("Funções"), "function", store.functions.map {
                        Row(id: $0.id, name: $0.name, sub: $0.description, action: .open(.function($0))) })
                }
                #if os(iOS)
                .listStyle(.insetGrouped)
                #else
                .listStyle(.inset)
                #endif
                .scrollContentBackground(.hidden)
                .readableColumn()
            }
            .errorBanner(store.error) { store.error = nil }
            .navigationTitle("Workspace")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: Text("Buscar no Workspace"))
            .navigationDestination(for: WorkspaceRoute.self) { route in
                WorkspaceDetail(app: app, route: route)
            }
            .task { await store.appeared() }
            .refreshable { await store.load() }
        }
        .tint(theme.accent)
    }

    @ViewBuilder
    private var modelKinds: [OWModelKind] {
        OWModelKind.allCases.filter { k in store.models.contains { $0.kind == k } }
    }

    private func matches(_ r: Row) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return true }
        return r.name.localizedCaseInsensitiveContains(q) || (r.sub ?? "").localizedCaseInsensitiveContains(q)
    }

    @ViewBuilder
    private func sec(_ title: String, _ icon: String, _ all: [Row]) -> some View {
        let rows = all.filter(matches)
        let waiting = !store.loaded
        if waiting || query.isEmpty || !rows.isEmpty {
            Section {
                if waiting {
                    // Placeholders while the first answer is on its way: "Vazio (0)"
                    // here claimed the server had nothing.
                    ForEach(0..<2, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: "Nome do item").font(.ody(.subheadline))
                            Text(verbatim: "Uma descrição curta do item").font(.ody(size: 10))
                        }
                        .redacted(reason: .placeholder)
                        .listRowBackground(theme.panel.opacity(0.35))
                    }
                    .accessibilityHidden(true)
                } else if rows.isEmpty {
                    Text("Vazio")
                        .font(.ody(size: 11)).foregroundStyle(theme.secondaryText)
                        .listRowBackground(theme.panel.opacity(0.35))
                } else {
                    ForEach(rows) { r in row(r).listRowBackground(theme.panel.opacity(0.35)) }
                }
            } header: {
                // `title` arrives already translated. Interpolated into a
                // LocalizedStringKey it was looked up as nothing and drawn as the
                // Portuguese literal it was written as, in every language.
                Label {
                    Text(verbatim: waiting ? title : L("%@ (%@)", title, String(rows.count)))
                } icon: {
                    Image(systemName: icon).accessibilityHidden(true)
                }
                .font(.ody(.caption)).foregroundStyle(theme.secondaryText)
            }
        }
    }

    @ViewBuilder
    private func row(_ r: Row) -> some View {
        let label = VStack(alignment: .leading, spacing: 2) {
            Text(r.name).font(.ody(.subheadline)).foregroundStyle(theme.fg)
            if let s = r.sub, !s.isEmpty {
                Text(s).font(.ody(size: 11))
                    .foregroundStyle(theme.secondaryText).lineLimit(2)
            }
        }
        switch r.action {
        case .none:
            label
        case .chat(let model):
            Button {
                app.chatRequest = ChatRequest(model: model)
            } label: {
                HStack {
                    label
                    Spacer()
                    Image(systemName: "bubble.left.and.bubble.right")
                        .foregroundStyle(theme.accent).accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("Abre uma conversa nova com este modelo"))
            .accessibilityIdentifier("workspace.model.\(r.id)")
        case .open(let route):
            NavigationLink(value: route) { label }
                .accessibilityIdentifier("workspace.item.\(r.id)")
        }
    }
}

/// One knowledge base, prompt, tool or function.
struct WorkspaceDetail: View {
    let app: AppState
    let route: WorkspaceRoute
    @Environment(\.theme) private var theme
    @State private var files: [OWKnowledgeFile] = []
    @State private var filesLoaded = false
    @State private var filesError: String?

    private var item: OWNamedItem {
        switch route {
        case .knowledge(let i), .prompt(let i), .tool(let i), .function(let i): return i
        }
    }

    var body: some View {
        ZStack {
            ThemeCanvas()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let d = item.description, !d.isEmpty, d != item.content {
                        Text(d).font(.ody(.body)).foregroundStyle(theme.secondaryText)
                    }
                    content
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .readableColumn()
            }
        }
        .navigationTitle(Text(verbatim: item.name))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: item.id) {
            guard case .knowledge(let kb) = route, !filesLoaded else { return }
            do { files = try await app.client.knowledgeFiles(kb.id) }
            catch is CancellationError { return }
            catch { filesError = OWFailure.msg(error) }
            filesLoaded = true
        }
    }

    @ViewBuilder private var content: some View {
        switch route {
        case .knowledge(let kb):
            primary("Conversar com esta base", "bubble.left.and.text.bubble.right", id: "workspace.useKnowledge") {
                app.chatRequest = ChatRequest(knowledge: kb)
            }
            Text("DOCUMENTOS").font(.ody(size: 10)).foregroundStyle(theme.secondaryText)
            if !filesLoaded {
                ProgressView().tint(theme.accent).frame(maxWidth: .infinity)
            } else if let e = filesError {
                Text(e).font(.ody(.subheadline)).foregroundStyle(theme.secondaryText)
            } else if files.isEmpty {
                Text("Nenhum documento nesta base.").font(.ody(.subheadline)).foregroundStyle(theme.secondaryText)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(files) { f in
                        HStack(spacing: 10) {
                            Image(systemName: "doc.text").foregroundStyle(theme.accent).accessibilityHidden(true)
                            Text(verbatim: f.name).font(.ody(.subheadline)).foregroundStyle(theme.fg).lineLimit(2)
                            Spacer()
                            if let size = f.size {
                                Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                                    .font(.ody(size: 11)).foregroundStyle(theme.secondaryText)
                            }
                        }
                        .padding(.vertical, 10).padding(.horizontal, 12)
                        .accessibilityElement(children: .combine)
                        if f.id != files.last?.id { Divider().overlay(theme.border) }
                    }
                }
                .background(theme.panel, in: RoundedRectangle(cornerRadius: Radius.control))
                .overlay(RoundedRectangle(cornerRadius: Radius.control).stroke(theme.border, lineWidth: 1))
            }
        case .prompt(let p):
            if let text = p.content, !text.isEmpty {
                primary("Usar no chat", "text.bubble", id: "workspace.usePrompt") {
                    app.chatRequest = ChatRequest(prompt: text)
                }
                Text(verbatim: text)
                    .font(.ody(.body)).foregroundStyle(theme.fg)
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.panel, in: RoundedRectangle(cornerRadius: Radius.control))
                    .overlay(RoundedRectangle(cornerRadius: Radius.control).stroke(theme.border, lineWidth: 1))
            }
            if p.id.hasPrefix("/") {
                Text(L("Atalho no chat: %@", p.id)).font(.ody(.subheadline)).foregroundStyle(theme.secondaryText)
            }
        case .tool(let t):
            primary("Usar numa conversa nova", "wrench.and.screwdriver", id: "workspace.useTool") {
                app.chatRequest = ChatRequest(toolIDs: [t.id])
            }
            Text("A ferramenta fica ligada só nessa conversa; o modelo decide quando chamá-la.")
                .font(.ody(.subheadline)).foregroundStyle(theme.secondaryText)
        case .function(let f):
            if let kind = f.type {
                Text(L("Tipo: %@", functionKind(kind))).font(.ody(.subheadline)).foregroundStyle(theme.fg)
            }
            Text("Funções são configuradas pelo administrador no navegador e agem sozinhas nas conversas.")
                .font(.ody(.subheadline)).foregroundStyle(theme.secondaryText)
        }
    }

    private func functionKind(_ t: String) -> String {
        switch t {
        case "filter": return L("Filtro")
        case "action": return L("Ação")
        case "pipe":   return L("Modelo")
        default:       return t
        }
    }

    private func primary(_ title: LocalizedStringKey, _ icon: String, id: String,
                         _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.ody(.headline))
                .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.plain)
        .primaryFill(theme, enabled: true)
        .accessibilityIdentifier(id)
    }
}
