import Foundation

// Compiled with src/localvoice-shortcuts.swift by scripts/check.sh. Covers what
// needs no keyboard: the config parser, tap counting, what the event tap makes of
// the events its callback hands over, and the service channel.

nonisolated(unsafe) var config: [String: String] = [:]
func readSetting(_ key: String) -> String? { config[key] }

func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        FileHandle.standardError.write(Data("shortcuts_smoke.swift:\(line): \(message)\n".utf8))
        exit(1)
    }
}

/// The events a KeyboardTap delivered, in order.
final class Delivered: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func append(_ event: TapEvent) {
        let text: String
        switch event {
        case .gesture: text = "gesture"
        case .chord(.pressed): text = "chord down"
        case let .chord(.released(clean)): text = clean ? "chord up" : "chord up, unclean"
        case let .chord(.ended(clean)): text = clean ? "chord ended" : "chord ended, unclean"
        case .chordInterrupted: text = "chord interrupted"
        case .tapInterrupted: text = "tap interrupted"
        case let .key(keyCode, _, down): text = "key \(keyCode) \(down ? "down" : "up")"
        }
        lock.lock()
        events.append(text)
        lock.unlock()
    }

    func take() -> [String] {
        lock.lock()
        defer { events = []; lock.unlock() }
        return events
    }
}

/// The tap's logic behind its callback, fed the events a keyboard would produce.
func checkKeyboardTap() {
    // Each with its device-dependent bit, as a left Control or Command key sets it.
    let control: UInt64 = 0x40001, command: UInt64 = 0x100008
    func modifier(_ keyCode: Int64, _ flags: UInt64, at time: TimeInterval) -> TapInput {
        TapInput(kind: .flagsChanged, keyCode: keyCode, flags: flags, time: time)
    }
    let delivered = Delivered()
    let tap = KeyboardTap(watch: .init(gesture: .standard, chord: nil, keys: [53]), deliver: delivered.append)
    // Control three times; the releases in between do not count.
    for (index, time) in [0.0, 0.2, 0.4].enumerated() {
        tap.process(modifier(59, control, at: time))
        check(delivered.take() == (index == 2 ? ["gesture"] : []), "gesture after tap \(index + 1)")
        tap.process(modifier(59, 0, at: time + 0.05))
    }
    // A key in between starts the count over, and ordinary typing is not forwarded.
    tap.process(modifier(59, control, at: 2.0))
    tap.process(modifier(59, 0, at: 2.05))
    tap.process(TapInput(kind: .keyDown, keyCode: 0, time: 2.1))
    tap.process(TapInput(kind: .keyUp, keyCode: 0, time: 2.15))
    tap.process(modifier(59, control, at: 2.2))
    tap.process(modifier(59, 0, at: 2.25))
    tap.process(modifier(59, control, at: 2.4))
    check(delivered.take().isEmpty, "a key between the taps voids the gesture")
    // Watched keys are forwarded, their auto-repeats are not.
    tap.process(TapInput(kind: .keyDown, keyCode: 53, time: 3.0))
    tap.process(TapInput(kind: .keyDown, keyCode: 53, autorepeat: true, time: 3.1))
    tap.process(TapInput(kind: .keyUp, keyCode: 53, time: 3.2))
    check(delivered.take() == ["key 53 down", "key 53 up"], "watched key")
    // Too slow is no gesture: the times are the callback's, not the queue's.
    for time in [10.0, 10.6, 11.2] {
        tap.process(modifier(59, control, at: time))
        tap.process(modifier(59, 0, at: time + 0.05))
    }
    check(delivered.take().isEmpty, "slow taps are no gesture")

    // A modifier chord: down when both are held, up when one is let go.
    tap.setWatch(.init(gesture: nil, chord: [.control, .command], keys: []))
    tap.process(modifier(59, control, at: 20.0))
    tap.process(modifier(55, control | command, at: 20.1))
    check(delivered.take() == ["chord down"], "chord down")
    tap.process(modifier(55, control, at: 20.5))
    check(delivered.take() == ["chord up"], "chord up")
    tap.process(modifier(59, 0, at: 20.6))
    check(delivered.take() == ["chord ended"], "chord ended")
    // A click while it is held makes the release an unclean one.
    tap.process(modifier(59, control, at: 21.0))
    tap.process(modifier(55, control | command, at: 21.1))
    tap.process(TapInput(kind: .mouseDown, time: 21.2))
    tap.process(modifier(55, control, at: 21.3))
    check(delivered.take() == ["chord down", "chord up, unclean"], "a click voids the chord")
    tap.process(modifier(59, 0, at: 21.4))
    check(delivered.take() == ["chord ended, unclean"], "the voided chord ends unclean")
    // macOS switched the tap off while the chord was held: the hold must end.
    tap.process(modifier(59, control, at: 22.0))
    tap.process(modifier(55, control | command, at: 22.1))
    tap.process(TapInput(kind: .tapDisabled, time: 22.2))
    check(delivered.take() == ["chord down", "chord up, unclean", "tap interrupted"], "a disabled tap ends a held chord")

    tap.setWatch(.init(gesture: nil, chord: .fn, keys: [], catchChordInterruption: true,
                       allowAdditionalModifiersWhileDown: true))
    let fn: UInt64 = 0x800000
    tap.process(modifier(63, fn, at: 25))
    tap.process(modifier(55, fn | command, at: 25.5))
    check(delivered.take() == ["chord down", "chord interrupted"], "an extra modifier does not release Fn")
    tap.process(modifier(55, fn, at: 25.6))
    tap.process(modifier(63, 0, at: 25.7))
    check(delivered.take() == ["chord up, unclean", "chord ended, unclean"], "only releasing Fn ends its hold")

}

