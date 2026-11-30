import Foundation

// Turns captured audio into segments for the transcription worker, as the Python
// service's AudioManager did (utils/audio.py):
//
// - While no recording collects, the last ~0.45 s stay in a rolling onset buffer, and
//   inside a recording silence before the first speech rolls there too. The moment the
//   VAD first hears speech the roll is put in front of the segment, so soft first
//   phonemes and words said just before the hotkey are kept.
// - Silero VAD classifies each 512-sample block; a capture chunk is speech if any block
//   reaches 0.5. Without the VAD (no weights, or it failed) a chunk is speech at an RMS
//   of 0.012, and segments are cut every 30 s.
// - One second of silence after speech ends a segment (if it is 0.5 s or longer) and
//   queues it, so earlier sentences are transcribed while the speaker goes on.
// - After speech, consecutive chunks that are neither speech nor loud count as the quiet
//   tail. The ticker (DictationService) decodes the open segment once that tail reaches
//   four chunks; if nothing but quiet audio followed, the segment reuses that decode
//   instead of being decoded again.
// - Streaming models get fixed-size chunks instead of segments (none is offered now).

let dictationSampleRate = 16_000

struct TranscriptionJob {
    enum Kind: Equatable {
        case batch, preview, resolved, stream, streamStart, streamFinish, preload, idleCheck, shutdown
    }

    var recordingID: Int
    var kind: Kind = .batch
    var audio: [Float] = []
    /// The segment counter a preview was taken at.
    var previewSegment = -1
    var isFinal = false
    /// For a preview of the whole open segment, how many capture chunks it held; -1 for a tail.
    var previewChunks = -1
    /// `.resolved`: the segment's transcript, already known from its preview.
    var text: String?
}

/// The newest preview that covered a whole open segment. If only quiet audio followed,
/// it already is that segment's transcript.
struct SegmentPreview: Equatable {
    var recordingID: Int
    var segment: Int
    var chunks: Int
    var text: String
}

/// Speech probability per 512-sample block.
protocol VoiceActivityDetector: AnyObject {
    func probability(_ block: [Float]) throws -> Float
    func resetStates() throws
}

extension SileroVAD: VoiceActivityDetector {}

final class AudioSegmenter: @unchecked Sendable {
    static let onsetPrerollSamples = Int(0.45 * Double(dictationSampleRate))
    static let vadBlockSamples = 512
    static let vadThreshold: Float = 0.5
    static let fallbackRMSThreshold: Float = 0.012
    static let fallbackSegmentSeconds = 30
    static let silenceSeconds = 1.0
    static let minimumSegmentSeconds = 0.5
    /// Quiet chunks after speech before the open segment is decoded speculatively.
    static let speculateQuietChunks = 4

    /// Serializes capture, freezing and publishing results; never held while decoding.
    let lock = NSRecursiveLock()
    let queue: JobQueue<TranscriptionJob>
    /// Woken when the quiet tail reaches four chunks or capture stops, so the ticker
    /// does not have to poll faster.
    let speculate = NSCondition()
    private var speculatePending = false

    /// Called whenever `isCollecting` flips (with the lock held): the app keeps Return
    /// and Esc only while a recording collects.
    var onCollectingChanged: ((Bool) -> Void)?

    private(set) var isCollecting = false
    private(set) var recordingID = 0
    /// Segments handed to the queue this recording; a preview stamped with an older
    /// count belongs to audio that has been finalized since.
    private(set) var segmentsQueued = 0
    private(set) var audioBuffer: [[Float]] = []
    private(set) var quietTailChunks = 0
    private(set) var lastRMS: Float = 0
    var lastPreview: SegmentPreview?

    private var onset: [[Float]] = []
    private var onsetSamples = 0
    private var currentSilence = 0.0
    private var potentiallySpeaking = false
    private var vad: VoiceActivityDetector?
    private var vadBuffer: [Float] = []
    var usesVAD: Bool { lock.withLock { vad != nil } }

    private var streaming = false
    private var streamingChunkSamples = 0
    private var streamingBuffer: [Float] = []
    private var onStreamingChunk: (([Float], Bool) -> Void)?
    var fallbackSegmentSeconds = AudioSegmenter.fallbackSegmentSeconds

    init(queue: JobQueue<TranscriptionJob>, vad: VoiceActivityDetector?) {
        self.queue = queue
        self.vad = vad
        if vad == nil {
            dictationLog.warning("Local speech detector unavailable; using microphone level detection.")
        }
    }

    private func setCollecting(_ value: Bool) {
        let changed = value != isCollecting
        isCollecting = value
        if !value { signalSpeculate() }
        if changed { onCollectingChanged?(value) }
    }

    func signalSpeculate() {
        speculate.lock()
        speculatePending = true
        speculate.broadcast()
        speculate.unlock()
    }

    /// Waits up to `timeout` for a speculate signal and clears it.
    func waitForSpeculate(timeout: TimeInterval) {
        speculate.lock()
        if !speculatePending { _ = speculate.wait(until: Date().addingTimeInterval(timeout)) }
        speculatePending = false
        speculate.unlock()
    }

