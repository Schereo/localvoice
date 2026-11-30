# How it works

## One app identity for the permissions

macOS attributes TCC permissions to the *responsible process* — the root of the process tree, not whichever binary calls the API. Run a Python script from a LaunchAgent and that root is `/bin/bash`; permissions then have to be granted to bash or to a versioned Homebrew Python path that Input Monitoring often refuses and every Python upgrade breaks.

LocalVoice ships a real app bundle as that root: `LocalVoice.app` contains a small native launcher that spawns the service wrapper as a child and forwards termination signals (it deliberately does not `exec` — that would hand the tree back to the shell). All three permissions attach to one stable identity, shown by name and icon in the privacy panes. The launcher holds no configuration; paths come from `Contents/Resources/launch.conf`, so the binary stays byte-identical across machines.

The same launcher implements the permission wizard (`--setup`): it requests Microphone (AVCaptureDevice), Accessibility (AXIsProcessTrustedWithOptions) and Input Monitoring (IOHIDRequestAccess) itself, which makes macOS pre-list the app in each pane. It must be launched through LaunchServices (`open -W`) — started from a shell, macOS would attribute the requests to the terminal.

## The shortcuts

The app, not the Python service, watches the keyboard. pynput — what the service used before — can only observe: Esc and Enter pressed to end a recording reached the frontmost app as well, so Enter also sent the half-written message in Slack. The launcher detects the shortcuts natively and sends commands to the service:

- **A key combination** for dictation (⌥Space) is a Carbon hotkey as well, registered while a service is ready (not while the model loads): macOS hands it to LocalVoice, not the app in front, and refuses it if another app holds it — then the tap sees the key and it works unswallowed.
- **The tap gesture** (Control three times by default) comes from a listen-only `CGEventTap` on a thread of its own. Presses of the configured modifier at most 0.5 s apart count up; any other key starts over. The tap thread forwards only the gesture and the few keys shortcuts use, never ordinary typing, and a busy main thread cannot delay it or get it switched off.
- **Modifiers pressed together** (⌃⌘) come from the same tap, and only count when all of them were held at once. In toggle mode the shortcut fires once every modifier is up again, and only if nothing else — no key, no mouse button, no other modifier — came in the whole sequence. That leaves ⌃⌘Q, ⌃⌘-click or ⌃⌘ then ⌘Space alone. Hold and hybrid have to start on the press; a key or click before the release then discards that recording (⌃⌘Q), and a latched hybrid recording ends only on a clean release. Modifiers cannot be swallowed, and need not be.
- **Esc and Enter** are Carbon hotkeys (`RegisterEventHotKey`), registered only while a recording runs. macOS then delivers them to LocalVoice instead of the frontmost app; the rest of the time they are not touched. If another app already holds one of them, the tap still sees that key and it works as before, unswallowed.

The service's stdin is the channel: one end of a Unix socket pair, so it carries a line protocol in both directions and is still the lifeline — when the app quits or crashes, the kernel closes its end and the service reads EOF and stops. With `LOCALVOICE_HOTKEYS=app` set, the service runs no keyboard listener of its own.

| Direction | Line | Meaning |
|---|---|---|
| app → service | `toggle` | The hotkey in toggle mode: start a recording, or stop one and insert |
| app → service | `start` / `stop` / `cancel` | Hold to talk: press starts, release stops and inserts, or discards when another key came in between |
| app → service | `finish` / `discard` | Enter / Esc during a recording |
| app → service | `quit` | Option+Esc: stop the service |
| app → service | `set <key> <value>` | A setting changed in Settings (UTF-8, the rest of the line; no value restores the default) |
| service → app | `ready` | Commands are accepted from now on |
| service → app | `recording 1` / `recording 0` | A recording started collecting audio / stopped |
| service → app | `idle` | A `start` left no recording (the microphone failed to open) |

Shortcuts are stored as key codes plus modifiers (`dictate = alt+space`, letters by their US-keyboard position) and shown through `UCKeyTranslate` in the active layout, so ⌘Y on a German keyboard reads ⌘Z where the key says Z. While the recorder in Settings is open (Return saves, Esc closes), the app unregisters its hotkey and ignores the tap, so pressing the current shortcut records it rather than starting dictation.

