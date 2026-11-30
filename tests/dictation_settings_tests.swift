import Foundation

// DictationSettings against the rules of the Python service's settings
// (tests/test_sounds_config.py, test_localvoice_config.py and the vocabulary and
// per-model language cases of test_recording_boundaries.py / test_whisper_backend.py).
@main
struct DictationSettingsTests {
    static func settings(_ values: [String: String]) -> DictationSettings {
        DictationSettings { values[$0] }
    }

    static func main() {
        runSuite("dictation settings", [
            ("sounds are on unless switched off", {
                for (value, expected) in [("", true), ("on", true), ("OFF", false), ("no", false), ("onn", true), (" off ", false)] {
                    try expectEqual(settings(["sounds": value]).sounds, expected, "sounds=\(value)")
                }
            }),
            ("defaults apply without settings", {
                let empty = settings([:])
                try expectEqual(empty.microphone, "built-in")
                try expect(!empty.micStandby && !empty.pauseMedia && !empty.livePreview, "switches default off")
                try expectEqual(empty.idleUnloadMinutes, 0)
                try expectEqual(empty.vocabulary, [])
            }),
            ("a blank value restores the default", {
                try expectEqual(settings(["microphone": "  "]).microphone, "built-in")
                try expectEqual(settings(["microphone": " Yeti Nano "]).microphone, "Yeti Nano")
            }),
            ("switches take only explicit on values", {
                for (value, expected) in [("on", true), ("TRUE", true), ("1", true), ("yes", true), ("onn", false), ("off", false)] {
                    try expectEqual(settings(["mic-standby": value]).micStandby, expected, value)
                }
            }),
            ("idle unload is minutes, capped, off for anything else", {
                for (value, expected) in [("off", 0), ("never", 0), ("5", 5), ("0", 0), ("-3", 0), ("99999", 1440), ("abc", 0)] {
                    try expectEqual(settings(["idle-unload": value]).idleUnloadMinutes, expected, value)
                }
            }),
            ("the language is per model; Parakeet always detects", {
                let values = settings([
                    "language": "en", "language.whisper-turbo-q5": "de",
                    "language.nemotron-unified-0.6b": "en", "language.qwen3-asr-1.7b": "DE",
                    "language.parakeet-ultra": "de", "language.whisper-turbo": "unknown",
                ])
                try expectEqual(values.language(for: "whisper-turbo-q5"), "de")
                try expectEqual(values.language(for: "nemotron-unified-0.6b"), "en")
                try expectEqual(values.language(for: "qwen3-asr-1.7b"), "de")
                try expectEqual(values.language(for: "parakeet-ultra"), "auto")
                try expectEqual(values.language(for: "whisper-turbo"), "auto")
            }),
            ("vocabulary: notes, wide commas and special tokens", {
                try expectEqual(settings(["vocabulary": "Ada, MLX"]).vocabulary, ["Ada", "MLX"])
                try expectEqual(DictationSettings.parseVocabulary("Ada<|endoftext|>, <|nospeech|>, C# # notes"), ["Ada", "C#"])
                try expectEqual(DictationSettings.parseVocabulary("東京、大阪，札幌 , ,"), ["東京", "大阪", "札幌"])
                try expectEqual(DictationSettings.parseVocabulary("#hashtag, x"), ["#hashtag", "x"])
            }),
            ("the selected model is a user default; an earlier build's file is taken over once", {
                let suite = "com.localvoice.tests.\(UUID().uuidString)"
                let store = UserDefaults(suiteName: suite)!
                defer { store.removePersistentDomain(forName: suite) }
                let file = scratchDirectory("selection").appendingPathComponent("selected-model")
                try expect(SelectedModel.current(in: store) == nil, "nothing chosen yet")
                // The file of an earlier build becomes the setting, and goes.
                try Data("parakeet-ultra\n".utf8).write(to: file)
                SelectedModel.migrate(from: file, into: store)
                try expectEqual(SelectedModel.current(in: store), "parakeet-ultra")
                try expectEqual(store.string(forKey: "model"), "parakeet-ultra", "`defaults read … model` shows it")
                try expect(!FileManager.default.fileExists(atPath: file.path), "the file stays behind")
                // Clearing the defaults resets the model: nothing brings the old choice back.
                store.removeObject(forKey: "model")
                SelectedModel.migrate(from: file, into: store)
                try expect(SelectedModel.current(in: store) == nil, "the reset choice came back")
                // A choice in the defaults wins over a leftover file.
                SelectedModel.save("qwen3-asr-1.7b", in: store)
                try Data("whisper-turbo".utf8).write(to: file)
                SelectedModel.migrate(from: file, into: store)
                try expectEqual(SelectedModel.current(in: store), "qwen3-asr-1.7b")
                try expect(!FileManager.default.fileExists(atPath: file.path), "the leftover file stays behind")
                // An unknown model, in the file or written by hand, is no choice.
                store.removeObject(forKey: "model")
                try Data("whisper-turbo-coreml".utf8).write(to: file)
                SelectedModel.migrate(from: file, into: store)
                try expect(SelectedModel.current(in: store) == nil, "an unknown model was taken over")
                store.set("../../etc", forKey: "model")
                try expect(SelectedModel.current(in: store) == nil, "an invalid value was accepted")
                store.set(" whisper-turbo-q5 ", forKey: "model")
                try expectEqual(SelectedModel.current(in: store), "whisper-turbo-q5")
            }),
        ])
    }
}
