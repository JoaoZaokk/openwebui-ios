import SwiftUI
import OpenWebUIKit

struct VoiceSettingsView: View {
    @Environment(\.theme) private var theme
    @StateObject private var downloads = ModelDownloadManager.shared
    @ObservedObject private var speech = SpeechManager.shared
    // Observed so the neural row re-labels the moment the app language changes.
    @ObservedObject private var uiLanguage = LanguageManager.shared
    @ObservedObject private var neural = NeuralVoiceStore.shared
    /// Non-nil while the delete confirmation is up. Freeing ~550 MB is cheap to
    /// undo (re-download) but slow, so it asks first.
    @State private var pendingDelete: NeuralVoiceStore.Pack?
    /// A downloaded model waiting for "Apagar" to be confirmed. The trash used
    /// to delete at once, next to the ⚡: report on build 28, a tap meant for
    /// the bolt — on a row being redrawn by a running download — threw away a
    /// 3.1 GB Whisper.
    @State private var pendingModelDelete: VoiceModel?
    @State private var customURL = ""
    @State private var addingModel = false

    @AppStorage(STTEngine.key) private var sttEngine = STTEngine.native.rawValue
    @AppStorage("voice.stt.model") private var sttModelID = ""
    @AppStorage("voice.stt.onDeviceOnly") private var sttOnDeviceOnly = false
    @AppStorage(SpeechLanguage.key) private var sttLanguage = SpeechLanguage.followApp
    @AppStorage("voice.tts.engine") private var ttsEngine = "native"
    @AppStorage("voice.tts.pocketVoice") private var pocketVoice = "alba"
    @AppStorage("voice.tts.serverVoice") private var serverVoice = ""
    @AppStorage("voice.bargein.enabled") private var bargeEnabled = true
    @AppStorage("voice.bargein.sensitivity") private var bargeSensitivity = 0.5
    @AppStorage(VoiceConversation.webSearchKey) private var voiceWebSearch = true
    @AppStorage(EndpointWait.key) private var endpointWait = EndpointWait.automatic.rawValue
    /// Stored value of the language filter meaning "nothing picked yet". The
    /// filter used to open on "all", and "all" is 65 models laid end to end —
    /// the choice that shortens the list was buried under the list it shortens.
    /// Now the catalogue stays folded until the user opens the menu.
    private static let noLanguage = ""
    /// Remembered between visits (report from 1.14: it asked for English every
    /// time the screen opened).
    @AppStorage("voice.catalog.langFilter") private var langFilter = VoiceSettingsView.noLanguage
    /// Which size groups are open, keyed `engine|bucket`. Empty at launch: every
    /// group starts closed, so picking a language costs four rows, not forty.
    @State private var openBuckets: Set<String> = []

    private var lang: VoiceLang? { VoiceLang(rawValue: langFilter) }
    private var languageChosen: Bool { langFilter != Self.noLanguage }

    /// The catalogue opens on the app's language (UX review: it stayed hidden
    /// behind "Escolha um idioma"); a language with no tuned model gets the
    /// universal ones.
    static func defaultFilter(appLanguage code: String) -> String {
        let base = String(code.prefix { $0 != "-" && $0 != "_" }).lowercased()
        return (VoiceLang.allCases.first { $0.whisperCode == base } ?? .universal).rawValue
    }

    /// Open/closed state of one size group. Keyed by engine as well as bucket:
    /// "Up to 1 GB" under Whisper and under Parakeet are two different rows.
    private func bucketBinding(_ engine: STTModelEngine, _ bucket: VoiceModel.Bucket) -> Binding<Bool> {
        let key = "\(engine.rawValue)|\(bucket.rawValue)"
        return Binding(get: { openBuckets.contains(key) },
                       set: { open in
                           if open { openBuckets.insert(key) } else { openBuckets.remove(key) }
                       })
    }

    // The engine is *persisted* as a raw string — that is what the picker binds
    // to — but every question this screen asks about it is asked of the enum.
    private var stt: STTEngine { STTEngine(rawValue: sttEngine) ?? .native }

