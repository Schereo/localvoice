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
    static func deliver(_ text: String, using system: InsertionSystem, pasteTarget: (() -> Bool)? = nil,
                        while wanted: () -> Bool = { true }) -> DeliveryOutcome {
        let saved = system.saveClipboard()
        guard wanted() else { return .abandoned }
        if system.copy(text) {
            guard wanted() else {
                if let saved { system.restoreClipboard(saved, after: 0) }
                return .abandoned
            }
            guard pasteTarget?() ?? system.focusedElementAcceptsText() else {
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
        if pasteTarget == nil, system.focusedElementAcceptsText(), wanted(), system.type(text) {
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
        // Let the pasteboard settle before delivery verifies the destination, not
        // between the focus check and the actual keystroke.
        if written == true { usleep(50_000) }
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

// MARK: - Streaming text

protocol StreamingTextTarget: AnyObject, Sendable {
    func isCurrent() -> Bool
    func update(_ text: String, while wanted: () -> Bool) -> Bool
}

/// Paste at the insertion point when an editor accepts ordinary paste but cannot
/// expose a rewritable range. Never send Backspace to revise unverifiable text.
final class PasteStreamingTextTarget: StreamingTextTarget, @unchecked Sendable {
    private let insertion: InsertionSystem
    private let focused: () -> Bool
    // Only the serial transcription worker updates these. The focus watcher just reads focus.
    private var previous = ""
    private var inserted = ""

    init(insertion: InsertionSystem, focused: @escaping () -> Bool) {
        self.insertion = insertion
        self.focused = focused
    }

    func isCurrent() -> Bool { focused() }

    func update(_ text: String, while wanted: () -> Bool) -> Bool {
        guard wanted(), focused() else { return false }
        // Paste text, never terminal control characters or a line that submits the prompt.
        let words = text.components(separatedBy: CharacterSet.controlCharacters.union(.whitespacesAndNewlines))
            .filter { !$0.isEmpty }
        let next = words.joined(separator: " ")
        guard !next.isEmpty, next != previous else { return true }
        let addition = StreamingTranscript.newSpeech(after: previous, in: next, editor: inserted)
        if !addition.isEmpty {
            guard Insertion.deliver(addition, using: insertion, pasteTarget: focused, while: wanted) == .pasted
            else { return false }
            inserted += addition
        }
        if !addition.isEmpty || words.count >= previous.split(separator: " ").count { previous = next }
        return true
    }
}

/// Bound to the exact editable element that had focus at the start. A web editor
/// may report AXSelectedText as writable but ignore the setter, so it gets typed
/// input addressed to the verified process after AX confirms the selection.
final class AXStreamingTextTarget: StreamingTextTarget, @unchecked Sendable {
    private let lock = NSLock()
    private let application: AXUIElement
    private let pid: pid_t
    private let field: AXUIElement
    private let webEditor: Bool
    private var value: String
    private var transcript: StreamingTranscript
    /// Set once an edit could not be verified: the field may not show what was typed
    /// (a terminal empties its input after each key) or may add text of its own. New
    /// words are then typed at the caret, unverified and never revised.
    private var unverified: (spoken: String, typed: String)?

    /// Terminal surfaces often support Paste without exposing editable AX text.
    /// Pin the destination before recording; keep the transcript on the clipboard
    /// if focus cannot be confirmed at finish.
    static func capturePasteTarget() -> () -> Bool {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return { false } }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.2)
        guard let field = focused(in: application),
              let role = attribute(field, kAXRoleAttribute) as? String,
              attribute(field, kAXSubroleAttribute) as? String != "AXSecureTextField",
              ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXWebArea", "AXGroup",
               "AXScrollArea"].contains(role) else { return { false } }
        return {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  let current = focused(in: application) else { return false }
            return CFEqual(current, field)
        }
    }

    init?() {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        // The system-wide AX object can fail to resolve focus even when the
        // active app's own AX object reports its focused editor.
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.2)
        guard let field = Self.focused(in: application) else { return nil }
        AXUIElementSetMessagingTimeout(field, 0.2)
        guard let role = Self.attribute(field, kAXRoleAttribute) as? String,
              role == "AXTextField" || role == "AXTextArea" || role == "AXSearchField" || role == "AXComboBox",
              Self.attribute(field, kAXSubroleAttribute) as? String != "AXSecureTextField",
              Self.settable(field, kAXSelectedTextRangeAttribute),
              Self.settable(field, kAXSelectedTextAttribute),
              let selection = Self.selection(field) else { return nil }
        let webEditor = Self.isWebEditor(field)
        guard let value = Self.editorValue(field, at: selection, webEditor: webEditor),
              NSMaxRange(selection) <= value.utf16.count else { return nil }
        self.application = application
        self.pid = pid
        self.field = field
        self.webEditor = webEditor
        self.value = value
        transcript = StreamingTranscript(selection: selection, in: value)
    }

    func isCurrent() -> Bool { isFocused() }

    func update(_ text: String, while wanted: () -> Bool) -> Bool {
        lock.withLock {
            if unverified != nil { return appendUnverified(text, while: wanted) }
            guard wanted(), isFocused(),
                  let selection = Self.selection(field),
                  let current = Self.editorValue(field, at: selection, webEditor: webEditor),
                  NSMaxRange(selection) <= current.utf16.count else { return false }
            if !sameText(current, value), !transcript.userEdited(from: value, to: current) { return false }
            value = current
            var next = transcript
            guard let (range, replacement) = next.edit(text, in: value) else {
                transcript = next
                return true
            }
            let changed = (value as NSString).replacingCharacters(in: range, with: replacement)
            let caret = NSRange(location: range.location + replacement.utf16.count, length: 0)
            let restore = StreamingTranscript.selectionAfterEdit(selection, replacing: range, with: caret)
            if range != selection {
                guard wanted(), matches(selection, value: value), setSelection(range),
                       confirmedSelection(in: value, accepting: [range], after: value, at: selection, while: wanted) != nil else {
                    dictationLog.info("Streaming could not select the previous transcript range.")
                    return false
                }
            }
            var sent = 0
            let edited = webEditor
                ? typeReplacement(replacement, at: range, sent: &sent, while: wanted)
                : replaceSelectedText(replacement, at: range, expected: changed, caret: caret, sent: &sent,
                                      while: wanted)
            guard edited else {
                // Only an edit that adds at the caret can go on unverified: it removed
                // nothing, so the worst case is a word too many or too few, never lost text.
                guard range == selection, range.length == 0, wanted(), isFocused() else {
                    dictationLog.info("Streaming could not verify the text edit.")
                    return false
                }
                dictationLog.info("Streaming could not verify the text edit; new words are typed without revising.")
                let typed = transcript.ownedText + String(decoding: replacement.utf16.prefix(sent), as: UTF16.self)
                unverified = (Self.words(typed), typed)
                return appendUnverified(text, while: wanted)
            }
            value = changed
            transcript = next
            // Keep the user's caret or selection in the part they're editing. Never
            // restore a cached selection if the user moved it again during the write.
            if restore != caret, wanted(), matches(caret, value: changed) { _ = setSelection(restore) }
            return true
        }
    }

    private func replaceSelectedText(_ replacement: String, at range: NSRange, expected: String, caret: NSRange,
                                     sent: inout Int, while wanted: () -> Bool) -> Bool {
        guard matches(range, value: value), wanted() else { return false }
        let status = AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, replacement as CFString)
        guard status == .success else {
            dictationLog.info("Streaming text edit was rejected (AX status \(status.rawValue)).")
            return false
        }
        sent = replacement.utf16.count
        // Some native editors select the replacement. Only move their caret after
        // verifying that the selection belongs to this edit.
        let inserted = NSRange(location: range.location, length: replacement.utf16.count)
        guard let actual = confirmedSelection(in: expected, accepting: [caret, inserted], after: value, at: range,
                                              allowMovedCaret: true, while: wanted) else { return false }
        return actual != inserted || actual == caret || (wanted() && matches(inserted, value: expected) && setSelection(caret)
            && confirmedSelection(in: expected, accepting: [caret], after: expected, at: actual, while: wanted) != nil)
    }

    private func typeReplacement(_ replacement: String, at range: NSRange, sent: inout Int,
                                 while wanted: () -> Bool) -> Bool {
        guard let source = Self.keySource() else { return false }
        let units = Array(replacement.utf16)
        // Chromium's ordinary key path drops events with multiple UTF-16 units.
        // Never send one half of a supplementary character.
        guard !units.contains(where: { UTF16.isLeadSurrogate($0) }) else { return false }
        var offset = 0
        var previous = value
        var current = range
        repeat {
            guard matches(current, value: previous), wanted() else { return false }
            let end = min(offset + 1, units.count)
            let slice = Array(units[offset..<end])
            if slice.isEmpty && current.length == 0 { return true }
            guard postKey(slice, source: source) else { return false }
            sent = end
            let expected = (previous as NSString).replacingCharacters(in: current, with: String(decoding: slice, as: UTF16.self))
            let caret = NSRange(location: current.location + slice.count, length: 0)
            guard confirmedSelection(in: expected, accepting: [caret], after: previous, at: current,
                                     allowMovedCaret: end == units.count,
                                     while: wanted) != nil else { return false }
            previous = expected
            current = caret
            offset = end
        } while offset < units.count
        return true
    }

    /// Types the words that are new since the last update at the caret, without
    /// reading the field back. Line breaks and control characters never go out: in a
    /// terminal they would submit the prompt.
    private func appendUnverified(_ text: String, while wanted: () -> Bool) -> Bool {
        guard var state = unverified, wanted(), isFocused() else { return false }
        let next = Self.words(text)
        guard !next.isEmpty, next != state.spoken else { return true }
        let addition = StreamingTranscript.newSpeech(after: state.spoken, in: next, editor: state.typed)
        if !addition.isEmpty {
            let units = Array(addition.utf16)
            guard !units.contains(where: { UTF16.isLeadSurrogate($0) }), let source = Self.keySource() else { return false }
            for unit in units {
                guard wanted(), isFocused(), postKey([unit], source: source) else { return false }
            }
            state.typed += addition
        }
        if !addition.isEmpty || next.split(separator: " ").count >= state.spoken.split(separator: " ").count {
            state.spoken = next
        }
        unverified = state
        return true
    }

    private static func words(_ text: String) -> String {
        text.components(separatedBy: CharacterSet.controlCharacters.union(.whitespacesAndNewlines))
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func keySource() -> CGEventSource? {
        guard let source = CGEventSource(stateID: .privateState) else { return nil }
        source.userData = Int64(getpid())
        return source
    }

    /// One key press for these UTF-16 units, or Delete for none, sent to the field's process.
    private func postKey(_ units: [UInt16], source: CGEventSource) -> Bool {
        // An empty replacement deletes only the verified selected range.
        let key: CGKeyCode = units.isEmpty ? 51 : 0
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return false }
        for event in [down, up] {
            event.flags = []
            if !units.isEmpty { event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units) }
            event.postToPid(pid)
        }
        return true
    }

    /// Selection and text cross a process boundary and need not be visible on
    /// the first read. Keep waiting only while they are consistent with this edit.
    private func confirmedSelection(in expected: String, accepting ranges: [NSRange],
                                    after previous: String, at oldRange: NSRange,
                                    allowMovedCaret: Bool = false,
                                    while wanted: () -> Bool) -> NSRange? {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.15
        // What the field last showed, for the log when the edit cannot be confirmed:
        // lengths and ranges only, never the text.
        var seen = "nothing readable"
        var difference = ""
        repeat {
            guard wanted() else { return nil }
            guard isFocused() else {
                dictationLog.info("Streaming edit unconfirmed: the field lost focus.")
                return nil
            }
            if let range = Self.selection(field), let value = Self.editorValue(field, at: range, webEditor: webEditor) {
                let changed = sameText(value, expected)
                if changed && ranges.contains(range) { return range }
                // The complete edit is visible and the user moved the caret. Leave it there.
                // Never accept a moved caret before a remaining character is sent.
                if changed, allowMovedCaret, !sameText(expected, previous) { return range }
                seen = "selection \(range.location)+\(range.length), \(value.utf16.count) units"
                difference = changed ? "" : "; " + Self.difference(value, expected)
                guard (changed || sameText(value, previous)),
                      range == oldRange || ranges.contains(range) else {
                    dictationLog.info("Streaming edit unconfirmed: the field shows \(seen); expected "
                        + "\(ranges.map { "\($0.location)+\($0.length)" }.joined(separator: " or ")), "
                        + "\(expected.utf16.count) units (before: \(previous.utf16.count))\(difference).")
                    return nil
                }
            }
            Thread.sleep(forTimeInterval: 0.01)
        } while ProcessInfo.processInfo.systemUptime < deadline
        dictationLog.info("Streaming edit unconfirmed after 150 ms: the field shows \(seen); expected "
            + "\(ranges.map { "\($0.location)+\($0.length)" }.joined(separator: " or ")), "
            + "\(expected.utf16.count) units (web editor: \(webEditor))\(difference).")
        return nil
    }

    private func matches(_ selection: NSRange, value: String) -> Bool {
        guard isFocused(),
              Self.selection(field) == selection,
              let actual = Self.editorValue(field, at: selection, webEditor: webEditor) else { return false }
        return sameText(actual, value)
    }

    private func sameText(_ actual: String, _ expected: String) -> Bool {
        if actual.utf16.elementsEqual(expected.utf16) { return true }
        // Chromium exposes an ordinary space at the end of editable text as NBSP
        // until another character is typed. The offset is the same in either case.
        return webEditor && actual.replacingOccurrences(of: "\u{00a0}", with: " ").utf16
            .elementsEqual(expected.replacingOccurrences(of: "\u{00a0}", with: " ").utf16)
    }

    private func isFocused() -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let focused = Self.focused(in: application) else { return false }
        return CFEqual(focused, field)
    }

    private static func isWebEditor(_ field: AXUIElement) -> Bool {
        var current = field
        for _ in 0..<20 {
            guard let parent = attribute(current, kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { return false }
            current = parent as! AXUIElement
            switch attribute(current, kAXRoleAttribute) as? String {
            case "AXWebArea": return true
            case "AXWindow", "AXApplication": return false
            default: break
            }
        }
        return false
    }

    /// Where the field's text first differs from the expected text, for the log: the
    /// offset and the kind of character on each side. Whitespace, control characters
    /// and punctuation are named by code point; letters and digits only by kind.
    static func difference(_ actual: String, _ expected: String) -> String {
        let a = Array(actual.utf16), e = Array(expected.utf16)
        var index = 0
        while index < a.count, index < e.count, a[index] == e[index] { index += 1 }
        func describe(_ units: [UInt16]) -> String {
            guard index < units.count else { return "end of text" }
            guard let scalar = Unicode.Scalar(units[index]) else { return "surrogate" }
            let code = String(format: "U+%04X", scalar.value)
            let properties = scalar.properties
            if properties.isWhitespace || properties.generalCategory == .control { return code }
            switch properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
                return "letter"
            case .decimalNumber, .letterNumber, .otherNumber:
                return "digit"
            default:
                return code
            }
        }
        return "first difference at unit \(index): field has \(describe(a)), expected \(describe(e))"
    }

    private static func editorValue(_ field: AXUIElement, at selection: NSRange, webEditor: Bool) -> String? {
        guard let value = attribute(field, kAXValueAttribute) as? String else { return nil }
        guard webEditor, !value.isEmpty, selection.location == 0, selection.length == 0,
              let children = attribute(field, kAXChildrenAttribute) as? [AXUIElement],
              children.count == 1, let paragraph = children.first else { return value }

        // Tiptap marks its sole empty paragraph even when Chromium exposes the
        // CSS-generated placeholder as the editor's value. A bare empty
        // contenteditable paragraph can also surface as a lone line break.
        let classes = attribute(paragraph, "AXDOMClassList") as? [String] ?? []
        if classes.contains("is-editor-empty") ||
           (value == "\n" && attribute(paragraph, kAXSubroleAttribute) as? String == "AXEmptyGroup") {
            return ""
        }
        return value
    }

    private func setSelection(_ range: NSRange) -> Bool {
        var range = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &range) else { return false }
        return AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }

    private static func focused(in system: AXUIElement) -> AXUIElement? {
        guard let element = attribute(system, kAXFocusedUIElementAttribute),
              CFGetTypeID(element) == AXUIElementGetTypeID() else { return nil }
        return (element as! AXUIElement)
    }

    private static func attribute(_ field: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(field, name as CFString, &result) == .success else { return nil }
        return result
    }

    private static func settable(_ field: AXUIElement, _ name: String) -> Bool {
        var result: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(field, name as CFString, &result) == .success && result.boolValue
    }

    private static func selection(_ field: AXUIElement) -> NSRange? {
        guard let attribute = attribute(field, kAXSelectedTextRangeAttribute),
              CFGetTypeID(attribute) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(attribute as! AXValue, .cfRange, &range),
              range.location >= 0, range.length >= 0, range.location <= Int.max - range.length else { return nil }
        return NSRange(location: range.location, length: range.length)
    }
}

