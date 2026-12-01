# How it works

## One app, no Python

`LocalVoice.app` is one native process that does the whole dictation: the shortcuts, the microphone, voice activity detection and segmentation, the pill, the sounds, media pause and the insertion of the text. Two small helpers it starts run beside it, each for a reason of its own: the engine helper runs the speech model (crash isolation, and ending it hands the model's memory back at once), and `ctrlspeak-mic` holds the microphone stream (see [the microphone lives in its own process](#the-microphone-lives-in-its-own-process)). Earlier versions ran a patched copy of [ctrlSPEAK](https://github.com/patelnav/ctrlspeak) on a bundled Python runtime for the dictation itself; that service is gone, and the app's Swift code does what it did, rule for rule.

| Part | Where |
|---|---|
| Shortcuts, menu bar, Settings, setup | `src/ctrlspeak-launcher.swift`, `src/localvoice-shortcuts.swift` |
| The recording state machine and the transcription worker | `src/localvoice-dictation.swift` (`DictationService`) |
| Onset roll, VAD, segments | `src/localvoice-segmenter.swift`, `src/localvoice-vad.swift` |
| The microphone helper and its driver | `src/ctrlspeak-mic.swift`, `src/localvoice-capture.swift` |
| The engine clients | `src/localvoice-engine-client.swift` |
| Insertion, media pause, sounds | `src/localvoice-output.swift` |
| The pill | `src/ctrlspeak-overlay.swift` |

macOS attributes TCC permissions to the *responsible process*, the root of the process tree. The app is that root, and its helpers inherit it: Microphone and Accessibility attach to one stable identity, shown by name and icon in the privacy panes, and the Automation prompt for media pause names LocalVoice too. The launcher holds no configuration; the helpers' paths come from `Contents/Resources/launch.conf`, so the binary stays byte-identical across machines.

The same binary implements the permission wizard (`--setup`): it asks for Microphone (AVCaptureDevice) itself and leads to the Accessibility list in System Settings. Those two are all LocalVoice needs; it does not ask for Input Monitoring. It must be launched through LaunchServices (`open -W`) — started from a shell, macOS would attribute the requests to the terminal.

## The shortcuts

The app watches the keyboard itself. pynput — what ctrlSPEAK used — can only observe: Esc and Enter pressed to end a recording reached the frontmost app as well, so Enter also sent the half-written message in Slack.

- **A key combination** for dictation (⌥Space) is a Carbon hotkey, registered while dictation is ready (not while the model loads): macOS hands it to LocalVoice, not the app in front, and refuses it if another app holds it — then the tap sees the key and it works unswallowed.
- **The tap gesture** (Control three times by default) comes from a `CGEventTap` on a thread of its own. Presses of the configured modifier at most 0.5 s apart count up; any other key starts over. It is an active tap (`kCGEventTapOptionDefault`) that returns every event unchanged: an active tap is covered by Accessibility, which inserting the text needs anyway, where a listen-only tap would need Input Monitoring on top. Every key stroke waits for an active tap, so the callback only copies the key code, the flags and the time and hands them to a serial queue; the counting happens there. Only the gesture and the few keys shortcuts use go on to the main thread, never ordinary typing, and a busy main thread cannot delay the tap or get it switched off. If macOS switches the tap off it is switched back on, and it is switched off for as long as Accessibility is withdrawn while the app runs.
- **Modifiers pressed together** (⌃⌘) come from the same tap, and only count when all of them were held at once. In toggle mode the shortcut fires once every modifier is up again, and only if nothing else — no key, no mouse button, no other modifier — came in the whole sequence. That leaves ⌃⌘Q, ⌃⌘-click or ⌃⌘ then ⌘Space alone. Hold and hybrid have to start on the press; a key or click before the release then discards that recording (⌃⌘Q), and a latched hybrid recording ends only on a clean release. Modifiers cannot be swallowed, and need not be.
- **Esc and Enter** are Carbon hotkeys (`RegisterEventHotKey`), registered only while a recording runs. macOS then delivers them to LocalVoice instead of the frontmost app; the rest of the time they are not touched. If another app already holds one of them, the tap still sees that key and it works as before, unswallowed.

`ShortcutController` turns them into commands for `DictationService`, which only enqueues them: one worker thread runs them in order.

| Command | From | Meaning |
|---|---|---|
| `toggle` | The hotkey in toggle mode | Start a recording, or stop one and insert |
| `start` / `stop` / `cancel` | Hold to talk | The press starts; the release stops and inserts, or discards when another key came in between |
| `finish` / `discard` | Enter / Esc during a recording | Stop and insert / discard |
| `quit` | Option+Esc | Stop dictation (Restart in the menu brings it back) |

Dictation reports back: ready (commands are accepted from now on), a recording started or stopped collecting audio, a start that came to nothing (the microphone failed to open), and stopped.

Shortcuts are stored as key codes plus modifiers (`dictate = alt+space`, letters by their US-keyboard position) and shown through `UCKeyTranslate` in the active layout, so ⌘Y on a German keyboard reads ⌘Z where the key says Z. While the recorder in Settings is open (Return saves, Esc closes), the app unregisters its hotkey and ignores the tap, so pressing the current shortcut records it rather than starting dictation.

Hold to talk needs the release as well: Carbon reports a hotkey's release (`kEventHotKeyReleased`), and the tap sees modifiers go up. `stop` is not `finish`: `finish` checks for a running recording when it arrives and does nothing otherwise, which would drop a release that comes before the microphone has opened. `stop` queues behind the `start` on the single worker, so it always ends the recording its press began; `cancel` does the same for a discard. Hybrid is decided in `ShortcutController`: a release within 0.35 s of the press latches, and the next press sends `stop`. It ties the recording-started and start-failed reports to the press that sent the `start`, so a failed start leaves no latch behind, and a hold whose release can no longer be seen (the shortcut changes, the recorder opens, the tap loses events) is ended there and then.

The shortcuts drop gestures until dictation is ready: a tap while the model loads must not start a recording seconds later. The recording state comes from the segmenter's collecting flag, whatever ended the recording (Esc, the watchdog, a failed start), so the app never keeps Enter after the recording is gone. When the event tap cannot be created (no Accessibility), key combinations still work through Carbon; tap gestures and modifier chords do not.

Settings live in the app's user defaults (`com.localvoice.app`; a dev build, **LocalVoice Test**, has its own domain, `com.localvoice.dev`), the selected model among them (`model`, written once the chosen model has loaded). Dictation reads them where it uses them — the language, the vocabulary, sounds, media pause and the live preview at every recording — and applies a change to the microphone, standby or idle unloading to the running dictation at once.

## The pill

The pill is AppKit in the app, driven by its line protocol (`src/ctrlspeak-overlay.swift`): `arm`, `disarm` and `show`; then `state <mode>`, `level <0..1>`, `detail <text>`, `final <text>`, `partial <text>`. `DictationService` sends the commands; the app runs them on the main thread in the order they were sent, and feeds the level from the capture's RMS 25 times a second while a recording runs — no second microphone stream is opened. A start that fails or the watchdog shows a short-lived status pill of its own. The window is non-activating, floats across Spaces, and never takes focus from the field the text will land in. The same file still builds a standalone `ctrlspeak-overlay` that reads the protocol on stdin, for `scripts/preview-overlay.sh`; the app does not ship it.

The capsule's look comes from its theme (`src/localvoice-theme.swift`): a material or none, a fill over it, a rim (a lit glass edge or a plain line), a shadow and the colours drawn on it, each in a light and a dark variant. The default is frosted with the system's adaptive material, so contrast does not depend on what sits behind it. An opacity setting lays the frost's own colour under a glass theme's fill, up to a pill nothing shows through. The pill applies the chosen theme and opacity whenever it comes on screen; Settings › Theme draws each theme with the pill's own view, frozen (`PillStageView`), so adding one to `PillTheme.all` is all a new theme takes. Result states measure their text and morph the capsule to fit; single-line states use a flatter 44 pt capsule. The rim is drawn as a lit glass edge, and separation comes from a shadow layer whose transparent margin refuses hit-testing, so clicks beside the pill fall through.

## The live transcript

With `live-preview` on, the recording pill shows the transcript as it forms. The two protocol commands mirror the two kinds of text: `final` carries the phrases the segment pipeline has finished (full ink — this text will be inserted verbatim), `partial` carries the model's current guess at the phrase being spoken (dimmed, because it may still change). The capsule keeps its chrome in the bottom 44 pt band and grows upward around up to two lines of text, oldest words scrolling off behind an ellipsis; beyond the 56 pt status pill the corner radius is capped, so the grown capsule reads as a rounded card rather than a lozenge.

The guess costs extra decodes, so it is built to never compete with the real pipeline: about once a second, and only while the transcription queue is idle, a snapshot of the still-open segment (at most its last 15 s) is queued as a preview job for the same worker thread the real segments use, so there is exactly one decoding thread and one request at a time for the engine helper. Each snapshot is stamped with the segment counter; once the segmenter finalizes that audio into a real segment, the stamp no longer matches and the stale guess is dropped instead of racing the confirmed line. The inserted result is byte-for-byte the same with the preview on or off.

Every model receives mono PCM directly from the queue for both preview and final jobs; nothing writes temporary audio files.

## The engine helper

Every model runs in `Contents/Helpers/localvoice-engine`, one native helper: whisper.cpp (ggml on Metal) for Whisper, FluidAudio (Core ML) for the NVIDIA models, speech-swift's Qwen3ASR on MLX Swift for Qwen. The app starts it with the model's verified directory (`localvoice-engine whisper <dir> <file> <bytes>`; Whisper is told which file to open), on the transcription worker when dictation starts, and keeps that one process for the session (`EngineConnection` in `src/localvoice-engine-client.swift`). The model is verified again before every start of the helper, also the ones after an idle unload or a crash; files that have not changed since they were hashed are not hashed again. Requests are PCM in a small binary frame (a tag byte and a length, or one JSON line), for Whisper and Qwen with the language and the vocabulary as the prompt; the reply is one JSON line. Whisper gets a whole utterance in one request (whisper.cpp moves its own 30-second window over it, up to 10 minutes; anything longer is cut at a quiet point). For Qwen the client cuts audio over 30 seconds at quiet points, because its decoder stops at 512 tokens, and for Parakeet into equal parts, 30 seconds being the helper's limit per request. A helper that crashed is replaced on the next request, and unloading the model, on a model switch or after the idle timeout, ends the process, which hands its memory back at once. The helper is started with posix_spawn: only its pipes cross into it, and signals the app ignores work normally there.

MLX needs its Metal kernels at run time: `mlx.metallib`, compiled at build time from the pinned MLX sources, sits next to the helper. whisper.cpp carries its Metal shader source inside the helper and compiles it when the model loads (a few seconds the first time; macOS caches the result). Before reporting ready the helper decodes a second of audio (silence for Qwen, quiet noise with a short prompt and a language detection for Whisper), and the app decodes another half second after loading, so the first dictation does not wait for kernels to compile or pipelines to build; the helper clears MLX's buffer cache after every request.

Whisper keeps the guards the Python backend had: the temperature ladder with openai-whisper's confidence test and whisper.cpp's repetition test, a looped segment decoded again without the prompt, Auto restricted to German and English, and windows the model scores as non-speech dropped. Whisper Large V3 Turbo never scores silence as non-speech, though, and reads "Vielen Dank." into it; the helper therefore does not decode a request without a single frame at speech level (-40 dBFS). Collapsing short loops ("Will Will Will …") and the prompt-echo filter for the vocabulary run in the app's client. Details of the protocol: [providers/engine](../providers/engine/README.md).

## First Launch and Downloads

The Model Library runs in the app, independently of dictation, and talks to the model store in the app itself (`src/localvoice-model-store.swift`; the catalogue is `src/localvoice-model-catalog.swift`). No Python process runs for it.

The catalogue pins every model to a Hugging Face commit and lists each file the engine loads with its size and SHA256. A model lives in `~/Library/Application Support/LocalVoice/Models/<id>` (in dev builds, `LOCALVOICE_MODELS_DIR` overrides that; release builds ignore it). It counts as installed only if every pinned file is there as a regular file with its size and hash, nested folders hold nothing else, and nothing sits where the engine would load an unverified file (another `*.safetensors` for Qwen, a `CtcHead.mlmodelc` for Parakeet). Listing the models never uses the network and never writes; it hashes all models in parallel, and a file whose identity (inode, size, times) has not changed since it was hashed is not hashed again in the same app run. Anything else at a model's path shows as not installed, and **Download** repairs it.

A download fetches the pinned files over HTTPS (redirects must stay on HTTPS) with URLSession into a private staging folder next to the model, hashes each file with CryptoKit while it streams, reports bytes received, and publishes the folder with one rename once every file matched. A wrong size or hash, an HTTP error or a lost connection stops it and deletes the staging folder; so does **Cancel**. The next download starts from the beginning. Staging folders a crash left behind are deleted when that model is next downloaded or removed. A lock file per model (`.<id>.lock`) keeps two downloads or a download and a removal of the same model from overlapping.

LocalVoice only touches what it created: the model folder carries a marker (`.localvoice-model`) naming the model, and **Remove** deletes only the pinned files and the folders that held them. A folder without the marker, a symbolic link, a file the catalogue does not list or another volume stops it without deleting anything.

Model activation is separate from download. Switching is allowed only between recording sessions: a recording holds a session gate until its text is inserted, and a switch takes the same gate, so neither happens in the middle of the other (a hotkey during a switch shows "Model is changing"). The app stops dictation for the previous model, verifies the candidate and checks the engine helper for this Mac, and saves the selection only once the new model is ready; a model that does not verify does not start, and the Model Library opens. If the candidate fails to start, the app attempts to restore the previous model. Dictation never downloads weights.

## Updates

Release and dev builds embed [Sparkle](https://sparkle-project.org). The launcher starts it only after setup; from then on it checks GitHub once a day unless that is switched off in Settings, and dictation never waits on it. A found update is a reminder in the menu bar menu and in Settings, not a window. Updates are signed twice: with the EdDSA key the app trusts (`SUPublicEDKey`) and with the same Developer ID as the installed app. Most updates arrive as a delta patch of a few MB that rebuilds the new bundle from the installed one, file by file, after checking that the installed one is unchanged. Details: [setup](setup.md#in-app-updates).

## The microphone indicator

macOS lights the mic indicator whenever any process holds an open input stream — it cannot distinguish "listening and discarding" from "recording". LocalVoice therefore opens the stream per recording session by default, so the indicator reflects actual recordings. Standby mode (see [usage](usage.md#microphone-standby)) keeps the stream open for instant starts; idle audio then exists only as the rolling 0.45 s onset buffer in memory.

## Staying alive

Three rules keep a wedged subsystem from taking dictation down with it.

**The event tap never blocks.** Its callback only copies the event to a queue, and the shortcuts only enqueue commands; a worker thread does the work. A wedge in CoreAudio or the pasteboard cannot freeze the key handling itself. The pasteboard is used on a queue of its own and bounded to 5 s, the microphone open to 5 s, and every engine request to 45 s.

**A watchdog owns the last resort.** A deadlock leaves the process alive, so nothing would restart it — dictation would be dead while the app looks healthy. If a command makes no progress for 90 seconds, a watchdog thread shows a pill ("Audio stopped responding") and the app starts dictation afresh: the microphone helper and the engine helper are killed and a new `DictationService` takes over, the stuck thread is left behind. A second wedge right after the first shows the start error instead.

### The microphone lives in its own process

CoreAudio's HAL deadlocks in the stream teardown path: a sample of a frozen session showed `AudioOutputUnitStop → AudioDeviceStop_mac_imp → HALC_ProxyIOContext::StopIOProc → HALB_Mutex::Lock` blocked while the device's IO thread held that mutex. Those frames are CoreAudio's own, below any library: a native Swift `AudioOutputUnitStop` takes the same path, and a thread stuck in that mutex cannot be freed from inside the process in Swift any more than in Python. So the stream stays in `ctrlspeak-mic`, a native helper that owns it and writes raw float32 frames to the app over a pipe; voice activity detection, buffering and the onset roll stay in the app. Releasing the microphone is then a `kill`, which the kernel always honours: immediate, deadlock-proof, and the macOS indicator goes out with the process. Opening is bounded too — the helper reports `ready` or `open-failed`, and a timeout fails the start instead of hanging. A standby helper is started ahead of time (the HAL connection made, no stream open, the indicator off) and only receives `open <device>` when the hotkey fires; if it is gone, a new one is started.

## Why the first word is not swallowed

Two mechanisms used to eat word onsets: audio arriving before the recording flag flips was discarded, and within a recording, chunks only entered the segment buffer once Silero VAD classified them as speech — soft first phonemes were dropped as silence. A rolling ~0.45 s onset buffer bridges both gaps: the segmenter keeps recent chunks while idle and during unclassified silence, and the moment VAD first flips to speech the roll is prepended to the segment. The start beep plays after recording starts, so it marks "already capturing".

## Naming

The app appears everywhere as **LocalVoice** (`com.localvoice.app`). Its dictation logic began as [ctrlSPEAK](https://github.com/patelnav/ctrlspeak) by Nav Patel, patched and run on a private Python runtime until 2.0; the rules came along into Swift, as did the start and stop sounds. The helpers retain their `ctrlspeak-*` names. Settings, the selected model included, are in the app's user defaults; the app keeps its owned models and a bounded log (`service.log`, never transcripts) under `~/Library/Application Support/LocalVoice`.

## Fast paths in the stop path

**Language detection reuses the encoding.** For Whisper on Auto, whisper.cpp encodes the first window and scores the languages; the helper takes German or English, and the decode that follows reuses that encoder output (a small patch to whisper.cpp, `providers/engine/patches`), so Auto costs one decoder step and never a second encoder pass, previews included.

**A decode at every pause.** While recording, a ticker checks the open segment every 50 ms. Once about 0.26 s of quiet audio follows speech (four capture chunks without VAD speech and below the fallback RMS threshold, tracked as `quiet_tail_chunks`), it queues one decode of the whole segment (up to one 28 s Whisper window), live preview or not; with the live preview on, it also queues the usual preview every second. A whole-segment result is remembered with the number of chunks it saw, even if stop froze capture while it was decoding. When the segment ends, by the one-second silence cut or by stop, `AudioSegmenter.queueSegment` checks whether everything after that snapshot was quiet; if so, it queues a `resolved` job carrying the text, which the worker publishes in order without decoding. Any louder chunk, a newer segment or a snapshot of only the tail falls back to the normal decode.

**Media control is off the critical path.** `pause-media` pauses and resumes players through osascript on one serial thread, so the transcription never waits for Apple Events and a resume can never overtake its pause. The pause runs while the microphone opens; capture then waits for it (at most 0.5 s) and drops the pre-roll if a player was stopped, so music from the speakers does not open the dictation.

**The pill is waiting before the hotkey.** The app builds the pill's window once, hidden, with its animation clock stopped. At the hotkey, before the microphone opens, `arm` puts it on screen as a small circle with a quiet breathing dot, so the hotkey gets an answer within a frame. The recording pill itself still waits for the microphone: a Bluetooth input can take seconds to open, and a pill that says "recording" before then would invite words nobody captures. Once capture is live, `show` grows the circle into the pill on a spring, fading the dot, waveform and timer in as it widens. The blur is clipped by the window server through `maskImage`, which neither an animator nor a layer transform reaches, so the grow is stepped by hand: frame, mask and shadow path together, every frame. If the start fails, `disarm` folds the circle away and the pill goes back to waiting. At the end the same motion runs backwards: `state processing` first stops the pill at full size for up to 0.45 s (grey dot, timer stopped) so a quick result can go straight to its own shape; only then does it fold the pill into a circle with a neutral arc running round it, and a result that arrives while it folds waits until the fold has finished and the arc has turned for 0.3 s, `state success` spirals that arc inward into a green check (`state cancelled` draws a red cross), and every pill leaves by collapsing into a point.
