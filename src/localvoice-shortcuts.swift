import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import OSLog

// Global shortcuts. ctrlSPEAK watched the keyboard through pynput, which can only
// observe: Esc and Enter pressed to end a recording also reached the frontmost app
// (Enter sent the half-written Slack message). The app detects the shortcuts itself
// and hands dictation (DictationService) its commands directly:
//
//   * a modifier-tap gesture (Control three times) and a modifier chord come from
//     a CGEventTap on a thread of its own, so a busy main thread never delays or
//     disables it. It is an active tap that passes every event on unchanged:
//     that needs Accessibility, which pasting needs anyway, where a listen-only
//     tap would need Input Monitoring on top;
//   * a key combination (⌥Space) is a Carbon hotkey: macOS delivers it to us
//     instead of the frontmost app, and reports when another app holds it;
//   * Insert and Discard (Enter and Esc by default) are Carbon hotkeys
//     registered only while a recording runs, so they are swallowed then and
//     untouched the rest of the time.
//
// If the tap cannot be created (no Accessibility), key combinations still work
// through Carbon; tap gestures and modifier chords do not.

private let shortcutLog = Logger(subsystem: "com.localvoice.app", category: "shortcuts")

// MARK: - Model

/// `<modifier>,<taps>`: a repeated tap on one modifier key (`hotkey = ctrl,3`).
struct ModifierTapHotkey: Hashable, Sendable {
    enum Modifier: String, CaseIterable, Sendable {
        case ctrl, cmd, alt, shift, fn

        /// Left and right key codes (kVK_Control, kVK_RightControl, …).
        var keyCodes: [Int64] {
            switch self {
            case .ctrl: [59, 62]
            case .cmd: [55, 54]
            case .alt: [58, 61]
            case .shift: [56, 60]
            case .fn: [63]
            }
        }

        var modifiers: KeyModifiers {
            switch self {
            case .ctrl: .control
            case .cmd: .command
            case .alt: .option
            case .shift: .shift
            case .fn: .fn
            }
        }
    }

    var modifier: Modifier
    var taps: Int

    static let standard = ModifierTapHotkey(modifier: .ctrl, taps: 3)

    init(modifier: Modifier, taps: Int) {
        self.modifier = modifier
        self.taps = taps
    }

    /// Parses the setting the way ctrlSPEAK's settings did: a modifier and 2 to 4 taps.
    init?(config raw: String?) {
        guard let raw else { return nil }
        let text = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard let comma = text.firstIndex(of: ","),
              let modifier = Modifier(rawValue: String(text[..<comma])),
              let taps = Int(text[text.index(after: comma)...].trimmingCharacters(in: .whitespaces)),
              (2...4).contains(taps) else { return nil }
        self.init(modifier: modifier, taps: taps)
    }

    var configValue: String { "\(modifier.rawValue),\(taps)" }
}

/// Modifiers a key combination can hold, in display order.
struct KeyModifiers: OptionSet, Hashable, Sendable {
    let rawValue: Int
    static let control = KeyModifiers(rawValue: 1)
    static let option = KeyModifiers(rawValue: 2)
    static let shift = KeyModifiers(rawValue: 4)
    static let command = KeyModifiers(rawValue: 8)
    static let fn = KeyModifiers(rawValue: 16)

    /// (modifier, config name, glyph, spoken name, SF Symbol), in display order.
    static let all: [(KeyModifiers, String, String, String, String?)] = [
        (.fn, "fn", "Fn", "Fn", nil),
        (.control, "ctrl", "⌃", "Control", "control"),
        (.option, "alt", "⌥", "Option", "option"),
        (.shift, "shift", "⇧", "Shift", "shift"),
        (.command, "cmd", "⌘", "Command", "command"),
    ]
    /// Accepted spellings in the config file.
    static let configNames: [String: KeyModifiers] = [
        "ctrl": .control, "control": .control, "alt": .option, "opt": .option, "option": .option,
        "shift": .shift, "cmd": .command, "command": .command, "fn": .fn, "globe": .fn,
    ]

    init(rawValue: Int) { self.rawValue = rawValue }

    init(cgFlags flags: CGEventFlags) {
        var value: KeyModifiers = []
        if flags.contains(.maskControl) { value.insert(.control) }
        if flags.contains(.maskAlternate) { value.insert(.option) }
        if flags.contains(.maskShift) { value.insert(.shift) }
        if flags.contains(.maskCommand) { value.insert(.command) }
        if flags.contains(.maskSecondaryFn) { value.insert(.fn) }
        self = value
    }

    init(eventFlags flags: NSEvent.ModifierFlags) {
        var value: KeyModifiers = []
        if flags.contains(.control) { value.insert(.control) }
        if flags.contains(.option) { value.insert(.option) }
        if flags.contains(.shift) { value.insert(.shift) }
        if flags.contains(.command) { value.insert(.command) }
        if flags.contains(.function) { value.insert(.fn) }
        self = value
    }

    /// For RegisterEventHotKey.
    var carbon: Int {
        var value = 0
        if contains(.control) { value |= controlKey }
        if contains(.option) { value |= optionKey }
        if contains(.shift) { value |= shiftKey }
        if contains(.command) { value |= cmdKey }
        return value
    }

    var glyphs: String { Self.all.filter { contains($0.0) }.map(\.2).joined() }
    var count: Int { Self.all.filter { contains($0.0) }.count }
}

