import CoreML
import Darwin
import FluidAudio
import Foundation

@main
enum Worker {
    static func main() async {
        let output: FileHandle
        do {
            output = try isolateOutput()
        } catch {
            exit(EXIT_FAILURE)
        }

        AppLogger.mirrorsToConsole = false
        AppLogger.minimumLevel = .fault

        let handle: @Sendable (Data) async throws -> Response
        var reader = LineReader()
        var finish: () -> Void = {}
        do {
            let arguments = CommandLine.arguments
            // Whisper also takes the model file's name and size in the directory, as the
            // caller's manifest pins them; without them it takes the one ggml-*.bin there.
            // Nemotron Unified takes its language, which it loads with the encoder.
            let nemotronVariants = ["nemotron-unified", "nemotron-unified-streaming"]
            let usage = "Usage: localvoice-engine <ultra|redux|nemotron-unified|nemotron-unified-streaming|qwen|whisper> <absolute model directory>"
                + " [<Whisper model file> <its size in bytes> | <Nemotron Unified language: de|en|auto>]"
            guard arguments.count == 3 || (arguments.count == 5 && arguments[1] == "whisper")
                    || (arguments.count == 4 && nemotronVariants.contains(arguments[1])),
                  arguments[2].hasPrefix("/") else {
                throw WorkerError.message(usage)
            }
            let variant = arguments[1]
            let directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
            switch variant {
            case "nemotron-unified":
                let language = try DictationLanguage(argument: arguments.count == 4 ? arguments[3] : "auto")
                let session = try await NemotronUnifiedSession.load(from: directory, language: language)
                handle = { try await .result(session.handle($0)) }
            case "nemotron-unified-streaming":
                let language = try DictationLanguage(argument: arguments.count == 4 ? arguments[3] : "auto")
                let session = try await NemotronStreamingSession.load(from: directory, language: language)
                handle = { try await .result(session.handle($0)) }
            case "qwen":
                let session = try await QwenSession.load(from: directory)
                handle = { data in
                    let request = try QwenRequest.decode(data)
                    return try await .result(session.transcribe(request))
                }
                reader = LineReader(limit: QwenRequest.maximumLineBytes)
            case "whisper":
                var pinned: (file: String, size: Int64)?
                if arguments.count == 5 {
                    guard let size = Int64(arguments[4]), size > 0 else { throw WorkerError.message(usage) }
                    pinned = (arguments[3], size)
                }
                let session = try WhisperSession.load(from: directory, file: pinned?.file, size: pinned?.size)
                handle = { data in
                    let request = try WhisperRequest.decode(data)
                    let transcript = try session.transcribe(request)
                    return .result(transcript.text, language: transcript.language)
                }
                reader = LineReader(limit: WhisperRequest.maximumLineBytes,
                                    maximumSeconds: WhisperRequest.maximumSeconds)
                finish = session.close
            default:
                handle = try loadParakeet(variant: variant, directory: directory)
                reader = LineReader(limit: ParakeetRequest.maximumLineBytes)
            }
        } catch {
            let backend = switch CommandLine.arguments.dropFirst().first {
            case "nemotron-unified", "nemotron-unified-streaming": "Nemotron"
            case "qwen": "Qwen3-ASR"
            case "whisper": "Whisper"
            default: "Parakeet"
            }
            try? send(.failure("\(backend) startup failed: \(error.localizedDescription)"), to: output)
            exit(EXIT_FAILURE)
        }

        do {
            try await serve(output: output, reader: reader, handle: handle)
            finish()
        } catch {
            // Broken I/O ends the session. Do not try to write a second response.
            finish()
            exit(EXIT_FAILURE)
        }
    }

    private static func loadParakeet(
        variant: String, directory: URL
    ) throws -> @Sendable (Data) async throws -> Response {
        let version: AsrModelVersion
        switch variant {
        case "ultra": version = .ultra
        case "redux": version = .redux
        default:
            throw WorkerError.message("Unknown ASR variant; expected ultra, redux, nemotron-unified, qwen, or whisper")
        }
        // Keep the smaller components on CPU and avoid Neural Engine compilation.
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let models = try AsrModels.loadLocal(
            from: directory, version: version, configuration: configuration,
            encoderPrecision: .int8, encoderComputeUnits: .cpuAndGPU
        )
        let manager = AsrManager(models: models)
        // FluidAudio's default of 4.5 breaks words that merely start like a term.
        let vocabularyWeight: Float = 3
        return { data in
            let request = try ParakeetRequest.decode(data)
            func text(favouring vocabulary: [String]) async throws -> String {
                await manager.setCustomVocabulary(vocabulary.map { CustomVocabularyTerm(text: $0, weight: vocabularyWeight) })
                var state = try TdtDecoderState(decoderLayers: version.decoderLayers)
                return try await manager.transcribe(request.samples, decoderState: &state).text
            }
            // The bias can turn silence into words, so it only applies where the model hears some.
            let plain = try await text(favouring: [])
            if request.vocabulary.isEmpty || plain.isEmpty { return .result(plain) }
            return .result(try await text(favouring: request.vocabulary))
        }
    }

    private static func isolateOutput() throws -> FileHandle {
        // Save the parent's stdout for JSON only. Redirect both standard streams before any
        // Core ML or MLX work; prints and native logs must not corrupt JSON or block on a log pipe.
        let protocolFD = fcntl(STDOUT_FILENO, F_DUPFD_CLOEXEC, 3)
        guard protocolFD >= 0 else { throw WorkerError.system("dup stdout", errno) }
        let output = FileHandle(fileDescriptor: protocolFD, closeOnDealloc: true)
        let sink = open("/dev/null", O_WRONLY | O_CLOEXEC)
        guard sink >= 0 else { throw WorkerError.system("open /dev/null", errno) }
        defer { if sink > STDERR_FILENO { close(sink) } }
        guard dup2(sink, STDOUT_FILENO) >= 0, dup2(sink, STDERR_FILENO) >= 0 else {
            throw WorkerError.system("redirect output", errno)
        }
        return output
    }
}
