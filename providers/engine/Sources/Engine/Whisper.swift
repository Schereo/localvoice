import CWhisper
import Foundation

/// Whisper Large V3 Turbo through whisper.cpp (ggml on Metal), with the decoding rules of
/// the Python backend it replaced (mlx-whisper 0.4.3 plus LocalVoice's guards).
/// `whisper_full` already runs openai-whisper's loop: the temperature ladder with its
/// fallback tests, timestamps and seeking (a window that ends on a single timestamp
/// skips the rest of it), the vocabulary prompt and the text of earlier windows as
/// context, and openai's suppressed tokens. The helper adds the German/English-only
/// language choice, the silence gate, the no-speech rule and the re-decode of a segment
/// that still loops. Requests are served one at a time; nothing else touches the session.
final class WhisperSession: @unchecked Sendable {
    private let context: OpaquePointer
    private let state: OpaquePointer
    private let bpe: WhisperBPE
    /// CPU threads for the log-mel spectrogram and sampling; the model runs on the GPU.
    private let threads: Int32 = 4

    private init(context: OpaquePointer, state: OpaquePointer) {
        self.context = context
        self.state = state
        // The text tokens' bytes, from the model's own vocabulary (IDs below <|endoftext|>).
        var ranks: [[UInt8]: Int] = [:]
        for id in 0..<whisper_token_eot(context) {
            guard let bytes = whisper_token_to_str(context, id) else { continue }
            let token = Array(UnsafeBufferPointer(start: UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self),
                                                  count: strlen(bytes)))
            if !token.isEmpty, ranks[token] == nil { ranks[token] = Int(id) }
        }
        self.bpe = WhisperBPE(ranks: ranks)
    }

    /// The model is the directory's one `ggml-*.bin` file (LocalVoice's model store keeps
    /// the name it has on Hugging Face and refuses a directory with a second one).
    static func modelFile(in directory: URL) throws -> URL {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let models = names.filter { $0.hasPrefix("ggml-") && $0.hasSuffix(".bin") }
        guard models.count == 1 else {
            throw WorkerError.message(models.isEmpty
                ? "Missing Whisper model (ggml-*.bin) in \(directory.path)"
                : "More than one Whisper model in \(directory.path)")
        }
        let file = directory.appendingPathComponent(models[0])
        guard FileManager.default.isReadableFile(atPath: file.path) else {
            throw WorkerError.message("Cannot read the Whisper model at \(file.path)")
        }
        return file
    }

    static func load(from directory: URL) throws -> WhisperSession {
        let file = try modelFile(in: directory)
        // whisper.cpp and ggml log to stderr, which is /dev/null here anyway.
        whisper_log_set({ _, _, _ in }, nil)
        var parameters = whisper_context_default_params()
        parameters.use_gpu = true
        parameters.flash_attn = true
        guard let context = whisper_init_from_file_with_params_no_state(file.path, parameters) else {
            throw WorkerError.message("whisper.cpp could not load \(file.path)")
        }
        guard whisper_is_multilingual(context) != 0, let state = whisper_init_state(context) else {
            whisper_free(context)
            throw WorkerError.message("\(file.lastPathComponent) is not a multilingual Whisper model")
        }
        let session = WhisperSession(context: context, state: state)
        try session.warmUp()
        return session
    }

    /// Frees the model before the process exits. ggml's Metal backend asserts in its exit
    /// handler when buffers are still allocated, which would turn every unload into a crash.
    func close() {
        whisper_free_state(state)
        whisper_free(context)
    }

    /// Metal builds its pipelines on first use. One decode of a second of quiet noise with
    /// a prompt, after a language detection, runs every kernel a dictation needs, so the
    /// first dictation does not pay for them.
    private func warmUp() throws {
        var generator = SystemRandomNumberGenerator()
        let noise = (0..<16_000).map { _ in Float.random(in: -0.02...0.02, using: &generator) }
        try computeSpectrogram(noise)
        _ = try detectLanguage()
        _ = try decode(language: "en", prompt: tokenize(" LocalVoice, whisper.cpp"), span: nil)
    }

    struct Transcript {
        let text: String
        /// The language Whisper used; nil when "auto" had nothing to decide on.
        let language: String?
    }

    func transcribe(_ request: WhisperRequest) throws -> Transcript {
        if WhisperRules.isSilent(request.samples) {
            return Transcript(text: "", language: request.language.code)
        }
        let prompt = WhisperRules.promptTokens(
            request.prompt, specialTokenBegin: Int(whisper_token_eot(context)), encode: { self.tokenize($0) })
        try computeSpectrogram(request.samples)
        // "auto" detects once per request, from the first window, between German and
        // English only; later windows and the repair keep that answer.
        let language = try request.language.code ?? detectLanguage()
        var segments = try decode(language: language, prompt: prompt, span: nil)
        segments = repairingLoops(in: segments, language: language)
        return Transcript(text: WhisperRules.text(of: segments), language: language)
    }

    /// mlx-whisper hands back the last rung of the ladder even when it still fails the
    /// repetition test; that is how loops ("TN, TN, TN …") reached the text. Such a segment
    /// usually starts with real speech, so its time span is decoded again from scratch,
    /// without the vocabulary prompt a loop latches onto. The retry is trusted, silence
    /// included; if it fails outright, the original stays (the client collapses what is left).
    private func repairingLoops(in segments: [WhisperRules.Segment], language: String) -> [WhisperRules.Segment] {
        guard segments.contains(where: \.isLooped) else { return segments }
        var repaired: [WhisperRules.Segment] = []
        for segment in segments {
            guard segment.isLooped, segment.end > segment.start,
                  let retry = try? decode(language: language, prompt: [], span: (segment.start, segment.end)) else {
                repaired.append(segment)
                continue
            }
            repaired += retry
        }
        return repaired
    }

    /// The log-mel spectrogram of the request, kept in the state: language detection and
    /// every decode below read it (`whisper_full_with_state` with no samples), so it is
    /// computed once.
    private func computeSpectrogram(_ samples: [Float]) throws {
        let status = samples.withUnsafeBufferPointer {
            whisper_pcm_to_mel_with_state(context, state, $0.baseAddress, Int32($0.count), threads)
        }
        guard status == 0 else { throw WorkerError.message("Whisper could not compute the spectrogram") }
    }

    /// German or English from the first window: whisper.cpp encodes it and scores every
    /// language after <|startoftranscript|>; only those two are compared.
    private func detectLanguage() throws -> String {
        var probabilities = [Float](repeating: 0, count: Int(whisper_lang_max_id()) + 1)
        guard whisper_lang_auto_detect_with_state(context, state, 0, threads, &probabilities) >= 0 else {
            throw WorkerError.message("Whisper language detection failed")
        }
        return WhisperRules.restrictedLanguage(
            german: probabilities[Int(whisper_lang_id("de"))], english: probabilities[Int(whisper_lang_id("en"))])
    }

    private func tokenize(_ text: String) -> [Int] {
        bpe.encode(text)
    }

    /// One `whisper_full` run over the spectrogram, or over `span` (centiseconds) of it.
    private func decode(language: String, prompt: [Int], span: (Int, Int)?) throws -> [WhisperRules.Segment] {
        var parameters = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        parameters.n_threads = threads
        // Each request starts fresh; within it, every window sees the prompt and the text
        // decoded so far (openai's condition_on_previous_text), dropped above 0.5.
        parameters.no_context = true
        parameters.print_progress = false
        parameters.print_realtime = false
        parameters.print_timestamps = false
        parameters.print_special = false
        parameters.suppress_blank = true
        parameters.suppress_nst = true
        parameters.temperature = WhisperRules.temperatures[0]
        parameters.temperature_inc = WhisperRules.temperatureIncrement
        parameters.greedy.best_of = Int32(WhisperRules.samplesPerTemperature)
        parameters.entropy_thold = WhisperRules.entropyThreshold
        parameters.logprob_thold = WhisperRules.logProbThreshold
        parameters.no_speech_thold = WhisperRules.noSpeechThreshold
        if let (start, end) = span {
            parameters.offset_ms = Int32(start * 10)
            parameters.duration_ms = Int32((end - start) * 10)
        }
        let tokens = prompt.map { whisper_token($0) }
        let status = language.withCString { code in
            tokens.withUnsafeBufferPointer { prompt in
                parameters.language = code
                parameters.prompt_tokens = prompt.isEmpty ? nil : prompt.baseAddress
                parameters.prompt_n_tokens = Int32(prompt.count)
                return whisper_full_with_state(context, state, parameters, nil, 0)
            }
        }
        guard status == 0 else { throw WorkerError.message("Whisper decoding failed (\(status))") }
        return (0..<whisper_full_n_segments_from_state(state)).map { index in
            WhisperRules.Segment(
                text: String(cString: whisper_full_get_segment_text_from_state(state, index)),
                start: Int(whisper_full_get_segment_t0_from_state(state, index)),
                end: Int(whisper_full_get_segment_t1_from_state(state, index)),
                noSpeechProb: whisper_full_get_segment_no_speech_prob_from_state(state, index)
            )
        }
    }
}
