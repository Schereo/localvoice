# Development Checks

Run `./scripts/check.sh` after a change. It checks shell syntax and the build tools' Python, runs their tests, builds the app (both Swift language modes, the previews, the Sparkle build when fetched) on Apple Silicon, exercises the Model Library with a fake store, tests the model store (`tests/model_store_tests.swift`) against a fake Hugging Face, and runs the dictation test suites:

| Suite | Covers |
|---|---|
| `tests/dictation_tests.swift` | The recording state machine: toggle, hold and its queued stop and cancel, finish and discard, Esc dropping queued audio and late decodes, media pause beside the microphone open, the pill only once capture is live, the pause decode and its reuse, the live preview, streaming chunks, the session gate, sounds, delivery outcomes, idle unload and reload, settings applied while running, a microphone that is unplugged and comes back, the watchdog, ⌥Esc, a model that does not load |
| `tests/segmenter_tests.swift` | The onset roll, the silence cut, the quiet tail and preview reuse, the RMS fallback, streaming chunks |
| `tests/vad_tests.swift` | Silero VAD: the digest check, the ZIP reader, and the probabilities of the upstream PyTorch model (`tests/fixtures/silero-vad-vectors.json`, with the weights from `build/dev`) |
| `tests/engine_client_tests.swift` | The engine clients against a stand-in helper: framing, restarts, splitting, language, vocabulary, loop and echo filters |
| `tests/capture_tests.swift` | The microphone driver against a stand-in `ctrlspeak-mic`: standby, fallback, failures, device resolution |
| `tests/output_tests.swift` | Insertion decisions, the clipboard round trip on a private pasteboard, media pause, sounds |
| `tests/dictation_settings_tests.swift` | Defaults and parsing of the settings dictation reads |
| `tests/theme_tests.swift` | Every pill theme: found by its ID, opaque fills without a material, ink and marks legible on its own surface in light and dark |

The Python build tool tests need Python 3.9 or later; override it with `LOCALVOICE_CHECK_PYTHON=/path/to/python3` if needed. The check does not open the GUI, contact a model host, request permissions or touch the installed app.

## Model Library Preview

```sh
out="$(mktemp -d)"
xcrun swiftc -parse-as-library -target arm64-apple-macosx15.0 \
  -D MODEL_LIBRARY_PREVIEW src/localvoice-model-library.swift src/localvoice-model-catalog.swift \
  src/localvoice-model-store.swift -o "$out/model-library"
"$out/model-library"
```

The preview simulates model actions without using your installed models.

## Settings Preview

```sh
out="$(mktemp -d)"
xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macosx15.0 \
  -D SETTINGS_PREVIEW -D OVERLAY_EMBEDDED $(grep -v '^#' src/app-sources.txt | sed 's|^|src/|') \
  -o "$out/settings-preview"
SETTINGS_PREVIEW_ICON=assets/icon.png "$out/settings-preview"
```

The preview shows the Settings window on its own. It keeps its settings in a scratch defaults suite (`com.localvoice.settings-preview`), emptied at every start, so it never touches the app's own, and it does not open the microphone. `SETTINGS_PREVIEW_SETTINGS='{"sounds":"off","appearance":"dark","theme":"ember"}'` starts it from those settings; the stored `appearance` is applied as in the app, and changing it in the open window switches the preview. Set `SETTINGS_PREVIEW_SNAPSHOT=/path/name` to render `name.png` offscreen and quit, with `SETTINGS_PREVIEW_APPEARANCE=light|dark` to override the stored appearance, `SETTINGS_PREVIEW_SCENARIO=off|pending|denied|allowed` for the Pause Media line, `SETTINGS_PREVIEW_STATUS=ready|loading|permissions|off` for the sidebar's state line, `SETTINGS_PREVIEW_PAGE=general|dictation|recording|theme|models` for the section, `SETTINGS_PREVIEW_MODEL=<model id>` for the model in use (`nemotron-unified-streaming` shows Vocabulary greyed out), and `SETTINGS_PREVIEW_UPDATES=auto|off|available|none` for the Updates row. `SETTINGS_PREVIEW_RECORDER=1` renders the hotkey recorder popover instead of the window, and `SETTINGS_PREVIEW_PRESS=<shortcut>` (e.g. `shift+d`) shows what it says after that press. The Models section uses the demo library, so its actions are simulated.

## Dev Build Beside the Installed App

The app takes a per-user lock in `~/Library/Application Support/LocalVoice`, so a second copy exits while LocalVoice runs. A dev build (`scripts/build-dev-app.py` under any bundle identifier but the release one, `com.localvoice.app`; it compiles with `-D LOCALVOICE_DEV_BUILD`) honours `LOCALVOICE_DATA_DIR` for that folder (lock, `service.log`) and `LOCALVOICE_MODELS_DIR` for the model store, so it runs beside the installed app without touching its models. Its settings, the selected model among them, are in its own defaults domain (`defaults read com.localvoice.dev`), not the installed app's:

```sh
LOCALVOICE_DATA_DIR="$(mktemp -d)" LOCALVOICE_MODELS_DIR="$(mktemp -d)" \
  "build/dev/LocalVoice.app/Contents/MacOS/LocalVoice"
```

Release builds ignore both variables; `scripts/localvoice-models.swift` always honours `LOCALVOICE_MODELS_DIR`. Dictation in the dev build still needs its own microphone and accessibility permissions.

### The whole pipeline from a file

