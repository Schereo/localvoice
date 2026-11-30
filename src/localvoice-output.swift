import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

// What dictation does outside the app: insert the transcript where the cursor is, pause
// and resume media players, and play the start and stop sounds. Before this, the Python
// service did the same in utils/clipboard.py, utils/media_pause.py and utils/player.py.

// MARK: - Insertion

/// How a transcript reached the user, as the pill reports it.
enum DeliveryOutcome: Equatable {
    /// Pasted into the focused field.
    case pasted
    /// No field could take it: it stays on the clipboard ("Copied").
    case copied
    /// The clipboard failed; typed into the field instead.
    case typed
    /// Neither: nothing could take it.
    case failed
    /// Dictation stopped while the transcript was on its way; nothing was pasted.
    case abandoned
}

/// The system services insertion uses; the tests replace them.
protocol InsertionSystem: AnyObject {
    /// Saves what the clipboard holds now.
    func saveClipboard() -> ClipboardSnapshot?
    /// Writes the text; false if the pasteboard failed or did not answer in time.
    func copy(_ text: String) -> Bool
    /// A confident "no" only: true whenever the focused element might take text.
    func focusedElementAcceptsText() -> Bool
    func sendPaste()
    func type(_ text: String) -> Bool
    /// Puts the saved contents back unless something else wrote the clipboard since.
    func restoreClipboard(_ snapshot: ClipboardSnapshot, after delay: TimeInterval)
}

/// The clipboard's items before a transcript replaced them.
final class ClipboardSnapshot: @unchecked Sendable {
    let items: [[NSPasteboard.PasteboardType: Data]]

    init(items: [[NSPasteboard.PasteboardType: Data]]) {
        self.items = items
    }
}

enum Insertion {
    /// How long the previous clipboard waits before it is put back: the app that got ⌘V
    /// reads the pasteboard asynchronously, some (Electron) a little late.
    static let restoreDelay: TimeInterval = 1.0

    /// Puts the transcript on the clipboard and pastes it into the focused field, then
    /// gives the clipboard its previous contents back. Never sends ⌘V unless the new
    /// transcript reached the clipboard; if no field can take it, it stays there. If the
    /// clipboard fails, the transcript is typed instead.
    /// `wanted` is asked again before every keystroke goes out: a service that was
    /// stopped while the pasteboard stalled must not paste into whatever has the focus
    /// by then. The previous clipboard still comes back.
    static func deliver(_ text: String, using system: InsertionSystem,
                        while wanted: () -> Bool = { true }) -> DeliveryOutcome {
        let saved = system.saveClipboard()
        guard wanted() else { return .abandoned }
        if system.copy(text) {
            guard wanted() else {
                if let saved { system.restoreClipboard(saved, after: 0) }
                return .abandoned
            }
            guard system.focusedElementAcceptsText() else {
                dictationLog.info("The focused element does not accept text; the transcript stays on the clipboard.")
                return .copied
            }
            guard wanted() else {
                if let saved { system.restoreClipboard(saved, after: 0) }
                return .abandoned
            }
            system.sendPaste()
            if let saved { system.restoreClipboard(saved, after: restoreDelay) }
            return .pasted
        }
        guard wanted() else { return .abandoned }
        if system.focusedElementAcceptsText(), wanted(), system.type(text) {
            dictationLog.info("Typed the transcript directly.")
            return .typed
        }
        return .failed
    }
}

/// The real thing: NSPasteboard, the Accessibility API and synthetic key events.
final class SystemInsertion: InsertionSystem, @unchecked Sendable {
    /// A wedged pasteboard server must cost a failed copy, never a hung dictation.
    var pasteboardTimeout: TimeInterval = 5
    private static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
    /// Everything that touches the pasteboard runs here, one after the other.
    let pasteboardQueue = DispatchQueue(label: "com.localvoice.pasteboard")
    private let pasteboardName: NSPasteboard.Name
    // The restore still to come, only touched on the pasteboard queue: what the user had
    // on the clipboard before LocalVoice wrote to it, and the change count of
    // LocalVoice's last write. While the pasteboard still has that count, it holds a
    // transcript, and the next paste carries this original forward instead of saving
    // the transcript as "the previous clipboard".
    private var original: ClipboardSnapshot?
    private var lastWriteCount = -1
    private var restoreSerial = 0