/// Key names for the config file. Character keys are named by their position on a
/// US keyboard: the key code is what is stored, and Settings shows the key in the
/// active layout (on a German keyboard `cmd+y` is shown as ⌘Z).
enum KeyNames {
    private static let table: [(String, Int64)] = [
        ("a", 0), ("s", 1), ("d", 2), ("f", 3), ("h", 4), ("g", 5), ("z", 6), ("x", 7), ("c", 8), ("v", 9),
        ("section", 10), ("b", 11), ("q", 12), ("w", 13), ("e", 14), ("r", 15), ("y", 16), ("t", 17),
        ("1", 18), ("2", 19), ("3", 20), ("4", 21), ("6", 22), ("5", 23), ("equal", 24), ("9", 25),
        ("7", 26), ("minus", 27), ("8", 28), ("0", 29), ("bracketright", 30), ("o", 31), ("u", 32),
        ("bracketleft", 33), ("i", 34), ("p", 35), ("return", 36), ("l", 37), ("j", 38), ("quote", 39),
        ("k", 40), ("semicolon", 41), ("backslash", 42), ("comma", 43), ("slash", 44), ("n", 45),
        ("m", 46), ("period", 47), ("tab", 48), ("space", 49), ("grave", 50), ("delete", 51),
        ("escape", 53), ("enter", 76), ("f17", 64), ("f18", 79), ("f19", 80), ("f20", 90), ("f5", 96),
        ("f6", 97), ("f7", 98), ("f3", 99), ("f8", 100), ("f9", 101), ("f11", 103), ("f13", 105),
        ("f16", 106), ("f14", 107), ("f10", 109), ("f12", 111), ("f15", 113), ("help", 114),
        ("home", 115), ("pageup", 116), ("forwarddelete", 117), ("f4", 118), ("end", 119), ("f2", 120),
        ("pagedown", 121), ("f1", 122), ("left", 123), ("right", 124), ("down", 125), ("up", 126),
    ]
    private static let aliases: [String: Int64] = [
        "esc": 53, "ret": 36, "backspace": 51, "spacebar": 49, "=": 24, "-": 27, "]": 30, "[": 33,
        "'": 39, ";": 41, "\\": 42, ",": 43, "/": 44, ".": 47, "`": 50,
    ]
    private static let codes = Dictionary(table.map { ($0.0, $0.1) }, uniquingKeysWith: { first, _ in first })
    private static let names = Dictionary(table.map { ($0.1, $0.0) }, uniquingKeysWith: { first, _ in first })

    static let functionKeys: Set<Int64> = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107,
                                           113, 106, 64, 79, 80, 90]

    /// A key name, a US-layout character, or `#<key code>`.
    static func keyCode(_ name: String) -> Int64? {
        let name = name.lowercased()
        if name.hasPrefix("#"), let code = Int64(name.dropFirst()), (0..<128).contains(code) { return code }
        return codes[name] ?? aliases[name]
    }

    static func name(_ keyCode: Int64) -> String { names[keyCode] ?? "#\(keyCode)" }

    /// Keys that mean the same on every layout: label and SF Symbol (when one reads better).
    static let special: [Int64: (label: String, symbol: String?)] = [
        36: ("Return", "return"), 48: ("Tab", "arrow.right.to.line"), 49: ("Space", "space"),
        51: ("Delete", "delete.left"), 53: ("esc", nil), 76: ("Enter", "return"),
        114: ("Help", nil), 115: ("Home", "arrow.up.left"), 116: ("Page Up", "arrow.up.to.line"),
        117: ("Forward Delete", "delete.right"), 119: ("End", "arrow.down.right"),
        121: ("Page Down", "arrow.down.to.line"), 123: ("Left Arrow", "arrow.left"),
        124: ("Right Arrow", "arrow.right"), 125: ("Down Arrow", "arrow.down"), 126: ("Up Arrow", "arrow.up"),
    ]
}

/// One key as drawn: an SF Symbol where one reads better than text, and a small R
/// badge for a right-side modifier.
struct Keycap: Equatable, Sendable {
    var text: String
    var symbol: String?
    var rightSide = false
}

struct KeyCombo: Hashable, Sendable {
    var keyCode: Int64
    var modifiers: KeyModifiers

    static let returnKey = KeyCombo(keyCode: 36, modifiers: [])
    static let escape = KeyCombo(keyCode: 53, modifiers: [])

    var isTypingKey: Bool { modifiers.isEmpty && !KeyNames.functionKeys.contains(keyCode) }
}

/// What starts dictation: a key combination, two or more modifiers pressed together
/// and released, or a modifier-tap gesture.
enum Shortcut: Hashable, Sendable {
    case combo(KeyCombo)
    case chord(KeyModifiers)
    case taps(ModifierTapHotkey)
    case doubleTap(Int64)

    /// `ctrl,3` (tap gesture), `ctrl+cmd` (modifiers alone) or `alt+space`,
    /// `shift+cmd+d` (key combination).
    init?(config raw: String?) {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        if let taps = ModifierTapHotkey(config: raw) {
            self = .taps(taps)
            return
        }
        if raw.hasSuffix(",2"), let keyCode = KeyNames.keyCode(String(raw.dropLast(2))) {
            self = .doubleTap(keyCode)
            return
        }
        // A comma only appears as the key itself ("cmd+,"); otherwise it is a malformed gesture.
        guard !raw.contains(",") || raw.hasSuffix("+,") || raw == "," else { return nil }
        var parts = raw.lowercased().split(separator: "+", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard let last = parts.last, !last.isEmpty else { return nil }
        if parts.allSatisfy({ KeyModifiers.configNames[$0] != nil }) {
            let modifiers = parts.reduce(into: KeyModifiers()) { $0.insert(KeyModifiers.configNames[$1]!) }
            guard modifiers.count == parts.count else { return nil }
            self = .chord(modifiers)
            return
        }
        parts.removeLast()
        guard let keyCode = KeyNames.keyCode(last) else { return nil }
        var modifiers: KeyModifiers = []
        for part in parts {
            guard let modifier = KeyModifiers.configNames[part] else { return nil }
            modifiers.insert(modifier)
        }
        self = .combo(KeyCombo(keyCode: keyCode, modifiers: modifiers))
    }

    var configValue: String {
        switch self {
        case let .taps(taps): taps.configValue
        case let .doubleTap(keyCode): "\(KeyNames.name(keyCode)),2"
        case let .combo(combo):
            (KeyModifiers.all.filter { combo.modifiers.contains($0.0) }.map(\.1) + [KeyNames.name(combo.keyCode)])
                .joined(separator: "+")
        case let .chord(modifiers):
            KeyModifiers.all.filter { modifiers.contains($0.0) }.map(\.1).joined(separator: "+")
        }
    }

    var combo: KeyCombo? {
        if case let .combo(combo) = self { return combo }
        return nil
    }

    var repeated: Bool {
        switch self {
        case .taps, .doubleTap: true
        default: false
        }
    }

    var derivedStreaming: Shortcut? {
        switch self {
        case let .chord(modifiers):
            return ModifierTapHotkey.Modifier.allCases.first { $0.modifiers == modifiers }
                .map { .taps(ModifierTapHotkey(modifier: $0, taps: 2)) }
        case let .combo(combo) where combo.modifiers.isEmpty:
            return .doubleTap(combo.keyCode)
        default:
            return nil
        }
    }
}

// MARK: - Display

/// Characters for key codes in the active keyboard layout (UCKeyTranslate). Main thread only.
@MainActor
enum KeyboardLayout {
    static func character(for keyCode: Int64) -> String? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        return bytes.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { layout in
            var deadKeys: UInt32 = 0
            var length = 0
            var characters = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(layout, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0,
                                        UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit),
                                        &deadKeys, characters.count, &length, &characters)
            guard status == noErr, length > 0 else { return nil }
            let text = String(utf16CodeUnits: characters, count: length)
                .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
            return text.isEmpty ? nil : text.uppercased()
        }
    }

    static func label(for keyCode: Int64) -> (label: String, symbol: String?) {
        if let special = KeyNames.special[keyCode] { return special }
        if KeyNames.functionKeys.contains(keyCode) { return (KeyNames.name(keyCode).uppercased(), nil) }
        return (character(for: keyCode) ?? KeyNames.name(keyCode).uppercased(), nil)
    }
}

