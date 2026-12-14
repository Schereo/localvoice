import AppKit
import Foundation

// Insertion decisions (tests/test_recording_boundaries.py's delivery cases and
// utils/clipboard.py), the clipboard round trip on a private pasteboard, media pause
// (utils/media_pause.py) and the sounds (utils/player.py).

final class FakeInsertion: InsertionSystem, @unchecked Sendable {
    var copies = true
    var accepts = true
    var types = true
    var events: [String] = []
    func saveClipboard() -> ClipboardSnapshot? { events.append("save"); return ClipboardSnapshot(items: []) }
    func copy(_ text: String) -> Bool { events.append("copy \(text)"); return copies }
    func focusedElementAcceptsText() -> Bool { events.append("focus"); return accepts }
    func sendPaste() { events.append("paste") }
    func type(_ text: String) -> Bool { events.append("type \(text)"); return types }
    func restoreClipboard(_ snapshot: ClipboardSnapshot, after delay: TimeInterval) { events.append("restore") }
}

@main
struct OutputTests {
    static func main() {
        runSuite("output", [
            ("a transcript is pasted, then the old clipboard comes back", {
                let system = FakeInsertion()
                try expectEqual(Insertion.deliver("Hallo", using: system), .pasted)
                try expectEqual(system.events, ["save", "copy Hallo", "focus", "paste", "restore"])
            }),
            ("no text field: the transcript stays on the clipboard, no ⌘V", {
                let system = FakeInsertion()
                system.accepts = false
                try expectEqual(Insertion.deliver("Hallo", using: system), .copied)
                try expect(!system.events.contains("paste") && !system.events.contains("restore"), "kept")
            }),
            ("a failed copy never sends ⌘V; the transcript is typed instead", {
                let system = FakeInsertion()
                system.copies = false
                try expectEqual(Insertion.deliver("Hallo", using: system), .typed)
                try expect(!system.events.contains("paste"), "no paste of the old clipboard")
                system.types = false
                try expectEqual(Insertion.deliver("Hallo", using: system), .failed)
                system.types = true
                system.accepts = false
                try expectEqual(Insertion.deliver("Hallo", using: system), .failed)
            }),
            ("the clipboard round trip restores every type unless someone wrote meanwhile", {
                let name = NSPasteboard.Name("com.localvoice.tests.\(UUID().uuidString)")
                let pasteboard = NSPasteboard(name: name)
                defer { pasteboard.releaseGlobally() }
                pasteboard.clearContents()
                let item = NSPasteboardItem()
                item.setString("vorher", forType: .string)
                item.setData(Data([1, 2, 3]), forType: NSPasteboard.PasteboardType("com.localvoice.test"))
                pasteboard.writeObjects([item])
                let system = SystemInsertion(pasteboard: name)
                let saved = system.saveClipboard()
                try expect(system.copy("Transkript"), "copied")
                try expectEqual(pasteboard.string(forType: .string), "Transkript")
                system.restoreClipboard(saved!, after: 0.05)
                try expect(eventually { pasteboard.string(forType: .string) == "vorher" }, "restored")
                try expectEqual(pasteboard.data(forType: NSPasteboard.PasteboardType("com.localvoice.test")), Data([1, 2, 3]))
                // Someone copies after the transcript: their copy stays.
                let again = system.saveClipboard()
                try expect(system.copy("Zweites"), "copied")
                system.restoreClipboard(again!, after: 0.1)
                pasteboard.clearContents()
                pasteboard.setString("vom Nutzer", forType: .string)
                usleep(300_000)
                try expectEqual(pasteboard.string(forType: .string), "vom Nutzer")
            }),
            ("two pastes in quick succession still bring back the original clipboard", {
                let name = NSPasteboard.Name("com.localvoice.tests.\(UUID().uuidString)")
                let pasteboard = NSPasteboard(name: name)
                defer { pasteboard.releaseGlobally() }
                pasteboard.clearContents()
                pasteboard.setString("Original", forType: .string)
                let system = SystemInsertion(pasteboard: name)
                // The second paste starts inside the first one's restore delay: what it
                // finds on the clipboard is the first transcript, not the user's text.
                let first = system.saveClipboard()
                try expect(system.copy("Erstes Transkript"), "copied")
                system.restoreClipboard(first!, after: 0.3)
                let second = system.saveClipboard()
                try expectEqual(second?.items.first?[.string], Data("Original".utf8), "the original is carried forward")
                try expect(system.copy("Zweites Transkript"), "copied")
                system.restoreClipboard(second!, after: 0.3)
                usleep(150_000)
                try expectEqual(pasteboard.string(forType: .string), "Zweites Transkript", "not restored early")
                try expect(eventually { pasteboard.string(forType: .string) == "Original" }, "the original comes back")
                // After the transaction, a save reads the pasteboard again.
                pasteboard.clearContents()
                pasteboard.setString("Neu", forType: .string)
                try expectEqual(system.saveClipboard()?.items.first?[.string], Data("Neu".utf8))
            }),
            ("a copy that timed out behind a stalled pasteboard never runs later", {
                let name = NSPasteboard.Name("com.localvoice.tests.\(UUID().uuidString)")
                let pasteboard = NSPasteboard(name: name)
                defer { pasteboard.releaseGlobally() }
                pasteboard.clearContents()
                pasteboard.setString("vom Nutzer", forType: .string)
                let system = SystemInsertion(pasteboard: name)
                system.pasteboardTimeout = 0.1
                let stalled = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
                system.pasteboardQueue.async {
                    stalled.signal()
                    release.wait()
                }
                stalled.wait()
                try expect(system.saveClipboard() == nil, "the save timed out")
                try expect(!system.copy("Transkript"), "the copy timed out")
                release.signal()
                system.pasteboardQueue.sync {}
                try expectEqual(pasteboard.string(forType: .string), "vom Nutzer", "the late copy was skipped")
                try expect(system.copy("Nächstes"), "the pasteboard works again")
            }),
            ("a delivery abandoned on the way pastes and types nothing", {
                for allowed in 0...3 {
                    let system = FakeInsertion()
                    var asked = 0
                    let outcome = Insertion.deliver("Hallo", using: system, while: {
                        asked += 1
                        return asked <= allowed
                    })
                    try expectEqual(outcome, allowed == 3 ? .pasted : .abandoned, "\(allowed) checks passed")
                    try expectEqual(system.events.contains("paste"), allowed == 3)
                    try expect(!system.events.contains { $0.hasPrefix("type") }, "nothing typed")
                    // A transcript already on the clipboard gives way to what was there.
                    if (1...2).contains(allowed) { try expectEqual(system.events.last, "restore") }
                }
                let failing = FakeInsertion()
                failing.copies = false
                var asked = 0
                try expectEqual(Insertion.deliver("Hallo", using: failing, while: { asked += 1; return asked < 2 }), .abandoned)
                try expect(!failing.events.contains { $0.hasPrefix("type") }, "nothing typed after a stop")
            }),
            ("media pause skips osascript when no player runs, resumes only what it paused", {
                let media = AppleScriptMedia()
                let scripts = Shared<[String]>([])
                media.osascript = { script in scripts.mutate { $0.append(script) }; return "Spotify\n" }
                media.runningPlayers = { [] }
                try expect(!media.pausePlaying(), "nothing paused")
                media.resumePaused()
                try expect(scripts.value.isEmpty, "no osascript without a player")
                media.runningPlayers = { ["Spotify", "Music"] }
                try expect(media.pausePlaying(), "Spotify paused")
                try expect(scripts.value[0].contains("if player state is playing then"), "only a playing player")
                try expect(scripts.value[0].contains("application \"Music\""), "both asked")
                media.resumePaused()
                try expectEqual(scripts.value.last, "tell application \"Spotify\" to play")
                media.resumePaused()
                try expectEqual(scripts.value.count, 2, "resumed once")
                media.osascript = { _ in nil }
                try expect(!media.pausePlaying(), "a failed script pauses nothing")
            }),
            ("the pause script asks each player and returns what it paused", {
                let script = AppleScriptMedia.pauseScript(["Spotify"])
                try expect(script.hasPrefix("set pausedApps to {}") && script.hasSuffix("return pausedApps"), "shape")
                try expectEqual(AppleScriptMedia.runScript("return \"a, b\""), "a, b\n")
            }),
            ("sounds load from the bundle; missing ones are skipped", {
                let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                let sounds = SystemSounds(directory: root.appendingPathComponent("assets/sounds"))
                try expect(sounds.isLoaded, "on.wav and off.wav")  // not played: check.sh stays quiet
                let none = SystemSounds(directory: nil)
                try expect(!none.isLoaded, "nothing to load")
                none.playStart()
            }),
            ("an unconfirmed streaming edit is logged by kind of character, never by its text", {
                try expectEqual(AXStreamingTextTarget.difference("Hallo\n", "Hallo"),
                                "first difference at unit 5: field has U+000A, expected end of text")
                try expectEqual(AXStreamingTextTarget.difference("ab\u{00a0}", "abc"),
                                "first difference at unit 2: field has U+00A0, expected letter")
                try expectEqual(AXStreamingTextTarget.difference("x\"\"", "x\"y"),
                                "first difference at unit 2: field has U+0022, expected letter")
                try expectEqual(AXStreamingTextTarget.difference("7", "4"),
                                "first difference at unit 0: field has digit, expected digit")
            }),
        ])
    }
}
