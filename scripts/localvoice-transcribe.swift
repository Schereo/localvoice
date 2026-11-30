import Darwin
import Foundation

// A verified local model through the app's engine client, without the app or a
// microphone: load time, decode time, and either a phrase each recording must contain
// or the word error rate over a manifest. Transcripts are not printed unless asked for.
//
//   localvoice-transcribe MODEL --engine HELPER --model-dir DIR [--language de|en|auto]
//       [--vocabulary "Ada, MLX"] [--print] (--wav FILE [--expect TEXT])... | --manifest clips.json
//
// A manifest is a JSON list of {"path": "a.wav", "language": "de", "reference": "…"} (the
// path relative to the manifest; "script" is accepted for "reference"). Without
// recordings it decodes one second of silence. Build:
//
//   xcrun swiftc -O -parse-as-library src/localvoice-pipeline-support.swift \
//     src/localvoice-dictation-settings.swift src/localvoice-engine-client.swift \
//     scripts/localvoice-transcribe.swift -o localvoice-transcribe

@main
private struct LocalVoiceTranscribe {
    struct Clip {
        var url: URL?
        var language: String?
        var expect: String?
        var reference: String?
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("localvoice-transcribe: \(message)\n".utf8))
        exit(1)
    }

    static func samples(_ url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        var offset = 12
        var rate = 0, channels = 0, bits = 0
        while offset + 8 <= data.count {
            let id = String(decoding: data[offset..<(offset + 4)], as: UTF8.self)
            func field(_ at: Int, _ size: Int) -> Int {
                data[(offset + at)..<(offset + at + size)].reversed().reduce(0) { $0 << 8 | Int($1) }
            }
            let size = field(4, 4)
            if id == "fmt " {
                channels = field(10, 2)
                rate = field(12, 4)
                bits = field(22, 2)
            } else if id == "data" {
                guard rate == 16_000, channels == 1, bits == 16 else { fail("\(url.lastPathComponent): expected 16 kHz mono 16-bit PCM") }
                let body = data.subdata(in: (offset + 8)..<min(data.count, offset + 8 + size))
                return body.withUnsafeBytes { raw in
                    (0..<(body.count / 2)).map { Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32768 }
                }
            }
            offset += 8 + size + (size & 1)
        }
        fail("\(url.lastPathComponent): no PCM data")
    }

    static func words(_ text: String) -> [String] {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    static func wordErrors(_ reference: [String], _ actual: [String]) -> Int {
        var row = Array(0...actual.count)
        for (index, expected) in reference.enumerated() {
            var next = [index + 1]
            for (column, result) in actual.enumerated() {
                next.append(min(row[column + 1] + 1, next[column] + 1, row[column] + (expected == result ? 0 : 1)))
            }
            row = next
        }
        return row[actual.count]
    }

    static func main() {
        var arguments = Array(CommandLine.arguments.dropFirst())
        guard let model = arguments.first, !model.hasPrefix("-") else {
            fail("usage: localvoice-transcribe MODEL --engine HELPER --model-dir DIR [--language L] [--vocabulary V] [--print] (--wav FILE [--expect TEXT])... | --manifest FILE")
        }
        arguments.removeFirst()
        var engine: String?, directory: String?, language = "auto", vocabulary = "", show = false
        var clips: [Clip] = []
        while !arguments.isEmpty {
            let option = arguments.removeFirst()
            func value() -> String {
                guard !arguments.isEmpty else { fail("\(option) needs a value") }
                return arguments.removeFirst()
            }
            switch option {
            case "--engine": engine = value()
            case "--model-dir": directory = value()
            case "--language": language = value()
            case "--vocabulary": vocabulary = value()
            case "--print": show = true
            case "--wav": clips.append(Clip(url: URL(fileURLWithPath: value())))
            case "--expect":
                guard !clips.isEmpty else { fail("--expect follows a --wav") }
                clips[clips.count - 1].expect = value()
            case "--manifest":
                let manifest = URL(fileURLWithPath: value())
                guard let data = try? Data(contentsOf: manifest),
                      let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
                    fail("unreadable manifest")
                }
                for entry in entries {
                    guard let path = entry["path"] as? String else { fail("manifest entry without a path") }
                    let language = (entry["language"] as? String).map { name -> String in
                        switch name.lowercased() { case "german", "de": "de"; case "english", "en": "en"; default: "auto" }
                    }
                    clips.append(Clip(url: manifest.deletingLastPathComponent().appendingPathComponent(path),
                                      language: language,
                                      reference: (entry["reference"] ?? entry["script"]) as? String))
                }
            default: fail("unknown option \(option)")
            }
        }
        guard let engine, let directory else { fail("--engine and --model-dir are required") }
        // An empty value (a resolver that failed inside "$(…)") would be the current directory.
        guard engine.hasPrefix("/"), directory.hasPrefix("/") else {
            fail("--engine and --model-dir must be absolute paths")
        }
        let taught = DictationSettings.parseVocabulary(vocabulary)
        guard let backend = SpeechBackends.make(model: model, directory: URL(fileURLWithPath: directory),
                                                helper: URL(fileURLWithPath: engine), vocabulary: { taught }) else {
            fail("unknown model \(model)")
        }
        defer { backend.close() }
        signal(SIGPIPE, SIG_IGN)
        var started = Date()
        do { try backend.load() } catch { fail("\(model) did not load: \(error)") }
        print(String(format: "%@: loaded in %.2f s", model, Date().timeIntervalSince(started)))
        if clips.isEmpty { clips = [Clip()] }
        var failures = 0, errors = 0, total = 0
        for clip in clips {
            let audio: [Float]
            do { audio = try clip.url.map(samples) ?? [Float](repeating: 0, count: 16_000) } catch { fail("\(error)") }
            let name = clip.url?.lastPathComponent ?? "1 s of silence"
            started = Date()
            let text: String
            do { text = try backend.transcribe(audio, language: clip.language ?? language) } catch {
                print("\(name): failed (\((error as? EngineError).map { "\($0)" } ?? "\(type(of: error))"))")
                failures += 1
                continue
            }
            var line = String(format: "%@: %.1f s of audio in %.2f s", name, Double(audio.count) / 16_000,
                              Date().timeIntervalSince(started))
            if let expect = clip.expect {
                let found = text.lowercased().contains(expect.lowercased())
                line += found ? ", contains the expected phrase" : ", MISSING the expected phrase"
                if !found { failures += 1 }
            }
            if let reference = clip.reference {
                let expected = words(reference)
                let wrong = wordErrors(expected, words(text))
                errors += wrong
                total += expected.count
                line += String(format: ", WER %.1f %%", 100 * Double(wrong) / Double(max(1, expected.count)))
            }
            print(line)
            if show { print("  \(text)") }
        }
        if total > 0 { print(String(format: "overall WER %.1f %% over %d words", 100 * Double(errors) / Double(total), total)) }
        exit(failures == 0 ? 0 : 1)
    }
}
