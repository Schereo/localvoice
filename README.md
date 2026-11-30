<div align="center">
  <img src="assets/icon.png" width="110" alt="LocalVoice icon: three audio bars">

  # LocalVoice

  **Free, fully local dictation for Apple Silicon Macs.**

  Tap a key, speak, and the text lands wherever your cursor is —
  transcribed by Whisper, NVIDIA Parakeet, Nemotron or Qwen3-ASR, running entirely on your Mac.

  ![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-M1%E2%80%93M5-black)
  ![License](https://img.shields.io/badge/license-MIT-green)
  ![Local](https://img.shields.io/badge/cloud-none-blue)

  <img src="assets/pill-recording.png" width="264" alt="LocalVoice recording pill">
</div>

## Why

LocalVoice runs **Whisper Large V3 Turbo**, **Parakeet**, **Nemotron Unified** and **Qwen3-ASR** on your Mac for free. Dictation audio and text are processed locally. The private app's Model Library contacts Hugging Face only when you request a model download, and the app looks for updates on GitHub once a day (Settings › General › Updates turns that off). A native Swift app with no Python inside, a recording pill, automatic speech recognition and a configurable hotkey; its dictation logic began as [ctrlSPEAK](https://github.com/patelnav/ctrlspeak).

## Install

Download the signed and notarized app from [Releases](https://github.com/Schereo/localvoice/releases/latest), or install it with [Homebrew](https://brew.sh):

```sh
brew install --cask schereo/tap/localvoice
```

Requires an Apple Silicon Mac with macOS 15 or later. The cask lives in [Schereo/homebrew-tap](https://github.com/Schereo/homebrew-tap) and follows each release; `brew upgrade --cask localvoice` updates, `brew uninstall --zap --cask localvoice` also removes settings and models.

Releases after 1.3.0 update themselves: a new version shows up in the menu bar menu and under **Settings › General › Updates**, and installs in place, usually as a patch of a few MB. Permissions, models and settings stay. LocalVoice checks GitHub once a day; **Check for Updates…** looks right away, and the switch under **Settings › General › Updates** turns the daily check off. More: [In-app updates](docs/setup.md#in-app-updates).

To build it yourself: build the [engine helper](docs/development-checks.md#engine-helper) with `scripts/build-engine.sh`, then stage the ARM64 app with [`scripts/build-app.sh`](scripts/build-app.sh) (or a test build with `scripts/build-dev-app.py`). The app is native code throughout and does not use or change Homebrew on the target Mac. In the app, use **Models…** to download or select a model, **Set Up Permissions…** to enable dictation, and optionally **Launch at Login**. See [Setup](docs/setup.md) for build inputs and release checks.

## Use

| Key | Action |
|---|---|
| Your hotkey (default: triple-tap **Ctrl**, or e.g. ⌥Space or ⌃⌘) | Start recording / stop and insert |
| **Enter** / **Esc** while recording | Insert / discard |

Everything is set in **Settings…** under the menu bar icon: hotkey, microphone, vocabulary, sounds, appearance, the pill's theme and more, applied at once. The values live in the app's macOS user defaults, so `defaults write com.localvoice.app …` works too: **[docs/configuration.md](docs/configuration.md)**. Recording uses the built-in mic by default, so connected AirPods keep their audio quality. The mic opens only while you record (the indicator stays honest); if nothing can take the text, it stays on the clipboard. More: **[docs/usage.md](docs/usage.md)**.

For the private app, disable **Launch at Login**, quit LocalVoice, and move the app to Trash. Models and preferences are kept separately.

## More

- **[docs/setup.md](docs/setup.md)** — building the app, permissions, releases and in-app updates, uninstall
- **[docs/configuration.md](docs/configuration.md)** — every setting and its `defaults` key
- **[docs/usage.md](docs/usage.md)** — keys, language modes, insertion behaviour
- **[docs/how-it-works.md](docs/how-it-works.md)** — architecture: one native app and its two helpers, shortcuts, pill protocol, engine, download pipeline, onset buffer
- **[docs/development-checks.md](docs/development-checks.md)** — automated checks, UI preview, offline model smoke test
- **[docs/adding-a-language.md](docs/adding-a-language.md)** — how to add a third language beyond DE/EN
- **[CONTRIBUTING.md](CONTRIBUTING.md)** — project layout and how to hack on it

## Credits & license

Dictation logic and sounds derived from [ctrlSPEAK](https://github.com/patelnav/ctrlspeak) by Nav Patel (MIT); built with [Whisper Large V3 Turbo](https://huggingface.co/openai/whisper-large-v3-turbo) by OpenAI, [whisper.cpp](https://github.com/ggml-org/whisper.cpp) by the ggml authors, [speech-swift](https://github.com/soniqo/speech-swift) [Qwen3-ASR](https://github.com/QwenLM/Qwen3-ASR) by Alibaba's Qwen team and NVIDIA's [Parakeet](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) and [Nemotron](https://huggingface.co/nvidia/nemotron-labs-unified-asr-0.6b) models. MIT — see [LICENSE](LICENSE) and [NOTICE.md](NOTICE.md).
