import Foundation

// AudioSegmenter against the AudioManager cases of tests/test_recording_boundaries.py:
// the onset roll, the silence cut, the quiet tail and preview reuse, the RMS fallback,
// and streaming chunks.

/// Speech wherever a block holds a sample above 0.1.
final class LevelVAD: VoiceActivityDetector {
    var failProbability = false
    var calls = 0
    func probability(_ block: [Float]) throws -> Float {
        calls += 1
        if failProbability { throw TestFailure(description: "fixture") }
        return block.contains { abs($0) > 0.1 } ? 0.9 : 0.0
    }
    func resetStates() throws {}
}

func chunk(_ level: Float, _ count: Int = 1024) -> [Float] { [Float](repeating: level, count: count) }

func drain(_ queue: JobQueue<TranscriptionJob>) -> [TranscriptionJob] {
    var jobs: [TranscriptionJob] = []
    while let job = queue.getNow() {
        jobs.append(job)
        queue.taskDone()
    }
    return jobs
}

@main
struct SegmenterTests {
    static func make(vad: VoiceActivityDetector? = LevelVAD()) -> (AudioSegmenter, JobQueue<TranscriptionJob>) {
        let queue = JobQueue<TranscriptionJob>()
        return (AudioSegmenter(queue: queue, vad: vad), queue)
    }

