import Foundation
import Combine
#if os(iOS)
import UIKit
import AVFoundation
#endif
import OpenWebUIKit

/// Hands-free voice conversation: **listen → think → speak → listen**, looping
/// until stopped. It glues together the existing STT (`VoiceInputManager`) and
/// TTS (`SpeechManager`) engines with a streamed LLM reply.
///
/// This is the seed of app #2 (the voice-first companion); it lives in the app
/// layer because it depends on Speech/AVFoundation, while the model talk stays in
/// `OpenWebUIKit`.
@MainActor
final class VoiceConversation: ObservableObject {
    /// `.finishing` is the handoff between one turn and the next: the reply is
    /// over and the microphone is not open yet. It exists because several things
    /// can announce the end of a turn at the same instant (the TTS finish
    /// callback, a barge-in, a TTS failure, `ask()`'s own tail) and two of them
    /// arriving used to queue two `listen()` calls.
    enum Phase: Equatable { case idle, listening, thinking, speaking, finishing }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var active = false
    @Published var turns: [Turn] = []
    @Published var liveText = ""        // partial user transcription while listening
    @Published var reply = ""           // streaming assistant reply
    /// A web search the model asked for is running (`.thinking` either side).
    @Published private(set) var searching = false
    @Published var error: String?
    @Published var model: String?
    /// Per-conversation server TTS voice ("" = global default). Persisted per chat.
    @Published var ttsVoice: String = ""

    struct Turn: Identifiable, Equatable {
        var id: String = UUID().uuidString; let role: String; var text: String; var at = Date()
        /// Pages the reply was written from, when the model searched the web.
        var sources: [OWWebSource] = []
    }

    /// The model may search the web mid-conversation (Ajustes › Voz). On by
    /// default: the server only runs tools for its own browser tab, so without
    /// this a question about today got a search command read out as the answer.
    static let webSearchKey = "voice.webSearch.enabled"
    /// Workspace tools armed in the Voz tab, remembered per server and account
    /// (`toolsScope`): a call is started hands-free and nobody re-picks tools
    /// each time, but a pick made on one server must not follow the person to
    /// another, nor to another account on the same one.
    static let toolsKey = "voice.toolIDs.byAccount"

    /// The workspace tools this account may use (`/api/v1/tools/`), read each
    /// time the screen opens. Empty: no menu.
    @Published private(set) var availableTools: [OWNamedItem] = []
    /// What is armed for this call (report on 1.16 (30): in a call the model
    /// could only talk, the tools the chat offers were out of reach). In the
    /// Voz tab it is the remembered pick; in a call opened from a chat it is
    /// that chat's, and nothing is remembered.
    @Published private(set) var toolIDs: Set<String> = []
    /// False for a call opened from a chat (its tools are the chat's) — a pick
    /// there must not rewrite the Voz tab's.
    private var remembersTools = true
    private var toolsLoad: Task<Void, Never>?
    /// False for a call opened from a temporary chat: that chat is never saved,
    /// and the call must not save it either — `persist()` created a server chat
    /// with the whole temporary history in it.
    private(set) var savesToServer = true

    let models: [OWModel]
    private let client: OpenWebUIClient
    private let completions: ChatCompletionsClient
    /// Whether the server has web search on — asked per turn, since the signed-in
    /// config can arrive after the screen opened.
    private let serverSearches: () -> Bool
    /// 1.13 — the same two answers the chat asks `AppState` for: send the user's
    /// Memory with each turn, and let the model read their Notes. Per turn, for
    /// the same reason as `serverSearches`.
    private let sendsMemory: () -> Bool
    /// Takes the turn's tool ids: notes are not offered next to them.
    private let offersNotes: ([String]) -> Bool
    /// The server drops `tool_ids` with plugins off (`OWServerConfig`); asked
    /// per turn, since the signed-in config can arrive after the screen opened.
    private let pluginsAvailable: () -> Bool
    /// Server and account the remembered pick belongs to.
    private let toolsScope: () -> String
    private let voice = VoiceInputManager()
    private let tts = SpeechManager.shared
    private let bargeMonitor = BargeInMonitor()
    private var persistTask: Task<Void, Never>?

    /// Server chat this voice session is being saved to (created on first reply).
    private var chatID: String?

