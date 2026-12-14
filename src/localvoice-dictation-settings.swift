import Foundation

// The settings dictation reads, straight from the app's user defaults (readSetting),
// with the defaults the Python service had (utils/localvoice_config.py). Each value is
// read when it is used: a language at the start of a recording, the vocabulary per
// request, sounds and media pause per recording, standby and the microphone when they
// change (DictationService.applySettings).

struct DictationSettings {
    static let defaults: [String: String] = [
        "microphone": "built-in",
        "mic-standby": "off",
        "pause-media": "off",
        "vocabulary": "",
        "live-preview": "off",
        "sounds": "on",
        "idle-unload": "off",
    ]
    static let languages: Set<String> = ["de", "en", "auto"]
    /// The models that take a language hint; Parakeet always detects.
    static let languageModels: Set<String> = ["whisper-turbo", "whisper-turbo-q5",
                                              "nemotron-unified-0.6b", "nemotron-unified-streaming", "qwen3-asr-1.7b"]
    private static let truthy: Set<String> = ["on", "true", "1", "yes"]
    private static let falsy: Set<String> = ["off", "false", "0", "no"]

    var read: (String) -> String?

    init(read: @escaping (String) -> String?) {
        self.read = read
    }

    /// The stored value, else the default; nil for neither.
    func effective(_ key: String) -> String? {
        if let value = read(key)?.trimmingCharacters(in: .whitespaces), !value.isEmpty { return value }
        return Self.defaults[key].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// On only for an explicit on value ("on", "true", "1", "yes").
    func flag(_ key: String) -> Bool {
        Self.truthy.contains((effective(key) ?? "").lowercased())
    }

    var micStandby: Bool { flag("mic-standby") }
    var pauseMedia: Bool { flag("pause-media") }
    var livePreview: Bool { flag("live-preview") }

    /// Sounds stay on unless switched off explicitly; a typo keeps the default.
    var sounds: Bool { !Self.falsy.contains((effective("sounds") ?? "").lowercased()) }

    /// Minutes of inactivity before the model is unloaded; 0 never unloads.
    var idleUnloadMinutes: Int {
        let raw = (effective("idle-unload") ?? "off").lowercased()
        if ["", "off", "false", "0", "no", "never"].contains(raw) { return 0 }
        guard let minutes = Int(raw) else { return 0 }
        return max(0, min(minutes, 1440))
    }

    var microphone: String { effective("microphone") ?? "built-in" }

    /// A model's language: its own choice where it takes one, else automatic.
    func language(for model: String) -> String {
        guard Self.languageModels.contains(model) else { return "auto" }
        let legacyLanguage = SelectedModel.supportsStreaming(model) ? effective("language.nemotron-unified-0.6b") : nil
        let value = (effective("language.\(model)") ?? legacyLanguage ?? "").lowercased()
        return Self.languages.contains(value) ? value : "auto"
    }

    /// The words the transcriber should spell correctly, parsed the way people write
    /// such lists: an inline " # ..." note is dropped (the space keeps "C#"), fullwidth
    /// and ideographic commas separate entries too, and Whisper special-token strings
    /// ("<|endoftext|>") are removed rather than failing every request.
    var vocabulary: [String] { Self.parseVocabulary(effective("vocabulary") ?? "") }

    static func parseVocabulary(_ raw: String) -> [String] {
        var text = raw
        if let note = text.range(of: #"\s+#"#, options: .regularExpression) {
            text = String(text[..<note.lowerBound])
        }
        var words: [String] = []
        for entry in text.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "、" }) {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let cleaned = trimmed.replacingOccurrences(of: #"<\|[^<>|]*\|>"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { words.append(cleaned) }
        }
        return words
    }
}

/// The model dictation starts with: a setting like the others (`model` in the user
/// defaults), written once a chosen model has loaded. Earlier builds kept it in a file,
/// `selected-model` in the app's data directory.
enum SelectedModel {
    static let key = "model"
    static let allowed = ["whisper-turbo", "whisper-turbo-q5", "parakeet-ultra", "parakeet-redux",
                          "nemotron-unified-0.6b", "nemotron-unified-streaming", "qwen3-asr-1.7b"]

    static func supportsStreaming(_ model: String?) -> Bool { model == "nemotron-unified-streaming" }

    /// The stored choice, if it names a model this build knows.
    static func current(in store: UserDefaults) -> String? {
        guard let value = store.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines),
              allowed.contains(value) else { return nil }
        return value
    }

    static func save(_ model: String, in store: UserDefaults) {
        store.set(model, forKey: key)
    }

    /// Takes the choice over from the file of an earlier build, once: a choice already in
    /// the defaults wins, and the file goes either way, so that clearing the defaults
    /// really resets the model.
    static func migrate(from file: URL, into store: UserDefaults) {
        guard let data = try? Data(contentsOf: file) else { return }
        let value = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if store.object(forKey: key) == nil, allowed.contains(value) { save(value, in: store) }
        try? FileManager.default.removeItem(at: file)
    }
}
