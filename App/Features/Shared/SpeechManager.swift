import AVFoundation
import SwiftUI
import FluidAudio
import OpenWebUIKit
#if os(iOS)
import UIKit
#endif

/// Text-to-speech with three engines, chosen in Settings:
/// - **native**: Apple `AVSpeechSynthesizer`, in the app's UI language
///   (instant, robotic).
/// - **neural**: FluidAudio **PocketTTS** (CoreML/ANE, much more natural), in
///   the pack matching the app's UI language — Portuguese, English, Spanish,
///   French, German or Italian. ~550 MB per language, downloaded on first use
///   and then synthesized on-device. Any other UI language has no pack upstream
///   and falls back to the native voice.
/// - **server**: the Open WebUI instance's own `/audio/speech`.
@MainActor
final class SpeechManager: NSObject, ObservableObject {
    static let shared = SpeechManager()

    @Published private(set) var speakingID: String?
    @Published private(set) var preparingID: String?   // neural: downloading/synthesizing
    @Published var neuralReady = false

    /// A real failure to produce audio — a refused audio session, a synthesis
    /// error, a player that would not start. Rendered as a failure.
    @Published private(set) var neuralError: String?

    /// Informational, and deliberately *not* on `neuralError`: upstream ships
    /// no neural pack for the current UI language, so the native voice speaks
    /// instead.
    ///
    /// That branch goes on to SPEAK — it is a success — and while it shared the
    /// failure channel the Settings screen painted it in the danger colour, in
    /// each of the 36 UI languages with no pack. Same screen, different meaning,
    /// so: different property.
    @Published private(set) var neuralNotice: String?

    /// Why `activateTTSSession()` was last refused.
    ///
    /// The refusal is published to `neuralError` for the Settings screen, but
    /// the callers need the same text too: each of them has to abandon its own
    /// utterance, and the voice loop has to put the reason on the voice screen.
    /// Reading it back off a published property with several writers would be a
    /// guess about who wrote last.
    private(set) var sessionFailure: String?
    /// Why a message's 🔊 produced no audio from the chosen engine — the one
    /// failure the *chat* shows.
    ///
    /// Everything else here reports to `neuralError`, which only the Settings
    /// screen reads. So in the chat a failed 🔊 looked like this: a spinner,
    /// then the speaker icon again, then nothing ("não deixa ouvir as
    /// mensagens", 27/09). The button path now also falls back to the device
    /// voice, so the message is heard either way and this says why it did not
    /// come in the voice that was picked.
    struct PlaybackFailure: Equatable {
        let messageID: String
        let text: String
        /// True when the device voice went on to read the message instead.
        let readByDevice: Bool

        /// The sentence the chat banner shows.
        var banner: String {
            readByDevice ? L("%@ — lido com a voz do aparelho.", text) : text
        }
    }
    @Published private(set) var playbackFailure: PlaybackFailure?
    func dismissPlaybackFailure() { playbackFailure = nil }

    /// One-shot hook fired when an utterance finishes (or is cancelled) playing.
    /// The hands-free voice loop uses it to advance to the next turn.
    var onSpeechFinished: (() -> Void)?

    /// Fired when this manager could not produce audio for what it was handed —
    /// the counterpart of `onSpeechFinished`, since a turn that never plays gets
    /// no finish callback and would otherwise hang the loop forever.
    ///
    /// The loop used to learn about that by watching the `@Published neuralError`
    /// string, which was not a failure channel at all: `speakNeural`'s "no
    /// PocketTTS pack for this language" branch wrote it and then spoke anyway,
    /// natively. The loop read that as "TTS died" and reopened the microphone on
    /// top of the assistant's own voice — in any of the 36 UI languages with no
    /// pack, i.e. most of them. That notice has its own property now
    /// (`neuralNotice`), and only the paths that genuinely produce no audio call
    /// this.
    ///
    /// The message is nil when there is nothing left to say about it: a reply
    /// that strips down to no speakable text never plays either but is not an
    /// error to put on screen, and a refused audio session has already published
    /// its own reason.
    ///
    /// It fires only where nothing is about to be spoken. That is not a
    /// formality: the hands-free loop installs the hook *before* handing text
    /// over, so it runs while the call that fired it is still on the stack —
    /// the turn ends and the microphone reopens under a speak path that has not
    /// returned yet. Every caller has to have given up first.
    ///
    /// Unlike `onSpeechFinished` this is not one-shot — nothing consumes it, so
    /// it stays installed for the whole turn. Like the finish hook it belongs to
    /// whoever set it; this class never clears either one.
    var onSpeechFailed: ((String?) -> Void)?

