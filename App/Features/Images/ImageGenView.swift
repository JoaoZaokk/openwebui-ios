import SwiftUI
#if os(iOS)
import UIKit
#endif
import OpenWebUIKit

/// One past generation — enough to re-open the images (server URLs) later.
struct GenRecord: Codable, Identifiable {
    var id = UUID()
    var date = Date()
    var prompt: String
    var urls: [String]
}

@MainActor
final class ImageGenStore: ObservableObject {
    @Published var prompt = ""
    @Published var size = "1024x1024"
    @Published var steps = 20
    @Published var models: [OWNamedItem] = []
    @Published var selectedModel: String?
    @Published var generating = false
    @Published var images: [OWPlatformImage] = []
    /// Server URLs parallel to `images` — lets the viewer/history re-fetch.
    @Published var resultURLs: [String] = []
    @Published var error: String?

    /// Past generations, newest first (kept on-device, capped).
    @Published var history: [GenRecord] = GenRecord.load() {
        didSet { GenRecord.save(history) }
    }

    // AI prompt helper — an LLM rewrites the user's plain idea into a better
    // image prompt, so they don't "spend" a slow generation on a weak prompt.
    @Published var helperIdea = ""
    @Published var helperModel: String?
    @Published var helperResult = ""
    @Published var helping = false
    let llmModels: [OWModel]

    let sizes = ["512x512", "768x768", "1024x1024", "1024x1536", "1536x1024"]

    private let client: OpenWebUIClient
    private let completions: ChatCompletionsClient

    init(client: OpenWebUIClient, completions: ChatCompletionsClient, llmModels: [OWModel]) {
        self.client = client
        self.completions = completions
        self.llmModels = llmModels
        self.helperModel = llmModels.first?.id
    }

    func loadModels() async {
        do {
            models = try await client.imageModels()
            error = nil   // the tab's `.task` re-runs on every return; a stale failure must not outlive the failure
        } catch is CancellationError {
        } catch {
            self.error = OWFailure.msg(error)
        }
    }

    /// Ask the selected LLM (one-off, no saved chat) to turn the idea into a
    /// polished ComfyUI/SD prompt. Streams into `helperResult`.
    func improve() async {
        let idea = helperIdea.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !idea.isEmpty, let model = helperModel, !helping else { return }
        helping = true; helperResult = ""; error = nil
        defer { helping = false }
        let sys = """
        You are an expert text-to-image prompt engineer for ComfyUI / Stable Diffusion. \
        Turn the user's idea into ONE vivid, detailed English prompt: comma-separated \
        descriptors covering subject, style, lighting, composition and quality. \
        Output ONLY the prompt — no preamble, no quotes, no explanations.
        """
        let msgs = [OWChatMessageInput(role: "system", text: sys),
                    OWChatMessageInput(role: "user", text: idea)]
        do {
            for try await u in completions.stream(model: model, messages: msgs) {
                switch u {
                case .textDelta(let d): helperResult += d
                case .error(let m): self.error = m
                default: break
                }
            }
        } catch {
            self.error = OWFailure.msg(error)
        }
    }

    /// The prompt as it was before "Melhorar com IA" rewrote it — one tap back.
    @Published var promptBeforeImprove: String?

    /// One field, one button: the model rewrites the prompt in place. There were
    /// two fields — an idea for the assistant above, the real prompt below — and
    /// people typed in the first and found Gerar disabled (UX review, 2026-12-08).
    func improvePrompt() async {
        let idea = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !idea.isEmpty else { return }
        helperIdea = idea
        let before = prompt
        await improve()
        let t = helperResult.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty, error == nil { promptBeforeImprove = before; prompt = t }
    }

    func undoImprove() {
        if let p = promptBeforeImprove { prompt = p; promptBeforeImprove = nil }
    }

    /// Push the AI's prompt into the actual image-prompt field.
    func usePrompt() {
        let t = helperResult.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { prompt = t }
    }