Hold to talk needs the release as well: Carbon reports a hotkey's release (`kEventHotKeyReleased`), and the tap sees modifiers go up. `stop` is not `finish`: `finish` checks for a running recording when it arrives and does nothing otherwise, which would drop a release that comes before the microphone has opened. `stop` queues behind the `start` on the service's single worker, so it always ends the recording its press began; `cancel` does the same for a discard. Hybrid is decided in the app: a release within 0.35 s of the press latches, and the next press sends `stop`. The app ties `recording 1` and `idle` to the press that sent the `start`, so a failed start leaves no latch behind, and a hold whose release can no longer be seen (the shortcut changes, the recorder opens, the tap loses events) is ended there and then.

The settings themselves live in the app's user defaults (`com.localvoice.app`). The app passes the ones the service reads in `LOCALVOICE_SETTINGS`, a JSON object, when it starts it, sends `set` for each change, and sends every one of them again after `ready`, so a change made while the model loaded is not lost. The service keeps them in memory only.

Unknown lines are ignored on both sides, so either can learn a new command first. The app drops gestures until `ready`: a tap while the model loads must not start a recording seconds later. The recording state comes from the audio manager's `is_collecting` flag, whatever ended the recording (Esc, the watchdog, a failed start), so the app never keeps Enter after the recording is gone; if the service dies, the hotkeys are released with the channel. When the event tap cannot be created, the app starts the service without the channel and it falls back to its pynput listener, as it does when run on its own.

## The pill

The pill is a standalone Swift/AppKit process driven over a line protocol on stdin: `standby` pills also take `arm`, `disarm` and `show`; then `state <mode>`, `level <0..1>`, `progress <0..1>` (negative = indeterminate), `detail <text>`, `final <text>`, `partial <text>`, `quit`. Recording sessions stream ctrlSPEAK's existing RMS levels to it — no second microphone stream is opened. The window is non-activating, floats across Spaces, and never takes focus from the field the text will land in.

The capsule is frosted with the system's adaptive material, so contrast does not depend on what sits behind it; every chrome color derives from an appearance-aware ink. Result states measure their text and morph the capsule to fit; single-line states use a flatter 44 pt capsule. The rim is drawn as a lit glass edge, and separation comes from a shadow layer whose transparent margin refuses hit-testing, so clicks beside the pill fall through.

## The live transcript

With `live-preview` on, the recording pill shows the transcript as it forms. The two protocol commands mirror the two kinds of text: `final` carries the phrases the segment pipeline has finished (full ink — this text will be inserted verbatim), `partial` carries the model's current guess at the phrase being spoken (dimmed, because it may still change). The capsule keeps its chrome in the bottom 44 pt band and grows upward around up to two lines of text, oldest words scrolling off behind an ellipsis; beyond the 56 pt status pill the corner radius is capped, so the grown capsule reads as a rounded card rather than a lozenge.

The guess costs extra decodes, so it is built to never compete with the real pipeline: about once a second, and only while the transcription queue is idle, a snapshot of the still-open segment (at most its last 15 s) is queued as a preview job for the same worker thread the real segments use, so there is exactly one decoding thread and one request at a time for the engine helper. Each snapshot is stamped with the segment counter; once the audio manager finalizes that audio into a real segment, the stamp no longer matches and the stale guess is dropped instead of racing the confirmed line. The inserted result is byte-for-byte the same with the preview on or off.

Every backend receives mono PCM directly from the queue for both preview and final jobs; none writes temporary audio files.

## The engine helper

Every model runs in `Contents/Helpers/localvoice-engine`, one native helper: whisper.cpp (ggml on Metal) for Whisper, FluidAudio (Core ML) for the NVIDIA models, speech-swift's Qwen3ASR on MLX Swift for Qwen. The Python service only orchestrates dictation. It starts the helper with the model's verified directory (`localvoice-engine whisper <dir>`), on the transcription worker when the model is first needed, and keeps that one process for the session. Requests are PCM in a small binary frame (a tag byte and a length, or one JSON line), for Whisper and Qwen with the language and the vocabulary as the prompt; the reply is one JSON line. The client cuts recordings over 30 seconds at quiet points. A helper that crashed is replaced on the next request, and unloading the model, on a model switch or after the idle timeout, ends the process, which hands its memory back at once.

MLX needs its Metal kernels at run time: `mlx.metallib`, compiled at build time from the pinned MLX sources, sits next to the helper. whisper.cpp carries its Metal shader source inside the helper and compiles it when the model loads (a few seconds the first time; macOS caches the result). Before reporting ready the helper decodes a second of audio (silence for Qwen, quiet noise with a short prompt and a language detection for Whisper), so the first dictation does not wait for kernels to compile or pipelines to build; it clears MLX's buffer cache after every request.