    private var cancellables = Set<AnyCancellable>()
    private var silenceTimer: Timer?
    private var lastPartial = ""
    private var lastChange = Date()
    // Energy-based endpointing (for engines with no live transcript). The gates
    // follow the room's own level — a fixed number (it was 0.04) is never
    // crossed on a device whose mic reads a voice at 0.006–0.023.
    private var endpointer = EnergyEndpointer()
    private var sttIsNative: Bool { STTEngine.current.hasLivePartials }
    private var streamTask: Task<Void, Never>?
    private var speakingTurnID = ""
    /// False until this reply has queued its first chunk — see
    /// `SpokenText.openingCut`.
    private var openedThisTurn = false
    /// Reply text received but not yet handed to TTS. Complete sentences are cut
    /// off the front as they arrive, so speaking starts on the first one instead
    /// of after the whole generation.
    private var pendingSpeech = ""

    /// How long the transcription must stay unchanged before the turn is over
    /// (native engine). The energy endpointer gets its own wait from the same
    /// setting. Read at the start of every turn, so a change in Ajustes › Voz
    /// applies to the next one — `EndpointWait` has the numbers.
    private var turnWait = EndpointWait.automaticLive

    private var seeded = false
    #if DEBUG
    /// Set while a `-voiceSay` turn is the session (see `ScreenshotRoute`).
    private var scripted = false
    #endif