/// Plans edits against the focused field's latest value. Only a transcript whose
/// text still matches the last verified write can be revised in place.
struct StreamingTranscript {
    private var previous = ""
    private var ownedStart: Int
    private let original: String
    private let allowsAppendFallback: Bool
    private var separator = ""
    private var appendOnly = false

    /// The transcript as last written into the field, with its leading space.
    var ownedText: String { previous.isEmpty ? original : separator + previous }

    init(selection: NSRange, in value: String) {
        ownedStart = selection.location
        original = (value as NSString).substring(with: selection)
        allowsAppendFallback = selection.length == 0 && selection.location == value.utf16.count
    }

    @discardableResult
    mutating func userEdited(from before: String, to after: String) -> Bool {
        guard !appendOnly else { return true }
        let owned = previous.isEmpty ? original : separator + previous
        let tail = before.utf16.count - ownedStart
        if Self.sharedPrefix(before, after) >= ownedStart + owned.utf16.count {
            return true // Only text after the transcript changed.
        }
        if after.utf16.count >= tail, after.utf16.suffix(tail).elementsEqual(before.utf16.suffix(tail)) {
            self.ownedStart = after.utf16.count - tail
            return true
        }
        // Never redirect a spoken replacement to the end if its target was edited.
        appendOnly = allowsAppendFallback
        return appendOnly
    }