@main
struct ShortcutsSmoke {
    @MainActor
    static func main() {
        // Same acceptance as utils/localvoice_config.parse_hotkey.
        check(ModifierTapHotkey(config: "ctrl,3") == ModifierTapHotkey(modifier: .ctrl, taps: 3), "ctrl,3")
        check(ModifierTapHotkey(config: " CMD, 2 ") == ModifierTapHotkey(modifier: .cmd, taps: 2), "CMD, 2")
        for invalid in ["cmd ,2", "alt,5", "shift,1", "ctrl", "", "ctrl,x"] {
            check(ModifierTapHotkey(config: invalid) == nil, "accepted '\(invalid)'")
        }
        // Key combinations: modifiers in any order and spelling, written back canonically.
        check(Shortcut(config: "opt+space") == .combo(KeyCombo(keyCode: 49, modifiers: .option)), "opt+space")
        check(Shortcut(config: "CMD + Shift + D")?.configValue == "shift+cmd+d", "canonical order")
        check(Shortcut(config: "cmd+,")?.configValue == "cmd+comma", "comma key")
        check(Shortcut(config: "f5") == .combo(KeyCombo(keyCode: 96, modifiers: [])), "function key")
        check(Shortcut(config: "ctrl+#16")?.configValue == "ctrl+y", "raw key code")
        check(Shortcut(config: "ctrl,3") == .taps(.standard), "tap gesture")
        for invalid in ["hyper+a", "cmd+", "cmd+nokey", "ctrl,9", "", "+a", "ctrl,3+a"] {
            check(Shortcut(config: invalid) == nil, "accepted shortcut '\(invalid)'")
        }
        for value in ["return", "escape", "alt+space", "ctrl+alt+shift+cmd+f12", "cmd,2", "fn", "fn,2", "fn+space",
                      "f5,2", "a,2", "space,2", "comma,2", "tab,2"] {
            check(Shortcut(config: value)?.configValue == value, "round trip '\(value)'")
        }

        // Modifiers alone: two or more, written canonically.
        check(Shortcut(config: "cmd+ctrl") == .chord([.control, .command]), "ctrl+cmd chord")
        check(Shortcut(config: "cmd+ctrl")?.configValue == "ctrl+cmd", "chord canonical order")
        check(Shortcut(config: "cmd+command") == nil, "one modifier twice is not a chord")

        // dictate, then the pre-1.5 hotkey key, then Control three times.
        check(DictationShortcut.current() == .chord(.fn), "default Fn shortcut")
        config["hotkey"] = "alt,2"
        check(DictationShortcut.current() == .taps(ModifierTapHotkey(modifier: .alt, taps: 2)), "hotkey is read")
        config["dictate"] = "alt+space"
        check(DictationShortcut.current() == Shortcut(config: "alt+space"), "dictate wins over hotkey")
        config["dictate"] = "nonsense"
        check(DictationShortcut.current() == .taps(ModifierTapHotkey(modifier: .alt, taps: 2)), "bad dictate falls back")
        config["dictate"] = "return"
        check(DictationShortcut.current() == .taps(ModifierTapHotkey(modifier: .alt, taps: 2)),
              "a refused dictate from the file falls back too")

        check(DictationShortcut.problem(with: Shortcut(config: "d")!) == nil, "plain letter accepted")
        check(DictationShortcut.problem(with: Shortcut(config: "shift+d")!) != nil, "Shift alone refused")
        check(DictationShortcut.problem(with: Shortcut(config: "return")!) != nil, "Return refused")
        check(DictationShortcut.problem(with: Shortcut(config: "f5")!) == nil, "F5 alone is fine")
        check(DictationShortcut.problem(with: Shortcut(config: "alt+space")!) == nil, "alt+space is fine")
        check(DictationShortcut.problem(with: Shortcut(config: "space")!) == nil, "bare space can start dictation")
        check(DictationShortcut.problem(with: Shortcut(config: "ctrl+cmd")!) == nil, "ctrl+cmd is fine")
        check(DictationShortcut.problem(with: Shortcut(config: "alt+escape")!) != nil, "Option+Esc quits, refused")
        let suite = "localvoice.shortcuts.\(UUID().uuidString)"
        let saved = UserDefaults(suiteName: suite)!
        defer { saved.removePersistentDomain(forName: suite) }
        saved.set("fn", forKey: DictationShortcut.configKey)
        saved.set("hold", forKey: DictationShortcut.modeKey)
        saved.set("on", forKey: "hybrid-streaming")
        DictationShortcut.migrateLiveText(in: saved)
        check(saved.string(forKey: "live-text") == "on" && saved.string(forKey: "dictate-mode") == "hybrid",
              "legacy hybrid streaming is preserved")
        check(saved.string(forKey: DictationShortcut.noticeKey) == "fn,2", "notice for retired automatic shortcut")
        saved.removeObject(forKey: DictationShortcut.noticeKey)
        saved.set("off", forKey: "live-text")
        DictationShortcut.migrateLiveText(in: saved)
        check(saved.string(forKey: "live-text") == "off" && saved.object(forKey: DictationShortcut.noticeKey) == nil,
              "migration runs once")

        // ⌃⌘: pressed when exactly both are held, released as soon as that ends,
        // ended once all are up; not clean if a key, click or another modifier came.
        var chord = ModifierChordDetector(chord: [.control, .command])
        check(chord.modifiersChanged(to: .control) == [], "one of two is nothing")
        check(chord.modifiersChanged(to: [.control, .command]) == [.pressed], "both held is the press")
        check(chord.modifiersChanged(to: .command) == [.released(clean: true)], "letting one go releases")
        check(chord.modifiersChanged(to: []) == [.ended(clean: true)], "all up ends it")
        _ = chord.modifiersChanged(to: [.control, .command])
        chord.otherInput()
        check(chord.modifiersChanged(to: []) == [.released(clean: false), .ended(clean: false)],
              "a key in between is not clean")
        _ = chord.modifiersChanged(to: [.control, .command])
        check(chord.modifiersChanged(to: [.control, .command, .shift]) == [.released(clean: false)],
              "an extra modifier is another shortcut")
        check(chord.modifiersChanged(to: [.control, .command]) == [], "no new press until all are up")
        check(chord.modifiersChanged(to: []) == [.ended(clean: false)], "and the sequence stays unclean")
        _ = chord.modifiersChanged(to: [.control, .shift])
        check(chord.modifiersChanged(to: [.control, .command, .shift]) == []
              && chord.modifiersChanged(to: [.control, .command]) == [], "arriving via a superset never presses")
        _ = chord.modifiersChanged(to: [])
        // Ctrl, a click, then Cmd: never all clean from the start.
        _ = chord.modifiersChanged(to: .control)
        chord.otherInput()
        check(chord.modifiersChanged(to: [.control, .command]) == [], "a click before the press voids it")
        _ = chord.modifiersChanged(to: [])
        // ⌃⌘, let go of ⌃, ⌘Space (Spotlight): the release was clean, the sequence not.
        _ = chord.modifiersChanged(to: [.control, .command])
        _ = chord.modifiersChanged(to: .command)
        chord.otherInput()
        check(chord.modifiersChanged(to: []) == [.ended(clean: false)], "⌘Space after ⌃⌘ is not a toggle")
        chord.otherInput()  // typing with nothing held changes nothing
        check(chord.modifiersChanged(to: [.command, .control]) == [.pressed], "fires again afterwards")
        _ = chord.modifiersChanged(to: [])
        var triple = ModifierChordDetector(chord: [.control, .command, .shift])
        _ = triple.modifiersChanged(to: [.control, .command])
        _ = triple.modifiersChanged(to: .command)
        check(triple.modifiersChanged(to: [.command, .shift]) == [] && triple.modifiersChanged(to: []) == [],
              "held in turns, never all at once, is not the chord")

        // Modes: a tap gesture always toggles; otherwise dictate-mode decides.
        config["dictate"] = "ctrl+cmd"
        config["dictate-mode"] = "hybrid"
        check(DictationShortcut.mode() == .hybrid, "mode is read")
        config["dictate"] = "ctrl,3"
        check(DictationShortcut.mode() == .toggle, "a gesture toggles")
        config["dictate-mode"] = "sideways"
        config["dictate"] = "alt+space"
        check(DictationShortcut.mode() == .toggle, "unknown mode toggles")

        var hold = DictationPress(mode: .hold)
        check(hold.pressed(at: 0) == .start, "hold: press starts")
        check(hold.released(at: 0.1, clean: true) == .stop, "hold: even a short release stops")
        _ = hold.pressed(at: 1)
        check(hold.released(at: 2, clean: false) == .cancel, "hold: an unclean release cancels, queued")
        check(hold.released(at: 3, clean: true) == nil, "a stray release does nothing")
        _ = hold.pressed(at: 4)
        check(hold.settle() == .stop && hold.released(at: 5, clean: true) == nil,
              "hold: cut off from its release, it stops then")

        var hybrid = DictationPress(mode: .hybrid)
        check(hybrid.pressed(at: 0) == .start, "hybrid: press starts")
        check(hybrid.released(at: 0.2, clean: true) == nil, "hybrid: a short press latches")
        hybrid.recordingStarted()
        check(hybrid.pressed(at: 5) == .stop, "hybrid: the next press inserts")
        check(hybrid.released(at: 5.1, clean: true) == nil, "its release is ignored")
        check(hybrid.pressed(at: 5.2) == .start, "a press before recording 0 starts the next one")
        hybrid.recordingEnded()  // the earlier recording's end: not this press's
        check(hybrid.released(at: 5.3, clean: true) == nil, "short again: latched")
        hybrid.recordingStarted()
        check(hybrid.pressed(at: 6) == .stop, "the latch survived the earlier recording 0")
        _ = hybrid.released(at: 6.1, clean: true)
        check(hybrid.pressed(at: 9) == .start, "hybrid: press starts again")
        check(hybrid.released(at: 10, clean: true) == .stop, "hybrid: a long press was hold-to-talk")
        _ = hybrid.pressed(at: 11)
        _ = hybrid.released(at: 11.1, clean: true)
        hybrid.recordingStarted()
        hybrid.recordingEnded()  // Esc while latched
        check(hybrid.pressed(at: 12) == .start, "hybrid: after Esc a press starts anew")
        _ = hybrid.released(at: 12.1, clean: true)
        hybrid.startFailed()  // the microphone did not open
        check(hybrid.pressed(at: 13) == .start, "hybrid: after a failed start a press starts anew")
        _ = hybrid.released(at: 13.1, clean: true)
        hybrid.recordingStarted()
        check(hybrid.pressed(at: 14, deferStop: true) == nil, "hybrid chord: latched, the press waits")
        check(hybrid.released(at: 14.1, clean: false) == nil, "⌃⌘Q keeps the recording")
        check(hybrid.pressed(at: 15, deferStop: true) == nil && hybrid.released(at: 15.1, clean: true) == .stop,
              "a clean release inserts")

        _ = hybrid.pressed(at: 20)
        hybrid.recordingStarted()
        hybrid.recordingEnded()  // Esc while held
        check(hybrid.released(at: 20.1, clean: true) == nil && hybrid.pressed(at: 21) == .start,
              "hybrid: Esc while held leaves no latch")

        var toggle = DictationPress(mode: .toggle)
        check(toggle.pressed(at: 0) == .toggle && toggle.released(at: 1, clean: true) == nil,
              "toggle: press toggles, release is nothing")

        var counter = ModifierTapCounter(hotkey: .standard)
        check(!counter.press(isTapKey: true, at: 0) && !counter.press(isTapKey: true, at: 0.3),
              "two taps are not three")
        check(counter.press(isTapKey: true, at: 0.6), "third tap within 0.5 s of the last fires")
        check(!counter.press(isTapKey: true, at: 0.7), "the count starts over after firing")
        _ = counter.press(isTapKey: true, at: 0.8)
        check(!counter.press(isTapKey: true, at: 1.4), "a gap over 0.5 s starts over")
        _ = counter.press(isTapKey: true, at: 1.5)
        _ = counter.press(isTapKey: false, at: 1.6)
        check(!counter.press(isTapKey: true, at: 1.7), "another key in between starts over")
        _ = counter.press(isTapKey: true, at: 1.8)
        check(counter.press(isTapKey: true, at: 1.9), "three clean taps fire")

        checkKeyboardTap()

        // The controller hands its commands to dictation directly, and only once the
        // model is ready; the recording events keep its press state in step.
        config["dictate"] = "alt+space"
        config["dictate-mode"] = "hold"
        let controller = ShortcutController()
        var performed: [DictationCommand] = []
        controller.perform = { performed.append($0) }
        controller.dictationShortcut(pressed: true)
        controller.dictationShortcut(pressed: false)
        check(performed.isEmpty, "nothing reaches dictation before it is ready")
        controller.dictation(.ready)
        controller.dictationShortcut(pressed: true)
        controller.dictation(.recording(true))
        controller.dictationShortcut(pressed: false)
        check(performed == [.start, .stop], "hold: start, then stop: \(performed)")
        controller.dictation(.recording(false))
        controller.dictationShortcut(pressed: true)
        controller.dictation(.idle)
        controller.dictationShortcut(pressed: false)
        check(performed == [.start, .stop, .start], "a failed start leaves the release nothing to end: \(performed)")
        controller.dictationShortcut(pressed: true)
        controller.dictationShortcut(pressed: false, clean: false)
        check(performed.last == .cancel, "an unclean release cancels: \(performed)")
        controller.dictation(.stopped)
        controller.dictationShortcut(pressed: true)
        check(performed.count == 5, "nothing reaches dictation once it stopped")

        config["dictate-mode"] = "hybrid"
        controller.reloadConfig()
        controller.dictation(.ready)
        performed.removeAll()
        controller.dictationShortcut(pressed: true)
        controller.dictationShortcut(pressed: false)
        controller.dictationShortcut(pressed: true)
        controller.dictationShortcut(pressed: false)
        check(performed == [.start, .stop], "normal hybrid press stays classic")

        config["dictate"] = "fn"
        config["streaming-hotkey"] = "space"
        controller.reloadConfig()
        performed.removeAll()
        controller.handle(.chord(.pressed))
        check(performed == [.start], "Fn starts immediately with no double-tap delay")
        controller.dictation(.recording(true))
        controller.dictation(.streamingOutput(true))
        controller.handle(.chord(.released(clean: true)))
        controller.handle(.key(keyCode: 49, flags: 0, down: true))
        check(performed == [.start], "retired Space binding is ignored")
        controller.handle(.chord(.pressed))
        controller.handle(.chord(.released(clean: true)))
        check(performed == [.start, .stop], "a second tap ends live hybrid dictation")
        controller.dictation(.stopped)
        print("shortcuts smoke: ok")
    }
}