    var body: some View {
        List {
            Section {
                Picker("Reconhecimento (STT)", selection: $sttEngine) {
                    ForEach(STTEngine.allCases) { engine in
                        Text(verbatim: engine.label).tag(engine.rawValue)
                    }
                }
                if stt == .model { activeModelPicker }
                // Only the native engine has the choice: the Whisper engines are
                // on-device by construction, and the server one never is.
                if stt == .native {
                    Toggle("Processar só no aparelho", isOn: $sttOnDeviceOnly)
                }
                speechLanguagePicker
            } header: { Text("Voz → Texto") } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Nativo = transcrição ao vivo enquanto você fala. \"Modelo\" = Whisper offline no aparelho. \"Servidor\" = o Whisper do seu Open WebUI (envia o áudio e transcreve no fim).")
                    if sttLanguage == SpeechLanguage.followApp {
                        Text("A voz nativa e o reconhecimento nativo seguem o idioma do app (Ajustes › Idioma).")
                    } else {
                        Text("A voz nativa segue o idioma do app. O reconhecimento usa o idioma escolhido acima; detectar automaticamente erra mais em áudio curto ou com ruído, e o reconhecimento nativo do iOS não detecta nada — nele vale sempre o idioma do app.")
                    }
                    if stt == .native {
                        Text("Processar só no aparelho não envia áudio à Apple, mas o modelo offline erra mais palavras. Deixe desligado se a transcrição estiver ruim.")
                    }
                }
            }

            Section {
                Picker("Voz da IA (TTS)", selection: $ttsEngine) {
                    Text("Nativo iOS").tag("native")
                    // Names the pack that will actually be used, so picking
                    // "Neural" in a language with no pack isn't a surprise.
                    Text(verbatim: speech.neuralAvailableForCurrentLanguage
                         ? L("Neural (%@)", uiLanguage.current.endonym)
                         : L("Neural (indisponível)")).tag("neural")
                    Text("Servidor").tag("server")
                }
                if ttsEngine == "server" {
                    if !speech.serverVoices.isEmpty {
                        Picker("Voz", selection: $serverVoice) {
                            Text("Padrão do servidor").tag("")
                            ForEach(speech.serverVoices) { v in Text(v.name).tag(v.id) }
                        }
                    } else {
                        TextField("Voz (ex: alloy, nova, onyx)", text: $serverVoice)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    // No model field: `/audio/speech` overwrites whatever model the
                    // request names with the one in the server's admin audio
                    // settings, for every engine (routers/audio.py, 0.11.4), so a
                    // model typed here never reached anything.
                    Text("O modelo de voz é o das configurações de áudio do servidor (Painel de administração › Configurações › Áudio).")
                        .font(.ody(size: 11))
                        .foregroundStyle(theme.secondaryText)
                    Button {
                        speech.toggle(L("Olá! Esta é a voz do servidor."), id: SpeechManager.engineTestID)
                    } label: {
                        if speech.isPreparing(SpeechManager.engineTestID) {
                            HStack { ProgressView(); Text("Sintetizando…") }
                        } else {
                            Label("Testar voz", systemImage: "speaker.wave.2")
                        }
                    }
                }
                if ttsEngine == "neural" {
                    // The 26 voice names are identical in every pack, so the
                    // picker never has to change with the language.
                    Picker("Voz", selection: $pocketVoice) {
                        ForEach(PocketVoices.all, id: \.self) { Text($0).tag($0) }
                    }
                    .disabled(!speech.neuralAvailableForCurrentLanguage)
                    Button { speech.prepareNeural() } label: {
                        if speech.isPreparing("__prepare__") {
                            HStack { ProgressView(); Text("Baixando voz neural…") }
                        } else if speech.neuralReady {
                            Label("Voz neural pronta", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(theme.green)
                        } else {
                            Label("Baixar voz neural (~550 MB)", systemImage: "arrow.down.circle")
                        }
                    }
                    .disabled(speech.isPreparing("__prepare__") || speech.neuralReady
                              || !speech.neuralAvailableForCurrentLanguage)
                }
                // Two rows, because the manager has two things to say and they
                // are not the same thing. "No neural pack for this language —
                // using the native voice" is a notice on a path that goes on to
                // speak; it was sharing the failure row, so most UI languages
                // saw a red line saying the voice was broken when it was
                // working. A refused audio session is the failure.
                //
                // Both are shown for every engine, not just neural and server:
                // the session can be refused under the native voice too — the
                // default — and that message used to have nowhere to appear.
                // Switching engines clears whatever is left over (below).
                if let n = speech.neuralNotice {
                    Text(n).font(.footnote).foregroundStyle(theme.secondaryText)
                }
                if let e = speech.neuralError {
                    Text(e).font(.footnote).foregroundStyle(theme.danger)
                }
            } header: { Text("Texto → Voz") } footer: {
                Text("Neural = PocketTTS (CoreML/Neural Engine), bem mais natural que a voz nativa. Existe em português, inglês, espanhol, francês, alemão e italiano — segue o idioma do app e baixa ~550 MB por idioma na primeira vez. Roda no próprio aparelho.")
            }

            Section {
                Toggle("Interromper ao falar (barge-in)", isOn: $bargeEnabled)
                if bargeEnabled {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Sensibilidade").font(.ody(.subheadline))
                            Spacer()
                            Text(LocalizedStringKey(bargeSensitivity > 0.66 ? "Alta" : bargeSensitivity < 0.34 ? "Baixa" : "Média"))
                                .font(.ody(size: 11)).foregroundStyle(theme.secondaryText)
                        }
                        Slider(value: $bargeSensitivity, in: 0...1)
                    }
                }
                Toggle("Buscar na web", isOn: $voiceWebSearch)
            } header: { Text("Conversa por voz") } footer: {
                Text("Enquanto a IA fala, começar a falar corta a resposta e ele te ouve. Sensibilidade alta interrompe com pouca voz (mas pode disparar sozinho com o eco); baixa exige falar mais firme.")
            }

            Section {
                Picker("Espera do fim da fala", selection: $endpointWait) {
                    Text("Automático").tag(EndpointWait.automatic.rawValue)
                    Text(verbatim: "\(L("Alta")) · 1 s").tag(EndpointWait.high.rawValue)
                    Text(verbatim: "\(L("Média")) · 2 s").tag(EndpointWait.medium.rawValue)
                    Text(verbatim: "\(L("Baixa")) · 3 s").tag(EndpointWait.low.rawValue)
                }
                .accessibilityIdentifier("voice.endpointWait")
            } footer: {
                Text("Quanto silêncio encerra a sua vez de falar. Automático espera 1,6 s com o reconhecimento nativo e 2,3 s com Whisper ou servidor.")
            }

            Section("Filtrar catálogo por idioma") {
                // Menu (not segmented): 23 options (21 language buckets, "Todos",
                // and the empty opening state), text labels only — no flags.
                Picker("Idioma", selection: $langFilter) {
                    Text("Escolha um idioma").tag(VoiceSettingsView.noLanguage)
                    Text("Todos").tag("all")
                    ForEach(VoiceLang.allCases, id: \.rawValue) { l in
                        Text(l.label).tag(l.rawValue)
                    }
                }
                .pickerStyle(.menu)
            }

            neuralPacksSection

            customModelSection

            // Two engines, two headers: a Parakeet row under "Whisper" told the
            // user it was something it is not. The brand name needs no catalogue.
            modelSection(title: L("Modelos STT · Whisper"), task: .stt, engine: .whisper,
                         footer: L("O raio (⚡) baixa um arquivo extra que acelera o modelo no Neural Engine (Core ML). A primeira carga depois de ativar leva alguns minutos."),
                         selectedID: sttModelID) { id in sttModelID = id; sttEngine = STTEngine.model.rawValue }
            modelSection(title: "NVIDIA Parakeet", task: .stt, engine: .parakeet,
                         selectedID: sttModelID) { id in sttModelID = id; sttEngine = STTEngine.model.rawValue }

            if totalOnDisk > 0 {
                Section {
                    NavigationLink {
                        DownloadedModelsView()
                    } label: {
                        LabeledContent("Espaço usado",
                                       value: ByteCountFormatter.string(fromByteCount: totalOnDisk, countStyle: .file))
                    }
                }
            }
        }
        .navigationTitle("Voz e modelos")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(theme.bg)
        .tint(theme.accent)
        .onAppear {
            downloads.refresh(); neural.refresh()
            if langFilter == Self.noLanguage {
                langFilter = Self.defaultFilter(appLanguage: uiLanguage.current.rawValue)
            }
        }
        // Re-scan after a download finishes, so the new pack (and the freed or
        // claimed space) shows up without leaving the screen.
        .onChange(of: speech.neuralReady) { _, ready in if ready { neural.refresh() } }
        // A message belongs to the engine that produced it: leaving it up after
        // a switch has the new engine explaining itself with the old one's words.
        .onChange(of: ttsEngine) { _, _ in speech.clearVoiceMessages() }
        .confirmationDialog(
            Text("Apagar voz neural"),
            isPresented: Binding(get: { pendingDelete != nil },
                                 set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button(deleteButtonTitle, role: .destructive) {
                if let p = pendingDelete { neural.delete(p) }
                pendingDelete = nil
            }
            Button("Cancelar", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("Apagar libera o espaço; a voz é baixada de novo na próxima vez que você usar aquele idioma.")
        }
        .confirmationDialog(
            Text(verbatim: pendingModelDelete?.name ?? ""),
            isPresented: Binding(get: { pendingModelDelete != nil }, set: { if !$0 { pendingModelDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button(L("Apagar %@ (%@)", pendingModelDelete?.name ?? "",
                     pendingModelDelete.map { ByteCountFormatter.string(fromByteCount: $0.bytes + downloads.coreMLBytes($0), countStyle: .file) } ?? ""),
                   role: .destructive) {
                if let m = pendingModelDelete { downloads.delete(m) }
                pendingModelDelete = nil
            }
            Button("Cancelar", role: .cancel) { pendingModelDelete = nil }
        }
        .task(id: ttsEngine) { if ttsEngine == "server" { await speech.loadServerVoices() } }
        .alert("Erro no download", isPresented: Binding(get: { downloads.error != nil }, set: { if !$0 { downloads.error = nil } })) {
            Button("OK") { downloads.error = nil }
        } message: { Text(downloads.error ?? "") }
    }

    /// The language the mic listens in — deliberately not the app's language,
    /// which is the only thing the three engines followed before.
    ///
    /// Offered under every engine, the native one included, where "detect"
    /// degrades to the app language: dropping the row when the engine changes
    /// would leave an already-chosen "detect" selecting nothing, and the
    /// section's footer says so instead.
    private var speechLanguagePicker: some View {
        Picker("Idioma da fala", selection: $sttLanguage) {
            Text(verbatim: L("Seguir o app (%@)", uiLanguage.current.endonym))
                .tag(SpeechLanguage.followApp)
            Text("Detectar automaticamente").tag(SpeechLanguage.auto)
            // Endonyms, so someone hunting for their own language can find it
            // without first reading the one that is selected.
            ForEach(AppLanguage.allCases) { l in
                Text(verbatim: l.endonym).tag(l.rawValue)
            }
        }
    }

    /// The models already on the device, to switch between without hunting for
    /// them in the catalogue (report from 1.14: the active model was greyed out
    /// and the only way to change it was to filter by language and expand every
    /// group). A model that would not fit in memory is offered only while it is
    /// the one already selected — picking it would kill the app, not fail.
    @ViewBuilder
    private var activeModelPicker: some View {
        let ready = VoiceCatalog.all.filter { m in
            downloads.isInstalled(m) && !VoiceCatalog.unloadable.contains(m.id)
                && ((STTRunner.fits(m, coreMLBytes: downloads.coreMLBytes(m)) ?? true) || m.id == sttModelID)
        }
        if ready.isEmpty {
            LabeledContent("Modelo ativo", value: L("nenhum"))
        } else {
            Picker("Modelo ativo", selection: $sttModelID) {
                if !ready.contains(where: { $0.id == sttModelID }) {
                    Text("nenhum").tag(sttModelID)
                }
                ForEach(ready) { m in Text(m.name).tag(m.id) }
            }
        }
    }

    private func modelName(_ id: String) -> String? {
        VoiceCatalog.all.first { $0.id == id }?.name
    }

    /// Install a Whisper checkpoint the app doesn't ship, by URL.
    private var customModelSection: some View {
        Section {
            TextField("https://…/ggml-modelo.bin", text: $customURL)
                .font(.ody(size: 12))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.go)
                .onSubmit { addCustomModel() }
            Button { addCustomModel() } label: {
                if addingModel {
                    HStack { ProgressView(); Text("Verificando…") }
                } else {
                    Label("Baixar modelo", systemImage: "arrow.down.circle")
                }
            }
            .disabled(addingModel || customURL.trimmingCharacters(in: .whitespaces).isEmpty)
        } header: {
            Text("Modelo próprio")
        } footer: {
            Text("Aceita só link https de um modelo Whisper no formato ggml (.bin) — o mesmo do catálogo abaixo. Cole o link do arquivo; o link da página do Hugging Face é convertido sozinho.")
                .font(.ody(size: 11))
                .foregroundStyle(theme.secondaryText)
        }
    }

    private func addCustomModel() {
        let text = customURL
        guard !addingModel, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        addingModel = true
        Task {
            do {
                try await downloads.addCustomModel(from: text)
                customURL = ""
            } catch {
                downloads.error = OWFailure.msg(error)
            }
            addingModel = false
        }
    }

    /// Names what's being freed, so the destructive button isn't a bare "Delete".
    private var deleteButtonTitle: String {
        guard let p = pendingDelete else { return L("Apagar") }
        return L("Apagar %@ (%@)", NeuralVoiceStore.label(p.language),
                 ByteCountFormatter.string(fromByteCount: p.bytes, countStyle: .file))
    }

    /// Whisper models + the PocketTTS packs — everything this screen downloaded.
    private var totalOnDisk: Int64 {
        downloads.totalInstalledBytes() + neural.totalBytes
    }

    /// Downloaded neural voice packs, with what each costs and a way out.
    /// Only rendered once something is actually on disk, so the common case
    /// (never touched the neural engine) shows nothing.
    @ViewBuilder
    private var neuralPacksSection: some View {
        if !neural.packs.isEmpty {
            Section {
                ForEach(neural.packs) { pack in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: NeuralVoiceStore.label(pack.language))
                                .font(.ody(.subheadline)).foregroundStyle(theme.fg)
                            Text(verbatim: ByteCountFormatter.string(fromByteCount: pack.bytes, countStyle: .file))
                                .font(.ody(size: 10)).foregroundStyle(theme.secondaryText)
                        }
                        Spacer()
                        Button(role: .destructive) { pendingDelete = pack } label: {
                            Image(systemName: "trash").font(.ody(size: 16))
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(Text("Apagar voz neural"))
                    }
                    .listRowBackground(theme.bg)
                }
            } header: {
                Text("Vozes neurais baixadas")
            } footer: {
                Text("Apagar libera o espaço; a voz é baixada de novo na próxima vez que você usar aquele idioma.")
                    .font(.ody(size: 11))
                    .foregroundStyle(theme.secondaryText)
            }
        }
    }

    /// ⚡ = Core ML / Neural Engine acceleration for a Whisper model.
    @ViewBuilder
    private func coreMLControl(_ model: VoiceModel) -> some View {
        if let p = downloads.coreMLProgress(model) {
            HStack(spacing: 4) {
                Text("\(Int(p * 100))%").font(.ody(size: 9)).foregroundStyle(theme.secondaryText)
                Button { downloads.cancelCoreML(model) } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("Cancelar download"))
            }
        } else if downloads.hasCoreML(model) {
            Button { downloads.deleteCoreML(model) } label: {
                Image(systemName: "bolt.fill").font(.ody(size: 18)).foregroundStyle(theme.green)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text("Remover aceleração Core ML"))
        } else {
            // The encoder ADDS its weights to the model's RAM (whisper.cpp keeps
            // the ggml encoder too), so on a phone it is offered only when the
            // pair fits under the jetsam line right now.
            let zip = VoiceCatalog.coreMLZipBytes(forID: model.id)
            let fits = STTRunner.fits(model, coreMLBytes: zip) ?? true
            Button { downloads.downloadCoreML(model) } label: {
                Image(systemName: "bolt").font(.ody(size: 18)).foregroundStyle(fits ? theme.secondaryText : theme.secondaryText.opacity(0.35))
            }
            .buttonStyle(.borderless)
            .disabled(!fits)
            .accessibilityLabel(Text("Ativar aceleração Core ML"))
            .help(fits ? L("Baixa o encoder Core ML (%@). A primeira carga compila para o Neural Engine e pode levar minutos.", ByteCountFormatter.string(fromByteCount: zip, countStyle: .file))
                       : L("Este modelo não cabe na memória deste aparelho (precisa de %@, há %@ livres). Use um q5 ou o Parakeet.",
                           MemoryBudget.human(STTRunner.memoryRequired(for: model, coreMLBytes: zip)), MemoryBudget.human(MemoryBudget.availableBytes)))
        }
    }

    /// Nothing at all until a language is picked, then one closed row per size
    /// group. The catalogue is 65 speech-to-text models; drawn flat, as it was,
    /// the screen opened on a scroll no one reads to the end of.
    @ViewBuilder
    private func modelSection(title: String, task: VoiceTask, engine: STTModelEngine, footer: String? = nil, selectedID: String, select: @escaping (String) -> Void) -> some View {
        if languageChosen {
            let models = VoiceCatalog.filtered(task: task, lang: lang).filter { $0.engine == engine }
            if !models.isEmpty {
                Section {
                    ForEach(VoiceModel.Bucket.allCases, id: \.rawValue) { bucket in
                        let items = models.filter { $0.bucket == bucket }
                        if !items.isEmpty {
                            DisclosureGroup(isExpanded: bucketBinding(engine, bucket)) {
                                ForEach(items) { model in
                                    modelRow(model, selected: selectedID == model.id, select: select)
                                }
                            } label: {
                                HStack {
                                    Text(verbatim: bucket.label)
                                        .font(.ody(.subheadline)).foregroundStyle(theme.fg)
                                    Spacer()
                                    // How many are inside, so a closed group is
                                    // still worth a decision.
                                    Text(verbatim: "\(items.count)")
                                        .font(.ody(size: 11)).foregroundStyle(theme.secondaryText)
                                }
                            }
                            .listRowBackground(theme.bg)
                        }
                    }
                } header: {
                    Text(verbatim: title)
                } footer: {
                    if let footer { Text(verbatim: footer) }
                }
            }
        }
    }

    private func modelRow(_ model: VoiceModel, selected: Bool, select: @escaping (String) -> Void) -> some View {
        let fits = STTRunner.fits(model, coreMLBytes: downloads.coreMLBytes(model)) ?? true
        return HStack(spacing: 10) {
            Text(model.lang.label)
                .font(.ody(size: 9))
                .foregroundStyle(theme.secondaryText)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(theme.panel, in: Capsule())
            VStack(alignment: .leading, spacing: 2) {
                Text(model.name).font(.ody(.subheadline)).foregroundStyle(theme.fg)
                Text(model.humanSize).font(.ody(size: 10)).foregroundStyle(theme.secondaryText)
                if !fits {
                    // Selecting it would not fail, it would kill the app (jetsam,
                    // no error), so say so here instead.
                    Text("Não cabe na memória deste aparelho")
                        .font(.ody(size: 10)).foregroundStyle(theme.danger)
                }
            }
            Spacer()
            trailing(model, selected: selected, select: select)
        }
        .listRowBackground(theme.bg)
    }

    @ViewBuilder
    private func trailing(_ model: VoiceModel, selected: Bool, select: @escaping (String) -> Void) -> some View {
        if let p = downloads.progress[model.id] {
            HStack(spacing: 8) {
                Text("\(Int(p * 100))%").font(.ody(size: 10)).foregroundStyle(theme.secondaryText)
                Button { downloads.cancel(model) } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("Cancelar download"))
            }
        } else if downloads.isInstalled(model) {
            HStack(spacing: 16) {
                // Core ML (Neural Engine) acceleration — Whisper STT only.
                if downloads.coreMLAvailable(model) { coreMLControl(model) }
                // Select (use this model)
                Button { select(model.id) } label: {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.ody(size: 20))
                        .foregroundStyle(selected ? theme.green : theme.secondaryText)
                }
                .buttonStyle(.borderless)
                .disabled(!(STTRunner.fits(model, coreMLBytes: downloads.coreMLBytes(model)) ?? true) && !selected)
                .accessibilityLabel(Text("Selecionar modelo"))
                .accessibilityAddTraits(selected ? .isSelected : [])
                // Delete — asks first (see `pendingModelDelete`).
                Button(role: .destructive) { pendingModelDelete = model } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("Apagar modelo"))
            }
        } else {
            HStack(spacing: 16) {
                Button { downloads.download(model) } label: {
                    Image(systemName: "arrow.down.circle").font(.ody(size: 20)).foregroundStyle(theme.accent)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("Baixar modelo"))
                // A user-added model that failed or was cancelled still holds a
                // row; catalog entries can't be removed, so this is custom-only.
                if model.isCustom {
                    Button(role: .destructive) { downloads.delete(model) } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("Apagar modelo"))
                }
            }
        }
    }
}