extension Shortcut {
    @MainActor
    var keycaps: [Keycap] {
        switch self {
        case let .taps(taps):
            let modifier = KeyModifiers.all.first { $0.0 == taps.modifier.modifiers }!
            return Array(repeating: Keycap(text: modifier.2, symbol: modifier.4), count: taps.taps)
        case let .doubleTap(keyCode):
            return Array(repeating: Keycap(text: KeyboardLayout.label(for: keyCode).label), count: 2)
        case let .combo(combo):
            let key = KeyboardLayout.label(for: combo.keyCode)
            return KeyModifiers.all.filter { combo.modifiers.contains($0.0) }.map { Keycap(text: $0.2, symbol: $0.4) }
                + [Keycap(text: key.label, symbol: key.symbol)]
        case let .chord(modifiers):
            return KeyModifiers.all.filter { modifiers.contains($0.0) }.map { Keycap(text: $0.2, symbol: $0.4) }
        }
    }

    /// Short text form: "⌥Space", "⌃ ×3".
    @MainActor
    var displayName: String {
        switch self {
        case let .taps(taps):
            "\(KeyModifiers.all.first { $0.0 == taps.modifier.modifiers }!.2) ×\(taps.taps)"
        case let .doubleTap(keyCode):
            "\(KeyboardLayout.label(for: keyCode).label) ×2"
        case let .combo(combo):
            combo.modifiers.glyphs + KeyboardLayout.label(for: combo.keyCode).label
        case let .chord(modifiers):
            modifiers.glyphs
        }
    }

    /// For sentences and VoiceOver: "Control three times", "Option-Space".
    @MainActor
    var spokenName: String {
        switch self {
        case let .taps(taps):
            let counts = [2: "twice", 3: "three times", 4: "four times"]
            return "\(KeyModifiers.all.first { $0.0 == taps.modifier.modifiers }!.3) \(counts[taps.taps] ?? "")"
        case let .doubleTap(keyCode):
            return "\(KeyboardLayout.label(for: keyCode).label) twice"
        case let .combo(combo):
            return (KeyModifiers.all.filter { combo.modifiers.contains($0.0) }.map(\.3)
                + [KeyboardLayout.label(for: combo.keyCode).label]).joined(separator: "-")
        case let .chord(modifiers):
            return KeyModifiers.all.filter { modifiers.contains($0.0) }.map(\.3).joined(separator: "-")
        }
    }

    /// "tap Control three times", "press Option-Space".
    @MainActor
    var instruction: String {
        switch self {
        case .taps, .doubleTap: "tap \(spokenName)"
        case .combo, .chord: "press \(spokenName)"
        }
    }
}

// MARK: - The dictation shortcut

/// How the dictation shortcut behaves (`dictate-mode = …`).
enum DictationMode: String, CaseIterable, Sendable {
    /// Press to start, press again to insert.
    case toggle
    /// Hold while you speak, let go to insert.
    case hold
    /// A short press toggles, a long one is hold-to-talk.
    case hybrid

    var title: String {
        switch self {
        case .toggle: "Press to Start / Stop"
        case .hold: "Hold to Talk"
        case .hybrid: "Hybrid"
        }
    }
}

/// The dictation shortcut. Return and Esc during classic dictation are fixed.
enum DictationShortcut {
    static let configKey = "dictate"
    static let modeKey = "dictate-mode"
    static let standard = Shortcut.chord(.fn)
    static let noticeKey = "onboarding.retiredStreamingShortcut"

    /// The configured mode. A tap gesture has nothing to hold, so it always toggles.
    static func mode(for shortcut: Shortcut? = nil, _ read: (String) -> String? = readSetting) -> DictationMode {
        let shortcut = shortcut ?? current(read)
        if shortcut.repeated { return .toggle }
        let recommended: DictationMode = shortcut.derivedStreaming != nil ? .hold : .toggle
        return DictationMode(rawValue: read(modeKey)?.lowercased() ?? "") ?? recommended
    }

    /// The configured shortcut, or the default. Falls back to the pre-1.5
    /// `hotkey` key, which is a tap gesture.
    static func current(_ read: (String) -> String? = readSetting) -> Shortcut {
        // Settings refuses what `problem` names; a hand-edited file must not
        // get around it (dictate = return would take Return from every app).
        if let shortcut = Shortcut(config: read(configKey)), problem(with: shortcut) == nil { return shortcut }
        if let taps = ModifierTapHotkey(config: read("hotkey")) { return .taps(taps) }
        return standard
    }

