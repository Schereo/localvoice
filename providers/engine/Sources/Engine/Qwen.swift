import Foundation
import MLX
import Qwen3ASR

/// Qwen3-ASR 1.7B (8-bit) on MLX. All inference runs on the main actor: one decoding
/// thread, as MLX expects, and requests are served one at a time anyway.
@MainActor
final class QwenSession {
    /// The files speech-swift reads. It loads every `*.safetensors` in the directory and
    /// needs no index for a single file; LocalVoice's model store refuses extra ones.
    static let requiredFiles = ["model.safetensors", "vocab.json", "merges.txt", "tokenizer_config.json"]

    private let model: Qwen3ASRModel

    private init(model: Qwen3ASRModel) {
        self.model = model
    }

    static func load(from directory: URL) async throws -> QwenSession {
        for name in requiredFiles {
            let path = directory.appendingPathComponent(name).path
            guard FileManager.default.isReadableFile(atPath: path) else {
                throw WorkerError.message("Missing Qwen3-ASR file at \(path)")
            }
        }
        // The model ID only selects the 1.7B 8-bit architecture. Offline mode never touches
        // the network: it checks that weights exist in `cacheDir` and loads them from there.
        let model = try await Qwen3ASRModel.fromPretrained(
            modelId: Qwen3ASRModel.largeModelId, cacheDir: directory, offlineMode: true
        )
        let session = QwenSession(model: model)
        // The first decode compiles the Metal kernels (about a second); pay that before
        // ready, not on the first dictation.
        _ = try session.transcribe(QwenRequest(
            samples: [Float](repeating: 0, count: 16_000), language: .auto, context: ""
        ))
        return session
    }

    func transcribe(_ request: QwenRequest) throws -> String {
        // MLX keeps freed buffers for reuse; hand them back after every decode, as the
        // Python backend did, so the cache cannot grow between dictations.
        defer { Memory.clearCache() }
        let options = Qwen3DecodingOptions(
            maxTokens: request.maximumTokens,
            language: request.language.name,
            context: request.context.isEmpty ? nil : request.context,
            // speech-swift blocks repeated 3-grams above 15 s by default. mlx-qwen3-asr
            // does not, and real dictation repeats phrases ("eins, zwei, drei, eins, zwei,
            // drei"); keep plain greedy decoding, bounded by the token cap instead.
            longInputThresholdSeconds: .infinity
        )
        let text = try model.transcribeThrowing(audio: request.samples, sampleRate: 16_000, options: options)
        // mlx-qwen3-asr also stops decoding once a loop repeats 20 times; speech-swift
        // runs on to the token cap, so the text is repaired here the same way.
        return QwenText.collapsingRepetitions(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
