# LocalVoice Engine

`localvoice-engine` is the Apple Silicon helper that runs LocalVoice's native speech models offline: Parakeet and Nemotron Unified through [FluidAudio](https://github.com/FluidInference/FluidAudio) 0.18.4 (Core ML), and Qwen3-ASR 1.7B through [speech-swift](https://github.com/soniqo/speech-swift) 0.0.30 (only its `Qwen3ASR` product, on MLX). Requires Swift 6.2 or later and Xcode's Metal toolchain to build; runs on macOS 15 or later. The Python service starts one helper per loaded model and talks to it over stdin and stdout.

## Build

From the repository root:

```sh
scripts/build-engine.sh [scratch-directory]   # default: build/engine
```

It runs a release `swift build` with the versions in `Package.resolved`, then compiles MLX's Metal kernels into `mlx.metallib` with speech-swift's pinned `scripts/build_mlx_metallib.sh` (about 1.5 minutes; skipped when nothing changed). If `xcrun metal` is missing, install the toolchain first: `xcodebuild -downloadComponent MetalToolchain`. The script stages everything the app bundles in `<scratch>/dist`:

| File | Bundled as |
| --- | --- |
| `localvoice-engine` | `Contents/Helpers/localvoice-engine`, without the toolchain rpaths SwiftPM adds |
| `mlx.metallib` (about 100 MB) | `Contents/Helpers/mlx.metallib`. MLX looks for it next to the executable. |
| `libswiftCompatibilitySpan.dylib` | `Contents/Helpers/`. Swift's Span back-deployment runtime, which macOS 15 lacks (macOS 26 has it in `/usr/lib/swift`). |
| `FluidAudio-LICENSE`, `ThirdPartyLicenses/`, `licenses/*` | `Contents/Resources/Legal/`: the licenses of every package linked into the helper |

`build-app.sh` takes these as `--engine`, `--mlx-metallib`, `--engine-license` and `--engine-notices`; `build-dev-app.py` places them itself (`--engine <scratch>/dist/localvoice-engine` reuses a build).

