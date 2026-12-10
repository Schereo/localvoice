import Darwin
import Foundation

// MicCapture against a stand-in for ctrlspeak-mic (this binary as `--fake-mic`, through a
// /bin/sh wrapper), and the device setting. Ports the capture cases of
// tests/test_recording_boundaries.py and utils/audio.resolve_input_device.

enum FakeMic {
    static func run(_ arguments: [String]) -> Never {
        let environment = ProcessInfo.processInfo.environment
        let mode = environment["FAKE_MIC_MODE"] ?? "normal"
        let log = environment["FAKE_MIC_LOG"].flatMap { FileHandle(forWritingAtPath: $0) }
        _ = try? log?.seekToEnd()
        func say(_ line: String) { FileHandle.standardError.write(Data((line + "\n").utf8)) }
        func record(_ line: String) { log?.write(Data((line + "\n").utf8)) }
        let device = arguments.count > 3 ? arguments[3] : "-"
        if mode == "fail" {
            say("open-failed: no input device available")
            exit(1)
        }
        if device == "--standby" {
            say("standby")
            guard let line = readLine() else { exit(0) }
            record("standby " + line)
            if mode == "die-standby" { exit(0) }
        } else {
            record("new " + device)
        }
        if mode == "hang" {
            sleep(30)
            exit(0)
        }
        say("ready")
        var block = [Float](repeating: 0.25, count: 1024)
        while true {
            let ok = block.withUnsafeMutableBytes { Darwin.write(1, $0.baseAddress, $0.count) == $0.count }
            if !ok { exit(0) }
            usleep(20_000)
            block[0] += 1
        }
    }
}

final class MicFixture {
    let root = scratchDirectory("mic")
    let helper: URL
    let log: URL