    init(client: OpenWebUIClient, completions: ChatCompletionsClient,
         models: [OWModel], defaultModel: String? = nil,
         serverSearches: @escaping () -> Bool = { true },
         sendsMemory: @escaping () -> Bool = { false },
         offersNotes: @escaping ([String]) -> Bool = { _ in false },
         pluginsAvailable: @escaping () -> Bool = { true },
         toolsScope: @escaping () -> String = { "" }) {
        self.client = client
        self.completions = completions
        self.serverSearches = serverSearches
        self.sendsMemory = sendsMemory
        self.offersNotes = offersNotes
        self.pluginsAvailable = pluginsAvailable
        self.toolsScope = toolsScope
        self.models = models
        // Same remembered pick the chat screen opens with — voice was its own
        // `models.first`, so it reset on every session too.
        self.model = OWModelChoice.resolve(remembered: defaultModel, available: models.map(\.id))
        voice.client = client   // enables the "server" STT engine
        voice.$partialText
            .receive(on: RunLoop.main)
            .sink { [weak self] t in self?.partialChanged(t) }
            .store(in: &cancellables)
        voice.$level
            .receive(on: RunLoop.main)
            .sink { [weak self] lvl in self?.levelChanged(lvl) }
            .store(in: &cancellables)
        voice.$error
            .receive(on: RunLoop.main)
            .sink { [weak self] e in if let e { self?.error = e } }
            .store(in: &cancellables)
        #if os(iOS)
        let nc = NotificationCenter.default
        nc.publisher(for: UIApplication.didEnterBackgroundNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.leftTheApp() }
            .store(in: &cancellables)
        nc.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] n in self?.audioInterrupted(n) }
            .store(in: &cancellables)
        nc.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] n in self?.routeChanged(n) }
            .store(in: &cancellables)
        #endif
    }

    #if os(iOS)
    // MARK: - Leaving the app, interruptions, headsets (report on build 28)

    /// The app has no background audio: once it leaves, iOS suspends it and the
    /// microphone goes with it. The call carried on regardless — "listening"
    /// with a dead recorder — and on the way back every turn failed with
    /// "Microfone indisponível", headset or not, until the call was ended and
    /// started again. Leaving now ends the call the way Encerrar does (the
    /// conversation is saved); Start brings back a fresh one.
    private func leftTheApp() {
        guard active else { return }
        DiagnosticsStore.shared.event("voice.stopped", ["why": "background", "phase": "\(phase)"])
        stop()
    }

    /// A phone call, Siri or an alarm takes the audio session: same ending.
    private func audioInterrupted(_ n: Notification) {
        guard active,
              let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
        DiagnosticsStore.shared.event("voice.stopped", ["why": "interruption", "phase": "\(phase)"])
        stop()
    }

    /// A headset taken off or put back mid-call. The recorder keeps the input
    /// it started on: earbuds out, the reply stayed in them while the mic moved
    /// to the phone, and putting them back did not bring it back. A turn being
    /// heard is restarted on the new route — one sentence to repeat, instead of
    /// a deaf call — and a reply being spoken gets its output and barge-in
    /// monitor set up again. Changes the app causes itself (category switches
    /// between listening and speaking) are not new or lost devices and pass.
    private func routeChanged(_ n: Notification) {
        guard active,
              let raw = n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
              reason == .newDeviceAvailable || reason == .oldDeviceUnavailable else { return }
        let route = AVAudioSession.sharedInstance().currentRoute
        DiagnosticsStore.shared.event("voice.routeChange", [
            "reason": reason == .newDeviceAvailable ? "new" : "gone",
            "in": route.inputs.first?.portType.rawValue ?? "none",
            "out": route.outputs.first?.portType.rawValue ?? "none",
            "phase": "\(phase)",
        ])
        switch phase {
        case .listening:
            silenceTimer?.invalidate(); silenceTimer = nil
            voice.cancel()
            phase = .finishing
            Task { await listen() }
        case .speaking:
            tts.applyProximityRoute()
            if Self.bargeInEnabled { bargeMonitor.stop(); armBargeIn() }
        case .idle, .thinking, .finishing:
            break
        }
    }
    #endif

    // MARK: - Session control

    func toggleSession() {
        if active { stop() } else { Task { await startSession() } }
    }

    /// Loads an existing server chat so voice continues it (one-time, used when
    /// opening the voice screen from a chat's voice button). Carries the chat's
    /// model and its saved per-conversation voice.
    func seedOnce(chatID: String?, messages: [OWMessage], model seedModel: String? = nil,
                  toolIDs seedTools: Set<String> = [], temporary: Bool = false) {
        guard !seeded else { return }
        seeded = true
        self.chatID = chatID
        // The call uses the chat's tools — none, if the chat had none — and
        // leaves the Voz tab's remembered pick alone.
        remembersTools = false
        toolIDs = seedTools
        savesToServer = !temporary
        // A reply saved before tool calls were handled can be nothing but the
        // call the model wrote out. Sent back as history it is an example the
        // model copies, so it is cut here — and a turn left empty dropped.
        turns = messages.compactMap { m in
            let text = m.role == .user ? m.content : OWToolCallText.stripped(m.content)
            guard !text.isEmpty else { return nil }
            return Turn(id: m.id,
                        role: m.role == .user ? "user" : "assistant",
                        text: text,
                        at: m.timestamp.map { Date(timeIntervalSince1970: $0) } ?? Date(),
                        sources: m.sources)
        }
        model = seedModel ?? messages.last(where: { $0.role == .assistant })?.model ?? model
        if let id = chatID { ttsVoice = UserDefaults.standard.string(forKey: Self.voiceKey(id)) ?? "" }
    }

    /// Sets this conversation's TTS voice (and remembers it for the chat).
    func setVoice(_ v: String) {
        ttsVoice = v
        if let id = chatID { UserDefaults.standard.set(v, forKey: Self.voiceKey(id)) }
    }

    private static func voiceKey(_ id: String) -> String { "voice.chat.\(id).ttsVoice" }

    /// Clears everything for a brand-new conversation (the Voz tab always starts fresh).
    func reset() {
        stop()
        turns = []; reply = ""; liveText = ""; error = nil
        chatID = nil; seeded = false; ttsVoice = ""
    }

    func startSession() async {
        guard !active else { return }
        active = true; error = nil; reply = ""
        // Play-AND-record only when barge-in will actually listen mid-reply.
        // Report from 1.14: with barge-in switched off the reply came out of the
        // earpiece-quiet "call" path — the session was still `.voiceChat`, whose
        // output is the quiet one when nothing runs echo cancellation, and a
        // paired headset was not used either. With no one listening there is
        // nothing to cancel, so the reply is played as plain speech: media
        // volume, loudspeaker, any paired headset.
        tts.duplexSession = Self.bargeInEnabled
        enableProximity()
        #if DEBUG
        if let said = ScreenshotRoute.voiceSay, !scripted {
            scripted = true
            turns.append(Turn(role: "user", text: said))
            ask(said)
            return
        }
        // A WAV instead of the microphone: through the endpointer and the
        // selected STT engine (`TestVoiceWAV`), then the same turn as a voice.
        if let wav = TestVoiceWAV.input, !scripted {
            scripted = true
            phase = .listening
            let heard = await TestVoiceWAV.hear(wav, voice: voice,
                                                silence: EndpointWait.stored().seconds(liveTranscript: false))
            guard active else { return }
            guard !heard.text.isEmpty else {
                error = "-testVoiceInputWav: nothing recognised in the file."
                stop(); return
            }
            phase = .thinking
            turns.append(Turn(role: "user", text: heard.text))
            ask(heard.text)
            return
        }
        #endif
        await listen()
    }

    func stop() {
        active = false
        // Save before tearing the turn down. Ending the session used to throw the
        // whole conversation away: `persist()` ran inside `streamTask`, so
        // cancelling it cancelled the save's very first request and nothing
        // reached the server — with a raw CancellationError shown as the reason.
        schedulePersist()
        streamTask?.cancel(); streamTask = nil
        silenceTimer?.invalidate(); silenceTimer = nil
        bargeMonitor.stop()
        tts.onSpeechFinished = nil
        tts.onSpeechFailed = nil
        tts.duplexSession = false
        tts.stop()
        voice.cancel()
        disableProximity()
        phase = .idle
        searching = false
        liveText = ""
        pendingSpeech = ""
    }

    // MARK: - Proximity (raise-to-ear → earpiece, else loudspeaker)

    private var proximityObserver: NSObjectProtocol?

    private func enableProximity() {
        #if os(iOS)
        UIDevice.current.isProximityMonitoringEnabled = true
        NotificationCenter.default
            .publisher(for: UIDevice.proximityStateDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.tts.applyProximityRoute()
            }
            .store(in: &cancellables)
        #endif
    }

    private func disableProximity() {
        #if os(iOS)
        // Os observers do Combine já serão cancelados automaticamente via cancellables
        UIDevice.current.isProximityMonitoringEnabled = false
        #endif
    }

    /// Tap the orb mid-turn: end listening early, or skip the spoken reply.
    func tapOrb() {
        switch phase {
        case .listening: endTurn(by: "tap")
        case .speaking:  bargeIn()
        case .thinking, .idle, .finishing: break
        }
    }

    // MARK: - Listen (STT)

    private func listen() async {
        // Every exit from here has to leave `.finishing` behind, this one
        // included: nothing else moves out of that phase, so staying in it would
        // park the loop exactly the way the missing guard in afterSpeaking() did.
        // Arriving inactive means stop() ran during the handoff, and `.idle` is
        // the phase it already left.
        guard active else { phase = .idle; return }
        #if DEBUG
        if scripted { stop(); return }
        #endif
        reply = ""; liveText = ""; lastPartial = ""
        let wait = EndpointWait.stored()
        turnWait = wait.seconds(liveTranscript: true)
        endpointer = EnergyEndpointer(silence: wait.seconds(liveTranscript: false))
        // Release a recorder left running by an interrupted turn — a no-op on the
        // normal path, since cancel() returns at once when nothing is recording.
        // Without it a single stuck engine made every later start() return false,
        // so neither the orb nor "Iniciar conversa" could revive the screen.
        voice.cancel()
        // Failing here ends the session properly instead of only flipping the
        // flags: `active = false; phase = .idle` left the duplex session, the
        // proximity sensor and the barge-in monitor exactly as they were.
        guard await voice.start() else { stop(); return }
        // `start()` is the one suspension point in this loop, and it is a long
        // one: the first turn waits on the microphone/speech permission sheet.
        // Tapping "Encerrar" inside that window ran a stop() whose `voice.cancel()`
        // did nothing — `isRecording` was still false — and then start() resumed,
        // opened the mic and returned true. This used to walk straight on to
        // `.listening`: recording, with `active == false`, the status reading
        // "Ouvindo…" beside a button offering "Iniciar conversa", and the silence
        // check advancing the turn 1.6 s later. Cancelling here is what actually
        // turns the microphone off, since by now it really is recording.
        guard active else { voice.cancel(); phase = .idle; return }
        phase = .listening           // the turn handoff is complete
        lastChange = Date()
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkSilence() }
        }
    }

    private func partialChanged(_ t: String) {
        guard phase == .listening else { return }
        liveText = t
        if t != lastPartial { lastPartial = t; lastChange = Date() }
    }

    private func levelChanged(_ lvl: Float) {
        guard phase == .listening else { return }
        endpointer.feed(lvl, at: ProcessInfo.processInfo.systemUptime)
    }

    private func checkSilence() {
        guard phase == .listening else { return }
        if sttIsNative {
            // Native has a live transcript — end on a pause after real words.
            guard !lastPartial.isEmpty else { return }
            if Date().timeIntervalSince(lastChange) > turnWait { endTurn(by: "silence") }
        } else {
            // Server/Whisper: no live transcript → end on a pause after hearing speech.
            if endpointer.shouldEnd(at: ProcessInfo.processInfo.systemUptime) { endTurn(by: "silence") }
        }
    }

    /// `by` is "silence" when the endpointer closed the turn and "tap" when the
    /// person did. The event carries what the endpointer saw, so a report from a
    /// device where hands-free mode "keeps listening" says whether speech was
    /// ever heard (`heard=0` with a `peak` is a gate set too high) — the earlier
    /// reports could only say that a tap had been needed.
    private func endTurn(by: String) {
        guard phase == .listening else { return }
        DiagnosticsStore.shared.event("vad.turn", [
            "by": by, "engine": STTEngine.current.rawValue,
            "heard": endpointer.heardSpeech ? "1" : "0",
            "floor": String(format: "%.4f", endpointer.floor ?? 0),
            "peak": String(format: "%.4f", endpointer.peak),
        ])
        silenceTimer?.invalidate(); silenceTimer = nil
        phase = .thinking          // freeze the silence watcher; stop() finalizes STT
        Task {
            let text = await voice.stop()
            guard active else { return }
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty && voice.lastTranscriptionFailed {
                // The engine could not hear (a model too big for the memory left,
                // a server that refused). Listening again had the person talking
                // into nothing — report on build 27, Whisper large-v3 on a 12 GB
                // phone. End the call with the reason on screen; the take is kept
                // for a retry (`PendingAudioStore`).
                DiagnosticsStore.shared.event("vad.turn.failed", ["engine": STTEngine.current.rawValue])
                stop(); return
            }
            guard !t.isEmpty else { await listen(); return }   // heard nothing → keep listening
            turns.append(Turn(role: "user", text: t))
            liveText = ""
            ask(t)
        }
    }

    // MARK: - Tools

    /// Reads the workspace tools again (each time the screen shows: a tool made
    /// or removed in the web counts from the next call). A turn that starts while
    /// this runs waits for it — the first turn left with nothing armed when it
    /// beat the list. A failure keeps the list there was; with none, no menu,
    /// and the call works as it did before tools could be picked.
    func refreshTools() async {
        if toolsLoad == nil {
            toolsLoad = Task { [weak self] in
                guard let self else { return }
                if let list = try? await self.client.tools() { self.adoptTools(list) }
                self.toolsLoad = nil
            }
        }
        await toolsLoad?.value
    }

    /// Keeps only what the server listed, so an id it dropped (another server,
    /// a tool deleted or unshared) cannot keep the 🔧 lit with nothing in the
    /// menu to untick.
    private func adoptTools(_ list: [OWNamedItem]) {
        availableTools = list
        let listed = Set(list.map(\.id))
        if remembersTools {
            toolIDs = Self.rememberedTools(scope: toolsScope()).intersection(listed)
            Self.remember(toolIDs, scope: toolsScope())
        } else {
            toolIDs.formIntersection(listed)
        }
    }

    func toggleTool(_ id: String) {
        if toolIDs.contains(id) { toolIDs.remove(id) } else { toolIDs.insert(id) }
        if remembersTools { Self.remember(toolIDs, scope: toolsScope()) }
    }

    /// What goes out with the next turn, and what lights the 🔧.
    var armedTools: [String] {
        pluginsAvailable() ? Self.sendableTools(picked: toolIDs, listed: availableTools) : []
    }

    static func rememberedTools(scope: String) -> Set<String> {
        let all = UserDefaults.standard.dictionary(forKey: toolsKey) as? [String: [String]] ?? [:]
        return Set(all[scope] ?? [])
    }

    static func remember(_ ids: Set<String>, scope: String) {
        var all = UserDefaults.standard.dictionary(forKey: toolsKey) as? [String: [String]] ?? [:]
        all[scope] = ids.isEmpty ? nil : ids.sorted()
        UserDefaults.standard.set(all, forKey: toolsKey)
    }

    static func forgetTools(scope: String) { remember([], scope: scope) }

    /// The armed tools the server listed for this account, in its order. A pick
    /// remembered from another server, or one this account lost, would be
    /// refused — and before the list arrives nothing is known, so nothing goes.
    nonisolated static func sendableTools(picked: Set<String>, listed: [OWNamedItem]) -> [String] {
        listed.map(\.id).filter(picked.contains)
    }

    struct TurnRequest {
        var options: OWStreamOptions
        var search: OWReplySearch
        var notes: Bool
    }

    /// What one turn of the call asks the server for. Workspace tools go as
    /// `tool_ids`, which the server resolves only for a request with no `tools`
    /// key of its own — so the app's search and notes are not declared next to
    /// them (`buildRequest`). A search the model writes out still runs.
    nonisolated static func turnRequest(webSearch: Bool, memory: Bool, toolIDs: [String],
                                        notesAllowed: ([String]) -> Bool) -> TurnRequest {
        TurnRequest(options: OWStreamOptions(toolIDs: toolIDs, memory: memory),
                    search: OWReplySearch(offer: webSearch && toolIDs.isEmpty, mayRun: webSearch),
                    notes: toolIDs.isEmpty && notesAllowed(toolIDs))
    }

    // MARK: - Think (LLM)

    private func ask(_ userText: String) {
        guard let model else { error = L("Nenhum modelo disponível."); phase = .idle; return }
        phase = .thinking
        reply = ""
        pendingSpeech = ""
        openedThisTurn = false
        var msgs = [OWChatMessageInput(role: "system", text: Self.systemPrompt)]
        for t in turns { msgs.append(OWChatMessageInput(role: t.role, text: t.text)) }
        let allowed = (UserDefaults.standard.object(forKey: Self.webSearchKey) as? Bool ?? true) && serverSearches()
        let replyTurn = Turn(role: "assistant", text: "")
        turns.append(replyTurn)
        speakingTurnID = replyTurn.id
        streamTask = Task { [weak self] in
            guard let self else { return }
            // A turn that beat the tool list waits for it, so what is armed goes.
            await self.toolsLoad?.value
            if Task.isCancelled { return }
            let request = Self.turnRequest(webSearch: allowed, memory: self.sendsMemory(),
                                           toolIDs: self.armedTools, notesAllowed: self.offersNotes)
            // Timed because the voice loop's wait is not obviously the TTS: with
            // sentence-by-sentence speech the model's own latency to the first
            // sentence is what is left, and there is no way to tell a slow model
            // from a slow synthesis without both marks.
            let t0 = Date()
            var firstDelta = true
            defer { self.searching = false }
            do {
                // Memory and notes work in a call as in the chat: the model that
                // knows the user's age and what they wrote down answers the
                // question instead of saying it has no information. The status
                // is not spoken — the reply simply takes a moment longer.
                for try await u in self.completions.streamReply(model: model, messages: msgs,
                                                                options: request.options,
                                                                search: request.search,
                                                                notes: request.notes) {
                    if Task.isCancelled { return }
                    switch u {
                    case .searching(let q):
                        VoiceLog.log("busca.web", q.joined(separator: " | "))
                        self.searching = true
                    case .sources(let list):
                        if let i = self.turns.lastIndex(where: { $0.id == replyTurn.id }) {
                            self.turns[i].sources = list
                        }
                    case .searchFailed(let why):
                        self.searching = false
                        self.error = why
                    case .textDelta(let d):
                        self.searching = false
                        if firstDelta {
                            firstDelta = false
                            VoiceLog.log("llm.1ºdelta", String(format: "%.0f ms", Date().timeIntervalSince(t0) * 1000))
                        }
                        self.reply += d
                        if let i = self.turns.lastIndex(where: { $0.id == replyTurn.id }) {
                            self.turns[i].text = self.reply
                        }
                        self.pendingSpeech += d
                        self.emitSentences()
                    case .error(let m): self.error = m
                    default: break
                    }
                }
                // Cancelling the consumer of an `AsyncThrowingStream` ends the
                // loop *normally* — the producer turns the cancellation into
                // `continuation.finish()` (see ChatViewModel, which documents
                // this), so `for try await` returns instead of throwing and the
                // `if Task.isCancelled` inside the loop never runs again because
                // no further element arrives. Without this check a barge-in
                // still flushed the half-written sentence and spoke it over the
                // user who had just interrupted.
                if Task.isCancelled { return }
                self.emitSentences(flush: true)
                self.schedulePersist()
                self.finalizeReply(replyTurn.id)
            } catch is CancellationError {
                // The user ended the session or cut in — not a failure to report.
            } catch {
                self.error = OWFailure.msg(error)
                // Same finalization as a clean end. Calling afterSpeaking()
                // directly here jumped straight back to listening while queued
                // sentences were still playing, so the assistant talked into the
                // open microphone of the next turn.
                self.finalizeReply(replyTurn.id)
            }
        }
    }

    /// Saves the conversation to Open WebUI so it shows up in "Conversas"
    /// Runs the save outside `streamTask`, so stopping the reply never cancels it.
    /// Chained onto the previous save so two turns can't race on the same chat —
    /// two concurrent first-turn saves would each create a chat.
    private func schedulePersist() {
        let previous = persistTask
        persistTask = Task { @MainActor [weak self] in
            await previous?.value
            await self?.persist()
        }
    }

    /// (creates the chat on the first reply, then updates it each turn).
    private func persist() async {
        guard savesToServer, let model else { return }
        let msgs: [OWMessage] = turns.compactMap { t in
            let txt = t.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !txt.isEmpty else { return nil }
            return OWMessage(id: t.id,
                             role: t.role == "user" ? .user : .assistant,
                             content: txt,
                             model: t.role == "user" ? nil : model,
                             timestamp: t.at.timeIntervalSince1970,
                             sources: t.sources)
        }
        guard msgs.count >= 2 else { return }
        let firstUser = turns.first { $0.role == "user" }?.text ?? L("Conversa de voz")
        let title = String(firstUser.prefix(50))
        do {
            if let id = chatID {
                // Merge-safe: appends only unseen turns, keeps web-side data.
                try await client.syncChat(id: id, localMessages: msgs, model: model)
            } else {
                let id = try await client.createChat(title: title, model: model, messages: msgs)
                chatID = id
                if !ttsVoice.isEmpty { UserDefaults.standard.set(ttsVoice, forKey: Self.voiceKey(id)) }
            }
        } catch {
            self.error = OWFailure.msg(error)
        }
    }

    // MARK: - Speak (TTS)

    /// Cuts every complete sentence off `pendingSpeech` and queues it. With
    /// `flush`, whatever is left goes too — the model's last sentence often has
    /// no trailing space to detect.
    ///
    /// The first chunk of a reply is cut by a looser rule
    /// (`SpokenText.openingCut`), for the reason spelled out there.
    private func emitSentences(flush: Bool = false) {
        guard active else { return }
        while let cut = openedThisTurn ? SpokenText.sentenceCut(in: pendingSpeech)
                                       : SpokenText.openingCut(in: pendingSpeech) {
            let sentence = String(pendingSpeech.prefix(cut))
            pendingSpeech.removeFirst(cut)
            queueSpeech(sentence)
        }
        if flush {
            let rest = pendingSpeech
            pendingSpeech = ""
            queueSpeech(rest)
        }
    }

    private func queueSpeech(_ sentence: String) {
        let t = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only a turn that is still thinking (the first sentence) or already
        // speaking may queue audio. Once the turn has been finalized — barge-in,
        // TTS failure, stream error — a late sentence from the still-live stream
        // would otherwise re-enter .speaking on top of a live recording,
        // swapping the audio-session category out from under the recorder.
        guard active, !t.isEmpty, phase == .thinking || phase == .speaking else { return }
        // Ask before committing: `enqueue` silently drops a sentence that is
        // pure markdown, and entering .speaking for one would leave the turn with
        // an empty queue that `closeQueue` could never finish.
        guard SpokenText.isSpeakable(t) else { return }
        VoiceLog.log("tts.frase", "\(openedThisTurn ? "" : "ABERTURA ")\(t.count) chars: \"\(t.prefix(50))\"")
        openedThisTurn = true
        // Nothing is handed to TTS until the audio session is actually ours: a
        // refusal ends the turn inside beginSpeaking, and enqueueing after that
        // would speak into the microphone the next turn has just opened.
        guard beginSpeaking(turn: speakingTurnID) else { return }
        tts.enqueue(t, id: speakingTurnID)
    }

    /// Hands the reply over: if audio is playing, let the queue drain and end the
    /// turn from the finish callback; otherwise end it now. Used by both the
    /// clean end of the stream and the error path, so a mid-reply failure cannot
    /// jump back to listening while sentences are still being spoken.
    private func finalizeReply(_ id: String) {
        if phase == .speaking { tts.closeQueue(id: id) }
        else { afterSpeaking() }   // nothing was ever spoken — empty or failed reply
    }

    /// Enters the speaking phase on the first sentence of a reply. False means
    /// the OS refused the audio session and the turn is already over — the
    /// caller must not queue anything.
    private func beginSpeaking(turn: String) -> Bool {
        guard phase != .speaking else { return true }
        // The recorder leaves the session in .record/.measurement — a mode that
        // disables system signal processing, i.e. the echo cancellation barge-in
        // depends on. Every engine used to claim the session on its way in, and
        // barge-in was armed on the line right after `toggle()` returned; the
        // queue arms it *before* the first sentence is handed over, so the
        // session has to be configured here.
        //
        // Claimed before the phase moves, so a refusal never shows a "Falando…"
        // that nothing will ever speak.
        guard tts.prepareDuplexSession() else {
            // No audio can play, so there is no finish callback coming: end the
            // turn here — exactly once, from `.thinking`, which afterSpeaking()
            // accepts — instead of arming barge-in over silence.
            if let why = tts.sessionFailure { error = why }
            afterSpeaking()
            return false
        }
        phase = .speaking
        tts.voiceOverride = ttsVoice.isEmpty ? nil : ttsVoice
        tts.onSpeechFinished = { [weak self] in self?.afterSpeaking() }
        // Recovers the loop when TTS produces no audio: without it the
        // conversation sits in .speaking forever, waiting for a finish callback
        // that cannot come. This used to watch `SpeechManager.neuralError`, which
        // has a second writer that is not a failure — the "no PocketTTS pack for
        // this language" branch sets it and then speaks anyway, natively. Reading
        // that as "TTS died" reopened the mic over the assistant's own voice, in
        // every one of the 36 languages without a pack.
        tts.onSpeechFailed = { [weak self] message in
            guard let self else { return }
            if let message { self.error = message }
            self.afterSpeaking()
        }
        armBargeIn()
        return true
    }

    static var bargeInEnabled: Bool {
        UserDefaults.standard.object(forKey: "voice.bargein.enabled") as? Bool ?? true
    }

    private func armBargeIn() {
        guard Self.bargeInEnabled else { recordSpeakingSession(barge: "off"); return }
        // Without working echo cancellation the monitor hears the assistant's own
        // voice through the speaker and cuts it off mid-sentence, every time. No
        // barge-in is far better than that, so a failed AEC simply doesn't arm.
        // The reason is now reported — it used to be written to a `lastFailure`
        // nothing read, so barge-in could be dead with its setting still on and
        // no way to find out. A model that is merely still loading says nothing,
        // because the next sentence will arm normally.
        let why = bargeMonitor.start(onSpeech: { [weak self] in self?.bargeIn() })
        if let message = why?.message { error = message }
        recordSpeakingSession(barge: why.map { String(describing: $0) } ?? "armed")
    }

    /// What the audio session looked like as a reply began to be spoken. Report
    /// from 1.12 (iPad Pro M4): the volume dropped sharply and the system showed
    /// a call, only with the server's voices — and a screen recording brought
    /// it back. Nothing in the bug report said which mode, route or volume the
    /// session was in, nor whether echo cancellation had been switched on, so
    /// the engines could not be told apart from a report.
    private func recordSpeakingSession(barge: String) {
        #if os(iOS)
        let s = AVAudioSession.sharedInstance()
        DiagnosticsStore.shared.event("voice.speak", [
            "tts": UserDefaults.standard.string(forKey: "voice.tts.engine") ?? "native",
            "stt": STTEngine.current.rawValue,
            "mode": s.mode.rawValue,
            "route": s.currentRoute.outputs.map(\.portType.rawValue).joined(separator: "+"),
            "vol": String(format: "%.2f", s.outputVolume),
            "barge": barge,
            "duplex": tts.duplexSession ? "1" : "0",
            "category": s.category.rawValue,
        ])
        #endif
    }

    /// User started talking over the reply → drop whatever it was doing and
    /// listen.
    private func bargeIn() {
        guard phase == .speaking else { return }
        VoiceLog.log("barge.corta", "reply=\(reply.count) chars — cancelando stream e fala")
        bargeMonitor.stop()
        // The reply is usually still streaming now that speech starts mid-stream:
        // stopping only the audio left the model writing into `reply`, which
        // listen() had just cleared — so the bubble lost its beginning and the
        // queue kept being fed sentences to speak after the interruption.
        streamTask?.cancel(); streamTask = nil
        // Cancelling alone isn't enough: the stream's tail still runs (see
        // ask()). Dropping the buffered fragment here means that even if
        // something else flushes it, there is nothing left to speak.
        pendingSpeech = ""
        tts.onSpeechFinished = nil   // transition ourselves (AVAudioPlayer.stop fires no callback)
        tts.onSpeechFailed = nil
        tts.stop()
        afterSpeaking()
    }

    /// Ends the current turn and opens the next one — exactly once.
    ///
    /// It neither read nor wrote `phase` before, and `listen()` only reached
    /// `.listening` after `await voice.start()`. Inside that window `bargeIn()`
    /// and the TTS error path still saw `.speaking` and could announce the end of
    /// the same turn a second time; the second `listen()` found the recorder
    /// already running, `voice.start()` returned false, and the session was torn
    /// down with the microphone still live. `.finishing`, set here before
    /// anything can await, is what stops the second call.
    ///
    /// `.thinking` ends a turn here too, and that is not interchangeable with
    /// "only `.speaking`": a reply with nothing speakable in it, or a stream that
    /// failed before the first token, is finalized straight from `.thinking`, and
    /// a speaking-only guard would park the loop in "Pensando…" forever.
    private func afterSpeaking() {
        switch phase {
        case .thinking, .speaking: break
        case .idle, .listening, .finishing: return
        }
        phase = .finishing
        bargeMonitor.stop()
        tts.onSpeechFinished = nil
        tts.onSpeechFailed = nil
        guard active else { phase = .idle; return }
        Task { await listen() }
    }

    /// The companion's instructions, written in the language the user is
    /// speaking: the pinned voice language, or the interface language when the
    /// engine is left to detect — the same resolution `VoiceInputManager` uses
    /// to choose a recognizer.
    ///
    /// This was a Portuguese literal, which told the model to answer in
    /// Portuguese no matter who was speaking or what the app was set to. It is
    /// the one string in the app that is not read by the user but sent to
    /// something with a language of its own, which is why it takes `L(_:in:)`
    /// and not `L(_:)`.
    static var systemPrompt: String {
        let spoken = SpeechLanguage.pinned() ?? LanguageManager.shared.current
        return L("Você é um companheiro de voz amigável, falando português do Brasil. Responda de forma curta e natural (1 a 3 frases), como numa conversa falada. Nada de listas, markdown ou emojis — apenas fala fluida.", in: spoken)
    }
}
