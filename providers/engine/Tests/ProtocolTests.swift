import Foundation

@main
enum ProtocolTests {
    static func main() async throws {
        try testOversizedLine()
        try testPCM()
        try testBinaryFrames()
        try testMaximumDuration()
        try testLanguages()
        try testParakeetRequests()
        try testQwenRequests()
        try testQwenFrames()
        testQwenRepetitions()
        try testWhisperRequests()
        try await testWhisperFrames()
        testWhisperRules()
        testWhisperBPE()
        testWhisperBPEAgainstReference()
        testWhisperRepairAudio()
        try testModelFile()
        try await testSession()
        print("Engine protocol tests passed")
    }

    static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) rethrows {
        let ok = try condition()
        precondition(ok, message)
    }

    static func testOversizedLine() throws {
        var chunks = ["1234", "5", "6789\nOK\n", "\n", "end", ""].makeIterator()
        var reader = LineReader(limit: 5, nextChunk: { Data((chunks.next() ?? "").utf8) })
        try expect(reader.next() == .oversized, "oversized line accepted")
        try expect(reader.next() == .bytes(Data("OK".utf8)), "lost line after oversized input")
        try expect(reader.next() == .bytes(Data()), "lost blank line")
        try expect(reader.next() == .bytes(Data("end".utf8)), "lost buffered input at EOF")
        try expect(reader.next() == nil, "EOF yielded an extra line")
    }

    static func expectInvalid(_ line: Data) throws {
        do {
            _ = try PCMRequest.decode(line)
        } catch WorkerError.message {
            return
        }
        preconditionFailure("invalid PCM accepted")
    }

    static func testPCM() throws {
        let pcm = Data([0, 0, 128, 63, 0, 0, 0, 191]).base64EncodedString()
        try expect(PCMRequest.decode(Data(#"{"pcm":"\#(pcm)"}"#.utf8)) == [1, -0.5], "wrong endianness or format")
        for line in [#"{"pcm":null}"#, #"{"pcm":""}"#, #"{"pcm":"a!"}"#,
                     #"{"pcm":"AQ=="}"#, #"{"pcm":"AACAfw=="}"#, #"{"pcm":"AADAfw=="}"#] {
            try expectInvalid(Data(line.utf8))
        }
    }

    static func littleEndian(_ value: Int) -> Data {
        var length = UInt32(value).littleEndian
        return withUnsafeBytes(of: &length) { Data($0) }
    }

    static func frame(tag: UInt8, payload: Data) -> Data {
        Data([tag]) + littleEndian(payload.count) + payload
    }

    static func qwenPayload(header: String, pcm: Data) -> Data {
        littleEndian(header.utf8.count) + Data(header.utf8) + pcm
    }

    static func testBinaryFrames() throws {

        let raw = Data([0, 0, 128, 63, 0, 0, 0, 191]) // [1.0, -0.5]
        let f1 = frame(tag: PCMRequest.binaryPCMTag, payload: raw)
        let f2 = Data(#"{"pcm":"AACAPw=="}"#.utf8) + Data([0x0a])
        let f3 = frame(tag: PCMRequest.binaryPCMTag, payload: raw.prefix(4))
        let combined = f1 + f2 + f3
        // Feed in small pieces to test split headers and payloads.
        var offset = 0
        var reader = LineReader(nextChunk: {
            if offset >= combined.count { return Data() }
            let end = min(offset + 3, combined.count)
            let piece = combined[offset..<end]
            offset = end
            return Data(piece)
        })
        guard case .bytes(let b1)? = try reader.next() else { preconditionFailure("missing binary frame 1") }
        try expect(PCMRequest.decode(b1) == [1.0, -0.5], "binary PCM mismatch")
        guard case .bytes(let b2)? = try reader.next() else { preconditionFailure("missing json line") }
        try expect(PCMRequest.decode(b2) == [1.0], "mixed JSON after binary failed")
        guard case .bytes(let b3)? = try reader.next() else { preconditionFailure("missing binary frame 2") }
        try expect(PCMRequest.decode(b3) == [1.0], "second binary frame mismatch")
        try expect(reader.next() == nil, "expected EOF after binary frames")

        // Non-finite binary float (NaN) must be rejected.
        let nanFrame = Data([PCMRequest.binaryPCMTag, 0, 0, 192, 127])
        try expectInvalid(nanFrame)
    }

    static func testMaximumDuration() throws {
        let maximum = PCMRequest.maximumPCMBytes
        let pcm = Data(count: maximum).base64EncodedString()
        try expect(PCMRequest.decode(Data(#"{"pcm":"\#(pcm)"}"#.utf8)).count == 480_000, "30 seconds rejected")
        let tooLong = Data(count: maximum + 4).base64EncodedString()
        try expectInvalid(Data(#"{"pcm":"\#(tooLong)"}"#.utf8))
    }

    static func testSession() async throws {
        let valid = #"{"pcm":"AACAPw=="}"#
        var chunks = ["\(valid)\ninvalid\n\(valid)\n\(valid)\n", ""].makeIterator()
        let reader = LineReader(nextChunk: { Data((chunks.next() ?? "").utf8) })
        let pipe = Pipe()
        var calls = 0
        try await serve(output: pipe.fileHandleForWriting, reader: reader) { data in
            let samples = try PCMRequest.decode(data)
            calls += 1
            if calls == 2 { throw WorkerError.message("inference failed") }
            return .result("\(samples[0])\n")
        }
        try pipe.fileHandleForWriting.close()
        struct EventReply: Decodable, Equatable {
            let event: String
            let text: String?
            let error: String?
            let binary: Bool?
            var language: String? = nil
        }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let json = try output.split(separator: "\n").map {
            try JSONDecoder().decode(EventReply.self, from: Data($0.utf8))
        }
        expect(json.map(\.event) == ["ready", "result", "error", "error", "result"], "wrong events")
        expect(json[0].binary == true, "ready must advertise binary support")
        expect(json[1].language == nil, "only Whisper results name a language")
        expect(json[1] == EventReply(event: "result", text: "1.0\n", error: nil, binary: nil), "wrong result")
        expect(json[3] == EventReply(event: "error", text: nil, error: "inference failed", binary: nil), "wrong error")
        expect(json[4] == json[1] && calls == 3, "worker did not recover")
    }

    static func testParakeetRequests() throws {
        let pcm = Data([0, 0, 128, 63, 0, 0, 0, 191]) // [1.0, -0.5]
        let encoded = pcm.base64EncodedString()
        let header = #"{"vocabulary":["LocalVoice","Überprüfung"]}"#
        let expected = ParakeetRequest(samples: [1, -0.5], vocabulary: ["LocalVoice", "Überprüfung"])
        let plain = ParakeetRequest(samples: [1, -0.5], vocabulary: [])
        let tag = Data([PCMRequest.binaryParakeetTag])
        try expect(ParakeetRequest.decode(tag + qwenPayload(header: header, pcm: pcm)) == expected, "wrong binary request")
        try expect(ParakeetRequest.decode(Data([PCMRequest.binaryPCMTag]) + pcm) == plain, "bare PCM refused")
        try expect(ParakeetRequest.decode(Data(#"{"pcm":"\#(encoded)","vocabulary":["LocalVoice","Überprüfung"]}"#.utf8)) == expected,
                   "wrong JSON request")
        try expect(ParakeetRequest.decode(Data(#"{"pcm":"\#(encoded)"}"#.utf8)) == plain, "vocabulary must be optional")

        let long = #"{"vocabulary":["\#(String(repeating: "x", count: ParakeetRequest.maximumHeaderBytes))"]}"#
        for invalid in [tag, tag + qwenPayload(header: "{}", pcm: pcm), tag + qwenPayload(header: long, pcm: pcm),
                        tag + qwenPayload(header: header, pcm: Data()), Data("{}".utf8), Data("invalid".utf8)] {
            do {
                _ = try ParakeetRequest.decode(invalid)
            } catch WorkerError.message { continue }
            preconditionFailure("invalid Parakeet request accepted")
        }

        let full = frame(tag: PCMRequest.binaryParakeetTag,
                         payload: qwenPayload(header: header, pcm: Data(count: PCMRequest.maximumPCMBytes)))
        var chunks = [full, Data()].makeIterator()
        var reader = LineReader(limit: ParakeetRequest.maximumLineBytes, nextChunk: { chunks.next() ?? Data() })
        guard case .bytes(let body)? = try reader.next() else { preconditionFailure("30 seconds with a vocabulary refused") }
        try expect(ParakeetRequest.decode(body).samples.count == 480_000, "wrong length")
    }

    static func expectInvalidQwen(_ line: Data, _ message: String) {
        do {
            _ = try QwenRequest.decode(line)
        } catch WorkerError.message {
            return
        } catch {
            preconditionFailure("unexpected error for \(message): \(error)")
        }
        preconditionFailure("invalid Qwen request accepted: \(message)")
    }

    static func testQwenRequests() throws {
        let pcm = Data([0, 0, 128, 63, 0, 0, 0, 191]) // [1.0, -0.5]
        let encoded = pcm.base64EncodedString()
        let json = try QwenRequest.decode(Data(
            #"{"pcm":"\#(encoded)","language":"de","context":"LocalVoice, Qwen"}"#.utf8))
        expect(json == QwenRequest(samples: [1, -0.5], language: .de, context: "LocalVoice, Qwen"),
               "wrong JSON Qwen request")
        let noContext = try QwenRequest.decode(Data(#"{"pcm":"\#(encoded)","language":"auto"}"#.utf8))
        expect(noContext.context.isEmpty && noContext.language == .auto, "context must be optional")

        let header = #"{"language":"en","context":"Kubernetes, Sparkle"}"#
        let binary = try QwenRequest.decode(Data([PCMRequest.binaryQwenTag]) + qwenPayload(header: header, pcm: pcm))
        expect(binary == QwenRequest(samples: [1, -0.5], language: .en, context: "Kubernetes, Sparkle"),
               "wrong binary Qwen request")

        for (language, name) in [(QwenRequest.Language.de, "German"), (.en, "English"), (.auto, nil)] {
            expect(language.name == name, "wrong Qwen language name for \(language)")
        }

        expectInvalidQwen(Data(#"{"pcm":"\#(encoded)"}"#.utf8), "missing language")
        expectInvalidQwen(Data(#"{"pcm":"\#(encoded)","language":"fr"}"#.utf8), "unsupported language")
        expectInvalidQwen(Data(#"{"language":"de"}"#.utf8), "missing PCM")
        expectInvalidQwen(Data(#"{"pcm":"AQ==","language":"de"}"#.utf8), "partial sample")
        let longContext = String(repeating: "a", count: QwenRequest.maximumContextBytes + 1)
        expectInvalidQwen(Data(#"{"pcm":"\#(encoded)","language":"de","context":"\#(longContext)"}"#.utf8),
                          "oversized context")
        let tag = Data([PCMRequest.binaryQwenTag])
        expectInvalidQwen(tag + Data([1, 0]), "truncated header length")
        expectInvalidQwen(tag + littleEndian(1_000) + Data("{}".utf8), "header longer than the frame")
        expectInvalidQwen(tag + qwenPayload(header: #"{"language":"fr"}"#, pcm: pcm), "binary unsupported language")
        expectInvalidQwen(tag + qwenPayload(header: #"{"language":"de"}"#, pcm: Data()), "binary without PCM")
        expectInvalidQwen(tag + qwenPayload(header: #"{"language":"de"}"#, pcm: Data([0, 0, 192, 127])), "NaN")

        func tokens(seconds: Double) -> Int {
            QwenRequest(samples: [Float](repeating: 0, count: Int(seconds * 16_000)), language: .de, context: "")
                .maximumTokens
        }
        expect(tokens(seconds: 1) == 128 && tokens(seconds: 10) == 152 && tokens(seconds: 30) == 392,
               "token budget must follow mlx-qwen3-asr")
    }

    static func testQwenFrames() throws {
        let pcm = Data(count: PCMRequest.maximumPCMBytes)
        let context = String(repeating: "Wort, ", count: 2_000)
        let header = #"{"language":"de","context":"\#(context)"}"#
        let full = frame(tag: PCMRequest.binaryQwenTag, payload: qwenPayload(header: header, pcm: pcm))
        let tooLong = frame(tag: PCMRequest.binaryQwenTag, payload: qwenPayload(header: header, pcm: pcm + Data(count: 4)))
        let oversized = frame(tag: PCMRequest.binaryQwenTag, payload: Data(count: QwenRequest.maximumFrameBytes + 1))
        let stream = full + tooLong + oversized + Data(#"{"command":"finish"}"#.utf8) + Data([0x0a])
        var offset = 0
        var reader = LineReader(limit: QwenRequest.maximumLineBytes, nextChunk: {
            let end = min(offset + 65_536, stream.count)
            defer { offset = end }
            return stream[offset..<end]
        })
        guard case .bytes(let first)? = try reader.next() else { preconditionFailure("missing Qwen frame") }
        let request = try QwenRequest.decode(first)
        expect(request.samples.count == 480_000 && request.context == context, "30 s Qwen frame with context rejected")
        guard case .bytes(let second)? = try reader.next() else { preconditionFailure("missing second Qwen frame") }
        expectInvalidQwen(second, "PCM over 30 seconds")
        try expect(reader.next() == .oversized, "oversized Qwen frame accepted")
        try expect(reader.next() == .bytes(Data(#"{"command":"finish"}"#.utf8)), "lost line after an oversized Qwen frame")
        try expect(reader.next() == nil, "expected EOF after Qwen frames")
    }

    static func expectInvalidWhisper(_ line: Data, _ message: String) {
        do {
            _ = try WhisperRequest.decode(line)
        } catch WorkerError.message {
            return
        } catch {
            preconditionFailure("unexpected error for \(message): \(error)")
        }
        preconditionFailure("invalid Whisper request accepted: \(message)")
    }

    static func testWhisperRequests() throws {
        let pcm = Data([0, 0, 128, 63, 0, 0, 0, 191]) // [1.0, -0.5]
        let encoded = pcm.base64EncodedString()
        let json = try WhisperRequest.decode(Data(
            #"{"pcm":"\#(encoded)","language":"de","prompt":"LocalVoice, Qwen"}"#.utf8))
        expect(json == WhisperRequest(samples: [1, -0.5], language: .de, prompt: "LocalVoice, Qwen"),
               "wrong JSON Whisper request")
        let noPrompt = try WhisperRequest.decode(Data(#"{"pcm":"\#(encoded)","language":"auto"}"#.utf8))
        expect(noPrompt.prompt.isEmpty && noPrompt.language == .auto, "prompt must be optional")

        let header = #"{"language":"en","prompt":"Kubernetes, Sparkle"}"#
        let binary = try WhisperRequest.decode(Data([PCMRequest.binaryWhisperTag]) + qwenPayload(header: header, pcm: pcm))
        expect(binary == WhisperRequest(samples: [1, -0.5], language: .en, prompt: "Kubernetes, Sparkle"),
               "wrong binary Whisper request")
        expect(WhisperRequest.Language.de.code == "de" && WhisperRequest.Language.en.code == "en"
               && WhisperRequest.Language.auto.code == nil, "wrong Whisper language codes")

        expectInvalidWhisper(Data(#"{"pcm":"\#(encoded)"}"#.utf8), "missing language")
        expectInvalidWhisper(Data(#"{"pcm":"\#(encoded)","language":"nl"}"#.utf8), "unsupported language")
        expectInvalidWhisper(Data(#"{"language":"de"}"#.utf8), "missing PCM")
        let longPrompt = String(repeating: "a", count: WhisperRequest.maximumPromptBytes + 1)
        expectInvalidWhisper(Data(#"{"pcm":"\#(encoded)","language":"de","prompt":"\#(longPrompt)"}"#.utf8),
                             "oversized prompt")
        let tag = Data([PCMRequest.binaryWhisperTag])
        expectInvalidWhisper(tag + Data([1, 0]), "truncated header length")
        expectInvalidWhisper(tag + littleEndian(1_000) + Data("{}".utf8), "header longer than the frame")
        expectInvalidWhisper(tag + qwenPayload(header: #"{"language":"fr"}"#, pcm: pcm), "binary unsupported language")
        expectInvalidWhisper(tag + qwenPayload(header: #"{"language":"de"}"#, pcm: Data()), "binary without PCM")
        // A Qwen frame is not a Whisper request.
        expectInvalidWhisper(Data([PCMRequest.binaryQwenTag]) + qwenPayload(header: header, pcm: pcm), "Qwen tag")
    }

    static func testWhisperFrames() async throws {
        // A whole utterance goes in one request: ten minutes, not the 30 seconds of the others.
        expect(WhisperRequest.maximumSeconds == 600 && WhisperRequest.maximumPCMBytes == 38_400_000
               && PCMRequest.maximumFrameBytes(tag: PCMRequest.binaryWhisperTag) == WhisperRequest.maximumFrameBytes
               && PCMRequest.maximumFrameBytes(tag: PCMRequest.binaryQwenTag) < 2_000_000
               && PCMRequest.maximumFrameBytes(tag: PCMRequest.binaryPCMTag) == 1_920_000,
               "only Whisper takes more than 30 seconds")
        let pcm = Data(count: WhisperRequest.maximumPCMBytes)
        let prompt = String(repeating: "Wort, ", count: 2_000)
        let header = #"{"language":"auto","prompt":"\#(prompt)"}"#
        let tag = PCMRequest.binaryWhisperTag
        let full = frame(tag: tag, payload: qwenPayload(header: header, pcm: pcm))
        let tooLong = frame(tag: tag, payload: qwenPayload(header: header, pcm: pcm + Data(count: 4)))
        let oversized = frame(tag: tag, payload: Data(count: WhisperRequest.maximumFrameBytes + 1))
        let stream = full + tooLong + oversized + Data(#"{"pcm":"AACAPw==","language":"en"}"#.utf8) + Data([0x0a])
        var offset = 0
        var reader = LineReader(limit: WhisperRequest.maximumLineBytes, nextChunk: {
            let end = min(offset + 65_536, stream.count)
            defer { offset = end }
            return stream[offset..<end]
        })
        guard case .bytes(let first)? = try reader.next() else { preconditionFailure("missing Whisper frame") }
        let request = try WhisperRequest.decode(first)
        expect(request.samples.count == 9_600_000 && request.prompt == prompt && request.language == .auto,
               "ten-minute Whisper frame with prompt rejected")
        guard case .bytes(let second)? = try reader.next() else { preconditionFailure("missing second Whisper frame") }
        expectInvalidWhisper(second, "PCM over ten minutes")
        do {
            _ = try WhisperRequest.decode(second)
        } catch {
            expect(error.localizedDescription.contains("at most 600 seconds"), "the error must name Whisper's limit")
        }
        try expect(reader.next() == .oversized, "oversized Whisper frame accepted")
        guard case .bytes(let json)? = try reader.next() else { preconditionFailure("lost line after a Whisper frame") }
        try expect(WhisperRequest.decode(json).language == .en, "wrong JSON request after frames")
        try expect(reader.next() == nil, "expected EOF after Whisper frames")

        // The same limit as JSON: a minute passes, a sample over ten minutes does not.
        let minute = Data(count: 60 * 16_000 * 4).base64EncodedString()
        let line = try WhisperRequest.decode(Data(#"{"pcm":"\#(minute)","language":"de","prompt":"Qwen"}"#.utf8))
        expect(line.samples.count == 960_000 && line.prompt == "Qwen", "a minute of Whisper audio as JSON rejected")
        let over = (pcm + Data(count: 4)).base64EncodedString()
        expectInvalidWhisper(Data(#"{"pcm":"\#(over)","language":"de"}"#.utf8), "JSON PCM over ten minutes")
        // A minute is still too long for the models that take 30 seconds.
        try expectInvalid(Data(#"{"pcm":"\#(minute)"}"#.utf8))
        expectInvalidQwen(Data(#"{"pcm":"\#(minute)","language":"de"}"#.utf8), "a minute of Qwen audio")

        // An oversized request is answered with the limit of the model being served.
        let pipe = Pipe()
        var served = [frame(tag: tag, payload: Data(count: WhisperRequest.maximumFrameBytes + 1)), Data()].makeIterator()
        try await serve(output: pipe.fileHandleForWriting,
                        reader: LineReader(limit: WhisperRequest.maximumLineBytes,
                                           maximumSeconds: WhisperRequest.maximumSeconds,
                                           nextChunk: { served.next() ?? Data() }),
                        handle: { _ in .result("unreachable") })
        try pipe.fileHandleForWriting.close()
        let events = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        expect(events.contains("Request exceeds the limit of 600 seconds of audio"), "unclear oversize error: \(events)")

        // The result names the language Whisper used.
        let reply = try JSONEncoder().encode(Response.result("Hallo", language: "de"))
        let object = try JSONSerialization.jsonObject(with: reply) as? [String: String]
        expect(object == ["event": "result", "text": "Hallo", "language": "de"], "wrong Whisper result event")
    }

    static func testWhisperRules() {
        // Prompt: special-token strings stripped, a leading space as openai-whisper encodes
        // it, special token IDs dropped, and only the newest (last) 223 tokens kept.
        var seen: [String] = []
        let encodeWords: (String) -> [Int] = { text in
            seen.append(text)
            return text.split(separator: " ").map { Int($0.dropFirst(1)) ?? 0 } + [50_257]
        }
        let prompt = (0..<300).map { "w\($0)" }.joined(separator: " ")
        let tokens = WhisperRules.promptTokens("  " + prompt + " <|endoftext|><|de|> ", specialTokenBegin: 50_257,
                                               encode: encodeWords)
        expect(seen == [" " + prompt], "prompt must be encoded as one space plus the stripped text")
        expect(tokens.count == WhisperRules.maximumPromptTokens && WhisperRules.maximumPromptTokens == 223,
               "prompt must be capped at openai-whisper's 223 tokens")
        expect(tokens.first == 300 - 223 && tokens.last == 299, "the newest tokens must survive the cap")
        let short = WhisperRules.promptTokens("w1 w2", specialTokenBegin: 50_257, encode: encodeWords)
        expect(short == [1, 2], "a short prompt must be kept whole")
        expect(WhisperRules.promptTokens("<|endoftext|>", specialTokenBegin: 50_257, encode: encodeWords).isEmpty,
               "a prompt of special tokens only must be empty")
        expect(WhisperRules.strippingSpecialTokens("Ada<|nospeech|>, C#, <|0.00|>MLX") == "Ada, C#, MLX",
               "special-token strings not stripped")

        // Language: only German or English, whatever else the model prefers.
        expect(WhisperRules.restrictedLanguage(german: 0.3, english: 0.1) == "de", "German not chosen")
        expect(WhisperRules.restrictedLanguage(german: 0.02, english: 0.15) == "en", "English not chosen")

        // The ladder and thresholds whisper.cpp is configured with: openai-whisper's.
        expect(WhisperRules.temperatures.count == 6 && WhisperRules.temperatures.first == 0
               && abs(WhisperRules.temperatures.last! - 1.0) < 1e-5, "ladder must be 0.0 … 1.0")
        expect(zip(WhisperRules.temperatures, WhisperRules.temperatures.dropFirst())
               .allSatisfy { abs($1 - $0 - WhisperRules.temperatureIncrement) < 1e-5 }, "ladder must step by 0.2")
        expect(WhisperRules.samplesPerTemperature == 1, "one sample per temperature, as mlx-whisper's transcribe()")
        expect(WhisperRules.compressionRatioThreshold == 2.4 && WhisperRules.entropyThreshold == 2.4
               && WhisperRules.logProbThreshold == -1 && WhisperRules.noSpeechThreshold == 0.6, "openai thresholds")

        // Loop repair: openai's zlib test on the result.
        expect(WhisperRules.compressionRatio("") == 0, "empty text is not a loop")
        let loop = String(repeating: "TN, ", count: 60)
        expect(WhisperRules.compressionRatio(loop) > 2.4, "a loop must fail the repetition test")
        let speech = "Bitte prüfe morgen das Update für LocalVoice und schick mir das Ergebnis."
        expect(WhisperRules.compressionRatio(speech) < 2.4, "speech must pass the repetition test")
        expect(WhisperRules.isLooped(compressionRatio: 2.6, noSpeechProb: 0.2), "a looped segment must be repaired")
        expect(!WhisperRules.isLooped(compressionRatio: 2.6, noSpeechProb: 0.7), "non-speech is dropped, not repaired")
        expect(!WhisperRules.isLooped(compressionRatio: 1.8, noSpeechProb: 0.2), "speech must not be re-decoded")
        expect(WhisperRules.Segment(text: loop, start: 0, end: 300, noSpeechProb: 0.1).isLooped,
               "a looped segment's text must be recognized")

        // The transcript: non-speech segments dropped even when whisper.cpp kept them,
        // the rest trimmed and joined.
        let segments = [
            WhisperRules.Segment(text: " Guten Morgen.", start: 0, end: 150, noSpeechProb: 0.01),
            WhisperRules.Segment(text: " Vielen Dank.", start: 150, end: 300, noSpeechProb: 0.9),
            WhisperRules.Segment(text: "  ", start: 300, end: 320, noSpeechProb: 0.01),
            WhisperRules.Segment(text: " Bis später. ", start: 320, end: 500, noSpeechProb: 0.6),
        ]
        expect(WhisperRules.text(of: segments) == "Guten Morgen. Bis später.", "wrong Whisper transcript")
        expect(WhisperRules.text(of: []) == "", "no segments must give empty text")

        // Silence gate: about -40 dBFS in the loudest 100 ms frame.
        expect(WhisperRules.isSilent([Float](repeating: 0, count: 16_000)), "digital silence must be silent")
        expect(WhisperRules.isSilent((0..<16_000).map { Float($0 % 2 == 0 ? 0.005 : -0.005) }), "-46 dBFS must be silent")
        var burst = [Float](repeating: 0, count: 16_000)
        for index in 8_000..<9_600 { burst[index] = index % 2 == 0 ? 0.02 : -0.02 }
        expect(!WhisperRules.isSilent(burst), "one 100 ms frame at speech level must be decoded")
        expect(WhisperRules.isSilent([]), "no samples are silent")

        // The same gate per segment. 40 s: speech level up to 38.2 s, then quiet.
        func tone(_ seconds: Double, of total: Double) -> [Float] {
            (0..<Int(total * 16_000)).map { $0 < Int(seconds * 16_000) ? ($0 % 2 == 0 ? 0.05 : -0.05) : 0 }
        }
        func segment(_ text: String, _ start: Int, _ end: Int) -> WhisperRules.Segment {
            WhisperRules.Segment(text: text, start: start, end: end, noSpeechProb: 0)
        }
        let long = tone(38.2, of: 40)
        let spoken = [segment(" Erster Satz.", 0, 2_800), segment(" Zweiter Satz.", 2_800, 3_800)]
        // What Whisper reads into the quiet end: nothing at speech level in its span.
        expect(WhisperRules.droppingUnvoiced(spoken + [segment(" Vielen Dank.", 3_900, 3_990)], samples: long) == spoken,
               "a segment over silence must be dropped")
        // A leftover that only holds the tail of the last word (0.2 s) is dropped too …
        expect(WhisperRules.droppingUnvoiced(spoken + [segment(" Thank you.", 3_800, 3_900)], samples: long) == spoken,
               "a leftover with 0.2 s at speech level must be dropped")
        // … one with 0.3 s is a word, and so is anything before the last five seconds.
        let word = spoken.dropLast() + [segment(" Zweiter", 2_800, 3_790), segment(" Satz.", 3_790, 3_900)]
        expect(WhisperRules.droppingUnvoiced(Array(word), samples: long) == Array(word), "0.3 s at speech level is kept")
        let early = [segment(" Ja.", 0, 20), segment(" Nein.", 3_000, 3_010), segment(" Ende.", 3_300, 3_820)]
        expect(WhisperRules.droppingUnvoiced(early, samples: long) == early, "short segments outside a leftover are kept")
        // Up to one window nothing but silence is dropped, and a segment without a span stays.
        let quick = tone(9.1, of: 10)
        let brief = [segment(" Hallo.", 0, 800), segment(" Ja.", 900, 990), segment(" Danke.", 950, 1_000),
                     segment(" Ohne Zeit.", 1_000, 1_000), segment(" Zu spät.", 1_200, 1_300)]
        expect(WhisperRules.droppingUnvoiced(brief, samples: quick).map(\.text) == [" Hallo.", " Ja.", " Ohne Zeit.", " Zu spät."],
               "wrong gate for a short request")
        let only = [segment(" Thank you.", 3_800, 3_900)]
        expect(WhisperRules.droppingUnvoiced(only, samples: long) == only, "the only segment is not a leftover")
        expect(WhisperRules.droppingUnvoiced([], samples: long).isEmpty, "no segments stay none")
    }

    static func testWhisperBPE() {
        // tiktoken's pre-tokenizer: contractions, a leading space joins letters, digits
        // and symbols; trailing whitespace stays apart.
        expect(WhisperBPE.pieces(" It's 12 ok!!  zwölf") == [" It", "'s", " 12", " ok", "!!", " ", " zwölf"],
               "wrong pre-tokenization")
        // Merges by rank, lowest first: " Parakeet" must not become the longest match.
        var ranks: [[UInt8]: Int] = [:]
        for byte in UInt8.min...UInt8.max { ranks[[byte]] = 1_000 + Int(byte) }
        let merges = [" P", " Pa", " Par", "ak", "ake", "et", " Para", "ee", "kee"]
        for (rank, merge) in merges.enumerated() { ranks[Array(merge.utf8)] = rank }
        let bpe = WhisperBPE(ranks: ranks)
        let ids = bpe.encode(" Parakeet")
        expect(ids == [ranks[Array(" Par".utf8)]!, ranks[Array("ake".utf8)]!, ranks[Array("et".utf8)]!],
               "BPE must merge by rank, not by longest match: \(ids)")
        expect(bpe.encode("") == [], "empty text must have no tokens")
        let umlaut = bpe.encode("ö")
        expect(umlaut == Array("ö".utf8).map { 1_000 + Int($0) }, "unmerged bytes must stay single-byte tokens")
    }

    /// The merge loop as tiktoken writes it: after every merge, scan all pairs again and
    /// take the lowest rank, the leftmost of equals. Slow, and the reference.
    static func referenceBPE(_ piece: [UInt8], _ ranks: [[UInt8]: Int]) -> [Int] {
        if let whole = ranks[piece] { return [whole] }
        var parts = piece.map { [$0] }
        while parts.count > 1 {
            var best: (index: Int, rank: Int)?
            for index in 0..<(parts.count - 1) {
                if let rank = ranks[parts[index] + parts[index + 1]], rank < (best?.rank ?? .max) {
                    best = (index, rank)
                }
            }
            guard let (index, _) = best else { break }
            parts[index] += parts.remove(at: index + 1)
        }
        return parts.compactMap { ranks[$0] }
    }

    static func testWhisperBPEAgainstReference() {
        // A vocabulary with overlapping merges of every length, so the order of merges
        // decides the result: runs of one letter, and tokens that share prefixes.
        var ranks: [[UInt8]: Int] = [:]
        for byte in UInt8.min...UInt8.max { ranks[[byte]] = 10_000 + Int(byte) }
        var rank = 0
        var generator = SystemRandomNumberGenerator()
        for length in 2...6 {
            for _ in 0..<120 {
                let token = (0..<length).map { _ in UInt8(ascii: "a") + UInt8.random(in: 0..<4, using: &generator) }
                if ranks[token] == nil {
                    ranks[token] = rank
                    rank += 1
                }
            }
        }
        for (index, run) in ["aa", "aaaa", "aaa", "aaaaaaaa", "bb", "ab", "ba", "abab"].enumerated() {
            ranks[Array(run.utf8)] = rank + index
        }
        let bpe = WhisperBPE(ranks: ranks)
        var words = ["a", "aa", "aaa", "aaaaa", "abababab", "bbbbbbbbb", "aabbaabb", "dcba", "ö", "aöa"]
        for _ in 0..<400 {
            let length = Int.random(in: 1...60, using: &generator)
            words.append(String((0..<length).map { _ in "abcd".randomElement(using: &generator)! }))
        }
        for word in words {
            let expected = referenceBPE(Array(word.utf8), ranks)
            expect(bpe.encode(word) == expected, "BPE differs from the reference for \(word)")
        }
        // The largest prompt the protocol allows as one piece. The scan-again loop took
        // seconds here, on every request.
        let long = String(repeating: "a", count: WhisperRequest.maximumPromptBytes)
        let started = Date()
        let tokens = bpe.encode(long)
        let elapsed = Date().timeIntervalSince(started)
        expect(elapsed < 0.5, "encoding a 16 KiB piece took \(elapsed) s")
        expect(!tokens.isEmpty, "a long piece has tokens")
        expect(bpe.encode(String(long.prefix(2_000))) == referenceBPE(Array(long.prefix(2_000).utf8), ranks),
               "BPE differs from the reference for a long run")
    }

    static func testWhisperRepairAudio() {
        // Ten seconds: a looped segment from 2 s to 4 s, clean speech after 5 s.
        var samples = [Float](repeating: 0.1, count: 160_000)
        for index in 80_000..<160_000 { samples[index] = 0.9 }
        let crop = WhisperRules.repairAudio(samples, start: 200, end: 400)
        expect(crop?.count == 32_000, "the repair must decode the segment's own audio only")
        expect(crop?.allSatisfy { $0 == 0.1 } == true, "the repair saw audio from outside its segment")
        // Whisper.cpp skips 100 ms or less: a short segment is padded with silence.
        let short = WhisperRules.repairAudio(samples, start: 100, end: 108)
        expect(short?.count == WhisperRules.repairMinimumSamples, "a short repair must be padded")
        expect(short.map { Array($0[..<1_280]) } == [Float](repeating: 0.1, count: 1_280)
               && short?[1_280...].allSatisfy { $0 == 0 } == true, "wrong padding")
        // Clamped to the request, and nothing for a span outside it.
        expect(WhisperRules.repairAudio(samples, start: 900, end: 1_200)?.prefix(16_000).allSatisfy { $0 == 0.9 } == true,
               "the end of the span must be clamped")
        expect(WhisperRules.repairAudio(samples, start: 1_000, end: 1_100) == nil, "a span outside the audio has no samples")
        expect(WhisperRules.repairAudio(samples, start: 300, end: 300) == nil, "an empty span has no samples")

        // What the repair returns is timed from its own audio; the silence gate reads the
        // request. Speech at 20 s to 22 s of a quiet request, repaired, must survive it.
        func piece(_ text: String, _ start: Int, _ end: Int) -> WhisperRules.Segment {
            WhisperRules.Segment(text: text, start: start, end: end, noSpeechProb: 0)
        }
        var request = [Float](repeating: 0, count: 30 * 16_000)
        for index in (20 * 16_000)..<(22 * 16_000) { request[index] = index % 2 == 0 ? 0.05 : -0.05 }
        let looped = piece(" TN, TN, TN", 2_000, 2_200)
        let retry = [piece(" Erster", 0, 90), piece(" Satz.", 90, 260)]
        let placed = WhisperRules.placing(retry, in: looped)
        expect(placed == [piece(" Erster", 2_000, 2_090), piece(" Satz.", 2_090, 2_200)],
               "a repair must be timed in the request and end with its segment")
        expect(WhisperRules.droppingUnvoiced(placed, samples: request) == placed, "a repaired segment was gated on other audio")
        expect(WhisperRules.droppingUnvoiced(retry, samples: request).isEmpty, "the test does not tell the two timings apart")
    }

    static func testModelFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("localvoice-model-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = directory.appendingPathComponent("ggml-pinned.bin")
        try Data("pinned model".utf8).write(to: model)
        func refused(_ name: String, size: Int64? = nil, _ message: String) {
            do {
                close(try ModelFile.open(name, in: directory, expectedSize: size))
            } catch WorkerError.message {
                return
            } catch {}
            preconditionFailure(message)
        }
        let descriptor = try ModelFile.open("ggml-pinned.bin", in: directory, expectedSize: 12)
        var buffer = [UInt8](repeating: 0, count: 32)
        expect(read(descriptor, &buffer, 32) == 12 && Array(buffer[..<12]) == Array("pinned model".utf8),
               "the named file must be the one that is read")
        close(descriptor)
        try expect(ModelFile.onlyWhisperModel(in: directory) == "ggml-pinned.bin", "wrong lone model")

        // Replaced while the app runs: by a file of another name, by a link, by other bytes.
        try Data("another conversion".utf8).write(to: directory.appendingPathComponent("ggml-other.bin"))
        refused("ggml-missing.bin", "a missing model file was opened")
        refused("ggml-pinned.bin", size: 13, "a model file of the wrong size was opened")
        refused("../ggml-pinned.bin", "a path was accepted as a model file name")
        refused("", "an empty model file name was accepted")
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("ggml-link.bin"),
                                                   withDestinationURL: model)
        refused("ggml-link.bin", "a symbolic link was followed")
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("ggml-folder.bin"),
                                                withIntermediateDirectories: false)
        refused("ggml-folder.bin", "a directory was opened as the model")
        // The named file is still the one opened, whatever else has appeared beside it.
        close(try ModelFile.open("ggml-pinned.bin", in: directory, expectedSize: 12))
        do {
            _ = try ModelFile.onlyWhisperModel(in: directory)
            preconditionFailure("a directory with several models has no lone model")
        } catch WorkerError.message {}
    }

    static func testQwenRepetitions() {
        let collapse = { QwenText.collapsingRepetitions($0) }
        let plain = "Eins, zwei, drei, eins, zwei, drei. Bitte prüfe das Update für LocalVoice!!!"
        expect(collapse(plain) == plain, "ordinary text changed")
        expect(collapse("") == "" && collapse("ja") == "ja", "short text changed")
        expect(collapse("Hallo" + String(repeating: "o", count: 25) + " Welt") == "Hallo Welt",
               "character run not collapsed")
        expect(collapse("Na" + String(repeating: "a", count: 19) + " gut") == "Na" + String(repeating: "a", count: 19) + " gut",
               "a run of 20 must stay")
        expect(collapse("Gut. " + String(repeating: "danke ", count: 25) + "und tschüss") == "Gut. danke und tschüss",
               "pattern loop not collapsed")
        expect(collapse(String(repeating: "ha ", count: 19) + "x" + String(repeating: " ", count: 40))
               == String(repeating: "ha ", count: 19) + "x ", "fewer than 20 repetitions must stay")
        expect(collapse("Start " + String(repeating: "ab", count: 30) + " Mitte " + String(repeating: "xyz", count: 21) + " Ende")
               == "Start ab Mitte xyz Ende", "later loops not collapsed")
    }

    static func testLanguages() throws {
        for (argument, language) in [("de", DictationLanguage.de), ("en", .en), ("auto", .auto)] {
            try expect(DictationLanguage(argument: argument) == language, "wrong language")
        }
        for invalid in ["fr", "", "DE"] {
            do {
                _ = try DictationLanguage(argument: invalid)
            } catch WorkerError.message {
                continue
            }
            preconditionFailure("invalid language accepted")
        }
    }
}