    /// `pasteboard`: the general one; the tests use a private one.
    init(pasteboard: NSPasteboard.Name = .general) {
        pasteboardName = pasteboard
    }

    /// Runs `body` on the pasteboard queue; nil if it did not finish in time. A body that
    /// had not started by then is skipped: the caller has moved on (typed the text, given
    /// up), and a write that ran later would overwrite what the user copied since.
    private func bounded<T>(_ body: @escaping @Sendable () -> T) -> T? {
        let done = DispatchSemaphore(value: 0)
        let result = Shared<T?>(nil)
        let expired = Shared(false)
        pasteboardQueue.async {
            guard !expired.value else { return }
            result.value = body()
            done.signal()
        }
        guard done.wait(timeout: .now() + pasteboardTimeout) == .success else {
            expired.value = true
            dictationLog.error("The pasteboard did not answer within \(Int(pasteboardTimeout)) s; "
                + "restarting it usually helps: killall pboard")
            return nil
        }
        return result.value
    }

    func saveClipboard() -> ClipboardSnapshot? {
        let name = pasteboardName
        return bounded { [self] in
            let pasteboard = NSPasteboard(name: name)
            // A paste right after another: the pasteboard still holds the last
            // transcript, and what the user had before it is already saved.
            if let original, pasteboard.changeCount == lastWriteCount { return original }
            let items = (pasteboard.pasteboardItems ?? []).map { item in
                Dictionary(item.types.compactMap { type in item.data(forType: type).map { (type, $0) } },
                           uniquingKeysWith: { first, _ in first })
            }
            return ClipboardSnapshot(items: items)
        } ?? nil
    }

    func copy(_ text: String) -> Bool {
        let name = pasteboardName
        let written: Bool? = bounded { [self] in
            let pasteboard = NSPasteboard(name: name)
            pasteboard.clearContents()
            guard pasteboard.setString(text, forType: .string) else { return false }
            lastWriteCount = pasteboard.changeCount
            return true
        }
        return written == true
    }

    func restoreClipboard(_ snapshot: ClipboardSnapshot, after delay: TimeInterval) {
        let name = pasteboardName
        pasteboardQueue.async { [self] in
            // One transaction across consecutive pastes: the newest restore is the one
            // that counts, and it carries the original clipboard.
            original = snapshot
            restoreSerial += 1
            let serial = restoreSerial
            let expected = lastWriteCount
            pasteboardQueue.asyncAfter(deadline: .now() + delay) { [self] in
                guard serial == restoreSerial else { return }
                original = nil
                let pasteboard = NSPasteboard(name: name)
                // Someone copied something meanwhile: theirs stays.
                guard pasteboard.changeCount == expected else { return }
                pasteboard.clearContents()
                let items = snapshot.items.map { entries -> NSPasteboardItem in
                    let item = NSPasteboardItem()
                    for (type, data) in entries { item.setData(data, forType: type) }
                    return item
                }
                if !items.isEmpty { pasteboard.writeObjects(items) }
            }
        }
    }

    func focusedElementAcceptsText() -> Bool {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 1.0)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return true }
        let element = focused as! AXUIElement
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success,
              let role = role as? String else { return true }
        if Self.textRoles.contains(role) { return true }
        // Editable web content and custom views rarely use the text roles but do
        // expose a selected text range.
        var range: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range) == .success {
            return true
        }
        dictationLog.info("Focused element role \(role) does not accept text; keeping the clipboard only.")
        return false
    }

    func sendPaste() {
        // The pasteboard holds the transcript; give it a moment to settle.
        usleep(50_000)
        let source = CGEventSource(stateID: .combinedSessionState)
        let vKey: CGKeyCode = 9
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: down)
            event?.flags = .maskCommand
            event?.post(tap: .cghidEventTap)
        }
    }

    func type(_ text: String) -> Bool {
        usleep(100_000)
        let source = CGEventSource(stateID: .combinedSessionState)
        let units = Array(text.utf16)
        var offset = 0
        // Key events carry at most 20 UTF-16 units each.
        while offset < units.count {
            var end = min(offset + 20, units.count)
            // Never split a surrogate pair.
            if end < units.count, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
            let slice = Array(units[offset..<end])
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { return false }
                event.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: slice)
                event.post(tap: .cghidEventTap)
            }
            offset = end
            usleep(5_000)
        }
        return true
    }
}

// MARK: - Media pause