    init(mode: String = "normal") {
        helper = root.appendingPathComponent("ctrlspeak-mic")
        log = root.appendingPathComponent("capture.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let me = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
        try? "#!/bin/sh\nexec '\(me)' --fake-mic \"$@\"\n".write(to: helper, atomically: true, encoding: .utf8)
        chmod(helper.path, 0o700)
        setMode(mode)
    }

    func setMode(_ mode: String) {
        setenv("FAKE_MIC_MODE", mode, 1)
        setenv("FAKE_MIC_LOG", log.path, 1)
    }

    var lines: [String] { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }

    func capture() -> MicCapture {
        let capture = MicCapture(helper: helper)
        capture.device = "MacBook Air-Mikrofon"
        return capture
    }
}

func alive(_ pid: pid_t?) -> Bool { pid.map { kill($0, 0) == 0 } ?? false }

@main
struct CaptureTests {
    static func main() {
        if CommandLine.arguments.dropFirst().first == "--fake-mic" {
            FakeMic.run(Array(CommandLine.arguments.dropFirst(2)))
        }
        signal(SIGPIPE, SIG_IGN)
        runSuite("capture", [
            ("a recording opens the device in the prewarmed helper and readies the next", {
                let fixture = MicFixture()
                let capture = fixture.capture()
                defer { capture.close(); capture.discardStandby() }
                capture.prewarm()
                let standby = capture.standbyPID
                try expect(standby != nil, "a standby helper waits")
                try capture.open(prepareNext: true)
                try expectEqual(capture.activePID, standby, "the standby helper captures")
                try expectEqual(fixture.lines, ["standby open MacBook Air-Mikrofon"])
                try expect(eventually { capture.standbyPID != nil }, "the next standby helper is prepared")
                try expect(capture.standbyPID != standby, "a new one")
                capture.close()
                try expect(!alive(standby), "closing kills the helper and releases the microphone")
                try expect(!capture.isOpen, "closed")
            }),
            ("captured blocks reach the pipeline in order", {
                let fixture = MicFixture()
                let capture = fixture.capture()
                defer { capture.close() }
                let blocks = Shared<[[Float]]>([])
                capture.onChunk = { block in blocks.mutate { $0.append(block) } }
                let closed = Shared(0)
                capture.onClose = { closed.mutate { $0 += 1 } }
                try capture.open()
                try expect(eventually { blocks.value.count >= 3 }, "blocks arrive")
                let first = blocks.value.prefix(3)
                try expect(first.allSatisfy { $0.count == 1024 }, "1024 samples each")
                try expectEqual(first.map { $0[0] }, [0.25, 1.25, 2.25])
                try expectEqual(fixture.lines, ["new MacBook Air-Mikrofon"])
                capture.close()
                try expectEqual(closed.value, 1)
            }),
            ("a dead standby helper falls back to a new capture process", {
                let fixture = MicFixture(mode: "die-standby")
                let capture = fixture.capture()
                defer { capture.close() }
                let warnings = Shared<[String]>([])
                DictationLog.shared.sink = { level, message in if level == .warning { warnings.mutate { $0.append(message) } } }
                defer { DictationLog.shared.sink = nil }
                capture.prewarm()
                try capture.open()
                try expectEqual(fixture.lines, ["standby open MacBook Air-Mikrofon", "new MacBook Air-Mikrofon"])
                try expect(warnings.value.contains { $0.contains("Standby capture process was gone") }, "warned")
                try expect(capture.standbyPID == nil, "no standby left")
            }),
            ("a prewarm racing standby mode cannot revive a discarded helper", {
                let fixture = MicFixture()
                let capture = fixture.capture()
                defer { capture.discardStandby() }
                capture.discardStandby()
                // The background prewarm of an earlier open, arriving late:
                try capture.open(prepareNext: true)
                capture.close()
                usleep(200_000)
                try expect(capture.standbyPID == nil, "no helper came back")
                capture.prewarm()  // explicit: standby turned off again
                try expect(capture.standbyPID != nil, "an explicit prewarm works")
            }),
            ("a failed or silent open is an error, never dead air", {
                let fixture = MicFixture(mode: "fail")
                let capture = fixture.capture()
                do {
                    try capture.open()
                    throw TestFailure(description: "opened")
                } catch let CaptureError.openFailed(reason) {
                    try expectEqual(reason, "no input device available")
                }
                fixture.setMode("hang")
                capture.startTimeout = 0.3
                do {
                    try capture.open()
                    throw TestFailure(description: "opened")
                } catch CaptureError.timedOut {}
                try expect(!capture.isOpen, "nothing is left capturing")
                let missing = MicCapture(helper: fixture.root.appendingPathComponent("missing"))
                do { try missing.open(); throw TestFailure(description: "opened") } catch CaptureError.helperMissing {}
            }),
            ("restarting on another device reopens only a running capture", {
                let fixture = MicFixture()
                let capture = fixture.capture()
                defer { capture.close() }
                try capture.restart(device: "Shure MV7")
                try expect(!capture.isOpen && fixture.lines.isEmpty, "idle capture stays closed")
                try capture.open()
                try capture.restart(device: nil)
                try expect(capture.isOpen, "reopened")
                try expectEqual(fixture.lines, ["new Shure MV7", "new -"])
            }),
            ("the microphone setting resolves to a device name", {
                let devices = { ["AirPods Pro", "MacBook Pro-Mikrofon", "Shure MV7"] }
                typealias Choice = InputDevices.Choice
                try expectEqual(InputDevices.resolve("system", devices: devices), Choice(), "system default")
                try expectEqual(InputDevices.resolve("built-in", devices: devices), Choice(device: "MacBook Pro-Mikrofon"))
                try expectEqual(InputDevices.resolve("Built-In", devices: { ["Studio Display", "Mac Studio Microphone"] }),
                                Choice(device: "Mac Studio Microphone"))
                try expectEqual(InputDevices.resolve(" shure ", devices: devices), Choice(device: "Shure MV7"))
                try expectEqual(InputDevices.resolve("built-in", devices: { ["AirPods Pro"] }), Choice(), "no built-in")
            }),
            ("a microphone that is not connected gives way to the built-in one, then the default", {
                typealias Choice = InputDevices.Choice
                let away = InputDevices.resolve(" Yeti Nano ", devices: { ["AirPods Pro", "MacBook Pro-Mikrofon"] })
                try expectEqual(away, Choice(device: "MacBook Pro-Mikrofon", missing: "Yeti Nano"))
                try expectEqual(away.notice, "Yeti Nano not connected — using MacBook Pro-Mikrofon")
                let noBuiltIn = InputDevices.resolve("Yeti Nano", devices: { ["AirPods Pro"] })
                try expectEqual(noBuiltIn, Choice(device: nil, missing: "Yeti Nano"), "never the AirPods by name")
                try expectEqual(noBuiltIn.notice, "Yeti Nano not connected — using the default microphone")
                // Back again: the setting never changed.
                let back = InputDevices.resolve("Yeti Nano", devices: { ["MacBook Pro-Mikrofon", "Yeti Nano"] })
                try expectEqual(back, Choice(device: "Yeti Nano"))
                try expect(back.notice == nil, "nothing to say")
            }),
        ])
    }
}
