# Usage in detail

## Keys

| Key | Action |
|---|---|
| **Fn** (new installs) | Hold to dictate, release to finish |
| **Enter** (classic recording) | Stop and insert |
| **Esc** (classic recording) | Discard the recording |
| **Cmd+,** (when LocalVoice is active) | Open LocalVoice Settings |

Enter and Esc belong to LocalVoice only while a classic recording runs: then they stop the recording and do not reach the app you are typing in, so Enter will not send a message in Slack. The rest of the time they are untouched. With a modifier (Shift-Enter) they end the recording too, but also reach the app. If another app already holds plain Enter or Esc, the keys end the recording and reach the app as before. Right at the start and end of a recording, a key pressed within a few milliseconds may still fall on the other side of that line.

## Insertion

With **Show Text as I Speak** on, text replaces the selection you made before starting dictation, or appears at the cursor if nothing was selected. Later recognition updates revise that same passage when the editor exposes its text range. Where an input does not show back what was typed, such as a terminal prompt, new words are added at the cursor as you speak; LocalVoice does not backspace over earlier words or submit the prompt. Changing fields ends live output.

With live text off, the transcript is pasted wherever the cursor is when dictation ends. If the focused element clearly cannot take text, the transcript stays on the clipboard and the pill says `Copied`.

## Shortcuts

In **Settings › Dictation**, click **Dictation Shortcut**, press the key or combination you want, then click outside to save. Esc cancels. **How to Dictate** offers **Press to Start / Stop**, **Hold to Talk**, and **Hybrid** (tap to start or stop; hold to dictate until release). A modifier tap sequence always toggles. On a streaming model, **Show Text as I Speak** controls the output for all three modes. There is no separate streaming shortcut.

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
recording, which biases it strongly toward their exact spelling. Parakeet
favours them while decoding. Nemotron ignores the list; while it is in use,
Settings greys **Vocabulary** out and keeps the words for later. Edits apply from the next
recording. Details:
[configuration.md](configuration.md#vocabulary).