    /// Injected at launch — lets the "server" TTS engine reach Open WebUI.
    var client: OpenWebUIClient?
    /// Voices advertised by the server's TTS engine (loaded on demand).
    @Published var serverVoices: [OWVoice] = []
    /// Per-conversation server voice; when set, overrides the global Settings voice.
    var voiceOverride: String?
    /// When true (hands-free voice mode), TTS uses a play-AND-record session so the
    /// barge-in monitor can listen while the assistant speaks.
    var duplexSession = false

    // MARK: - Streaming queue
    //
    // A reply is spoken sentence by sentence as the model writes it, instead of
    // waiting for the whole thing: `toggle()` used to be called once the stream
    // had finished, so in hands-free mode the time to the first word was the
    // model's entire generation plus a full synthesis of the result — total
    // silence for both.

    private var chunks: [String] = []
    private var chunkID: String?
    /// True once the caller promises no further chunks, so the finish callback
    /// waits for the last one instead of firing between sentences.
    private var chunkClosed = false
    private var speakingChunk = false
    /// Reply whose queue was abandoned after a synthesis failure. Later
    /// sentences for it are dropped rather than retried: with a dead server
    /// every one of them would fail the same way, publishing one error per
    /// sentence for the rest of the reply.
    private var failedChunkID: String?

    /// Synthesis started for the sentence at the head of `chunks`, before its
    /// turn to play arrives.
    ///
    /// This holds the *task*, not the finished bytes, and that distinction is
    /// the whole design. Holding bytes meant a sentence whose turn came while
    /// its request was still in flight found nothing ready and started a
    /// second, duplicate synthesis — most likely on exactly the short sentences
    /// ("Sim.", "Claro.") that finish playing before a round trip completes.
    /// Holding the task lets that case await the one job already running.
    ///
    /// Carries the turn, the exact text and the engine, so a queue that moved
    /// on — or an engine switched mid-reply — cannot consume the wrong audio.
    private var pendingSynthesis: (id: String, text: String, engine: String, task: Task<Data, Error>)?

    /// True while a queued reply is being spoken — the voice loop uses it to arm
    /// barge-in the moment real audio starts, not before.
    var isSpeakingQueue: Bool { speakingChunk }

    /// Which engine `pendingSynthesis` was started against, so a mid-reply
    /// engine switch cannot hand PocketTTS audio to a server turn.
    private var engineName: String { UserDefaults.standard.string(forKey: "voice.tts.engine") ?? "native" }

    /// Appends one sentence to the current reply's queue. The first call for an
    /// id starts it; later calls extend it.
    func enqueue(_ text: String, id: String) {
        guard failedChunkID != id else { return }   // this reply's TTS already died
        let clean = SpokenText.strip(text)
        guard !clean.isEmpty else { return }
        if chunkID != id {
            stop()          // a new reply supersedes whatever was playing
            chunkID = id
            chunkClosed = false
        }
        chunks.append(clean)
        pump()
        // pump() bails out while a sentence is playing, so without this the
        // sentence that just arrived would not begin synthesizing until the
        // current one finished — exactly the gap prefetching removes.
        if let cur = chunkID { prefetchNext(id: cur) }
    }

    /// No more sentences are coming for `id`. Fires the finish callback now if
    /// everything queued has already been spoken.
    func closeQueue(id: String) {
        guard chunkID == id else { return }
        chunkClosed = true
        if !speakingChunk && chunks.isEmpty { finished() }
    }

    private func clearQueue() {
        chunks.removeAll()
        chunkID = nil
        chunkClosed = false
        speakingChunk = false
        failedChunkID = nil
        discardPrefetch()
    }

    /// Drops the speculative synthesis. Anything that invalidates the queue has
    /// to call this, or a later sentence could consume audio belonging to a turn
    /// that is already over.
    private func discardPrefetch() {
        pendingSynthesis?.task.cancel()
        pendingSynthesis = nil
    }