    static func main() {
        runSuite("segmentation", [
            ("the onset roll keeps 0.45 s before the hotkey and joins the first speech", {
                let (segmenter, queue) = make()
                for index in 0..<20 { segmenter.collect(chunk(0.001 * Float(index % 3 + 1))) }
                // 0.45 s = 7200 samples: the roll keeps the newest chunks that cover it.
                try expectEqual(segmenter.onsetSampleCount, 8 * 1024)
                segmenter.startRecording()
                segmenter.collect(chunk(0.3))
                try expectEqual(segmenter.audioBuffer.count, 9, "roll + the speech chunk")
                segmenter.freeze()
                segmenter.finishRecording()
                let jobs = drain(queue)
                try expectEqual(jobs.count, 1)
                try expectEqual(jobs[0].audio.count, 9 * 1024)
            }),
            ("dropping the pre-roll forgets music from before the recording", {
                let (segmenter, _) = make()
                segmenter.collect(chunk(0.4))
                segmenter.dropPreroll()
                try expectEqual(segmenter.onsetSampleCount, 0)
            }),
            ("one second of silence cuts a segment; short blips are dropped", {
                let (segmenter, queue) = make()
                segmenter.startRecording()
                for _ in 0..<10 { segmenter.collect(chunk(0.3)) }
                for _ in 0..<16 { segmenter.collect(chunk(0.001)) }  // 16 × 64 ms ≥ 1 s
                var jobs = drain(queue)
                try expectEqual(jobs.count, 1)
                try expectEqual(jobs[0].kind, .batch)
                try expectEqual(jobs[0].audio.count, 25 * 1024, "speech and the silence before the cut")
                try expectEqual(segmenter.segmentsQueued, 1)
                // A lone 64 ms blip followed by a cut is shorter than 0.5 s... with the
                // silence it is not, so check a blip at the very end instead.
                segmenter.collect(chunk(0.3))
                segmenter.freeze()
                segmenter.finishRecording()
                jobs = drain(queue)
                try expectEqual(jobs.count, 0, "a final segment under 0.5 s is not decoded")
            }),
            ("the silence cut reuses the pause decode when only quiet audio followed", {
                let (segmenter, queue) = make()
                segmenter.bumpRecordingForTesting()
                for _ in 0..<10 { segmenter.collect(chunk(0.3)) }
                for _ in 0..<4 { segmenter.collect(chunk(0.001)) }
                try expectEqual(segmenter.audioBuffer.count, 14)
                try expectEqual(segmenter.quietTailChunks, 4)
                segmenter.collect(chunk(0.05))  // not speech to the VAD, but too loud to be quiet
                try expectEqual(segmenter.quietTailChunks, 0)
                for _ in 0..<4 { segmenter.collect(chunk(0.001)) }
                segmenter.lastPreview = SegmentPreview(recordingID: segmenter.recordingID, segment: 0,
                                                       chunks: 19, text: "Ganzer Satz.")
                for _ in 0..<12 { segmenter.collect(chunk(0.001)) }  // reaches the one-second cut
                let jobs = drain(queue)
                try expectEqual(jobs.count, 1)
                try expectEqual(jobs[0].kind, .resolved)
                try expectEqual(jobs[0].text, "Ganzer Satz.")
                try expectEqual(segmenter.segmentsQueued, 1)
                try expect(segmenter.lastPreview == nil, "the preview is used once")
                try expectEqual(segmenter.quietTailChunks, 0)
            }),
            ("stop reuses a whole-segment preview only after a quiet tail", {
                for (tail, quiet, reused) in [(3, 3, true), (3, 1, false)] {
                    let (segmenter, queue) = make()
                    segmenter.startRecording()
                    segmenter.appendForTesting((0..<10).map { _ in chunk(0.3) })
                    segmenter.lastPreview = SegmentPreview(recordingID: segmenter.recordingID, segment: 0,
                                                           chunks: 10, text: "Fertiger Satz.")
                    segmenter.appendForTesting((0..<tail).map { _ in chunk(0.001) }, quietTail: quiet)
                    segmenter.freeze()
                    segmenter.finishRecording()
                    let jobs = drain(queue)
                    try expectEqual(jobs.count, 1)
                    try expectEqual(jobs[0].kind == .resolved, reused, "quiet tail \(quiet)")
                }
            }),
            ("a preview of another recording or segment is never reused", {
                let (segmenter, queue) = make()
                segmenter.startRecording()
                segmenter.appendForTesting((0..<10).map { _ in chunk(0.3) }, quietTail: 0)
                segmenter.lastPreview = SegmentPreview(recordingID: segmenter.recordingID - 1, segment: 0,
                                                       chunks: 10, text: "old")
                segmenter.freeze()
                segmenter.finishRecording()
                try expectEqual(drain(queue).first?.kind, .batch)
            }),
            ("a failing VAD falls back to the level for good, with one warning", {
                for broken in [true, false] {
                    let warnings = Shared<[String]>([])
                    DictationLog.shared.sink = { level, message in if level == .warning { warnings.mutate { $0.append(message) } } }
                    defer { DictationLog.shared.sink = nil }
                    let vad = LevelVAD()
                    vad.failProbability = true
                    let (segmenter, queue) = make(vad: broken ? nil : vad)
                    segmenter.fallbackSegmentSeconds = 0  // cut at once, like FALLBACK_SEGMENT_S = 0.1
                    segmenter.startRecording()
                    for _ in 0..<3 { segmenter.collect(chunk(0.1)) }
                    try expect(!segmenter.usesVAD, "VAD off")
                    try expectEqual(warnings.value.count, 1, "warnings (broken asset: \(broken))")
                    try expect(!drain(queue).isEmpty, "level-detected speech was queued")
                    try expect(segmenter.audioBuffer.count < 2, "segments are cut")
                    if !broken { try expectEqual(vad.calls, 1, "the VAD is not asked again") }
                }
            }),
            ("chunks that are not a multiple of 512 go through the VAD buffer", {
                let vad = LevelVAD()
                let (segmenter, _) = make(vad: vad)
                segmenter.startRecording()
                segmenter.collect(chunk(0.3, 300))
                try expectEqual(vad.calls, 0)
                segmenter.collect(chunk(0.3, 300))
                try expectEqual(vad.calls, 1)
                try expectEqual(segmenter.audioBuffer.count, 2, "the rolled first chunk and the one with a speech block")
            }),
            ("the snapshot of the open segment is its tail or the whole", {
                let (segmenter, _) = make()
                segmenter.startRecording()
                segmenter.appendForTesting((0..<20).map { _ in chunk(0.3) })
                segmenter.lock.lock()
                let tail = segmenter.snapshotLocked(seconds: 1.0)
                let whole = segmenter.snapshotLocked(seconds: 28)
                segmenter.lock.unlock()
                try expectEqual(tail?.audio.count, 16_000)
                try expectEqual(tail?.whole, false)
                try expectEqual(whole?.audio.count, 20 * 1024)
                try expectEqual(whole?.whole, true)
                try expectEqual(whole?.chunks, 20)
            }),
            ("streaming hands fixed chunks and the tail; a discard drops it", {
                let (segmenter, _) = make()
                let shared = Shared<[(Int, Bool)]>([])
                segmenter.startStreaming(chunkMilliseconds: 64) { samples, final in shared.mutate { $0.append((samples.count, final)) } }
                var chunks: [(Int, Bool)] { shared.value }
                segmenter.collect(chunk(0.2, 1500))
                try expectEqual(chunks.count, 1)
                try expectEqual(chunks[0].0, 1024)
                segmenter.freeze()
                segmenter.finishStreaming()
                try expectEqual(chunks.count, 2)
                try expect(chunks[1] == (476, true), "the tail is final")
                segmenter.startStreaming(chunkMilliseconds: 1120) { _, _ in shared.mutate { $0.append((0, false)) } }
                segmenter.collect(chunk(0.2))
                try expectEqual(segmenter.streamingBufferedSamples, 1024)
                segmenter.freeze(discard: true)
                segmenter.discardRecording()
                try expectEqual(segmenter.streamingBufferedSamples, 0)
                try expectEqual(chunks.count, 2, "nothing finalized")
            }),
            ("recording state changes are reported once each", {
                let (segmenter, _) = make()
                let changes = Shared<[Bool]>([])
                segmenter.onCollectingChanged = { value in changes.mutate { $0.append(value) } }
                segmenter.startRecording()
                segmenter.freeze(discard: true)
                segmenter.discardRecording()
                try expect(!segmenter.freeze(), "a second freeze is a no-op")
                try expectEqual(changes.value, [true, false])
            }),
            ("a job that was taken is not kept by the queue", {
                final class Payload {}
                let queue = JobQueue<Payload>()
                weak var first: Payload?
                do {
                    let payload = Payload()
                    first = payload
                    queue.put(payload)
                    queue.put(Payload())
                }
                _ = queue.get()
                queue.taskDone()
                try expect(first == nil, "the finished job's payload is still held")
                try expectEqual(queue.count, 1)
            }),
            ("a preview is only queued into an idle queue, in one step", {
                let queue = JobQueue<Int>()
                try expect(queue.putIfIdle(1), "idle")
                try expect(!queue.putIfIdle(2), "one job is waiting")
                try expectEqual(queue.get(), 1)
                try expect(!queue.putIfIdle(2), "one job is being worked on")
                queue.taskDone()
                try expect(queue.putIfIdle(3), "idle again")
                try expectEqual(queue.unfinishedTasks, 1)
            }),
            ("closing a queue wakes its waiters and takes nothing more", {
                let dropping = JobQueue<Int>()
                dropping.put(1)
                dropping.put(2)
                try expectEqual(dropping.get(), 1)  // being worked on, never finished
                let joined = DispatchSemaphore(value: 0)
                Thread.detachNewThread { dropping.join(); joined.signal() }
                usleep(50_000)
                dropping.close(dropping: true)
                try expect(joined.wait(timeout: .now() + 2) == .success, "join returned")
                try expect(!dropping.put(3), "refused")
                try expect(dropping.get() == nil, "a closed queue hands out nothing and does not wait")
                dropping.join()

                let draining = JobQueue<Int>()
                draining.put(1)
                draining.close(dropping: false)
                try expect(!draining.put(2), "refused")
                try expect(!draining.join(timeout: 0.05), "the queued item is still owed")
                try expectEqual(draining.get(), 1)
                draining.taskDone()
                try expect(draining.get() == nil, "then the end")
                try expect(draining.join(timeout: 0.05), "done")
            }),
        ])
    }
}