Whisper keeps the guards the Python backend had: the temperature ladder with openai-whisper's confidence test and whisper.cpp's repetition test, a looped segment decoded again without the prompt, Auto restricted to German and English, and windows the model scores as non-speech dropped. Whisper Large V3 Turbo never scores silence as non-speech, though, and reads "Vielen Dank." into it; the helper therefore does not decode a request without a single frame at speech level (-40 dBFS). Collapsing short loops ("Will Will Will …") and the prompt-echo filter for the vocabulary still run in Python. Details of the protocol: [providers/engine](../providers/engine/README.md).

## First Launch and Downloads

The Model Library runs in the app, independently of the dictation service, and talks to the model store in the app itself (`src/localvoice-model-store.swift`; the catalogue is `src/localvoice-model-catalog.swift`). No Python process runs for it.

The catalogue pins every model to a Hugging Face commit and lists each file the engine loads with its size and SHA256. A model lives in `~/Library/Application Support/LocalVoice/Models/<id>` (in dev builds, `LOCALVOICE_MODELS_DIR` overrides that; release builds ignore it). It counts as installed only if every pinned file is there as a regular file with its size and hash, nested folders hold nothing else, and nothing sits where the engine would load an unverified file (another `*.safetensors` for Qwen, a `CtcHead.mlmodelc` for Parakeet). Listing the models never uses the network and never writes; it hashes all models in parallel, and a file whose identity (inode, size, times) has not changed since it was hashed is not hashed again in the same app run. Anything else at a model's path shows as not installed, and **Download** repairs it.

A download fetches the pinned files over HTTPS (redirects must stay on HTTPS) with URLSession into a private staging folder next to the model, hashes each file with CryptoKit while it streams, reports bytes received, and publishes the folder with one rename once every file matched. A wrong size or hash, an HTTP error or a lost connection stops it and deletes the staging folder; so does **Cancel**. The next download starts from the beginning. Staging folders a crash left behind are deleted when that model is next downloaded or removed. A lock file per model (`.<id>.lock`) keeps two downloads or a download and a removal of the same model from overlapping.

LocalVoice only touches what it created: the model folder carries a marker (`.localvoice-model`) naming the model, and **Remove** deletes only the pinned files and the folders that held them. A folder without the marker, a symbolic link, a file the catalogue does not list or another volume stops it without deleting anything.

Model activation is separate from download. Switching is allowed only between recording sessions; the launcher stops the previous service before loading the candidate and saves the selection only after the hotkey listener is ready. Before it starts the service, the app verifies the model and checks the engine helper for this Mac, then passes both (`LOCALVOICE_MODEL_DIR`, `LOCALVOICE_ENGINE`); a model that does not verify does not start, and the Model Library opens. If the candidate fails to start, the launcher attempts to restore the previous model. The service never reads the store and does not download weights.

## Updates

