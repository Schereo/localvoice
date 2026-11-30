# Development Checks

Run `./scripts/check.sh` after a change. It checks shell and Python syntax, runs isolated tests, builds the AppKit code on Apple Silicon, exercises the Model Library with a fake store, and tests the model store (`tests/model_store_tests.swift`) against a fake Hugging Face. The test runner needs Python 3.9 or later; override it with `LOCALVOICE_CHECK_PYTHON=/path/to/python3` if needed. The check does not open the GUI, contact a model host, request permissions or touch the installed app.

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
  -D SETTINGS_PREVIEW -D OVERLAY_EMBEDDED src/ctrlspeak-launcher.swift src/localvoice-model-library.swift \
  src/localvoice-model-catalog.swift src/localvoice-model-store.swift \
  src/localvoice-updater.swift src/localvoice-shortcuts.swift src/localvoice-shortcut-recorder.swift \
  src/ctrlspeak-overlay.swift -o "$out/settings-preview"
SETTINGS_PREVIEW_ICON=assets/icon.png "$out/settings-preview"
```

The preview shows the Settings window on its own. It keeps its settings in a scratch defaults suite (`com.localvoice.settings-preview`), emptied at every start, so it never touches the app's own, and it does not open the microphone. `SETTINGS_PREVIEW_SETTINGS='{"sounds":"off","appearance":"dark"}'` starts it from those settings. Set `SETTINGS_PREVIEW_SNAPSHOT=/path/name` to render `name.png` offscreen and quit, with `SETTINGS_PREVIEW_APPEARANCE=light|dark`, `SETTINGS_PREVIEW_SCENARIO=off|pending|denied|allowed` for the Pause Media line, `SETTINGS_PREVIEW_STATUS=ready|loading|permissions|off` for the sidebar's state line, `SETTINGS_PREVIEW_PAGE=general|dictation|recording|models` for the section, `SETTINGS_PREVIEW_MODEL=<model id>` for the model in use (`parakeet-ultra` shows Vocabulary greyed out), and `SETTINGS_PREVIEW_UPDATES=auto|off|available|none` for the Updates row. `SETTINGS_PREVIEW_RECORDER=1` renders the hotkey recorder popover instead of the window, and `SETTINGS_PREVIEW_PRESS=<shortcut>` (e.g. `shift+d`) shows what it says after that press. The Models section uses the demo library, so its actions are simulated.

## Dev Build Beside the Installed App

The app takes a per-user lock in `~/Library/Application Support/LocalVoice`, so a second copy exits while LocalVoice runs. A dev build (`scripts/build-dev-app.py`, compiled with `-D LOCALVOICE_DEV_BUILD`) honours `LOCALVOICE_DATA_DIR` for that folder (lock, selected model, service state) and `LOCALVOICE_MODELS_DIR` for the model store, so it runs beside the installed app without touching its models:

```sh
LOCALVOICE_DATA_DIR="$(mktemp -d)" LOCALVOICE_MODELS_DIR="$(mktemp -d)" \
  "build/dev/LocalVoice.app/Contents/MacOS/LocalVoice"
```

Release builds ignore both variables; `scripts/localvoice-models.swift` always honours `LOCALVOICE_MODELS_DIR`. Dictation in the dev build still needs its own microphone, accessibility and input monitoring permissions.

## Offline Model Smoke Test

Run with the private app's Python (it needs NumPy) and the engine helper from `scripts/build-engine.sh`. The model must already be installed; the script never fetches it. It processes one second of synthetic silence by default, so it needs neither a microphone nor real audio.

```sh
<runtime-python> -I -B scripts/smoke-model.py whisper-turbo --engine build/engine/dist/localvoice-engine
```

For a quality comparison, pass `--manifest clips.json` and run each model in a separate process. Each entry is `{"path":"sample.wav","language":"de","reference":"Referenztext"}` with `de`, `en` or `auto`, a 16 kHz mono WAV and a path relative to the manifest; `--vocabulary "Ada, MLX"` sends a prompt. The report gives model load time, decode time and normalized word error rate. It does not print the transcripts. This measures the Whisper client and helper, not voice activity detection or the hotkey-to-paste path.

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
python3 -I -B scripts/smoke-parakeet.py parakeet-ultra \
  --worker "$LOCALVOICE_ENGINE" --model-dir "$("$out/localvoice-models" resolve parakeet-ultra)" \
  --wav speech-16k-mono.wav --expect "Guten Morgen"
```

Run with network access blocked to verify the offline path. The test uses the app's store and worker bridge, not the microphone or pasteboard. The picker uses automatic language selection when Parakeet is active. To test Nemotron Unified, request `download nemotron-unified-0.6b` and use that ID in the same smoke test, optionally with `--language de|en|auto`; each language runs in its own worker.