    /// One sentence failed to synthesize or play. Abandons the rest of that
    /// reply's queue and publishes the reason.
    ///
    /// Without it the failure paths would leave `speakingChunk` true forever:
    /// `pump()` is gated on it, so no later sentence would ever be dispatched,
    /// and `closeQueue()` — which only fires the finish callback when
    /// `!speakingChunk` — would become a permanent no-op. The turn could then
    /// never end on its own.
    private func chunkFailed(_ id: String, _ message: String?, fallback: String? = nil) {
        preparingID = nil
        if chunkID == id {
            chunks.removeAll()
            chunkID = nil
            chunkClosed = false
            speakingChunk = false
            failedChunkID = id
            discardPrefetch()
            fail(message)
            return
        }
        // Not a queued reply: a 🔊 the user tapped. Nothing is listening for
        // `onSpeechFailed` on this path — the voice loop only ever speaks
        // through the queue — so the failure goes to the chat, and the text
        // still gets read by the device voice when there is one to read with.
        if let message { neuralError = message }
        // Except the Settings "test voice" button: it exists to hear the engine
        // that was picked, and a device voice answering for it would pass the
        // test the engine just failed.
        let readByDevice = fallback != nil && id != Self.engineTestID
        playbackFailure = PlaybackFailure(messageID: id,
                                          text: message ?? sessionFailure ?? L("Não foi possível reproduzir o áudio."),
                                          readByDevice: readByDevice)
        if readByDevice, let fallback { speakNative(fallback, id: id) }
    }

    /// The utterance id of the Settings screen's "test voice" button.
    static let engineTestID = "__test__"