    /// Capture the old binding for the update notice before retiring it. Preserve the
    /// former implicit Ctrl triple-tap on existing installations.
    static func migrateLiveText(in store: UserDefaults) {
        let marker = "onboarding.singleDictationShortcut"
        guard !store.bool(forKey: marker) else { return }
        let read = store.string(forKey:)
        let existing = ["model", "dictate", "hotkey", "dictate-mode", "streaming-hotkey",
                        "dictate-stream-on-hold", "hybrid-streaming", "onboarding.readyShown"]
            .contains { store.object(forKey: $0) != nil }
        if existing && read(configKey) == nil && read("hotkey") == nil {
            store.set(Shortcut.taps(.standard).configValue, forKey: configKey)
        }
        let shortcut = current(read)
        let legacy = read("hybrid-streaming")
        let hold = read("dictate-stream-on-hold")
        let enabled = ["on", "true", "1", "yes"].contains((hold ?? legacy ?? "").lowercased())
        if hold == nil && enabled && !shortcut.repeated { store.set("hybrid", forKey: modeKey) }
        let binding = read("streaming-hotkey")
        if existing, binding != "off", let old = Shortcut(config: binding) ?? shortcut.derivedStreaming {
            store.set(old.configValue, forKey: noticeKey)
        }
        if read("live-text") == nil {
            let live = !existing || (enabled && mode(for: shortcut, read) == .hybrid) || Shortcut(config: binding) != nil
            store.set(live ? "on" : "off", forKey: "live-text")
        }
        for key in ["hybrid-streaming", "dictate-stream-on-hold", "streaming-hotkey", "streaming-mode"] {
            store.removeObject(forKey: key)
        }
        store.set(true, forKey: marker)
    }

    /// Why `shortcut` cannot start dictation, or nil.
    static func problem(with shortcut: Shortcut) -> String? {
        if case .doubleTap = shortcut {
            return "Choose a single key or a modifier tap sequence."
        }
        if let combo = shortcut.combo, !KeyNames.functionKeys.contains(combo.keyCode),
           combo.modifiers == .shift {
            return "Choose the key by itself or add ⌘, ⌥, ⌃ or Fn."
        }
        if let combo = shortcut.combo, combo.modifiers.isEmpty,
           [KeyCombo.returnKey.keyCode, KeyCombo.escape.keyCode].contains(combo.keyCode) {
            return "Return and Esc end a recording; pick another key."
        }
        if shortcut.combo == KeyCombo(keyCode: KeyCombo.escape.keyCode, modifiers: .option) {
            return "⌥Esc quits LocalVoice; pick another key."
        }
        return nil
    }
}

extension Notification.Name {
    /// A shortcut recorder opened (`object` true) or closed (false): global shortcuts pause meanwhile.
    static let localVoiceShortcutRecording = Notification.Name("LocalVoiceShortcutRecording")
    /// The shortcut was saved; apply it now instead of on the next config poll.
    static let localVoiceShortcutsChanged = Notification.Name("LocalVoiceShortcutsChanged")
}

// MARK: - Event tap

/// Device-dependent modifier bits (NX_DEVICELCTLKEYMASK …) by key code: whether a
/// flagsChanged event for that key is its press or its release.
private let modifierKeyMasks: [Int64: UInt64] = [
    59: 0x0000_0001, 62: 0x0000_2000,  // Control
    56: 0x0000_0002, 60: 0x0000_0004,  // Shift
    55: 0x0000_0008, 54: 0x0000_0010,  // Command
    58: 0x0000_0020, 61: 0x0000_0040,  // Option
]

enum ShortcutKey {
    static let escape: Int64 = 53
}

/// What the tap hands to the main thread. Only keys a shortcut uses leave the tap's
/// queue; ordinary typing is never forwarded.
enum TapEvent: Sendable {
    case gesture
    case chord(ChordEvent)
    case chordInterrupted
    case tapInterrupted
    case key(keyCode: Int64, flags: UInt64, down: Bool)
}

/// Repeated-tap detection, the same rules the pynput listener applied: presses of
/// the configured modifier at most 0.5 s apart count up, and any other key press
/// (another modifier too) starts over. Releases do not count.
struct ModifierTapCounter {
    var hotkey: ModifierTapHotkey
    var timeout: TimeInterval = 0.5
    private var count = 0
    private var last: TimeInterval = -.infinity

    init(hotkey: ModifierTapHotkey) { self.hotkey = hotkey }

    /// Feeds a modifier key going down (`isTapKey`: one of the configured
    /// modifier's keys) or any other key going down; true when the gesture completes.
    mutating func press(isTapKey: Bool, at time: TimeInterval) -> Bool {
        guard isTapKey else {
            count = 0
            return false
        }
        count = time - last > timeout ? 1 : count + 1
        last = time
        if count == hotkey.taps {
            count = 0
            return true
        }
        return false
    }

    mutating func reset() { count = 0 }
}

/// Two or more modifiers pressed together.
///
/// - `pressed`: exactly these are held (not reached through a superset, and
///   nothing else came in between).
/// - `released(clean:)`: that ends, as soon as one is let go or another
///   modifier joins; hold-to-talk acts on this. Not clean if a key, a click or
///   another modifier came in between.
/// - `ended(clean:)`: every modifier is up again after the chord was pressed.
///   Clean only if the whole sequence, from the first modifier down to the
///   last one up, held nothing but the chord and saw no other input. Toggle
///   acts on this, so ⌃⌘Q (lock screen), ⌃⌘-click or ⌃⌘ then ⌘Space never
///   starts dictation.
enum ChordEvent: Equatable, Sendable {
    case pressed
    case released(clean: Bool)
    case ended(clean: Bool)
}

struct ModifierChordDetector {
    var chord: KeyModifiers
    var allowAdditionalModifiersWhileDown = false
    private var down = false
    // Since the modifiers were last all up: the chord was pressed, and
    // something other than the chord's own modifiers came in between.
    private var reached = false
    private var voided = false
    private var holding: KeyModifiers = []

    init(chord: KeyModifiers) { self.chord = chord }

    /// The modifiers now held; at most one event, `released` before `ended`.
    mutating func modifiersChanged(to held: KeyModifiers) -> [ChordEvent] {
        var events: [ChordEvent] = []
        holding = held
        if !held.isSubset(of: chord) { voided = true }
        let stillHeld = allowAdditionalModifiersWhileDown ? chord.isSubset(of: held) : held == chord
        if down && !stillHeld {
            down = false
            events.append(.released(clean: !voided))
        }
        if held.isEmpty {
            if reached { events.append(.ended(clean: !voided)) }
            reset()
        } else if !down && !reached && !voided && held == chord {
            down = true
            reached = true
            events.append(.pressed)
        }
        return events
    }

    /// A key, a click, caps lock or fn while modifiers are held.
    @discardableResult
    mutating func otherInput() -> Bool {
        let interrupted = down && !voided
        if !holding.isEmpty { voided = true }
        return interrupted
    }

    mutating func reset() {
        down = false
        reached = false
        voided = false
    }

    /// Whether a press is in progress whose release has not been seen.
    var isDown: Bool { down }
}