    private func useRMSFallback() {
        // Off for the rest of the session, rather than failing and warning every block.
        vad = nil
        vadBuffer.removeAll()
        dictationLog.warning("Local speech detector unavailable; using microphone level detection.")
    }

    private func speechProbability(_ block: [Float]) -> Float? {
        guard let vad else { return nil }
        do {
            let value = try vad.probability(block)
            guard value >= 0, value <= 1 else { throw SileroVADError.archive("invalid probability") }
            return value
        } catch {
            useRMSFallback()
            return nil
        }
    }

    private func resetCollected() {
        audioBuffer = []
        vadBuffer = []
        quietTailChunks = 0
        currentSilence = 0
        potentiallySpeaking = false
        if let vad {
            do { try vad.resetStates() } catch { useRMSFallback() }
        }
    }

    // MARK: Capture

    /// One capture chunk (1024 samples from the microphone helper).
    func collect(_ chunk: [Float]) {
        lock.withLock { collectLocked(chunk) }
    }

    private func collectLocked(_ chunk: [Float]) {
        guard isCollecting else {
            // A short pre-roll instead of nothing: what was said just before the
            // hotkey joins the next segment.
            bufferOnset(chunk)
            return
        }
        if streaming {
            collectStreaming(chunk)
            return
        }
        let chunkSeconds = Double(chunk.count) / Double(dictationSampleRate)
        let rms = rootMeanSquare(chunk)
        lastRMS = rms

        var isSpeech = false
        if vad != nil {
            let step = Self.vadBlockSamples
            if vadBuffer.isEmpty && chunk.count % step == 0 {
                var offset = 0
                while offset < chunk.count {
                    if let probability = speechProbability(Array(chunk[offset..<(offset + step)])),
                       probability >= Self.vadThreshold {
                        isSpeech = true
                    }
                    offset += step
                }
            } else {
                vadBuffer.append(contentsOf: chunk)
                while vadBuffer.count >= step, vad != nil {
                    let block = Array(vadBuffer[0..<step])
                    vadBuffer.removeFirst(step)
                    if let probability = speechProbability(block), probability >= Self.vadThreshold {
                        isSpeech = true
                    }
                }
            }
        }
        if vad == nil {
            isSpeech = rms >= Self.fallbackRMSThreshold
        }

        if isSpeech {
            if !potentiallySpeaking {
                // The first speech after silence: the roll goes in front.
                flushOnset()
            }
            audioBuffer.append(chunk)
            quietTailChunks = 0
            currentSilence = 0
            potentiallySpeaking = true
        } else if potentiallySpeaking {
            currentSilence += chunkSeconds
            if currentSilence >= Self.silenceSeconds {
                if !audioBuffer.isEmpty {
                    let segment = audioBuffer.flatMap { $0 }
                    if Double(segment.count) / Double(dictationSampleRate) >= Self.minimumSegmentSeconds {
                        queueSegment(segment, chunks: audioBuffer.count)
                    }
                }
                audioBuffer = []
                quietTailChunks = 0
                currentSilence = 0
                potentiallySpeaking = false
            } else {
                // Speech may resume; the silence stays in the segment meanwhile.
                audioBuffer.append(chunk)
                // A loud chunk the VAD calls silence could still be a word.
                if rms < Self.fallbackRMSThreshold {
                    quietTailChunks += 1
                    if quietTailChunks >= Self.speculateQuietChunks { signalSpeculate() }
                } else {
                    quietTailChunks = 0
                }
            }
        } else {
            // Silence before any speech: kept rolling for the next onset.
            bufferOnset(chunk)
        }

        if vad == nil && audioBuffer.count * chunk.count >= fallbackSegmentSeconds * dictationSampleRate {
            queueSegment(audioBuffer.flatMap { $0 }, chunks: nil)
            audioBuffer = []
        }
    }

    /// Forgets audio from before the recording (music still playing while media pause
    /// took effect).
    func dropPreroll() {
        lock.withLock {
            onset.removeAll()
            onsetSamples = 0
        }
    }

    private func bufferOnset(_ chunk: [Float]) {
        onset.append(chunk)
        onsetSamples += chunk.count
        while let first = onset.first, onsetSamples - first.count >= Self.onsetPrerollSamples {
            onset.removeFirst()
            onsetSamples -= first.count
        }
    }

    private func flushOnset() {
        guard !onset.isEmpty else { return }
        audioBuffer.append(contentsOf: onset)
        onset.removeAll()
        onsetSamples = 0
    }

    /// Releasing the microphone also ends the roll: the next recording opens fresh.
    func clearOnset() {
        lock.withLock {
            onset.removeAll()
            onsetSamples = 0
        }
    }

    var onsetSampleCount: Int { lock.withLock { onsetSamples } }

    // MARK: Recording

    func startRecording() {
        lock.withLock {
            resetCollected()
            recordingID += 1
            segmentsQueued = 0
            setCollecting(true)
        }
    }