    mutating func edit(_ text: String, in value: String) -> (NSRange, String)? {
        if previous.utf16.elementsEqual(text.utf16) { return nil }
        let end = value.utf16.count
        if appendOnly {
            let suffix = Self.newSpeech(after: previous, in: text, editor: value)
            // A retraction cannot move the append point back into words already shown.
            if !suffix.isEmpty ||
                text.split(whereSeparator: \.isWhitespace).count >= previous.split(whereSeparator: \.isWhitespace).count {
                previous = text
            }
            guard !suffix.isEmpty else { return nil }
            return (NSRange(location: end, length: 0), suffix)
        }

        let before = previous.isEmpty ? original : separator + previous
        if previous.isEmpty, allowsAppendFallback {
            separator = Self.spaceBetween((value as NSString).substring(to: ownedStart), text)
        }
        let after = text.isEmpty ? original : separator + text
        let shared = previous.isEmpty ? 0 : Self.sharedPrefix(before, after)
        let range = NSRange(location: ownedStart + shared, length: before.utf16.count - shared)
        previous = text
        return (range, String(decoding: after.utf16.dropFirst(shared), as: UTF16.self))
    }

    fileprivate static func newSpeech(after previous: String, in text: String, editor: String) -> String {
        if previous.isEmpty { return text }
        let oldWords = previous.split(whereSeparator: \.isWhitespace)
        if text.utf16.starts(with: previous.utf16) {
            let remainder = String(decoding: text.utf16.dropFirst(previous.utf16.count), as: UTF16.self)
            if let word = oldWords.last, editor.hasSuffix(word), remainder.first?.isWhitespace == false {
                return remainder  // Finish a word only if its beginning is still at the end.
            }
            let newWords = remainder.first?.isWhitespace == true ? remainder : String(remainder.drop(while: { !$0.isWhitespace }))
            let tail = newWords.trimmingCharacters(in: .whitespacesAndNewlines)
            return spaceBetween(editor, tail) + tail
        }
        // Final decoding can revise words. Use the last unchanged word to align
        // prior speech, and account for any already-published words after it.
        let newWords = text.split(whereSeparator: \.isWhitespace)
        let difference = newWords.difference(from: oldWords)
        let removed = Set(difference.removals.map { change in
            if case let .remove(offset, _, _) = change { return offset }
            return -1
        })
        let inserted = Set(difference.insertions.map { change in
            if case let .insert(offset, _, _) = change { return offset }
            return -1
        })
        let oldAnchor = oldWords.indices.last(where: { !removed.contains($0) })
        let newAnchor = newWords.indices.last(where: { !inserted.contains($0) })
        let boundary = if let oldAnchor, let newAnchor { newAnchor + oldWords.count - oldAnchor } else { oldWords.count }
        guard boundary < newWords.count else { return "" }
        let suffix = String(text[newWords[boundary].startIndex...])
        return spaceBetween(editor, suffix) + suffix
    }

    private static func spaceBetween(_ first: String, _ second: String) -> String {
        guard let last = first.last, !last.isWhitespace, let next = second.first,
              !next.isWhitespace, !".,;:?!…)]}".contains(next) else { return "" }
        return " "
    }

    /// AX ranges count UTF-16 units. Don't split a composed character at the seam.
    static func sharedPrefix(_ previous: String, _ next: String) -> Int {
        var units = 0
        for (lhs, rhs) in zip(previous, next) {
            let lhs = String(lhs)
            guard lhs.utf16.elementsEqual(String(rhs).utf16) else { break }
            units += lhs.utf16.count
        }
        return units
    }

    static func selectionAfterEdit(_ selection: NSRange, replacing range: NSRange,
                                   with caret: NSRange) -> NSRange {
        if selection == range || (selection.length == 0 && selection.location == NSMaxRange(range)) { return caret }
        func moved(_ position: Int) -> Int {
            if position <= range.location { return position }
            if position < NSMaxRange(range) { return caret.location }
            return position + caret.location - NSMaxRange(range)
        }
        let start = moved(selection.location)
        return NSRange(location: start, length: moved(NSMaxRange(selection)) - start)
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