    func generate() async {
        let p = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty, !generating else { return }
        generating = true; error = nil
        defer { generating = false }
        do {
            let urls = try await client.generateImages(
                OWImageRequest(prompt: p, size: size, model: selectedModel, steps: steps))
            var imgs: [OWPlatformImage] = []
            for u in urls {
                if let d = await client.imageData(path: u), let i = OWPlatformImage(data: d) { imgs.append(i) }
            }
            images = imgs
            resultURLs = urls
            if !urls.isEmpty {
                history.insert(GenRecord(prompt: p, urls: urls), at: 0)
                if history.count > 60 { history.removeLast(history.count - 60) }
            }
            if imgs.isEmpty { error = L("Imagem gerada, mas não foi possível carregá-la.") }
        } catch {
            self.error = OWFailure.msg(error)
        }
    }
}

extension GenRecord {
    private static let key = "imagegen.history"
    static func load() -> [GenRecord] {
        guard let d = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([GenRecord].self, from: d)) ?? []
    }
    static func save(_ records: [GenRecord]) {
        if let d = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(d, forKey: key)
        }
    }
}

/// Image generation (ComfyUI). Size is per-request; steps is best-effort
/// (the canonical steps live in the admin image config).
struct ImageGenView: View {
    let app: AppState
    @Environment(\.theme) private var theme
    @StateObject private var store: ImageGenStore
    @FocusState private var promptFocused: Bool
    @FocusState private var ideaFocused: Bool
    @State private var showHistory = false
    @State private var viewer: ViewerItem?
    struct ViewerItem: Identifiable { let id = UUID(); let url: String }
    private var editing: Bool { promptFocused || ideaFocused }

    init(app: AppState) {
        self.app = app
        _store = StateObject(wrappedValue: ImageGenStore(client: app.client,
                                                         completions: app.completions,
                                                         llmModels: app.chatModels))
    }