/// What the tap's callback copies out of an event. The tap is an active one, so every
/// key stroke waits for the callback; it copies these fields and returns, and the
/// gesture and chord logic runs on a queue behind it.
struct TapInput: Sendable {
    enum Kind: Sendable { case keyDown, keyUp, flagsChanged, mouseDown, tapDisabled }
    var kind: Kind
    var keyCode: Int64 = 0
    var flags: UInt64 = 0
    var autorepeat = false
    /// When the callback saw the event (system uptime), so a busy queue does not
    /// stretch the gaps between taps.
    var time: TimeInterval = 0
}

final class KeyboardTap: @unchecked Sendable {
    /// What the tap looks for: the tap gesture (nil while dictation uses a key
    /// combination) and the key codes to forward.
    struct Watch: Sendable {
        var gesture: ModifierTapHotkey?
        var chord: KeyModifiers?
        var keys: Set<Int64>
        var catchChordInterruption = false
        var allowAdditionalModifiersWhileDown = false
        var capture: Set<KeyCombo> = []
        var consumeFn = false
    }

    // Written on the main thread, read on the queue.
    private let lock = NSLock()
    private var pendingWatch: Watch?
    // The tap callback uses these before events can reach the frontmost app.
    private var capturedCombos: Set<KeyCombo>
    private var consumeFn: Bool
    private var swallowedKeys: Set<Int64> = []
    private var physicalFnDown = false
    private var swallowedFn = false
    // Queue only.
    private var counter = ModifierTapCounter(hotkey: .standard)
    private var gestureEnabled = false
    private var chord: ModifierChordDetector?
    private var keys: Set<Int64> = []
    private var catchChordInterruption = false
    private var fnDown = false
    // Set once in start(), before the tap thread exists.
    private var port: CFMachPort?
    private let queue = DispatchQueue(label: "com.localvoice.keyboard-tap", qos: .userInteractive)
    private let deliver: @Sendable (TapEvent) -> Void
    init(watch: Watch, deliver: @escaping @Sendable (TapEvent) -> Void) {
        self.deliver = deliver
        pendingWatch = watch
        capturedCombos = watch.capture
        consumeFn = watch.consumeFn
    }

    func setWatch(_ watch: Watch) {
        lock.lock()
        pendingWatch = watch
        capturedCombos = watch.capture
        consumeFn = watch.consumeFn
        lock.unlock()
    }

    /// Creates the tap and runs it on its own thread; false without Accessibility.
    ///
    /// The tap is an active one (`.defaultTap`), which macOS allows with Accessibility,
    /// the permission pasting needs anyway; a listen-only tap is what Input Monitoring
    /// is for. The callback intercepts only the keys needed for configured shortcuts.
    func start() -> Bool {
        if port != nil { return true }
        guard AXIsProcessTrusted() else {
            shortcutLog.error("No keyboard event tap without Accessibility")
            return false
        }
        // Mouse buttons only void a modifier chord (⌃⌘-click is not dictation).
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            .reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        // The tap lives as long as the app; this reference is never released
        // once it is installed.
        let context = Unmanaged.passRetained(self)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                let tap = Unmanaged<KeyboardTap>.fromOpaque(info).takeUnretainedValue()
                let swallowed = tap.captureShortcut(type, event)
                tap.received(type, event)
                return swallowed ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: context.toOpaque()
        ) else {
            shortcutLog.error("Could not create the keyboard event tap")
            context.release()
            return false
        }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            context.release()
            return false
        }
        self.port = port
        let box = RunLoopSourceBox(source: source, port: port)
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), box.source, .commonModes)
            CGEvent.tapEnable(tap: box.port, enable: true)
            // An active tap must not stay in the event path of a process macOS no longer
            // trusts: switch it off when Accessibility is withdrawn, and back on when it
            // returns (or when a re-enable was missed).
            let watchdog = Timer(timeInterval: 1, repeats: true) { _ in
                let trusted = AXIsProcessTrusted()
                if trusted != CGEvent.tapIsEnabled(tap: box.port) {
                    CGEvent.tapEnable(tap: box.port, enable: trusted)
                    shortcutLog.notice("Keyboard event tap \(trusted ? "enabled" : "disabled: Accessibility is off", privacy: .public)")
                }
            }
            RunLoop.current.add(watchdog, forMode: .common)
            CFRunLoopRun()
        }
        thread.name = "LocalVoice keyboard tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        return true
    }

    private func captureShortcut(_ type: CGEventType, _ event: CGEvent) -> Bool {
        guard event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()),
              event.getIntegerValueField(.eventSourceUserData) != Int64(getpid()) else { return false }
        return lock.withLock {
            let key = event.getIntegerValueField(.keyboardEventKeycode)
            switch type {
            case .tapDisabledByTimeout, .tapDisabledByUserInput:
                physicalFnDown = false
                swallowedFn = false
                swallowedKeys.removeAll()
                return false
            case .flagsChanged where key == 63:
                physicalFnDown = event.flags.contains(.maskSecondaryFn)
                if physicalFnDown { swallowedFn = consumeFn }
                let swallowed = swallowedFn
                if !physicalFnDown { swallowedFn = false }
                return swallowed
            case .keyUp:
                return swallowedKeys.remove(key) != nil
            case .keyDown:
                if swallowedKeys.contains(key) { return true }
                guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return false }
                var modifiers = KeyModifiers(cgFlags: event.flags)
                if !physicalFnDown { modifiers.remove(.fn) }
                if capturedCombos.contains(KeyCombo(keyCode: key, modifiers: modifiers)) {
                    swallowedKeys.insert(key)
                    return true
                }
                return false
            default:
                return false
            }
        }
    }

    /// The tap's callback, on the tap thread: copy what the queue needs, nothing more.
    private func received(_ type: CGEventType, _ event: CGEvent) {
        // Insertion can post keystrokes while a modifier chord is still held.
        // They are our output, not a second user shortcut.
        if type == .keyDown || type == .keyUp,
           event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid())
            || event.getIntegerValueField(.eventSourceUserData) == Int64(getpid()) { return }
        var input: TapInput
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // macOS switches a tap off after a slow callback or secure input; turn it
            // back on, unless Accessibility is gone (the watchdog follows that).
            if let port, AXIsProcessTrusted() { CGEvent.tapEnable(tap: port, enable: true) }
            input = TapInput(kind: .tapDisabled)
        case .keyDown: input = TapInput(kind: .keyDown)
        case .keyUp: input = TapInput(kind: .keyUp)
        case .flagsChanged: input = TapInput(kind: .flagsChanged)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: input = TapInput(kind: .mouseDown)
        default: return
        }
        if input.kind == .keyDown || input.kind == .keyUp || input.kind == .flagsChanged {
            input.keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            input.flags = event.flags.rawValue
            input.autorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        }
        input.time = ProcessInfo.processInfo.systemUptime
        let copied = input
        queue.async { self.process(copied) }
    }

    /// One event, in the order the tap saw them (the queue is serial).
    func process(_ input: TapInput) {
        if input.kind == .tapDisabled {
            counter.reset()
            fnDown = false
            // Events were lost meanwhile, the chord's release among them perhaps:
            // a hold must not be left running.
            if chord?.isDown == true { deliver(.chord(.released(clean: false))) }
            chord?.reset()
            deliver(.tapInterrupted)
            return
        }
        lock.lock()
        if let watch = pendingWatch {
            pendingWatch = nil
            gestureEnabled = watch.gesture != nil
            if let gesture = watch.gesture { counter.hotkey = gesture }
            counter.reset()
            chord = watch.chord.map(ModifierChordDetector.init(chord:))
            chord?.allowAdditionalModifiersWhileDown = watch.allowAdditionalModifiersWhileDown
            keys = watch.keys
            catchChordInterruption = watch.catchChordInterruption
        }
        lock.unlock()

        let keyCode = input.keyCode
        var flags = CGEventFlags(rawValue: input.flags)
        if input.kind == .flagsChanged && keyCode == 63 { fnDown = flags.contains(.maskSecondaryFn) }
        if !fnDown { flags.remove(.maskSecondaryFn) }
        let modifiers = KeyModifiers(cgFlags: flags)
        let modifierDown: Bool? = if input.kind != .flagsChanged { nil }
            else if keyCode == 63 { fnDown }
            else if let mask = modifierKeyMasks[keyCode] { input.flags & mask != 0 }
            else { nil }
        switch input.kind {
        case .tapDisabled:
            break
        case .mouseDown:
            interruptChord()
        case .flagsChanged:
            if let modifierDown {
                if let chord, chord.allowAdditionalModifiersWhileDown, chord.isDown,
                   !modifiers.isSubset(of: chord.chord),
                   self.chord?.otherInput() == true, catchChordInterruption { deliver(.chordInterrupted) }
                for change in chord?.modifiersChanged(to: modifiers) ?? [] {
                    deliver(.chord(change))
                }
                if !modifierDown { return }
            } else {
                interruptChord()
            }
            if counter.press(isTapKey: counter.hotkey.modifier.keyCodes.contains(keyCode), at: input.time),
               gestureEnabled {
                deliver(.gesture)
            }
        case .keyDown:
            _ = counter.press(isTapKey: false, at: input.time)
            interruptChord()
            if keys.contains(keyCode), !input.autorepeat {
                deliver(.key(keyCode: keyCode, flags: flags.rawValue, down: true))
            }
        case .keyUp:
            if keys.contains(keyCode) { deliver(.key(keyCode: keyCode, flags: flags.rawValue, down: false)) }
        }
    }

    private func interruptChord() {
        if chord?.otherInput() == true, catchChordInterruption { deliver(.chordInterrupted) }
    }

}