    /// Starts the next queued sentence, if nothing is playing.
    private func pump() {
        guard !speakingChunk, !chunks.isEmpty, let id = chunkID else { return }
        speakingChunk = true
        let next = chunks.removeFirst()
        let engine = engineName
        if let p = pendingSynthesis, p.id == id, p.text == next, p.engine == engine {
            // Already synthesized, or still in flight — either way, wait on the
            // job that is already running rather than starting a second one.
            pendingSynthesis = nil
            preparingID = id
            neuralError = nil
            speechGeneration &+= 1
            let generation = speechGeneration
            VoiceLog.log("tts.toca", "motor=\(engine) PREFETCH restam=\(chunks.count) \"\(next.prefix(40))\"")
            neuralTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let data = try await p.task.value
                    // The turn can end while this is awaited (barge-in, stop).
                    guard self.isCurrent(generation) else { return }
                    self.play(data, id: id, text: next)
                } catch is CancellationError {
                    if self.isCurrent(generation) { self.preparingID = nil }
                } catch {
                    guard self.isCurrent(generation) else { return }
                    self.chunkFailed(id, OWFailure.msg(error))
                }
            }
        } else {
            // Whatever was being prefetched is not what plays next.
            discardPrefetch()
            VoiceLog.log("tts.toca", "motor=\(engine) restam=\(chunks.count) \"\(next.prefix(40))\"")
            dispatchSpeak(next, id: id)
        }
        prefetchNext(id: id)
    }

    /// Starts synthesizing the sentence that will play next, while the current
    /// one is still playing.
    ///
    /// The sentence queue removed the wait for the *whole* reply but left a full
    /// synthesis of dead air at every sentence boundary — the next job only
    /// began once the previous sentence had finished playing. On the server
    /// engine that is one HTTP round trip per sentence; on the neural engine one
    /// PocketTTS pass per sentence. Both are perfectly hideable behind the
    /// sentence already playing.
    ///
    /// The sibling app prefetches only for network engines, on the grounds that
    /// a second neural synthesis would compete with the one being played. That
    /// does not hold here: this fork's neural path synthesizes a whole WAV and
    /// then hands it to `AVAudioPlayer`, so the Neural Engine is idle for the
    /// entire playback and the prefetch has it to itself.
    ///
    /// Native is excluded because it has nothing to prefetch: `AVSpeechUtterance`
    /// is synthesized by the system as it speaks, with no buffer to prepare.
    private func prefetchNext(id: String) {
        let engine = engineName
        guard pendingSynthesis == nil, let text = chunks.first else { return }
        // The neural pack is a ~550 MB load with no in-flight dedupe: prefetching
        // before the *playing* sentence has finished loading it would start a
        // second copy of exactly that load. Once the pack is in memory, every
        // later sentence prefetches normally.
        if engine == "neural" {
            guard let pack = Self.pocketPack(for: LanguageManager.shared.current),
                  pocket != nil, pocketLanguage == pack else { return }
        }
        guard let make = synthesizer(for: engine) else { return }
        let task = Task<Data, Error> { try await Self.timed(text, make) }
        pendingSynthesis = (id: id, text: text, engine: engine, task: task)
        VoiceLog.log("tts.prefetch", "iniciada \"\(text.prefix(40))\"")
    }

    /// Text → audio bytes for one of the two engines that produce a buffer, or
    /// nil when that engine has nothing to produce it with (no server client, no
    /// language pack).
    ///
    /// Everything the engine needs is resolved *here*, on the main actor, and
    /// captured: the returned closure cannot then fail for want of a pack or a
    /// client, and both callers get to decide what a missing one means — the
    /// server engine reports it, the neural one falls back to the native voice.
    private func synthesizer(for engine: String) -> ((String) async throws -> Data)? {
        switch engine {
        case "server":
            guard let client else { return nil }
            let voice = voiceOverride ?? serverVoice
            return { try await client.speech(text: $0, voice: voice) }
        case "neural":
            guard let pack = Self.pocketPack(for: LanguageManager.shared.current) else { return nil }
            let voice = neuralVoice
            return { [weak self] text in
                guard let self else { throw CancellationError() }
                let m = try await self.ensurePocket(pack)
                // The pack is only proven usable once it has loaded, so the flag
                // the Settings screen watches is set here rather than up front.
                self.neuralReady = true
                return try await m.synthesize(text: text, voice: voice)
            }
        default:
            return nil
        }
    }

    /// Runs a synthesizer and times it.
    ///
    /// Timed because "the voice is slow" is otherwise unfalsifiable: this number
    /// against the `p.duration` logged at playback says whether synthesis is
    /// slower than speech itself — the only case where a deeper prefetch would
    /// buy anything.
    private static func timed(_ clean: String,
                              _ make: @escaping (String) async throws -> Data) async throws -> Data {
        let t0 = Date()
        let data = try await make(clean)
        VoiceLog.log("tts.sintetizou", String(format: "%.0f ms — %d chars — %d KB",
                                              Date().timeIntervalSince(t0) * 1000,
                                              clean.count, data.count / 1024))
        return data
    }

    /// Routes already-stripped text to the configured engine.
    private func dispatchSpeak(_ clean: String, id: String) {
        if useServer { speakServer(clean, id: id) }
        else if useNeural { speakNeural(clean, id: id) }
        else { speakNative(clean, id: id) }
    }

    /// Common tail of both buffered engines: claim the session, hand the bytes
    /// to a player, start it.
    private func play(_ data: Data, id: String, text: String) {
        // The refusal has to abandon the chunk *before* a player exists. It used
        // to report the failure and then play anyway — and in the hands-free
        // loop the report is what reopens the microphone, so the assistant sang
        // straight into it.
        guard activateTTSSession() else { chunkFailed(id, sessionFailure); return }
        #if DEBUG
        TestVoiceWAV.save(data)
        #endif
        do {
            let p = try AVAudioPlayer(data: data)
            p.delegate = self
            player = p
            preparingID = nil
            speakingID = id
            VoiceLog.log("tts.áudio", String(format: "%.1f s", p.duration))
            p.play()
        } catch {
            // Report from 1.14: "OSStatus error -39" in the middle of long,
            // formatted replies, with a self-hosted speech server. -39 is
            // end-of-file: the server answered 200 with a body that is not a
            // whole audio file. What is in it is the one thing nobody could tell
            // from the report, so the first bytes go to the diagnostic log.
            let head = data.prefix(12).map { String(format: "%02x", $0) }.joined()
            DiagnosticsStore.shared.event("tts.badAudio", [
                "bytes": String(data.count), "head": head,
                "chars": String(text.count),
                "code": String((error as NSError).code),
                "engine": engineName,
            ])
            VoiceLog.log("tts.áudio.inválido", "\(data.count) bytes head=\(head) chars=\(text.count) — \(error)")
            // One unreadable sentence must not take the whole reply with it: the
            // queue used to be abandoned and the raw error shown. The device
            // voice reads that sentence and the next ones go back to the engine.
            if chunkID == id, !text.isEmpty {
                speakNative(text, id: id)
            } else {
                chunkFailed(id, L("Não foi possível reproduzir o áudio."), fallback: text)
            }
        }
    }

    /// Puts the audio session into the play-and-record configuration the
    /// barge-in monitor needs, before any audio exists.
    ///
    /// The voice loop calls it as it enters `.speaking`, so echo cancellation is
    /// set up ahead of the first spoken sentence rather than after the first
    /// synthesis. That ordering used to be implicit — every engine activated the
    /// session on its way in and barge-in was armed on the line right after
    /// `toggle()` returned — but the queue arms barge-in *before* handing the
    /// first sentence over, so the session has to be claimed by someone else.
    /// Returns false when the OS refused the session: the caller must then
    /// neither arm barge-in nor open a speaking turn, because nothing can play
    /// and no finish callback will ever arrive to close it.
    func prepareDuplexSession() -> Bool {
        let ok = activateTTSSession()
        #if os(iOS)
        let s = AVAudioSession.sharedInstance()
        VoiceLog.log("sessão", "ok=\(ok) categoria=\(s.category.rawValue) modo=\(s.mode.rawValue) duplex=\(duplexSession)")
        #endif
        return ok
    }

    /// Configures the session for playback, and says whether it worked.
    ///
    /// Failures used to be four `try?`s, so a session the OS refused produced
    /// silent no-audio and nothing else — while `VoiceInputManager` raises a
    /// localized error for the very same failure on the recording side. It is
    /// reported now, but *only* reported: it publishes the reason and hands the
    /// verdict back.
    ///
    /// Calling `fail(...)` from in here — which is what it did — fired
    /// `onSpeechFailed` from inside the synchronous body of every TTS entry
    /// point. In the hands-free loop that hook ends the turn and schedules the
    /// next `listen()`; control then returned into the speak path, which went on
    /// to `synth.speak(u)` regardless. The assistant spoke into a microphone
    /// that was already reopening. Every caller now checks the Bool *before*
    /// there is anything to speak.
    private func activateTTSSession() -> Bool {
        #if os(iOS)
        let s = AVAudioSession.sharedInstance()
        do {
            if duplexSession {
                try s.setCategory(.playAndRecord, mode: .voiceChat,
                                  options: [.duckOthers, .allowBluetoothHFP, .allowBluetoothA2DP])
                try s.setActive(true)
                applyProximityRoute()
            } else {
                try s.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
                try s.setActive(true)
            }
        } catch {
            let why = L("Áudio indisponível: %@", OWFailure.msg(error))
            sessionFailure = why
            neuralError = why
            return false
        }
        #endif
        sessionFailure = nil
        return true
    }

    /// In hands-free voice mode: loudspeaker when the phone is away from the ear,
    /// earpiece when held to it (driven by the proximity sensor). Call on each TTS
    /// start and whenever proximity changes.
    func applyProximityRoute() {
        #if os(iOS)
        guard duplexSession else { return }
        let session = AVAudioSession.sharedInstance()
        // `.speaker` forces the built-in loudspeaker even with AirPods on: the
        // report from 1.14 was "the call will not use any Bluetooth speaker or
        // headset". Only override when the route is the phone itself.
        guard !Self.routeIsExternal(session.currentRoute) else {
            try? session.overrideOutputAudioPort(.none)
            return
        }
        let device = UIDevice.current
        if !device.isGeneratingDeviceOrientationNotifications {
            device.beginGeneratingDeviceOrientationNotifications()
        }
        let ear = Self.earpieceWanted(near: device.proximityState, orientation: device.orientation)
        DiagnosticsStore.shared.event("voice.route", [
            "near": device.proximityState ? "1" : "0",
            "orientation": String(device.orientation.rawValue),
            "earpiece": ear ? "1" : "0",
        ])
        try? session.overrideOutputAudioPort(ear ? .none : .speaker)
        #endif
    }

    /// True when audio is leaving through something the user plugged in or
    /// paired — Bluetooth, wired headphones, a car, AirPlay, USB — rather than
    /// the phone's own earpiece or loudspeaker.
    #if os(iOS)
    /// The earpiece is for a phone raised to the ear. The proximity sensor alone
    /// cannot tell that from a phone lying face-up or face-down on a desk, held
    /// flat, or open as a book — it reads "near" for all of them, and the reply
    /// then comes out of the earpiece at call volume (the "handset speaker" in the
    /// 1.14 report, on an iPhone Duo). Held to the ear a phone is upright, so
    /// anything else stays on the loudspeaker.
    static func earpieceWanted(near: Bool, orientation: UIDeviceOrientation) -> Bool {
        guard near else { return false }
        switch orientation {
        case .portrait, .portraitUpsideDown, .unknown: return true
        default: return false      // flat, face up/down, landscape
        }
    }

    static func routeIsExternal(_ route: AVAudioSessionRouteDescription) -> Bool {
        route.outputs.contains {
            switch $0.portType {
            case .builtInReceiver, .builtInSpeaker: return false
            default: return true
            }
        }
    }
    #endif

    private let synth = AVSpeechSynthesizer()
    /// Read fresh on every utterance — the user can change the app language at
    /// any time and the next 🔊 must follow it (a stored constant is what made
    /// English replies come out in a Portuguese voice).
    private var language: String { LanguageManager.shared.current.speechLocale }

    // Neural (PocketTTS). One manager per language pack — `pocketLanguage`
    // records which pack is loaded so switching the app language swaps it
    // instead of speaking German with the Portuguese weights.
    private var pocket: PocketTtsManager?
    private var pocketLanguage: PocketTtsLanguage?
    private var player: AVAudioPlayer?
    private var neuralTask: Task<Void, Never>?

    var useNeural: Bool { UserDefaults.standard.string(forKey: "voice.tts.engine") == "neural" }
    var useServer: Bool { UserDefaults.standard.string(forKey: "voice.tts.engine") == "server" }
    private var neuralVoice: String { UserDefaults.standard.string(forKey: "voice.tts.pocketVoice") ?? "alba" }
    private var serverVoice: String { UserDefaults.standard.string(forKey: "voice.tts.serverVoice") ?? "" }

    override init() { super.init(); synth.delegate = self }

    func isSpeaking(_ id: String) -> Bool { speakingID == id }
    func isPreparing(_ id: String) -> Bool { preparingID == id }

    /// Speak `text` for message `id`, or stop if it's already active (toggle).
    func toggle(_ text: String, id: String) {
        if speakingID == id || preparingID == id { stop(); return }
        stop()
        playbackFailure = nil
        let clean = SpokenText.strip(text)
        // Nothing speakable left (a reply that was only a think block, or bare
        // markdown punctuation). No audio will play and no delegate will fire,
        // so whoever is waiting on this turn has to be told now.
        guard !clean.isEmpty else { onSpeechFailed?(nil); return }
        dispatchSpeak(clean, id: id)
    }

    /// Loads the voices the server's TTS engine offers (for the Settings picker).
    func loadServerVoices() async {
        guard let client else { return }
        serverVoices = await client.audioVoices()
    }

    func stop() {
        clearQueue()
        speechGeneration &+= 1
        neuralTask?.cancel(); neuralTask = nil
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        currentUtterance = nil
        player?.stop(); player = nil
        speakingID = nil; preparingID = nil
        // Neither hook is cleared here. `player.stop()` above fires no delegate
        // callback, so stopping is precisely the moment the owner still has to
        // decide whether the turn ended — and the owner does nil both, at each
        // of its own transitions.
    }

    // MARK: - Native (AVSpeechSynthesizer)

    private func speakNative(_ clean: String, id: String) {
        // Before the utterance exists, so a refusal speaks nothing at all.
        guard activateTTSSession() else { chunkFailed(id, sessionFailure); return }
        let u = AVSpeechUtterance(string: clean)
        u.voice = Self.bestVoice(for: language)
        u.rate = AVSpeechUtteranceDefaultSpeechRate
        currentUtterance = u
        speakingID = id
        synth.speak(u)
        #if DEBUG
        TestVoiceWAV.render(u)
        #endif
    }

    // MARK: - Neural (PocketTTS)

    /// The PocketTTS pack for the app's UI language, or nil when upstream ships
    /// none. Kyutai publishes six packs; everything else falls back to the
    /// native voice rather than reading, say, Japanese with Italian weights.
    static func pocketPack(for lang: AppLanguage) -> PocketTtsLanguage? {
        switch lang {
        case .ptBR:             return .portuguese
        case .en:               return .english
        case .es:               return .spanish
        case .fr:               return .french24L   // upstream ships only the 24-layer French pack
        case .de, .deAT, .deCH: return .german
        case .it:               return .italian
        default:                return nil
        }
    }

    /// True when the neural engine can actually speak the current UI language.
    var neuralAvailableForCurrentLanguage: Bool {
        Self.pocketPack(for: LanguageManager.shared.current) != nil
    }

    /// Proactively downloads + loads the PocketTTS pack for the current language
    /// (so the first 🔊 isn't a multi-minute wait). Safe to call repeatedly.
    func prepareNeural() {
        guard preparingID == nil else { return }
        let lang = LanguageManager.shared.current
        guard let pack = Self.pocketPack(for: lang) else {
            neuralNotice = L("Voz neural indisponível para %@ — usando a voz nativa.", lang.endonym)
            return
        }
        neuralNotice = nil
        guard pocket == nil || pocketLanguage != pack else { return }
        preparingID = "__prepare__"
        neuralError = nil
        neuralTask = Task {
            do { _ = try await ensurePocket(pack); neuralReady = true }
            // Any `toggle` calls `stop()`, which cancels this task — so the user
            // starting to speak mid-download painted FluidAudio's raw "cancelled"
            // as a download failure. Their own cancellation is not an error.
            catch { if !Task.isCancelled { neuralError = OWFailure.msg(error) } }
            if preparingID == "__prepare__" { preparingID = nil }
        }
    }

    /// Which utterance the manager is currently serving.
    ///
    /// A cancelled task does not stop where it was cancelled — it resumes at its
    /// next suspension point, by which time the *next* utterance has already
    /// claimed `preparingID`, `neuralError` and `player`. Every one of those
    /// writes used to be unconditional, so tapping 🔊 on a second message wiped
    /// the spinner the second one had just set: it synthesized in silence with its
    /// button reading idle. Comparing ids is not enough — stop-then-replay of the
    /// *same* message hands the stale task a matching id. A counter bumped on
    /// every start and every stop is what actually settles who owns the state.
    private var speechGeneration = 0

    /// True while this task is still the one whose output anyone wants.
    private func isCurrent(_ generation: Int) -> Bool {
        generation == speechGeneration && !Task.isCancelled
    }

    /// The utterance the native engine is speaking, so a delegate callback from
    /// one that has been superseded cannot end the turn that replaced it.
    ///
    /// `stopSpeaking(at: .immediate)` fires `didCancel`, which arrives one
    /// main-actor hop later and funnels into `finished()` exactly like a normal
    /// end. That was harmless while a reply was a single utterance — the `stop()`
    /// and the callback belonged to the same turn — but the queue makes
    /// `enqueue` stop a still-playing reply on behalf of the *next* one, whose
    /// finish hook is already installed. The stale cancellation would then end
    /// the new turn before its first sentence had been spoken.
    private var currentUtterance: AVSpeechUtterance?

    private func speakNeural(_ clean: String, id: String) {
        let lang = LanguageManager.shared.current
        // No pack for this language: say so once and still speak, natively.
        // Silently swapping engines would look like the neural setting is
        // ignored; refusing to speak at all would be worse.
        //
        // This is a notice on a path that goes on to SPEAK, which is why it has
        // its own channel and neither reads nor writes the failure one — see
        // `neuralNotice` and `onSpeechFailed`.
        guard let make = synthesizer(for: "neural") else {
            neuralNotice = L("Voz neural indisponível para %@ — usando a voz nativa.", lang.endonym)
            speakNative(clean, id: id)
            return
        }
        // There is a pack for this language, so any notice left over from an
        // earlier one has stopped being true.
        neuralNotice = nil
        speakBuffered(clean, id: id, make)
    }

    // MARK: - Server (Open WebUI /audio/speech)

    private func speakServer(_ clean: String, id: String) {
        guard let make = synthesizer(for: "server") else {
            // Synchronous bail-out: it still has to release the queue, or the
            // turn hangs exactly the way an async failure would.
            chunkFailed(id, L("Servidor de voz indisponível."), fallback: clean)
            return
        }
        speakBuffered(clean, id: id, failure: { L("TTS do servidor falhou: %@", $0) }, make)
    }

    /// Common body of both engines that produce a finished audio buffer: claim
    /// the turn, synthesize, hand the bytes to `play`.
    ///
    /// It replaces two copies of the same shape that had already drifted apart.
    /// The turn can end while synthesis is awaited (barge-in, stop, a newer
    /// reply), which is what the generation guard before every write is for.
    ///
    /// `failure` wraps the decoded error text, so a dead server stays
    /// distinguishable from a failed on-device synthesis.
    private func speakBuffered(_ clean: String, id: String,
                               failure: @escaping (String) -> String = { $0 },
                               _ make: @escaping (String) async throws -> Data) {
        // Claim the audio session now, synchronously, exactly as speakNative
        // does. It used to happen inside the task, after synthesis — but the mic
        // tap was then installed while the session was still `.playback` and the
        // input node reported 0 Hz, so barge-in silently never armed for neural
        // or server TTS.
        //
        // First of all, though: a refusal has to return before the synthesis
        // task is created, and before `neuralError` is cleared — that line would
        // wipe the very reason the session just published.
        guard activateTTSSession() else { chunkFailed(id, sessionFailure); return }
        preparingID = id
        neuralError = nil
        speechGeneration &+= 1
        let generation = speechGeneration
        neuralTask = Task { [weak self] in
            guard let self else { return }
            do {
                let data = try await Self.timed(clean, make)
                guard self.isCurrent(generation) else { return }
                self.play(data, id: id, text: clean)
            } catch is CancellationError {
                if self.isCurrent(generation) { self.preparingID = nil }
            } catch {
                guard self.isCurrent(generation) else { return }
                self.chunkFailed(id, failure(OWFailure.msg(error)), fallback: clean)
            }
        }
    }

    /// Drops the in-memory manager when its pack was deleted from disk, so the
    /// next 🔊 re-downloads instead of speaking from a half-freed cache.
    func forgetPack(_ pack: PocketTtsLanguage) {
        guard pocketLanguage == pack else { return }
        stop()
        pocket = nil
        pocketLanguage = nil
        neuralReady = false
    }

    /// Loads (downloading on first use) the manager for `pack`, reusing the
    /// cached one only when it's the same pack — each language is a separate
    /// ~550 MB download and a separate set of weights.
    private func ensurePocket(_ pack: PocketTtsLanguage) async throws -> PocketTtsManager {
        if let pocket, pocketLanguage == pack { return pocket }
        neuralReady = false
        let m = PocketTtsManager(language: pack, precision: .int8)
        try await m.initialize()
        // The cache only exists once FluidAudio has created it, so flag it after
        // the first load rather than up front.
        NeuralVoiceStore.excludeCacheFromBackup()
        pocket = m
        pocketLanguage = pack
        return m
    }

    /// A real failure to produce audio: shown on the Settings screen and handed
    /// to the voice loop.
    ///
    /// `nil` means the reason is already published — the refused audio session
    /// writes `neuralError` on its way out — or that there is nothing worth
    /// showing. The loop still has to be told either way, or it waits for a
    /// finish callback that cannot come.
    private func fail(_ text: String?) {
        if let text { neuralError = text }
        onSpeechFailed?(text)
    }

    /// Drops both status rows. The Settings screen calls it when the TTS engine
    /// changes: a message about the engine the user just left would otherwise
    /// stay on screen, now describing the new one.
    func clearVoiceMessages() {
        neuralError = nil
        neuralNotice = nil
    }

    // MARK: - Helpers

    /// Best installed voice for `lang`, degrading region → language → nil.
    /// Returning nil is deliberate: AVSpeechSynthesizer then picks the system
    /// default, which is far better than reading e.g. Japanese with a Brazilian
    /// voice just because that identifier happened to be hard-coded.
    private static func bestVoice(for lang: String) -> AVSpeechSynthesisVoice? {
        func rank(_ v: AVSpeechSynthesisVoice) -> Int {
            switch v.quality { case .premium: return 3; case .enhanced: return 2; default: return 1 }
        }
        let installed = AVSpeechSynthesisVoice.speechVoices()
        let exact = installed
            .filter { $0.language.caseInsensitiveCompare(lang) == .orderedSame }
            .sorted { rank($0) > rank($1) }
        if let v = exact.first { return v }

        // "de-AT" with no Austrian voice installed should still speak German,
        // not fall through to the system default (often English).
        let base = lang.split(separator: "-").first.map(String.init) ?? lang
        let sameLanguage = installed
            .filter { $0.language.lowercased().hasPrefix(base.lowercased() + "-") }
            .sorted { rank($0) > rank($1) }
        if let v = sameLanguage.first { return v }

        return AVSpeechSynthesisVoice(language: lang) ?? AVSpeechSynthesisVoice(language: base)
    }

}

