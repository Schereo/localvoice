# Usage in detail

## Keys

| Key | Action |
|---|---|
| Your hotkey (default: triple-tap **Ctrl**) | Start recording / stop and insert |
| **Enter** (while recording) | Stop and insert |
| **Esc** (while recording) | Discard the recording |
| **Cmd+,** (when LocalVoice is active) | Open LocalVoice Settings |

Enter and Esc belong to LocalVoice only while a recording runs: then they stop the recording and do not reach the app you are typing in, so Enter will not send a message in Slack. The rest of the time they are untouched. With a modifier (Shift-Enter) they end the recording too, but also reach the app. If another app already holds plain Enter or Esc, or LocalVoice cannot watch the keyboard itself (Input Monitoring), the keys end the recording and reach the app as before. Right at the start and end of a recording, a key pressed within a few milliseconds may still fall on the other side of that line.

## Insertion

The transcript is pasted wherever the cursor is. Before pasting, the focused UI element is checked through the Accessibility API; if it clearly cannot take text, nothing is typed — the transcript stays on the clipboard and the pill says `Copied`. Apps with incomplete accessibility trees (many Electron apps) keep the normal paste behaviour.

## Shortcuts

**Settings › Dictation › Hotkey**: click the field, press the new hotkey and hit Return; Esc closes without changing anything. It can be a key combination such as ⌥Space, modifiers pressed together such as ⌃⌘ (in Toggle it fires when you let go, unless another key or a click came in between; in Hold to Talk and Hybrid recording starts as you press them, and a key or click before you let go discards it), or a modifier tapped two to four times such as ⌃⌃⌃. The popover shows the keys as you press them and says when a combination cannot be used (no modifier, or Return/Esc). The menu beside the field picks the mode: **Toggle** (press to start, again to insert), **Hold to Talk** (hold while you speak, let go to insert) or **Hybrid** (a short press toggles, a long one is hold-to-talk); a tap gesture always toggles. The hotkey is paused while the popover is open, the arrow beside the field restores the default, and changes apply at once. Full reference: [configuration.md](configuration.md#dictate).

Any other key pressed between taps voids the sequence, so `Cmd+C` quickly followed by `Cmd+V` never triggers a double-tap. If your gesture collides with a system shortcut (macOS binds *press Cmd twice* to Siri, for example), change either side — Siri's binding lives in System Settings → Apple Intelligence & Siri.

## Microphone standby

By default the microphone is opened when a recording starts and released the moment it ends, so the macOS indicator tracks your dictation exactly. Capture runs in its own small process (see [how it works](how-it-works.md#the-microphone-lives-in-its-own-process)), which makes the release a `kill` — instant, and immune to the CoreAudio deadlock that a normal teardown can hit. A capture process is started ahead of the hotkey with no stream open, so opening the microphone takes a few tens of milliseconds (longer for a Bluetooth input). The trade-off: no pre-tap audio in the onset buffer (the in-recording protection against swallowed first syllables remains).

If you prefer instant starts, enable **Microphone Standby** in Settings. The stream then stays open while dictation is on, and the indicator with it. Idle audio is held only as a rolling 0.45 s in memory and never stored or sent anywhere.

## Language modes

**Automatic** is the default. In Settings › **Models**, choose **Deutsch** or **English**
for Whisper, Nemotron or Qwen3-ASR if you want to pin a language. The choice is remembered
per model and applies to the next dictation. On Automatic, Whisper chooses between German
and English only. Parakeet always detects automatically.

## Microphone

By default LocalVoice records through the Mac's **built-in microphone**, even
when Bluetooth headphones are connected — opening an AirPods microphone would
drop all their audio into phone-call quality for the whole recording. Pick a
different device in **Settings…**, or set `microphone` with `defaults write`
(`system` for the macOS default input, or a device name like `Shure MV7`).
Details: [configuration.md](configuration.md#microphone).

## Media pause

Recording pauses whatever Spotify or Apple Music is playing and resumes it
the moment you stop — only what was playing comes back, nothing is ever
started. macOS asks once whether LocalVoice may control each player
("LocalVoice wants to control Spotify"); turning the option on in Settings
asks right away for open players and shows the answer under the option.
Disable with `pause-media = off` or in Settings.

## Menu bar

The menu bar icon opens **Settings…**, **Models…** (Settings at its Models
section), and permission setup. It also has restart and quit controls. Hide
it in Settings or with `menubar = off`; with the icon hidden, open LocalVoice
again to reach Settings.

## Live preview

With `live-preview = on`, the recording pill mirrors the transcript as it
forms: phrases the pipeline has finished appear in full ink after each pause,
and a dimmed guess of the phrase being spoken updates about once a second in
between. The capsule grows upward around up to two lines; the oldest words
scroll off behind an ellipsis. Off by default — the guess re-runs the model
about once a second while you talk, which costs battery, and the inserted
result is byte-for-byte the same either way. Details:
[configuration.md](configuration.md#live-preview).

## Vocabulary

Teach the transcriber your names and jargon: add them under **Vocabulary**
in Settings › Dictation, or run `defaults write com.localvoice.app vocabulary "Ada, ctrlSPEAK, MLX"`. The words are fed to Whisper or Qwen3-ASR as context before every
recording, which biases it strongly toward their exact spelling. Parakeet and
Nemotron ignore the list; while one of them is in use, Settings greys
**Vocabulary** out and keeps the words for later. Edits apply from the next
recording. Details:
[configuration.md](configuration.md#vocabulary).
