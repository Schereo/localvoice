import Foundation

@main
enum ProtocolTests {
    static func main() async throws {
        try testOversizedLine()
        try testPCM()
        try testBinaryFrames()
        try testMaximumDuration()
        try testLanguages()
        try testQwenRequests()
        try testQwenFrames()
        testQwenRepetitions()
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
            return "\(samples[0])\n"
        }
        try pipe.fileHandleForWriting.close()
        struct EventReply: Decodable, Equatable {
            let event: String
            let text: String?
            let error: String?
            let binary: Bool?
        }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let json = try output.split(separator: "\n").map {
            try JSONDecoder().decode(EventReply.self, from: Data($0.utf8))
        }
        expect(json.map(\.event) == ["ready", "result", "error", "error", "result"], "wrong events")
        expect(json[0].binary == true, "ready must advertise binary support")
        expect(json[1] == EventReply(event: "result", text: "1.0\n", error: nil, binary: nil), "wrong result")
        expect(json[3] == EventReply(event: "error", text: nil, error: "inference failed", binary: nil), "wrong error")
        expect(json[4] == json[1] && calls == 3, "worker did not recover")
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
