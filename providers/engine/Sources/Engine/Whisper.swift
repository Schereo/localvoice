import CWhisper
import Foundation

/// Whisper Large V3 Turbo through whisper.cpp (ggml on Metal), with the decoding rules of
/// the Python backend it replaced (mlx-whisper 0.4.3 plus LocalVoice's guards).
/// `whisper_full` already runs openai-whisper's loop: the temperature ladder with its
/// fallback tests, timestamps and seeking (a window that ends on a single timestamp
/// skips the rest of it), the vocabulary prompt and the text of earlier windows as
/// context, and openai's suppressed tokens. The helper adds the German/English-only
/// language choice, the silence gate, the no-speech rule and the re-decode of a segment
/// that still loops. Two patches to whisper.cpp (providers/engine/patches) let the decode
/// reuse the encoding language detection made and read the no-speech probability from
/// the logits after <|startoftranscript|>. A request is a whole utterance of up to ten
/// minutes: `whisper_full` moves the 30-second window itself, and the helper keeps the
/// vocabulary in front of every window and drops what Whisper reads into the quiet end.
/// Requests are served one at a time; nothing else touches the session.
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

    /// Reads the model from one open descriptor, so whisper.cpp loads the file that was
    /// opened and checked and never resolves a path again.
    private final class ModelReader {
        let descriptor: Int32
        var atEnd = false
        init(descriptor: Int32) { self.descriptor = descriptor }
    }

    /// `file` is the model's name in `directory` and `size` its size, as the caller's
    /// manifest pins them; the file is opened by that name without following a link and
    /// must have that size (`ModelFile`). Without a name (the command-line tools) the
    /// directory's one `ggml-*.bin` is taken.
    static func load(from directory: URL, file: String? = nil, size: Int64? = nil) throws -> WhisperSession {
        let name = try file ?? ModelFile.onlyWhisperModel(in: directory)
        let reader = ModelReader(descriptor: try ModelFile.open(name, in: directory, expectedSize: size))
        defer { Darwin.close(reader.descriptor) }
        // whisper.cpp and ggml log to stderr, which is /dev/null here anyway.
        whisper_log_set({ _, _, _ in }, nil)
        var parameters = whisper_context_default_params()
        parameters.use_gpu = true
        parameters.flash_attn = true
        var loader = whisper_model_loader(
            context: Unmanaged.passUnretained(reader).toOpaque(),
            read: { context, output, size in
                guard let context, let output else { return 0 }
                let reader = Unmanaged<ModelReader>.fromOpaque(context).takeUnretainedValue()
                var total = 0
                while total < size {
                    let count = Darwin.read(reader.descriptor, output + total, size - total)
                    if count < 0 && errno == EINTR { continue }
                    if count <= 0 {
                        // Like a stream's eof: set by the read that came up short.
                        reader.atEnd = true
                        break
                    }
                    total += count
                }
                return total
            },
            eof: { context in
                guard let context else { return true }
                return Unmanaged<ModelReader>.fromOpaque(context).takeUnretainedValue().atEnd
            },
            // The descriptor is closed here, when the load is over either way.
            close: { _ in }
        )
        let loaded = withExtendedLifetime(reader) { whisper_init_with_params_no_state(&loader, parameters) }
        guard let context = loaded else {
            throw WorkerError.message("whisper.cpp could not load \(name)")
        }
        guard whisper_is_multilingual(context) != 0 else {
            whisper_free(context)
            throw WorkerError.message("\(name) is not a multilingual Whisper model")
        }
        guard let state = whisper_init_state(context) else {
            whisper_free(context)
            throw WorkerError.message("whisper.cpp could not set up decoding for \(name) (out of memory?)")
        }
        let session = WhisperSession(context: context, state: state)
        do {
            try session.warmUp()
        } catch {
            // The process exits on a startup error, and ggml's Metal backend asserts in
            // its exit handler while buffers are allocated: free them here as well.
            session.close()
            throw error
        }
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
        _ = try decode(language: "en", prompt: tokenize(" LocalVoice, whisper.cpp"))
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
        var segments = try decode(language: language, prompt: prompt)
        segments = repairingLoops(in: segments, of: request.samples, language: language)
        segments = WhisperRules.droppingUnvoiced(segments, samples: request.samples)
        return Transcript(text: WhisperRules.text(of: segments), language: language)
    }

    /// mlx-whisper hands back the last rung of the ladder even when it still fails the
    /// repetition test; that is how loops ("TN, TN, TN …") reached the text. Such a segment
    /// usually starts with real speech, so its audio is decoded again from scratch,
    /// without the vocabulary prompt a loop latches onto. The retry gets the segment's own
    /// samples and nothing after them (`WhisperRules.repairAudio`): limiting the duration
    /// alone still lets the encoder read 30 seconds from the segment's start, and a retry
    /// could then return the next segment's speech a second time. The retry is trusted,
    /// silence included; if it fails outright, the original stays (the client collapses
    /// what is left).
    private func repairingLoops(in segments: [WhisperRules.Segment], of samples: [Float],
                                language: String) -> [WhisperRules.Segment] {
        guard segments.contains(where: \.isLooped) else { return segments }
        var repaired: [WhisperRules.Segment] = []
        for segment in segments {
            guard segment.isLooped,
                  let audio = WhisperRules.repairAudio(samples, start: segment.start, end: segment.end),
                  let retry = try? decodeAlone(audio, language: language) else {
                repaired.append(segment)
                continue
            }
            // The retry's times count from its own audio; the silence gate that follows
            // reads the request's.
            repaired += WhisperRules.placing(retry, in: segment)
        }
        return repaired
    }

    /// Decodes `samples` on their own: a new spectrogram replaces the request's, which
    /// nothing reads any more once its segments are out.
    private func decodeAlone(_ samples: [Float], language: String) throws -> [WhisperRules.Segment] {
        try computeSpectrogram(samples)
        return try decode(language: language, prompt: [])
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

    /// One `whisper_full` run over the spectrogram in the state.
    private func decode(language: String, prompt: [Int]) throws -> [WhisperRules.Segment] {
        var parameters = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        parameters.n_threads = threads
        // Each request starts fresh; within it, every window sees the prompt and the text
        // decoded so far (openai's condition_on_previous_text), dropped above 0.5.
        parameters.no_context = true
        // The vocabulary stays in front of every window. Without this it is ordinary
        // context, which the text of a long request pushes out after about a minute.
        parameters.carry_initial_prompt = true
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