The first build fetches the Swift dependencies and two checksum-pinned binary artifacts that are not linked: FluidAudio's NeMo text-processing XCFramework, and speech-swift's `CSpeechCore` (`libspeech_core.a` from [soniqo/speech-core](https://github.com/soniqo/speech-core) v0.0.14, Apache 2.0, a C++ voice-agent pipeline). speech-swift's manifest declares `CSpeechCore` for its `SpeechCore` target; `Qwen3ASR` does not depend on that target, so the library never reaches the helper or the app. `FluidAudio_FluidAudio.bundle`, if produced, holds TTS data the engine does not use. The helper does not need the `mlx-swift_Cmlx`, `swift-crypto_Crypto` or `swift-transformers_Hub` resource bundles SwiftPM writes beside it.

The protocol tests need no dependencies (`scripts/check.sh` runs them):

```sh
swiftc -swift-version 6 providers/engine/Sources/Engine/Protocol.swift \
  providers/engine/Tests/ProtocolTests.swift -o "$scratch/protocol-tests"
"$scratch/protocol-tests"
```

## Local Models

The helper never downloads. Pass a verified, absolute directory.

For Parakeet, the directory contains `parakeet_vocab.json` and the complete `Preprocessor.mlmodelc/`, `Encoder.mlmodelc/`, `Decoder.mlmodelc/`, and `JointDecisionv3.mlmodelc/` directory trees from the chosen variant:

| Variant | Hugging Face repository | Model revision |
| --- | --- | --- |
| `ultra` | `FluidInference/parakeet-ultra-coreml` | `95eaa59a39d4394f047a4dc5cce480388a60d1b6` |
| `redux` | `FluidInference/parakeet-redux-coreml` | `8c5ef97a29cd120dc76b354b3f22b7fec3b486f9` |

The encoder uses `.cpuAndGPU`; the preprocessor, decoder, and joint use `.cpuOnly`.

For `nemotron-unified`, pass the verified **root** of `FluidInference/nemotron-labs-unified-asr-0.6b-coreml` at revision `bd13ddde81d3134719c520845346b3252daf3175`, and a language (`de`, `en` or `auto`, the default). The helper opens `coreml/` under that root and needs `nemotron_unified_encoder_int8.mlmodelc/`, `nemotron_unified_decoder.mlmodelc/`, `nemotron_unified_joint_decision_single_step.mlmodelc/` and `vocab.json`. FluidAudio computes mel features in Swift, decodes offline in 15 s windows merged on their overlap, keeps the decoder and joint on the CPU and runs the int8 encoder on CPU and Neural Engine. The language prompt is loaded with the encoder, so one helper serves one language.

For `qwen`, pass LocalVoice's `qwen3-asr-1.7b` directory: `mlx-community/Qwen3-ASR-1.7B-8bit` at revision `a8379a2e2f9e313c9292cdf1af4055ab56d50d55`, whose weights are byte-identical to `aufklarer/Qwen3-ASR-1.7B-MLX-8bit`, the checkpoint speech-swift is built for. The helper reads `model.safetensors`, `vocab.json`, `merges.txt` and `tokenizer_config.json`. speech-swift loads every `*.safetensors` file in the directory and needs no index for a single file; LocalVoice's model store refuses a directory with any other weights file.

## Protocol

Start `localvoice-engine <ultra|redux|nemotron-unified|qwen> <absolute model directory>` (for `nemotron-unified`, optionally followed by `de`, `en` or `auto`). After loading the model once, stdout emits `{"event":"ready","binary":true}`. A startup failure instead emits an `error` event and exits nonzero. Each request receives `{"event":"result","text":"..."}` or `{"event":"error","error":"..."}`; the same process handles subsequent requests until stdin closes. Stdout carries only protocol events; stderr and native logs go to `/dev/null`.

PCM is raw little-endian mono float32 at 16 kHz, at most 30 seconds (1,920,000 bytes) per request. A request is either one newline-terminated JSON line, with the PCM in base64, or, when ready reported `"binary":true`, a binary frame: a tag byte, a little-endian uint32 payload length, then the payload. JSON and binary requests can be mixed. A frame or line over the limit is skipped and answered with an error.

### Parakeet and Nemotron Unified

One utterance per request; decoder state is fresh for each. Nemotron Unified takes no language in the request: it is the helper's third argument.

| JSON | Binary |
| --- | --- |
| `{"pcm":"..."}` | tag `0x01`, payload: the PCM |

### Qwen3-ASR

One utterance per request, with its language and context:

| JSON | Binary |
| --- | --- |
| `{"pcm":"...","language":"de","context":"LocalVoice, Qwen"}` | tag `0x03`, payload: uint32 LE header length, the header `{"language":"de","context":"LocalVoice, Qwen"}` (UTF-8 JSON), then the PCM |

`language` is required: `de` and `en` force German or English (Qwen's `language German` / `language English` prompt), `auto` lets the model detect it. `context` is optional, at most 16 KiB of UTF-8; LocalVoice sends the vocabulary joined with `, `. The result is the transcript without Qwen's language prefix. Longer audio is the client's to split.

Decoding follows the Python backend it replaced (mlx-qwen3-asr 0.4.4): greedy, with its token cap of 12 tokens per second of audio plus 32, clamped to 128–512. speech-swift's default 3-gram blocking for audio over 15 seconds is turned off: mlx-qwen3-asr does not block n-grams, and blocking would forbid phrases a dictation legitimately repeats. mlx-qwen3-asr instead stops decoding when a loop repeats 20 times and collapses it in the text. speech-swift cannot stop early, so a loop runs on to the token cap (a few seconds at most); the helper then collapses the text with the same rule (`QwenText.collapsingRepetitions`: a character, or a pattern of up to 20 characters, repeated 20 times or more becomes one copy). After loading, the helper decodes one second of silence before it reports ready, so the first dictation does not pay for compiling the Metal kernels (about a second). It clears MLX's buffer cache after every request.

## Offline Smoke Test

Provide a verified model directory and a speech fixture in the same raw PCM format:

```sh
/usr/bin/ruby providers/engine/smoke-worker.rb \
  build/engine/dist/localvoice-engine ultra "$model_directory" "$pcm_fixture" "expected phrase"
```

Run for each variant on a supported OS. The smoke test blocks network access for the helper, checks recovery from malformed input, and requires a matching transcription twice in one session. It reports timing without printing transcripts.

For `nemotron-unified`, optionally pass `de`, `en`, or `auto` after the expected phrase; the test starts the helper with it. For `qwen`, pass the language the same way (default `auto`); the request carries it with an empty context.