private struct RunLoopSourceBox: @unchecked Sendable {
    let source: CFRunLoopSource
    let port: CFMachPort
}

// MARK: - Carbon hotkeys

/// RegisterEventHotKey: the system delivers the key to us instead of the
/// frontmost app. Needs no permission.
@MainActor
final class CarbonHotkeys {
    static let shared = CarbonHotkeys()
    private static let signature: OSType = 0x4C56_686B  // 'LVhk'
    private var handler: EventHandlerRef?
    private var registered: [UInt32: (ref: EventHotKeyRef, action: @MainActor (_ pressed: Bool) -> Void)] = [:]

    private func installHandler() -> Bool {
        if handler != nil { return true }
        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard status == noErr else { return status }
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            // Carbon dispatches hotkeys on the main thread's event loop.
            MainActor.assumeIsolated { CarbonHotkeys.shared.fire(id, pressed: pressed) }
            return noErr
        }, specs.count, &specs, nil, &handler)
        return status == noErr
    }

    /// False if the key is taken (eventHotKeyExistsErr) or cannot be registered.
    /// Exclusive, so an app that registers the key after us does not get it too.
    /// `action` runs with true on the press and false on the release.
    func register(_ id: UInt32, keyCode: Int64, modifiers: Int,
                  action: @escaping @MainActor (_ pressed: Bool) -> Void) -> Bool {
        unregister(id)
        guard installHandler() else { return false }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers),
                                         EventHotKeyID(signature: Self.signature, id: id),
                                         GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &ref)
        guard status == noErr, let ref else {
            shortcutLog.error("Could not register hotkey \(id) (key \(keyCode)): \(status)")
            return false
        }
        registered[id] = (ref, action)
        return true
    }

    func unregister(_ id: UInt32) {
        if let entry = registered.removeValue(forKey: id) {
            UnregisterEventHotKey(entry.ref)
        }
    }

    private func fire(_ id: EventHotKeyID, pressed: Bool) {
        guard id.signature == Self.signature else { return }
        registered[id.id]?.action(pressed)
    }
}

// MARK: - Press handling

/// What a press and release of the dictation shortcut mean in each mode, as the
/// commands for dictation (DictationService). Toggle sends `toggle` per press. Hold sends `start`
/// on the press and `stop` on the release. Hybrid starts on the press; a release
/// within `holdThreshold` latches (the next press sends `stop`), a later one stops.
/// A release that was not clean (⌃⌘ held, then Q) discards what the press began.
struct DictationPress {
    static let holdThreshold: TimeInterval = 0.35

    // `confirmed`: dictation reported the recording this press started (recording
    // started). Until then a "recording stopped" belongs to an earlier one.
    private enum State: Equatable {
        case idle
        /// A press started a recording; its release decides how it ends.
        case holding(since: TimeInterval, confirmed: Bool)
        /// Hybrid: a short press; the recording runs until the next press.
        case latched(confirmed: Bool)
        /// Hybrid, a chord pressed while latched: its release decides, since
        /// ⌃⌘Q or ⌃⌘-click must not end the recording.
        case closing(confirmed: Bool)
        /// The press sent stop; its release is nothing.
        case ending
    }

