import Foundation

// The words the shortcuts and dictation speak to each other (ShortcutController and
// DictationService), in a file of their own so both can be tested apart.

/// What happens to a recording, as the shortcuts ask for it.
enum DictationCommand: String, Equatable, Sendable {
    /// The hotkey in toggle mode: start a recording, or stop one and insert.
    case toggle
    /// Hold to talk: the press starts; the release stops and inserts, or cancels
    /// (discards) when another key came in between. Both queue behind the start.
    case start, stop, cancel
    /// Return and Esc during a recording; only for a recording that collects now.
    case finish, discard
    /// Option+Esc: stop dictation.
    case quit
}

/// What dictation tells the shortcuts.
enum DictationEvent: Equatable, Sendable {
    /// Commands are accepted from now on (the model has loaded).
    case ready
    /// Dictation stopped (model switch, quit, ⌥Esc): shortcuts are released.
    case stopped
    /// A recording started (true) or stopped (false) collecting audio.
    case recording(Bool)
    /// Live text has taken ownership of the recording's output.
    case streamingOutput(Bool)
    /// A start came to nothing (the microphone failed to open).
    case idle
}