    var body: some View {
        NavigationStack {
            ZStack {
                ThemeCanvas()
                ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        promptField
                        controls
                        generateButton
                        results.id("results")
                    }
                    .padding(16)
                    .readableColumn()
                }
                // The new picture was born under the tab bar, below the fold.
                .onChange(of: store.images.count) { old, new in
                    if new > old { withAnimation { proxy.scrollTo("results", anchor: .top) } }
                }
                .scrollDismissesKeyboard(.interactively)
                }
                // Above the content, not inside it: inline, the reason scrolled
                // away with the results and a failed model load left an empty
                // picker with nothing to explain it.
                .errorBanner(store.error) { store.error = nil }
            }
            .navigationTitle("Imagem")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Generation history (images created on this device).
                ToolbarItem(placement: .topBarLeading) {
                    Button { showHistory = true } label: {
                        Image(systemName: "clock.arrow.circlepath").foregroundStyle(theme.accent)
                    }
                    .accessibilityLabel(Text("Histórico"))
                }
                // One "Concluído", in the bar while editing — the fields are
                // multi-line (Return = newline). A second one rode on the keyboard
                // at the same time, over the model picker (UX review, 2026-12-08).
                ToolbarItem(placement: .topBarTrailing) {
                    if editing {
                        Button("Concluído") { hideKeyboard() }
                            .font(.ody(.subheadline))
                            .foregroundStyle(theme.accent)
                    }
                }
            }
            .task {
                await store.loadModels()
                #if DEBUG
                if let p = ScreenshotRoute.value("image"), ScreenshotRoute.once("image") {
                    store.prompt = p
                    await store.generate()
                }
                #endif
            }
            .sheet(isPresented: $showHistory) {
                GenHistorySheet(store: store, client: app.client)
                    .environment(\.theme, theme)
            }
            .fullScreenCover(item: $viewer) { v in
                ImageViewerView(url: v.url, client: app.client)
            }
        }
        .tint(theme.accent)
    }

    private func hideKeyboard() {
        promptFocused = false
        ideaFocused = false
        #if os(iOS)
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }

    // The AI prompt helper: describe an idea → an LLM returns a polished prompt →
    // the ↑ button drops it into the real image-prompt field below.
    private var promptField: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("PROMPT").font(.ody(size: 10)).foregroundStyle(theme.secondaryText)
                Spacer()
                // The model that improves the prompt, where it is used.
                if !store.llmModels.isEmpty {
                    Menu {
                        ForEach(store.llmModels) { m in
                            Button { store.helperModel = m.id } label: {
                                if store.helperModel == m.id { Label(m.shortName, systemImage: "checkmark") }
                                else { Text(verbatim: m.shortName) }
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "wand.and.stars").font(.system(size: 10))
                            Text(store.llmModels.first { $0.id == store.helperModel }?.shortName ?? "Modelo")
                                .font(.ody(size: 11)).lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 8))
                        }
                        .foregroundStyle(theme.accent).frame(maxWidth: 160, alignment: .trailing)
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(Text("Modelo do assistente"))
                }
            }
            TextField("Descreva a imagem…", text: $store.prompt,
                      prompt: Text("Descreva a imagem…").foregroundColor(theme.secondaryText), axis: .vertical)
                .font(.ody(.body)).foregroundStyle(theme.fg)
                .focused($promptFocused).lineLimit(2...8)
                .padding(12)
                .background(theme.panel, in: RoundedRectangle(cornerRadius: Radius.control))
                .overlay(RoundedRectangle(cornerRadius: Radius.control).stroke(theme.border, lineWidth: 1))
                .accessibilityIdentifier("image.prompt")
            HStack(spacing: 10) {
                Button {
                    hideKeyboard()
                    Task { await store.improvePrompt() }
                } label: {
                    HStack(spacing: 6) {
                        if store.helping { ProgressView().controlSize(.small).tint(theme.accent) }
                        Text(LocalizedStringKey(store.helping ? "Pensando…" : "Melhorar com IA"))
                            .font(.ody(.subheadline))
                        Image(systemName: "sparkles").font(.system(size: 12))
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .foregroundStyle(theme.accent)
                    .overlay(RoundedRectangle(cornerRadius: Radius.control).stroke(theme.accent, lineWidth: 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(store.helping || store.prompt.trimmingCharacters(in: .whitespaces).isEmpty
                          || store.helperModel == nil)
                .accessibilityIdentifier("image.improve")
                if store.promptBeforeImprove != nil && !store.helping {
                    Button("Desfazer") { store.undoImprove() }
                        .font(.ody(.subheadline))
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("image.undoImprove")
                }
            }
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Tamanho").font(.ody(.subheadline)).foregroundStyle(theme.fg)
                Spacer()
                Menu {
                    ForEach(store.sizes, id: \.self) { s in
                        Button { store.size = s } label: {
                            if store.size == s { Label(s, systemImage: "checkmark") } else { Text(verbatim: s) }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(store.size).font(.ody(.subheadline))
                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 10))
                    }.foregroundStyle(theme.accent)
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Tamanho"))
            }
            Divider().overlay(theme.border)
            HStack {
                Text("Passos").font(.ody(.subheadline)).foregroundStyle(theme.fg)
                Spacer()
                Stepper("\(store.steps)", value: $store.steps, in: 1...60)
                    .font(.ody(.subheadline)).foregroundStyle(theme.fg)
                    .fixedSize()
                    .accessibilityLabel(Text("Passos"))
                    .accessibilityValue(Text(verbatim: "\(store.steps)"))
            }
            if !store.models.isEmpty {
                Divider().overlay(theme.border)
                HStack {
                    Text("Modelo").font(.ody(.subheadline)).foregroundStyle(theme.fg)
                    Spacer()
                    Menu {
                        Button { store.selectedModel = nil } label: {
                            if store.selectedModel == nil { Label("Padrão do servidor", systemImage: "checkmark") }
                            else { Text("Padrão do servidor") }
                        }
                        ForEach(store.models) { m in
                            Button { store.selectedModel = m.id } label: {
                                if store.selectedModel == m.id { Label(m.name, systemImage: "checkmark") }
                                else { Text(verbatim: m.name) }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(store.selectedModel.flatMap { id in store.models.first { $0.id == id }?.name } ?? L("Padrão"))
                                .font(.ody(size: 12)).lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 10))
                        }.foregroundStyle(theme.accent).frame(maxWidth: 160, alignment: .trailing)
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(Text("Modelo"))
                }
            }
        }
        .padding(14)
        .background(theme.panel.opacity(0.4), in: RoundedRectangle(cornerRadius: Radius.control))
        .overlay(RoundedRectangle(cornerRadius: Radius.control).stroke(theme.border, lineWidth: 1))
    }

    private var generateButton: some View {
        Button {
            promptFocused = false
            Task { await store.generate() }
        } label: {
            HStack {
                if store.generating { ProgressView().tint(theme.onAccent) }
                Text(LocalizedStringKey(store.generating ? "Gerando…" : "Gerar imagem"))
                    .font(.ody(.headline))
                Image(systemName: "sparkles")
            }
            .frame(maxWidth: .infinity).padding(.vertical, 14)
            .primaryFill(theme, enabled: !store.prompt.trimmingCharacters(in: .whitespaces).isEmpty || store.generating)
        }
        .disabled(store.generating || store.prompt.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    @ViewBuilder private var results: some View {
        ForEach(Array(store.images.enumerated()), id: \.offset) { i, img in
            VStack(spacing: 8) {
                // Tap to open the zoomable fullscreen viewer.
                Button {
                    if i < store.resultURLs.count { viewer = ViewerItem(url: store.resultURLs[i]) }
                } label: {
                    Image(platformImage: img).resizable().scaledToFit()
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: Radius.control))
                        .overlay(RoundedRectangle(cornerRadius: Radius.control).stroke(theme.hairline, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: store.prompt.isEmpty ? L("Imagem gerada") : store.prompt))
                .accessibilityIdentifier("image.result")
                HStack(spacing: 18) {
                    Button { owSaveImage(img) } label: {
                        Label("Salvar na galeria", systemImage: "square.and.arrow.down")
                    }
                    ShareLink(item: Image(platformImage: img),
                              preview: SharePreview(L("Imagem"), image: Image(platformImage: img))) {
                        Label("Compartilhar", systemImage: "square.and.arrow.up")
                    }
                    #if os(iOS)
                    Button { UIPasteboard.general.image = img } label: {
                        Label("Copiar", systemImage: "doc.on.doc")
                    }
                    #endif
                }
                .font(.ody(.subheadline)).foregroundStyle(theme.accent)
                .labelStyle(.titleAndIcon)
                .frame(minHeight: 44)
            }
            .padding(.top, 4)
        }
    }
}

/// Past generations (on-device): prompt, date, and tappable thumbnails.
struct GenHistorySheet: View {
    @ObservedObject var store: ImageGenStore
    let client: OpenWebUIClient
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var viewer: ImageGenView.ViewerItem?
    @State private var confirmingClear = false

    var body: some View {
        NavigationStack {
            ZStack {
                ThemeCanvas()
                if store.history.isEmpty {
                    Text("Nenhuma imagem gerada ainda.")
                        .font(.ody(.subheadline))
                        .foregroundStyle(theme.secondaryText)
                } else {
                    List {
                        ForEach(store.history) { rec in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(rec.prompt)
                                    .font(.ody(size: 12))
                                    .foregroundStyle(theme.fg).lineLimit(2)
                                Text(verbatim: OWDates.dayAndTime(rec.date))
                                    .font(.ody(size: 10))
                                    .foregroundStyle(theme.secondaryText)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        ForEach(Array(rec.urls.enumerated()), id: \.offset) { _, url in
                                            Button { viewer = ImageGenView.ViewerItem(url: url) } label: {
                                                AttachmentThumb(url: url, size: 84, client: client)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                            .listRowBackground(theme.panel)
                        }
                        .onDelete { store.history.remove(atOffsets: $0) }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("Histórico")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !store.history.isEmpty {
                        // Destructive, so red and asked first: it was a blue button
                        // that wiped the list at once (UX review, 2026-12-08).
                        Button("Limpar histórico", role: .destructive) { confirmingClear = true }
                            .font(.ody(size: 12))
                            .tint(.red)
                            .foregroundStyle(.red)
                            .confirmationDialog("Limpar o histórico de imagens deste aparelho?",
                                                isPresented: $confirmingClear, titleVisibility: .visible) {
                                Button("Limpar histórico", role: .destructive) { store.history.removeAll() }
                                Button("Cancelar", role: .cancel) {}
                            }
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("OK") { dismiss() } }
            }
            .fullScreenCover(item: $viewer) { v in ImageViewerView(url: v.url, client: client) }
        }
        .tint(theme.accent)
    }
}
