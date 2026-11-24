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

/// Read-only Workspace: Models, Knowledge, Prompts, Tools, Functions.
/// (Heavy admin config is intentionally out of scope.)
struct WorkspaceView: View {
    let app: AppState
    @Environment(\.theme) private var theme
    @StateObject private var store: WorkspaceStore

    init(app: AppState) {
        self.app = app
        _store = StateObject(wrappedValue: WorkspaceStore(client: app.client))
    }

    struct Row: Identifiable { let id = UUID(); let name: String; let sub: String? }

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
                            store.models.filter { $0.kind == kind }.map { Row(name: $0.shortName, sub: $0.ownedBy) })
                    }
                    sec(L("Conhecimento"), "books.vertical", store.knowledge.map { Row(name: $0.name, sub: $0.description) })
                    sec(L("Prompts"), "text.quote", store.prompts.map { Row(name: $0.name, sub: $0.description) })
                    sec(L("Tools"), "wrench.and.screwdriver", store.tools.map { Row(name: $0.name, sub: $0.description) })
                    sec(L("Functions"), "function", store.functions.map { Row(name: $0.name, sub: $0.description) })
                }
                #if os(iOS)
                .listStyle(.insetGrouped)
                #else
                .listStyle(.inset)
                #endif
                .scrollContentBackground(.hidden)
                .readableColumn()
                if store.loading && store.models.isEmpty { ProgressView().tint(theme.accent) }
            }
            .errorBanner(store.error) { store.error = nil }
            .navigationTitle("Workspace")
            .navigationBarTitleDisplayMode(.inline)
            .task { await store.appeared() }
            .refreshable { await store.load() }
        }
        .tint(theme.accent)
    }

    @ViewBuilder
    private var modelKinds: [OWModelKind] {
        OWModelKind.allCases.filter { k in store.models.contains { $0.kind == k } }
    }

    private func sec(_ title: String, _ icon: String, _ rows: [Row]) -> some View {
        Section {
            if rows.isEmpty {
                Text("Vazio")
                    .font(.ody(size: 11)).foregroundStyle(theme.secondaryText)
                    .listRowBackground(theme.panel.opacity(0.35))
            } else {
                ForEach(rows) { r in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r.name).font(.ody(.subheadline)).foregroundStyle(theme.fg)
                        if let s = r.sub, !s.isEmpty {
                            Text(s).font(.ody(size: 10))
                                .foregroundStyle(theme.secondaryText).lineLimit(2)
                        }
                    }
                    .listRowBackground(theme.panel.opacity(0.35))
                }
            }
        } header: {
            // `title` arrives already translated. Interpolated into a
            // LocalizedStringKey it was looked up as nothing and drawn as the
            // Portuguese literal it was written as, in every language.
            Label(L("%@ (%@)", title, String(rows.count)), systemImage: icon)
                .font(.ody(.caption)).foregroundStyle(theme.secondaryText)
        }
    }
}