extension SpeechManager: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        Task { @MainActor in self.finished(utterance: u) }
    }
    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) {
        Task { @MainActor in self.finished(utterance: u) }
    }
}

extension SpeechManager: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.finished(player: player) }
    }
}

private extension SpeechManager {
    /// Both callbacks arrive one main-actor hop after the fact, by which time a
    /// newer sentence — or a whole newer reply — may already own the manager.
    /// Only the source that is still the current one may end a turn.
    func finished(utterance u: AVSpeechUtterance) {
        guard u === currentUtterance else { return }
        currentUtterance = nil
        finished()
    }

    func finished(player p: AVAudioPlayer) {
        guard p === player else { return }
        finished()
    }

    func finished() {
        speakingID = nil
        if speakingChunk {
            speakingChunk = false
            // More sentences ready: keep going without telling the caller the
            // reply is over.
            if !chunks.isEmpty { pump(); return }
            // Nothing queued but the model is still writing — wait for the next
            // sentence rather than ending the turn mid-reply.
            guard chunkClosed else { return }
            chunkID = nil
        }
        let cb = onSpeechFinished
        onSpeechFinished = nil
        cb?()
    }
}

/// The PocketTTS voices (from FluidInference/pocket-tts-coreml).
///
/// The same 26 names ship in **every** language pack — only the acoustic
/// embedding behind each name differs (verified against the repo tree: all of
/// `v2.1/{english,spanish,french_24l,german,italian,portuguese}/constants_bin/`
/// hold an identical set of `<voice>.safetensors`). So one list serves all
/// languages, and a voice the user picked keeps working after switching.
enum PocketVoices {
    static let all = [
        "alba", "anna", "azelma", "bill_boerst", "caro_davy", "charles", "cosette",
        "eponine", "estelle", "eve", "fantine", "george", "giovanni", "jane", "javert",
        "jean", "juergen", "lola", "marius", "mary", "michael", "paul", "peter_yearsley",
        "rafael", "stuart_bell", "vera",
    ]
}
