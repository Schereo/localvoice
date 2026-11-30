import Darwin
import Foundation

// The app's model store on the command line, for development and the smoke tests:
//
//   localvoice-models status            JSON: every model, its state, size and path
//   localvoice-models resolve MODEL     the verified directory, or exit 1
//   localvoice-models download MODEL    progress on stderr, the directory on stdout
//   localvoice-models remove MODEL      removes LocalVoice's copy
//
// LOCALVOICE_MODELS_DIR picks the store (default: the app's,
// ~/Library/Application Support/LocalVoice/Models) and LOCALVOICE_ENGINE the engine
// helper, which download requires. Ctrl-C or SIGTERM cancels a download and removes
// its staging directory. Build:
//
//   xcrun swiftc -O -parse-as-library src/localvoice-model-catalog.swift \
//     src/localvoice-model-store.swift scripts/localvoice-models.swift -o localvoice-models
@main
private struct LocalVoiceModels {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let environment = ProcessInfo.processInfo.environment
        let engine = environment["LOCALVOICE_ENGINE"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        // This tool always honours LOCALVOICE_MODELS_DIR; the app only in dev builds.
        let directory = environment["LOCALVOICE_MODELS_DIR"].flatMap {
            $0.isEmpty ? nil : URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true)
        }
        let store = ModelStore(directory: directory ?? ModelStore.defaultDirectory(), engine: engine)
        do {
            switch (arguments.first, arguments.count) {
            case ("status"?, 1):
                print(status(store))
            case ("resolve"?, 2):
                print(try store.resolve(arguments[1]).path)
            case ("download"?, 2):
                print(try download(store, arguments[1]).path)
            case ("remove"?, 2):
                print(try store.remove(arguments[1]) ? "removed" : "not installed")
            default:
                FileHandle.standardError.write(Data("usage: localvoice-models status | resolve MODEL | download MODEL | remove MODEL\n".utf8))
                exit(2)
            }
        } catch {
            FileHandle.standardError.write(Data("localvoice-models: \(error.localizedDescription)\n".utf8))
            exit(error as? ModelStoreError == .cancelled ? 130 : 1)
        }
    }

    private static func status(_ store: ModelStore) -> String {
        let rows: [[String: Any]] = store.status().map { row in
            ["id": row.id, "name": row.name, "bytes": row.bytes, "present_bytes": row.presentBytes,
             "source": row.source, "revision": row.revision,
             "status": "\(row.state)", "path": row.path?.path ?? NSNull(), "removable": row.removable,
             "available": row.availabilityReason == nil, "availability_reason": row.availabilityReason ?? ""]
        }
        let data = try! JSONSerialization.data(withJSONObject: ["store": store.directory.path, "models": rows],
                                               options: [.prettyPrinted, .sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private static func download(_ store: ModelStore, _ id: String) throws -> URL {
        let cancellation = ModelStoreCancellation()
        let signals = [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { cancellation.cancel() }
            source.resume()
            return source
        }
        defer { signals.forEach { $0.cancel() } }
        let started = Date()
        let url = try store.download(id, cancellation: cancellation) { downloaded, total in
            let seconds = max(Date().timeIntervalSince(started), 0.001)
            let line = String(format: "\r%@: %.1f of %.1f MB (%.0f %%), %.1f MB/s", id, Double(downloaded) / 1e6,
                              Double(total) / 1e6, 100 * Double(downloaded) / Double(max(total, 1)),
                              Double(downloaded) / 1e6 / seconds)
            FileHandle.standardError.write(Data(line.utf8))
        }
        FileHandle.standardError.write(Data(String(format: "\n%@: done in %.1f s\n", id, Date().timeIntervalSince(started)).utf8))
        return url
    }
}
