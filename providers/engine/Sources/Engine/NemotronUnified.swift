import CoreML
import FluidAudio
import Foundation

/// Offline decoding with NVIDIA's Nemotron Labs Unified ASR 0.6B (25 European languages).
///
/// The language prompt is part of the loaded encoder state in FluidAudio 0.18.4, so a
/// helper serves one language; the service starts a new helper when the language changes.
actor NemotronUnifiedSession {
    private let manager: UnifiedAsrManager

    private init(manager: UnifiedAsrManager) {
        self.manager = manager
    }

    static func load(from root: URL, language: DictationLanguage) async throws -> NemotronUnifiedSession {
        let directory = root.appendingPathComponent("coreml", isDirectory: true)
        let family = UnifiedModelFamily.nemotronMultilingual(language.unifiedLanguage)
        for name in [
            family.offlineEncoderFile(precision: .int8), family.decoderFile, family.jointDecisionFile,
        ] {
            var isDirectory: ObjCBool = false
            let path = directory.appendingPathComponent(name).path
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw WorkerError.message("Missing compiled Nemotron Unified asset at \(path)")
            }
        }
        // FluidAudio keeps the decoder and joint on the CPU and moves the int8
        // encoder from `.all` to CPU + Neural Engine; on the GPU its quantized ops fail.
        let manager = UnifiedAsrManager(
            config: UnifiedConfig(family: family), encoderPrecision: .int8
        )
        try await manager.loadModels(from: directory)
        return NemotronUnifiedSession(manager: manager)
    }

    func handle(_ data: Data) async throws -> String {
        try await manager.transcribe(PCMRequest.decode(data))
    }
}

extension DictationLanguage {
    var unifiedLanguage: NemotronUnifiedLanguage {
        switch self {
        case .de: .de
        case .en: .en
        case .auto: .auto
        }
    }
}