Release and dev builds embed [Sparkle](https://sparkle-project.org). The launcher starts it only after setup; from then on it checks GitHub once a day unless that is switched off in Settings, and dictation never waits on it. A found update is a reminder in the menu bar menu and in Settings, not a window. Updates are signed twice: with the EdDSA key the app trusts (`SUPublicEDKey`) and with the same Developer ID as the installed app. Most updates arrive as a delta patch of a few MB that rebuilds the new bundle from the installed one, file by file, after checking that the installed one is unchanged. Details: [setup](setup.md#in-app-updates).

## The microphone indicator

macOS lights the mic indicator whenever any process holds an open input stream — it cannot distinguish "listening and discarding" from "recording". LocalVoice therefore opens the stream per recording session by default, so the indicator reflects actual recordings. Standby mode (see [usage](usage.md#microphone-standby)) keeps the stream open for instant starts; idle audio then exists only as the rolling 0.45 s onset buffer in memory.

## Staying alive

Three rules keep a wedged subsystem from taking dictation down with it.

**The event tap never blocks.** Commands from the app (and, in the standalone fallback, pynput's CGEventTap callbacks, which macOS expects to return promptly) only enqueue; a worker thread does the work. A wedge in CoreAudio or the pasteboard can no longer freeze the key handling itself.

**A watchdog owns the last resort.** A deadlock leaves the process alive, so nothing restarts it — dictation is dead while the service looks healthy. If a command makes no progress for 90 seconds, a watchdog thread shows a pill and calls `os._exit(1)`, the only exit that works with threads stuck in a kernel mutex. The app restarts a service that crashes after it was ready, once; back-to-back crashes show the start error instead.

**The microphone lives in its own process.** CoreAudio's HAL deadlocks in the stream teardown path, and a mutex wedged inside our own process cannot be broken from Python — that is what repeatedly killed dictation for good. `mic_capture.py` owns the stream and writes raw frames to the parent over a pipe; silence detection, buffering and the onset roll stay in the parent, unchanged. Releasing the microphone is then a `kill`, which the kernel always honours: immediate, deadlock-proof, and the macOS indicator goes out with the process. Opening is bounded too — the child reports `ready` or `open-failed`, and a timeout raises instead of hanging. Starting that child (Python plus PortAudio, ~0.2 s) used to open every recording; now a standby child is started ahead of time, waits with PortAudio loaded but no stream open (the indicator stays off), and only receives `open <device>` when the hotkey fires. It refreshes PortAudio's device list on open (a few ms), so a microphone connected meanwhile is still found; if the standby child is gone, a new one is started as before.

## Why the first word is not swallowed

Two mechanisms used to eat word onsets: audio arriving before the recording flag flips was discarded, and within a recording, chunks only entered the segment buffer once Silero VAD classified them as speech — soft first phonemes were dropped as silence. A rolling ~0.45 s onset buffer bridges both gaps: the callback keeps recent chunks while idle and during unclassified silence, and the moment VAD first flips to speech the roll is prepended to the segment. The start beep plays after recording starts, so it marks "already capturing".

## Naming

The app appears everywhere as **LocalVoice** (`com.localvoice.app`). The engine underneath is [ctrlSPEAK](https://github.com/patelnav/ctrlspeak). The private app stages its own patched copy and runtime without using Homebrew. Helpers retain their `ctrlspeak-*` names. LocalVoice preferences are in `~/.config/localvoice/config`; the private app keeps its selections, owned models, and bounded service logs under `~/Library/Application Support/LocalVoice`.

## Fast paths in the stop path

**Language detection reuses the encoding.** For Whisper on Auto, whisper.cpp encodes the first window and scores the languages; the helper takes German or English, and the decode that follows reuses that encoder output (a small patch to whisper.cpp, `providers/engine/patches`), so Auto costs one decoder step and never a second encoder pass, previews included.

**A decode at every pause.** While recording, a ticker checks the open segment every 50 ms. Once about 0.26 s of quiet audio follows speech (four capture chunks without VAD speech and below the fallback RMS threshold, tracked as `quiet_tail_chunks`), it queues one decode of the whole segment (up to one 28 s Whisper window), live preview or not; with the live preview on, it also queues the usual preview every second. A whole-segment result is remembered with the number of chunks it saw, even if stop froze capture while it was decoding. When the segment ends, by the one-second silence cut or by stop, `AudioManager._queue_segment` checks whether everything after that snapshot was quiet; if so, it queues a `resolved` job carrying the text, which the worker publishes in order without decoding. Any louder chunk, a newer segment or a snapshot of only the tail falls back to the normal decode.

**Media control is off the critical path.** `pause-media` pauses and resumes players through osascript on one serial thread, so the transcription never waits for Apple Events and a resume can never overtake its pause. The pause runs while the microphone opens; capture then waits for it (at most 0.5 s) and drops the pre-roll if a player was stopped, so music from the speakers does not open the dictation.

**The pill is waiting before the hotkey.** `ctrlspeak-overlay standby` builds the window hidden with its animation clock stopped. The service keeps one such pill ready (started at launch and again with every recording). At the hotkey, before the microphone opens, `arm` puts it on screen as a small circle with a quiet breathing dot, so the hotkey gets an answer within a frame. The recording pill itself still waits for the microphone: a Bluetooth input can take seconds to open, and a pill that says "recording" before then would invite words nobody captures. Once capture is live, `show` grows the circle into the pill on a spring, fading the dot, waveform and timer in as it widens. The blur is clipped by the window server through `maskImage`, which neither an animator nor a layer transform reaches, so the grow is stepped by hand: frame, mask and shadow path together, every frame. If the start fails, `disarm` folds the circle away and the pill goes back to waiting. At the end the same motion runs backwards: `state processing` first stops the pill at full size for up to 0.45 s (grey dot, timer stopped) so a quick result can go straight to its own shape; only then does it fold the pill into a circle with a neutral arc running round it, and a result that arrives while it folds waits until the fold has finished and the arc has turned for 0.3 s, `state success` spirals that arc inward into a green check (`state cancelled` draws a red cross), and every pill leaves by collapsing into a point. Without a standby pill, a new overlay process is launched as before.