    /// Stops accepting audio, waiting only for the chunk being processed. A discard
    /// also invalidates every decode that has already left the queue.
    @discardableResult
    func freeze(discard: Bool = false) -> Bool {
        lock.withLock {
            guard isCollecting else { return false }
            setCollecting(false)
            onset.removeAll()
            onsetSamples = 0
            if discard { recordingID += 1 }
            return true
        }
    }

    /// Queues the last segment once capture is frozen.
    func finishRecording() {
        lock.withLock {
            setCollecting(false)
            if !audioBuffer.isEmpty {
                let segment = audioBuffer.flatMap { $0 }
                if Double(segment.count) / Double(dictationSampleRate) >= Self.minimumSegmentSeconds {
                    queueSegment(segment, chunks: audioBuffer.count)
                }
            }
            resetCollected()
        }
    }

    /// Drops buffered audio without passing it to any decoder.
    func discardRecording() {
        lock.withLock {
            setCollecting(false)
            resetStreaming()
            resetCollected()
        }
    }

    /// Hands a finished segment (`chunks` capture chunks long) to the worker; if a preview
    /// already decoded all of it and only quiet audio came after, its text instead.
    func queueSegment(_ audio: [Float], chunks: Int?) {
        lock.withLock {
            let text = previewedText(chunks: chunks)
            segmentsQueued += 1
            if let text {
                queue.put(TranscriptionJob(recordingID: recordingID, kind: .resolved, text: text))
                dictationLog.info("Segment transcript taken from its preview; nothing was said after it.")
            } else {
                queue.put(TranscriptionJob(recordingID: recordingID, audio: audio))
            }
        }
    }

    private func previewedText(chunks: Int?) -> String? {
        guard let preview = lastPreview, let chunks else { return nil }
        guard preview.recordingID == recordingID, preview.segment == segmentsQueued else { return nil }
        let added = chunks - preview.chunks
        guard preview.chunks > 0, added >= 0, added <= quietTailChunks else { return nil }
        lastPreview = nil
        return preview.text
    }

    // MARK: Snapshots for the ticker

    struct Snapshot {
        var audio: [Float]
        var chunks: Int
        var whole: Bool
    }

    /// The open segment's last `seconds` (lock held by the caller).
    func snapshotLocked(seconds: Double) -> Snapshot? {
        guard !audioBuffer.isEmpty else { return nil }
        var remaining = Int(seconds * Double(dictationSampleRate))
        var parts: [ArraySlice<Float>] = []
        for chunk in audioBuffer.reversed() {
            let part = chunk.suffix(remaining)
            parts.append(part)
            remaining -= part.count
            if remaining <= 0 { break }
        }
        return Snapshot(audio: parts.reversed().flatMap { $0 }, chunks: audioBuffer.count, whole: remaining > 0)
    }

    // MARK: Streaming

    func startStreaming(chunkMilliseconds: Int, onChunk: @escaping ([Float], Bool) -> Void) {
        lock.withLock {
            guard !isCollecting else { return }
            streaming = true
            onStreamingChunk = onChunk
            streamingChunkSamples = dictationSampleRate * chunkMilliseconds / 1000
            streamingBuffer = []
            resetCollected()
            recordingID += 1
            setCollecting(true)
        }
    }

    /// Hands what is left to the streaming callback once capture is frozen.
    func finishStreaming() {
        lock.withLock {
            setCollecting(false)
            if !streamingBuffer.isEmpty, let onStreamingChunk {
                onStreamingChunk(streamingBuffer, true)
            }
            resetStreaming()
            resetCollected()
        }
    }

    var isStreaming: Bool { lock.withLock { streaming && isCollecting } }
    var streamingBufferedSamples: Int { lock.withLock { streamingBuffer.count } }

    private func resetStreaming() {
        streaming = false
        onStreamingChunk = nil
        streamingBuffer = []
        streamingChunkSamples = 0
    }

    private func collectStreaming(_ chunk: [Float]) {
        streamingBuffer.append(contentsOf: chunk)
        lastRMS = rootMeanSquare(chunk)
        if streamingBuffer.count >= streamingChunkSamples {
            let samples = Array(streamingBuffer[0..<streamingChunkSamples])
            streamingBuffer.removeFirst(streamingChunkSamples)
            onStreamingChunk?(samples, false)
        }
    }

    // MARK: Test seams

    /// Puts chunks into the open segment as if the VAD had heard them (tests only).
    func appendForTesting(_ chunks: [[Float]], quietTail: Int? = nil) {
        lock.withLock {
            audioBuffer.append(contentsOf: chunks)
            if let quietTail { quietTailChunks = quietTail }
        }
    }

    func setQuietTailForTesting(_ count: Int) { lock.withLock { quietTailChunks = count } }
    func bumpRecordingForTesting() { lock.withLock { recordingID += 1; setCollecting(true) } }
    func stopCollectingForTesting() { lock.withLock { setCollecting(false) } }
}