    var mode: DictationMode { didSet { if mode != oldValue { state = .idle } } }
    private var state = State.idle
    var isHolding: Bool {
        if case .holding = state { return true }
        return false
    }

    func hasHeld(at time: TimeInterval) -> Bool {
        guard case let .holding(since, _) = state else { return false }
        return time - since >= Self.holdThreshold
    }

    init(mode: DictationMode) { self.mode = mode }

    /// `deferStop`: the shortcut is a modifier chord, whose press may still turn
    /// out to be part of another shortcut.
    mutating func pressed(at time: TimeInterval, deferStop: Bool = false) -> DictationCommand? {
        switch mode {
        case .toggle:
            return .toggle
        case .hold:
            guard !isHolding else { return nil }
            state = .holding(since: time, confirmed: false)
            return .start
        case .hybrid:
            guard !isHolding else { return nil }
            if case let .latched(confirmed) = state {
                if deferStop {
                    state = .closing(confirmed: confirmed)
                    return nil
                }
                state = .ending
                return .stop
            }
            state = .holding(since: time, confirmed: false)
            return .start
        }
    }

    /// `clean`: false when another key, click or modifier came while it was held.
    mutating func released(at time: TimeInterval, clean: Bool) -> DictationCommand? {
        switch state {
        case let .holding(since, confirmed):
            if !clean {
                state = .idle
                // Queued behind the start, so it also ends a recording whose
                // microphone was still opening.
                return .cancel
            }
            if mode == .hybrid && time - since < Self.holdThreshold {
                state = .latched(confirmed: confirmed)
                return nil
            }
            state = .idle
            return .stop
        case let .closing(confirmed):
            if clean {
                state = .idle
                return .stop
            }
            state = .latched(confirmed: confirmed)
            return nil
        case .ending:
            state = .idle
            return nil
        case .idle, .latched:
            return nil
        }
    }

    /// The recording the current press started is live.
    mutating func recordingStarted() {
        switch state {
        case let .holding(since, _): state = .holding(since: since, confirmed: true)
        case .latched: state = .latched(confirmed: true)
        case .closing: state = .closing(confirmed: true)
        case .idle, .ending: break
        }
    }

    /// Return, Esc or a stop ended the recording; a latch no longer applies.
    mutating func recordingEnded() {
        switch state {
        case .latched(confirmed: true), .closing(confirmed: true): state = .idle
        // Esc while still held: the release has nothing left to end or latch.
        case .holding(_, confirmed: true): state = .ending
        default: break
        }
    }

    /// A start came to nothing (the microphone failed to open).
    mutating func startFailed() {
        switch state {
        case .holding(_, confirmed: false), .latched(confirmed: false), .closing(confirmed: false): state = .idle
        default: break
        }
    }

    /// The press is cut off from its release. A latched recording normally keeps
    /// running, unless the setting changes the way it would be stopped.
    mutating func settle(includingLatched: Bool = false) -> DictationCommand? {
        switch state {
        case .holding, .closing:
            state = .idle
            return .stop
        case .latched:
            guard includingLatched else { return nil }
            state = .idle
            return .stop
        case .idle, .ending:
            state = .idle
            return nil
        }
    }
}

// MARK: - Controller

/// Owns the shortcuts and turns them into dictation commands.
@MainActor
final class ShortcutController {
    private enum HotkeyID: UInt32 {
        case discard = 1, finish, dictate = 10

        var command: DictationCommand {
            switch self {
            case .discard: .discard
            case .finish: .finish
            case .dictate: .toggle
            }
        }
    }

