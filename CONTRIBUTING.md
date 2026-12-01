# Contributing to LocalVoice

Thanks for wanting to help! LocalVoice is a small project with a clear shape —
this page tells you where things live and how to work on them.

## Reporting bugs

Please include:

- the LocalVoice version (Settings › General, or the app's Get Info)
- the last ~30 lines of `~/Library/Application Support/LocalVoice/service.log`
- what **Permissions…** in the menu shows
- your macOS version and Mac model

## How the project is laid out

| Path | What it is |
|---|---|
| `src/ctrlspeak-launcher.swift` | The app: menu bar, Settings, setup (including the permission wizard, `--setup`), and the dictation it hosts. |
| `src/localvoice-dictation.swift` | `DictationService`: the recording state machine, the transcription worker, the segment ticker, the watchdog. |
| `src/localvoice-segmenter.swift`, `src/localvoice-vad.swift` | The onset roll, Silero VAD (Swift, over the pinned `silero_vad.jit`), segments and the quiet tail. |
| `src/localvoice-capture.swift`, `src/ctrlspeak-mic.swift` | The microphone: the app's driver and the native helper process that owns the stream. |
| `src/localvoice-engine-client.swift` | The clients of the engine helper: framing, restarts, splitting long audio, prompt and echo filters. |
| `src/localvoice-output.swift` | Inserting the text (pasteboard, ⌘V, Accessibility check), media pause, sounds. |
| `src/localvoice-dictation-settings.swift`, `src/localvoice-dictation-commands.swift`, `src/localvoice-pipeline-support.swift` | Settings as dictation reads them, the commands between shortcuts and dictation, and shared pieces (work queue, log, helper processes). |
| `src/localvoice-dev-seam.swift` | Dev builds only: dictation from a WAV file into a text file, for tests without permissions. |
| `src/ctrlspeak-overlay.swift` | The pill UI, driven by a line protocol; in the app, and as a standalone process for previews. |
| `src/localvoice-model-store.swift`, `src/localvoice-model-catalog.swift` | The model store (status, download, verify, remove) and the pinned catalogue of models and their files. |
| `src/localvoice-updater.swift` | In-app updates through [Sparkle](https://sparkle-project.org); a stub in builds without Sparkle. |
| `src/localvoice-shortcuts.swift` | The shortcut model and config format, and global shortcuts (event tap, Carbon hotkeys). |
| `src/localvoice-shortcut-recorder.swift` | The shortcut recorder in Settings: keycaps, field and popover. |
| `src/ctrlspeak-icon.swift` | Generates the app icon at build time. |
| `src/app-sources.txt` | The sources of the app executable, read by `check.sh` and the build scripts. |
| `providers/engine/` | `localvoice-engine`, the native helper that runs Whisper (whisper.cpp), Parakeet, Nemotron (FluidAudio) and Qwen3-ASR (speech-swift, MLX); built by `scripts/build-engine.sh`. |
| `tests/*.swift` | The test executables `check.sh` builds and runs (dictation, segmentation, VAD, engine clients, capture, output, settings, shortcuts, model store). |
| `scripts/` | Building, signing and releasing the app (`build-app`, `build-dev-app`, `build-engine`, `sign-app`, `make-appcast`, …; the Python ones are developer tools and never ship), `check.sh`, `localvoice-models.swift`, `localvoice-transcribe.swift` and `preview-overlay.sh`. |

## Working on the pill UI

You never need to record to see your changes:

```bash
LOCALVOICE_THEME=ember ./scripts/preview-overlay.sh [preview|recording|start|live|results]
```

compiles `src/ctrlspeak-overlay.swift` into a temporary directory and drives
that build, so it always shows your current source.

The standalone pill speaks a line protocol on stdin — `state <mode>`, `level <0..1>`,
`detail <text>`, `quit` — so you can also puppet it directly from a shell.
`LOCALVOICE_THEME`, `LOCALVOICE_OPACITY=0..100` and `LOCALVOICE_APPEARANCE=light|dark`
pick its theme, opacity and look.
A new theme is one entry in `src/localvoice-theme.swift`; Settings › Theme picks
it up, and `tests/theme_tests.swift` checks its contrast.

## Working on dictation

The behaviour lives in Swift and is covered by test executables that need no
microphone, keyboard or model: `tests/dictation_tests.swift` drives
`DictationService` with fakes for the model, the microphone, the pill, sounds,
media and insertion; the engine and capture tests start the test binary itself
as a stand-in helper. Add a test with the change.

To try a change in the app, build a test app with `python3 -B scripts/build-dev-app.py`
(see [setup](docs/setup.md#local-test-app)). It can run a whole dictation from a
WAV file without permissions (`LOCALVOICE_TEST_WAV`, see
[development checks](docs/development-checks.md#the-whole-pipeline-from-a-file)).
`./scripts/check.sh` runs the tests and every native build without launching anything.

## Pull requests

- One topic per PR, with a commit message that explains *why*.
- `./scripts/check.sh` passes.
- UI changes: include a screenshot (the preview script makes this easy).

## License

MIT. By contributing you agree that your contributions are licensed under the
same terms. Upstream attribution lives in [NOTICE.md](NOTICE.md).