A dev build can record a WAV file (16 kHz mono, 16-bit PCM) instead of the microphone: it starts a recording once the model is ready, plays the file into it at real-time pace (so the VAD, the silence cuts and the pause decodes run as for speech), stops a second after it and writes the transcript to a file instead of inserting it. It needs no permissions and takes no keys from other apps. The model is the `model` setting; `-model <id>` on the command line sets it for this run only:

```sh
data="$(mktemp -d)"
LOCALVOICE_DATA_DIR="$data" LOCALVOICE_MODELS_DIR=/path/to/Models \
LOCALVOICE_TEST_WAV=speech.wav LOCALVOICE_TEST_RESULT="$data/result.txt" LOCALVOICE_TEST_QUIT=1 \
  "build/dev/LocalVoice.app/Contents/MacOS/LocalVoice" -model parakeet-ultra
cat "$data/result.txt"; cat "$data/service.log"
```

A file that is not 16 kHz mono 16-bit PCM, or cannot be read, ends the app at once with status 66; the test never falls back to the real microphone and clipboard. With `LOCALVOICE_TEST_QUIT=1` the app exits with status 1 if the recording did not run to the end of the file (refused, cancelled, or dictation stopped).

A build under the release identity (`com.localvoice.app`, as `build.yml` builds tagged releases) has none of these overrides: `build-dev-app.py` leaves out `LOCALVOICE_DEV_BUILD` for it and refuses the result if the executable still names one, and `check.sh` checks a release-configured build the same way.

## Offline Model Smoke Test

`scripts/localvoice-transcribe.swift` runs a verified local model through the app's engine client, without the app or a microphone. The model must already be installed; the tool never fetches it. Without recordings it decodes one second of silence.

```sh
out="$(mktemp -d)"
xcrun swiftc -O -parse-as-library src/localvoice-pipeline-support.swift src/localvoice-dictation-settings.swift \
  src/localvoice-engine-client.swift scripts/localvoice-transcribe.swift -o "$out/localvoice-transcribe"
"$out/localvoice-transcribe" whisper-turbo --engine build/engine/dist/localvoice-engine \
  --model-dir "$(localvoice-models resolve whisper-turbo)" --wav speech.wav --expect "Guten Morgen"
```

For a quality comparison, pass `--manifest clips.json`: a list of `{"path":"sample.wav","language":"de","reference":"Referenztext"}` with `de`, `en` or `auto`, a 16 kHz mono WAV and a path relative to the manifest; `--vocabulary "Ada, MLX"` sends the vocabulary as Whisper's prompt or Qwen's context. The report gives model load time, decode time and the word error rate; `--print` adds the transcripts. This measures the engine client and helper, not voice activity detection or the hotkey-to-paste path (the file test above covers that).

## Release Gate

- Verify and relocate the staged bundle with `scripts/build-app.sh --verify`.
- On a clean Apple Silicon install of the declared minimum macOS, run the signed build. Ensure it does not use Homebrew or enable login launch by default.
- Test denied permissions, deferred onboarding, a missing model, and an interrupted, cancelled or corrupt download (a corrupt copy shows Download again and is repaired).
- Check start/stop, cancellation, insertion and a successful and failed model switch. With networking disabled, restart and dictate using the installed model.
- Check signing and notarization separately. Passing the staging verifier is not a release attestation.

## Engine Helper

Build the engine helper (`localvoice-engine`) with `scripts/build-engine.sh`; it builds the pinned whisper.cpp release from source with CMake (`brew install cmake`) first, compiles MLX's `mlx.metallib` and needs Xcode's Metal toolchain (`xcodebuild -downloadComponent MetalToolchain`). SwiftPM and the script fetch the pinned build dependencies, not the speech models. The script stages the helper, `mlx.metallib` and the licenses in `build/engine/dist`; package them with `build-app.sh --engine ... --mlx-metallib ... --engine-license ... --engine-notices ...` and include the package resource bundle if produced. The app and every bundled native component target macOS 15. To check Whisper or Qwen3-ASR through the helper, run `providers/engine/smoke-worker.rb` with the `whisper` or `qwen` variant and an installed model directory (see [providers/engine](../providers/engine/README.md#offline-smoke-test)).

Run `scripts/check-nvidia.sh --download /path/to/localvoice-engine` for the three-model walkthrough with synthetic German and English. This explicitly downloads about 1.48 GB to a disposable store, relocates the helper, then blocks the network for inference. Use `--reuse-store /path/to/Models /path/to/localvoice-engine` to skip the downloads.

To test without installing the app, build the store's command-line tool and point it at a fresh temporary directory and the built helper:

```sh
out="$(mktemp -d)"
xcrun swiftc -O -parse-as-library src/localvoice-model-catalog.swift src/localvoice-model-store.swift \
  scripts/localvoice-models.swift -o "$out/localvoice-models"
export LOCALVOICE_MODELS_DIR="$(mktemp -d)" LOCALVOICE_ENGINE=/path/to/localvoice-engine
"$out/localvoice-models" download parakeet-ultra   # or parakeet-redux / nemotron-unified-0.6b
```

It also has `status`, `resolve MODEL` (prints the verified directory) and `remove MODEL`; Ctrl-C cancels a download. Then run:

```sh
"$out/localvoice-transcribe" parakeet-ultra \
  --engine "$LOCALVOICE_ENGINE" --model-dir "$("$out/localvoice-models" resolve parakeet-ultra)" \
  --wav speech-16k-mono.wav --expect "Guten Morgen"
```

Run with network access blocked to verify the offline path. The test uses the app's store and engine client, not the microphone or pasteboard. Parakeet always selects the language automatically. To test Nemotron Unified, request `download nemotron-unified-0.6b` and use that ID in the same smoke test, optionally with `--language de|en|auto`; each language runs in its own helper.