/// Pauses Spotify and Music while a recording runs and resumes exactly what it paused:
/// only players that are playing are paused, so nothing is ever started. Spotify and
/// Music report their state over Apple Events, so macOS asks once for the Automation
/// permission ("LocalVoice wants to control Spotify") on first use. Browser tabs would
/// need the private MediaRemote framework and are out of scope.
protocol MediaControl: AnyObject {
    /// Pauses what plays; returns whether anything was paused.
    func pausePlaying() -> Bool
    func resumePaused()
}

final class AppleScriptMedia: MediaControl, @unchecked Sendable {
    static let players = ["com.spotify.client": "Spotify", "com.apple.Music": "Music"]
    /// Covers a pending Automation prompt, which holds the Apple Event until answered.
    static let timeout: TimeInterval = 8
    /// The apps paused for the current recording; only touched on the media queue.
    private var paused: [String] = []
    /// Listing running apps without spawning osascript.
    var runningPlayers: () -> [String] = {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        return ["com.spotify.client", "com.apple.Music"].filter(running.contains).compactMap { AppleScriptMedia.players[$0] }
    }
    var osascript: (String) -> String? = AppleScriptMedia.runScript

    static func pauseScript(_ players: [String]) -> String {
        (["set pausedApps to {}"] + players.map { app in
            """
            if application "\(app)" is running then
                tell application "\(app)"
                    if player state is playing then
                        pause
                        set end of pausedApps to "\(app)"
                    end if
                end tell
            end if
            """
        } + ["return pausedApps"]).joined(separator: "\n")
    }

    /// Runs a script with osascript; nil if it failed or timed out.
    static func runScript(_ script: String) -> String? {
        guard let process = try? ChildProcess.spawn("/usr/bin/osascript", ["-e", script], input: false, output: true) else {
            dictationLog.warning("Could not run osascript.")
            return nil
        }
        let output = Shared(Data())
        let finished = DispatchSemaphore(value: 0)
        let reader = Thread {
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = chunk.withUnsafeMutableBytes { Darwin.read(process.output, $0.baseAddress, $0.count) }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                output.mutate { $0.append(contentsOf: chunk[0..<count]) }
            }
            process.close(process.output)
            finished.signal()
        }
        reader.start()
        guard process.wait(timeout: timeout) else {
            dictationLog.warning("Controlling a media player timed out, likely waiting on the Automation permission; answer it and dictate again.")
            process.kill(closing: false)
            return nil
        }
        _ = finished.wait(timeout: .now() + 1)
        guard process.exitStatus.map({ $0 == 0 }) == true else { return nil }
        return String(decoding: output.value, as: UTF8.self)
    }

    func pausePlaying() -> Bool {
        paused = []
        let players = runningPlayers()
        guard !players.isEmpty else { return false }
        guard let result = osascript(Self.pauseScript(players)) else {
            dictationLog.warning("Could not pause media players.")
            return false
        }
        paused = result.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { Self.players.values.contains($0) }
        if !paused.isEmpty { dictationLog.info("Paused for dictation: \(paused.joined(separator: ", "))") }
        return !paused.isEmpty
    }

    func resumePaused() {
        let apps = paused
        paused = []
        for app in apps where osascript("tell application \"\(app)\" to play") == nil {
            dictationLog.warning("Could not resume \(app).")
        }
        if !apps.isEmpty { dictationLog.info("Resumed after dictation: \(apps.joined(separator: ", "))") }
    }
}

// MARK: - Sounds

protocol SoundPlayer: AnyObject {
    func playStart()
    func playStop()
}

/// The start and stop sounds (Resources/on.wav, off.wav) through NSSound. Each play uses
/// a copy, so quick start/stop sounds never cut each other off.
final class SystemSounds: SoundPlayer, @unchecked Sendable {
    private let start: NSSound?
    private let stop: NSSound?

    init(directory: URL?) {
        func load(_ name: String) -> NSSound? {
            guard let url = directory?.appendingPathComponent(name),
                  let sound = NSSound(contentsOf: url, byReference: true) else {
                dictationLog.warning("Sound file not found: \(name)")
                return nil
            }
            return sound
        }
        start = load("on.wav")
        stop = load("off.wav")
    }

    private func play(_ sound: NSSound?) {
        guard let sound, let copy = sound.copy() as? NSSound else { return }
        copy.play()
    }

    var isLoaded: Bool { start != nil && stop != nil }

    func playStart() { play(start) }
    func playStop() { play(stop) }
}