    private var dictate: Shortcut
    private var press: DictationPress
    private var mode: DictationMode { press.mode }
    // Fixed: during a recording, Return inserts and Esc discards.
    private let insert = KeyCombo.returnKey
    private let discard = KeyCombo.escape
    private lazy var tap = KeyboardTap(watch: watch) { [weak self] event in
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self?.handle(event) }
        }
    }
    /// Runs each command; DictationService.handle in the app.
    var perform: ((DictationCommand) -> Void)?
    private var serviceReady = false
    private var recording = false
    private var streamingOutput = false
    // A shortcut recorder is open: its keys must reach it, not start dictation.
    private var paused = false
    // Combinations that could not be registered (another app holds them); the tap
    // still sees those keys and they work as before, unswallowed.
    private var unswallowed: [KeyCombo: HotkeyID] = [:]

    init() {
        dictate = DictationShortcut.current()
        press = DictationPress(mode: DictationShortcut.mode(for: dictate))
        let center = NotificationCenter.default
        center.addObserver(forName: .localVoiceShortcutRecording, object: nil, queue: .main) { [weak self] note in
            let active = note.object as? Bool ?? false
            MainActor.assumeIsolated { self?.setPaused(active) }
        }
        center.addObserver(forName: .localVoiceShortcutsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadConfig() }
        }
        registerDictate()
    }

    /// Starts watching the keyboard; false without Accessibility.
    @discardableResult
    func startWatching() -> Bool {
        let started = tap.start()
        if !started { shortcutLog.error("The keyboard tap is unavailable; tap gestures and chords will not work") }
        return started
    }

    /// Follows edits of the shortcut in the config file.
    func reloadConfig() {
        let current = DictationShortcut.current()
        let currentMode = DictationShortcut.mode(for: current)
        guard current != dictate || currentMode != mode else { return }
        if let command = press.settle(includingLatched: true) { send(command) }
        press.mode = currentMode
        dictate = current
        registerDictate()
    }

    private var capturedDictate: KeyCombo? {
        guard let combo = dictate.combo, combo.isTypingKey || combo.modifiers.contains(.fn) else { return nil }
        return combo
    }

    /// The tap's view: the gesture or modifier chord dictation uses, and the keys it
    /// may have to stand in for when their Carbon hotkey could not be registered.
    private var watch: KeyboardTap.Watch {
        // While a recorder is open nothing is tracked, so taps made in it do not
        // count toward a gesture after it closes.
        if paused { return .init(gesture: nil, chord: nil, keys: []) }
        var watch = KeyboardTap.Watch(gesture: nil, chord: nil, keys: [insert.keyCode, discard.keyCode])
        switch dictate {
        case let .taps(taps):
            watch.gesture = taps
            if serviceReady && taps.modifier == .fn { watch.consumeFn = true }
        case let .chord(modifiers):
            watch.chord = modifiers
            watch.catchChordInterruption = mode != .toggle
            watch.allowAdditionalModifiersWhileDown = mode != .toggle
            if serviceReady && modifiers.contains(.fn) { watch.consumeFn = true }
        case let .combo(combo):
            watch.keys.insert(combo.keyCode)
            if serviceReady, let capturedDictate { watch.capture.insert(capturedDictate) }
        case .doubleTap:
            break
        }
        return watch
    }

    /// What dictation reports; delivered on the main thread.
    func dictation(_ event: DictationEvent) {
        switch event {
        case .ready:
            serviceReady = true
            registerDictate()
        case .stopped:
            serviceReady = false
            press = DictationPress(mode: mode)
            setRecording(false)
            registerDictate()
        case .recording(true):
            press.recordingStarted()
            setRecording(true)
        case .recording(false):
            press.recordingEnded()
            setRecording(false)
        case .idle:
            press.startFailed()
        case let .streamingOutput(active):
            guard recording else { return }
            streamingOutput = active
            if active { unregisterRecordingKeys() }
            else if !paused { registerRecordingKeys() }
        }
    }

    /// The dictation shortcut went down or up, as Carbon or the tap would report it
    /// (the smoke test drives the controller through this).
    func dictationShortcut(pressed: Bool, clean: Bool = true) {
        if pressed { dictatePressed() } else { dictateReleased(clean: clean) }
    }

    private func send(_ command: DictationCommand) {
        // Before ready the model is still loading; a buffered toggle would start a
        // recording long after the gesture.
        guard serviceReady, !paused else { return }
        perform?(command)
    }

    private func setPaused(_ value: Bool) {
        guard value != paused else { return }
        // The recorder takes the keys: a hold in progress would never see its release.
        if value, let command = press.settle() { send(command) }
        paused = value
        // Unregister so the recorder can capture the combination itself.
        registerDictate()
        if recording {
            unregisterRecordingKeys()
            if !paused { registerRecordingKeys() }
        }
    }

    private func register(_ id: HotkeyID, _ combo: KeyCombo, fallback: Bool = true) {
        unswallowed = unswallowed.filter { $0.value != id }
        if !CarbonHotkeys.shared.register(id.rawValue, keyCode: combo.keyCode, modifiers: combo.modifiers.carbon,
                                          action: { [weak self] pressed in self?.fired(id, pressed: pressed) }), fallback {
            unswallowed[combo] = id
        }
    }

    private func fired(_ id: HotkeyID, pressed: Bool) {
        if id == .dictate {
            if pressed { dictatePressed() } else { dictateReleased(clean: true) }
        } else if pressed {
            send(id.command)
        }
    }

    // MARK: Modes

    private func dictatePressed() {
        guard serviceReady, !paused else { return }
        let deferStop = if case .chord = dictate { true } else { false }
        if let command = press.pressed(at: ProcessInfo.processInfo.systemUptime, deferStop: deferStop) { send(command) }
    }

    private func dictateReleased(clean: Bool) {
        let time = ProcessInfo.processInfo.systemUptime
        if let command = press.released(at: time, clean: clean || press.hasHeld(at: time)) { send(command) }
    }

    private func unregister(_ id: HotkeyID) {
        CarbonHotkeys.shared.unregister(id.rawValue)
        unswallowed = unswallowed.filter { $0.value != id }
    }

    /// A combination is taken from other apps only while a service is ready to
    /// act on it: not while the model loads, and not after dictation stopped.
    private func registerDictate() {
        if let combo = dictate.combo, capturedDictate == nil, !paused, serviceReady {
            register(.dictate, combo)
        } else {
            unregister(.dictate)
        }
        tap.setWatch(watch)
    }

    private func registerRecordingKeys() {
        guard !streamingOutput else { return }
        register(.discard, discard)
        register(.finish, insert)
    }

    private func unregisterRecordingKeys() {
        for id in [HotkeyID.discard, .finish] { unregister(id) }
    }

    private func setRecording(_ active: Bool) {
        guard active != recording else { return }
        recording = active
        if !active { streamingOutput = false }
        unregisterRecordingKeys()
        if active && !paused { registerRecordingKeys() }
    }

    func handle(_ event: TapEvent) {
        guard !paused else { return }
        switch event {
        case .tapInterrupted:
            if let command = press.settle() { send(command) }
        case .gesture:
            dictatePressed()
        case .chordInterrupted:
            if !press.hasHeld(at: ProcessInfo.processInfo.systemUptime) { dictateReleased(clean: false) }
        case .chord(.pressed):
            if mode != .toggle { dictatePressed() }
        case let .chord(.released(clean)):
            if mode != .toggle { dictateReleased(clean: clean) }
        case let .chord(.ended(clean)):
            if mode == .toggle && clean { dictatePressed() }
        case let .key(keyCode, rawFlags, down):
            let modifiers = KeyModifiers(cgFlags: CGEventFlags(rawValue: rawFlags))
            if down && keyCode == ShortcutKey.escape && modifiers == .option {
                // Option+Esc stops dictation, as it always has; observed, not swallowed.
                send(.quit)
                return
            }
            if !down {
                // The modifiers may already be up; the key alone identifies the release.
                if let combo = dictate.combo, combo.keyCode == keyCode, unswallowed[combo] == .dictate {
                    dictateReleased(clean: true)
                }
                if capturedDictate?.keyCode == keyCode { dictateReleased(clean: true) }
                return
            }
            let combo = KeyCombo(keyCode: keyCode, modifiers: modifiers)
            if combo == capturedDictate {
                dictatePressed()
                return
            }
            if let id = unswallowed[combo] {
                if id == .dictate {
                    dictatePressed()
                } else if recording {
                    send(id.command)
                }
                return
            }
            // The plain keys are Carbon hotkeys and arrive there, swallowed.
            // With a modifier (Shift+Return) they still end the recording, as
            // as they always did, but reach the app as well.
            guard recording, !streamingOutput, !modifiers.isEmpty, combo != dictate.combo else { return }
            if keyCode == discard.keyCode {
                send(.discard)
            } else if keyCode == insert.keyCode {
                send(.finish)
            }
        }
    }
}
