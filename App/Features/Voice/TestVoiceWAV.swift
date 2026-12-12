#if DEBUG
import AVFoundation
import Speech
import OpenWebUIKit

/// Voice in the simulator, for a reviewer outside the code (agy/neon, PEDIDOS.md 1).
///
/// The simulator has no microphone the app may open, and `-voiceSay` skips the
/// ear entirely. These two switches put real audio through the real parts:
///
/// - `-testVoiceInputWav <path>`: the voice screen's first turn is that file.
///   It goes through the same energy endpointer as the microphone (a `vad.wav`
///   diagnostics event says whether speech was heard and where the turn would
///   end) and through the STT engine chosen in Ajustes — the native recognizer
///   reads the file, Whisper/server get its 16 kHz frames.
/// - `-testVoiceOutputWav <path>`: every sentence the app speaks is also
///   written there — the native voice rendered to PCM, the server/neural
///   engines' bytes as they came. Sentence n > 1 goes to `<path>-n.<ext>`.
enum TestVoiceWAV {
    static var input: URL? { path("testVoiceInputWav") }
    static var output: URL? { path("testVoiceOutputWav") }

    private static func path(_ key: String) -> URL? {
        guard let v = UserDefaults.standard.string(forKey: key), !v.isEmpty else { return nil }
        return URL(fileURLWithPath: (v as NSString).expandingTildeInPath)
    }

    // MARK: - Input

    struct Heard {
        var text: String
        var heardSpeech: Bool
        /// Seconds into the file where the endpointer would have closed the turn.
        var endedAt: TimeInterval?
        var peak: Float
    }

    /// 16 kHz mono float frames of any file AVAudioFile can read.
    static func frames(of url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        guard let conv = AVAudioConverter(from: file.processingFormat, to: target) else { return [] }
        let inCap = AVAudioFrameCount(file.length)
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: inCap) else { return [] }
        try file.read(into: inBuf)
        let outCap = AVAudioFrameCount(Double(inCap) * 16_000 / file.processingFormat.sampleRate) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outCap) else { return [] }
        var given = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if given { status.pointee = .endOfStream; return nil }
            given = true; status.pointee = .haveData; return inBuf
        }
        if let err { throw err }
        guard let ch = out.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: ch, count: Int(out.frameLength)))
    }

    /// Runs the file through the endpointer the way the microphone's levels
    /// would arrive (100 ms windows), then through the selected STT engine.
    @MainActor
    static func hear(_ url: URL, voice: VoiceInputManager, silence: TimeInterval) async -> Heard {
        guard let samples = try? frames(of: url), !samples.isEmpty else {
            return Heard(text: "", heardSpeech: false, endedAt: nil, peak: 0)
        }
        var ep = EnergyEndpointer(silence: silence)
        var endedAt: TimeInterval?
        let window = 1_600
        var i = 0
        while i < samples.count {
            let chunk = samples[i..<min(i + window, samples.count)]
            let rms = (chunk.reduce(0) { $0 + $1 * $1 } / Float(chunk.count)).squareRoot()
            let t = Double(i + chunk.count) / 16_000
            ep.feed(rms, at: t)
            if endedAt == nil, ep.shouldEnd(at: t) { endedAt = t }
            i += window
        }
        // The trailing silence a person leaves: a file cut right after the last
        // word still shows whether the endpointer would close the turn.
        if endedAt == nil {
            let end = Double(samples.count) / 16_000
            for k in 1...40 {
                let t = end + Double(k) * 0.1
                ep.feed(0, at: t)
                if ep.shouldEnd(at: t) { endedAt = t; break }
            }
        }
        let engine = STTEngine.current
        let text: String
        if engine == .native {
            text = await recognize(url)
        } else {
            let model = UserDefaults.standard.string(forKey: "voice.stt.model") ?? ""
            let language = engine == .model ? nil : SpeechLanguage.pinned()?.sttServerCode
            text = await voice.transcribe(frames: samples, engine: engine, modelID: model, language: language)
        }
        DiagnosticsStore.shared.event("vad.wav", [
            "engine": engine.rawValue, "heard": ep.heardSpeech ? "1" : "0",
            "end": endedAt.map { String(format: "%.2f", $0) } ?? "-",
            "peak": String(format: "%.4f", ep.peak), "chars": String(text.count),
        ])
        return Heard(text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                     heardSpeech: ep.heardSpeech, endedAt: endedAt, peak: ep.peak)
    }

    /// The native recognizer, reading the file instead of the microphone.
    @MainActor
    private static func recognize(_ url: URL) async -> String {
        let status = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        guard status == .authorized,
              let r = SFSpeechRecognizer(locale: Locale(identifier: LanguageManager.shared.current.speechLocale)),
              r.isAvailable else { return "" }
        let req = SFSpeechURLRecognitionRequest(url: url)
        req.shouldReportPartialResults = false
        return await withCheckedContinuation { c in
            var done = false
            r.recognitionTask(with: req) { result, error in
                guard !done else { return }
                if let result, result.isFinal { done = true; c.resume(returning: result.bestTranscription.formattedString) }
                else if error != nil { done = true; c.resume(returning: "") }
            }
        }
    }

    // MARK: - Output

    nonisolated(unsafe) private static var written = 0
    private static let renderer = AVSpeechSynthesizer()

    /// The next file name: the path itself, then `-2`, `-3`… beside it.
    private static func nextURL(_ base: URL, ext: String) -> URL {
        written += 1
        let stem = base.deletingPathExtension()
        let e = base.pathExtension.isEmpty ? ext : base.pathExtension
        if written == 1 { return stem.appendingPathExtension(e) }
        return URL(fileURLWithPath: stem.path + "-\(written)").appendingPathExtension(e)
    }

    /// Bytes an engine produced (WAV or MP3 as the server sent them).
    static func save(_ data: Data) {
        guard let base = output else { return }
        let ext = data.starts(with: Array("RIFF".utf8)) ? "wav" : "mp3"
        try? data.write(to: nextURL(base, ext: ext))
    }

    /// The native voice rendered to a PCM WAV, with the same voice and rate.
    @MainActor
    static func render(_ utterance: AVSpeechUtterance) {
        guard let base = output else { return }
        let copy = AVSpeechUtterance(string: utterance.speechString)
        copy.voice = utterance.voice; copy.rate = utterance.rate
        let url = nextURL(base, ext: "wav")
        var file: AVAudioFile?
        renderer.write(copy) { buffer in
            guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else { return }
            if file == nil { file = try? AVAudioFile(forWriting: url, settings: pcm.format.settings) }
            try? file?.write(from: pcm)
        }
    }
}
#endif
