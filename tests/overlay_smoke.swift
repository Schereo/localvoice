import AppKit

// Compiled with src/ctrlspeak-overlay.swift (-D OVERLAY_EMBEDDED) by scripts/check.sh.
// Drives the reusable recording pill through whole dictations and checks that its window
// always has room for the capsule and its shadow: a window narrower than the capsule cuts
// the pill off into a grey rectangle. The pill shows at the bottom of the screen meanwhile.

@MainActor
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        FileHandle.standardError.write(Data("overlay_smoke.swift:\(line): \(message)\n".utf8))
        exit(1)
    }
}

@MainActor
func wait(_ seconds: TimeInterval) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

/// The capsule lies inside the window with the shadow margin free on both sides and below.
@MainActor
func checkRoom(_ pill: OverlayController, _ step: String, line: Int = #line) {
    let margin: CGFloat = 28
    let (panel, capsule) = pill.layout
    check(
        capsule.minX >= margin - 0.5 && capsule.maxX <= panel.width - margin + 0.5
            && capsule.minY >= margin - 0.5 && capsule.maxY <= panel.height - margin + 0.5,
        "\(step): capsule \(capsule) does not fit the window \(panel)", line: line
    )
}

@MainActor
func checkRecordingPill(_ pill: OverlayController, _ step: String, line: Int = #line) {
    check(pill.isVisible, "\(step): the pill is not showing", line: line)
    let capsule = pill.layout.capsule
    check(abs(capsule.width - 240) < 1 && abs(capsule.height - 44) < 1,
          "\(step): the recording capsule is \(capsule.size)", line: line)
    checkRoom(pill, step, line: line)
}

@main
struct OverlaySmoke {
    @MainActor
    static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let pill = OverlayController(embedded: true)

        pill.handleCommand("show")
        wait(0.7)
        checkRecordingPill(pill, "first recording")

        // Live text makes the pill taller; "Copied" then hugs its text, far narrower than
        // the recording pill, and the window shrinks with it.
        pill.handleCommand("partial Live text grows the pill upward")
        wait(0.4)
        checkRoom(pill, "live text")
        pill.handleCommand("state processing")
        pill.handleCommand("state clipboard")
        wait(0.5)
        checkRoom(pill, "copied")
        check(pill.layout.capsule.width < 200, "copied: expected a narrow capsule, got \(pill.layout.capsule)")
        wait(2.2)
        check(!pill.isVisible, "the pill did not fold away after the result")

        pill.handleCommand("arm")
        wait(0.1)
        pill.handleCommand("show")
        wait(0.15)
        // Mid-grow the spring overshoots a few points into the shadow margin.
        let growing = pill.layout
        check(growing.capsule.minX >= 12 && growing.capsule.maxX <= growing.panel.width - 12,
              "second recording, growing: capsule \(growing.capsule) does not fit the window \(growing.panel)")
        wait(0.6)
        checkRecordingPill(pill, "second recording")

        // The same with the pill taken down at once instead of folding away.
        pill.handleCommand("partial Live text grows the pill upward")
        wait(0.3)
        pill.handleCommand("state clipboard")
        wait(0.4)
        pill.hideNow()
        pill.handleCommand("show")
        wait(0.7)
        checkRecordingPill(pill, "recording after hide")

        // A notice (another microphone records) comes with "show" and takes the place of
        // the live text; the next recording has none.
        pill.hideNow()
        pill.handleCommand("arm")
        wait(0.1)
        pill.handleCommand("show Shure MV7 not connected — using MacBook Pro Microphone")
        wait(0.8)
        checkRoom(pill, "notice")
        check(pill.layout.capsule.height > 50, "notice: the pill did not grow for its line, got \(pill.layout.capsule)")
        pill.hideNow()
        pill.handleCommand("show")
        wait(0.7)
        checkRecordingPill(pill, "recording after a notice")

        // A two-line result is wider and taller than what the window held.
        pill.handleCommand("detail Some audio could not be transcribed")
        pill.handleCommand("state failed")
        wait(0.5)
        checkRoom(pill, "two-line result")
        pill.hideNow()
        print("overlay smoke: ok")
    }
}
