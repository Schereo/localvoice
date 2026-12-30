# LocalVoice Engine

`localvoice-engine` is the Apple Silicon helper that runs LocalVoice's speech models offline: Whisper Large V3 Turbo through [whisper.cpp](https://github.com/ggml-org/whisper.cpp) v1.9.6 (ggml on Metal), Parakeet and Nemotron Unified through [FluidAudio](https://github.com/FluidInference/FluidAudio) 0.18.8 (Core ML), and Qwen3-ASR 1.7B through [speech-swift](https://github.com/soniqo/speech-swift) 0.0.31 (only its `Qwen3ASR` product, on MLX). Requires Swift 6.2 or later, CMake and Xcode's Metal toolchain to build; runs on macOS 15 or later. The app starts one helper per loaded model (`src/localvoice-engine-client.swift`) and talks to it over stdin and stdout.

## Build

From the repository root:

```sh
scripts/build-engine.sh [scratch-directory]   # default: build/engine
```

It first builds whisper.cpp from source: the script fetches the pinned commit of release v1.9.6 (`96ec4d9823e9d0211944172da35f9f29134af990`, checked after the fetch) and builds static libraries with CMake (Ninja if installed): Metal on, with its shader source embedded in `libggml-metal` (`GGML_METAL_EMBED_LIBRARY`, so no shader file ships beside the helper; Metal compiles it when the model loads), Accelerate for the CPU fallback, no OpenMP, and `GGML_NATIVE=OFF`, so the CPU code runs on every Apple Silicon Mac and not only on the build machine. This takes under a minute and is skipped while `<scratch>/whisper.cpp/install` holds the same commit. whisper.cpp is not a Swift package; the `CWhisper` system-library target (`Sources/CWhisper/module.modulemap`) names its libraries, and the script passes their include and library directories to `swift build` (`-Xcc -I…`, `-Xlinker -L…`), so a plain `swift build` without the script cannot find them. If CMake is missing: `brew install cmake`.

It then runs a release `swift build` with the versions in `Package.resolved`, then compiles MLX's Metal kernels into `mlx.metallib` with speech-swift's pinned `scripts/build_mlx_metallib.sh` (about 1.5 minutes; skipped when nothing changed). If `xcrun metal` is missing, install the toolchain first: `xcodebuild -downloadComponent MetalToolchain`. The script stages everything the app bundles in `<scratch>/dist`:

| File | Bundled as |
| --- | --- |
| `localvoice-engine` | `Contents/Helpers/localvoice-engine`, without the toolchain rpaths SwiftPM adds |
| `mlx.metallib` (about 100 MB) | `Contents/Helpers/mlx.metallib`. MLX looks for it next to the executable. |
| `libswiftCompatibilitySpan.dylib` | `Contents/Helpers/`. Swift's Span back-deployment runtime, which macOS 15 lacks (macOS 26 has it in `/usr/lib/swift`). |
| `FluidAudio-LICENSE`, `ThirdPartyLicenses/`, `licenses/*` | `Contents/Resources/Legal/`: the licenses of every package linked into the helper, including `whisper.cpp-LICENSE` (MIT, which covers whisper.cpp and the ggml library it builds) |

`build-app.sh` takes these as `--engine`, `--mlx-metallib`, `--engine-license` and `--engine-notices`; `build-dev-app.py` places them itself (`--engine <scratch>/dist/localvoice-engine` reuses a build).

The first build fetches the Swift dependencies and two checksum-pinned binary artifacts that are not linked: FluidAudio's NeMo text-processing XCFramework, and speech-swift's `CSpeechCore` (`libspeech_core.a` from [soniqo/speech-core](https://github.com/soniqo/speech-core) v0.0.14, Apache 2.0, a C++ voice-agent pipeline). speech-swift's manifest declares `CSpeechCore` for its `SpeechCore` target; `Qwen3ASR` does not depend on that target, so the library never reaches the helper or the app. speech-swift's manifest also depends on WhisperKit (for its own benchmarks), so `Package.resolved` still pins WhisperKit 1.1.1 and SwiftPM fetches it; nothing of it is built or linked into the helper. `FluidAudio_FluidAudio.bundle`, if produced, holds TTS data the engine does not use. The helper does not need the `mlx-swift_Cmlx`, `swift-crypto_Crypto` or `swift-transformers_Hub` resource bundles SwiftPM writes beside it.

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

For `whisper`, pass LocalVoice's `whisper-turbo` or `whisper-turbo-q5` directory: one ggml file of Whisper Large V3 Turbo from `ggerganov/whisper.cpp` at revision `5359861c739e955e79d9a303bcbc70fb988958b1`, `ggml-large-v3-turbo-q8_0.bin` (8-bit, 874 MB) or `ggml-large-v3-turbo-q5_0.bin` (5-bit, 574 MB). The file carries the tokenizer and the mel filters. The app names the file and its size (`localvoice-engine whisper <dir> <file> <bytes>`): the helper opens exactly that name in the directory, never through a symbolic link, requires a regular file of that size and reads the model from the descriptor it opened, so a file swapped in beside or over it is not what gets loaded. Without the two arguments (the command-line tools) it takes the directory's one `ggml-*.bin` and refuses a directory with none or two. Encoder and decoder run on the GPU through ggml's Metal backend with flash attention; the CPU computes the log-mel spectrogram and samples tokens (4 threads). whisper.cpp's optional Core ML encoder is not built: it would add a 1.2 GB download per model for the one part (the encoder) that is already fast on the GPU.

For `qwen`, pass LocalVoice's `qwen3-asr-1.7b` directory: `mlx-community/Qwen3-ASR-1.7B-8bit` at revision `a8379a2e2f9e313c9292cdf1af4055ab56d50d55`, whose weights are byte-identical to `aufklarer/Qwen3-ASR-1.7B-MLX-8bit`, the checkpoint speech-swift is built for. The helper reads `model.safetensors`, `vocab.json`, `merges.txt` and `tokenizer_config.json`. speech-swift loads every `*.safetensors` file in the directory and needs no index for a single file; LocalVoice's model store refuses a directory with any other weights file.

## Protocol

Start `localvoice-engine <ultra|redux|nemotron-unified|qwen|whisper> <absolute model directory>` (for `whisper`, optionally followed by the model file's name and size, see above; for `nemotron-unified`, optionally followed by `de`, `en` or `auto`). After loading the model once, stdout emits `{"event":"ready","binary":true}`. A startup failure instead emits an `error` event and exits nonzero. Each request receives `{"event":"result","text":"..."}` or `{"event":"error","error":"..."}`; the same process handles subsequent requests until stdin closes. Stdout carries only protocol events; stderr and native logs go to `/dev/null`.

PCM is raw little-endian mono float32 at 16 kHz, at most 30 seconds (1,920,000 bytes) per request; Whisper takes up to 600 seconds (38,400,000 bytes). A request is either one newline-terminated JSON line, with the PCM in base64, or, when ready reported `"binary":true`, a binary frame: a tag byte, a little-endian uint32 payload length, then the payload. JSON and binary requests can be mixed. A frame or line over the limit is skipped and answered with an error that names the limit (`Request exceeds the limit of 600 seconds of audio (…)`); PCM over the limit inside an accepted request is refused the same way (`… at most 600 seconds`).

### Parakeet and Nemotron Unified

One utterance per request; decoder state is fresh for each. Nemotron Unified takes no language in the request: it is the helper's third argument.

| JSON | Binary |
| --- | --- |
| `{"pcm":"..."}` | tag `0x01`, payload: the PCM |
| `{"pcm":"...","vocabulary":["LocalVoice","Qwen"]}` (Parakeet only) | tag `0x05`, payload: uint32 LE header length, the header `{"vocabulary":["LocalVoice","Qwen"]}` (UTF-8 JSON, at most 17 KiB), then the PCM |

The vocabulary applies to its request alone. FluidAudio favours its words while Parakeet decodes (`AsrManager.setCustomVocabulary`): a token that starts or continues one gets a fixed bonus, 3 instead of FluidAudio's 4.5, which broke words that merely start like a term. Words under three letters are ignored. The bonus can turn silence into words, so each such request is decoded without it first and stays empty if that finds nothing. FluidAudio has no such bias for Nemotron Unified.

### Qwen3-ASR

One utterance per request, with its language and context:

| JSON | Binary |
| --- | --- |
| `{"pcm":"...","language":"de","context":"LocalVoice, Qwen"}` | tag `0x03`, payload: uint32 LE header length, the header `{"language":"de","context":"LocalVoice, Qwen"}` (UTF-8 JSON), then the PCM |

`language` is required: `de` and `en` force German or English (Qwen's `language German` / `language English` prompt), `auto` lets the model detect it. `context` is optional, at most 16 KiB of UTF-8; LocalVoice sends the vocabulary joined with `, `. The result is the transcript without Qwen's language prefix. Longer audio is the client's to split.

Decoding follows the Python backend it replaced (mlx-qwen3-asr 0.4.4): greedy, with its token cap of 12 tokens per second of audio plus 32, clamped to 128–512. speech-swift's default 3-gram blocking for audio over 15 seconds is turned off: mlx-qwen3-asr does not block n-grams, and blocking would forbid phrases a dictation legitimately repeats. mlx-qwen3-asr instead stops decoding when a loop repeats 20 times and collapses it in the text. speech-swift cannot stop early, so a loop runs on to the token cap (a few seconds at most); the helper then collapses the text with the same rule (`QwenText.collapsingRepetitions`: a character, or a pattern of up to 20 characters, repeated 20 times or more becomes one copy). After loading, the helper decodes one second of silence before it reports ready, so the first dictation does not pay for compiling the Metal kernels (about a second). It clears MLX's buffer cache after every request.

### Whisper

One request is a whole utterance of up to 10 minutes, with its language and prompt:

| JSON | Binary |
| --- | --- |
| `{"pcm":"...","language":"auto","prompt":"LocalVoice, Qwen"}` | tag `0x04`, payload: uint32 LE header length, the header `{"language":"auto","prompt":"LocalVoice, Qwen"}` (UTF-8 JSON), then the PCM |

`language` is required: `de` or `en` force the language; `auto` chooses between German and English only: whisper.cpp scores every language on the first window (`whisper_lang_auto_detect_with_state`) and the helper takes the more likely of the two (Whisper's ranking over all 99 languages readily picks Dutch for German speech), and keeps that choice for the request. The result also carries `"language"`, the language Whisper used (absent for `auto` when nothing was decoded), so a client can keep it for the rest of a longer recording. `prompt` is optional plain text, at most 16 KiB; LocalVoice sends the vocabulary joined with `, `. The helper strips special-token strings such as `<|endoftext|>`, encodes `" " + prompt` with Whisper's byte-level BPE as openai-whisper does (`WhisperBPE`, on the model's vocabulary; whisper.cpp's own `whisper_tokenize` matches the longest token instead and splits words differently from what the model was trained on), drops special-token IDs and keeps the **last** 223 tokens (openai-whisper's `n_text_ctx / 2 - 1`; whisper.cpp keeps the same after its `<|startofprev|>`). Audio longer than 30 seconds is not cut on the way in: `whisper_full` moves its 30-second window itself, each window starting at the last timestamp of the one before. A client cut at 30 seconds took the text so far away from the next part and could put an extra word at the seam. Audio beyond 10 minutes is the client's to split.

whisper.cpp's `whisper_full` runs openai-whisper's decoding loop; the helper configures it the way the Python backend it replaced (mlx-whisper 0.4.3 and LocalVoice's guards) decoded, with the pure rules in `WhisperRules` (`Protocol.swift`) and the calls in `WhisperSession` (`Whisper.swift`):

- Greedy, with the temperature ladder 0.0, 0.2, … 1.0 and one sample per rung, as mlx-whisper's `transcribe()`. A window falls back to the next temperature when its average log probability is below -1 (unless its no-speech probability is above 0.6), or when it repeats itself: whisper.cpp measures repetition by the entropy of the last 32 sampled tokens (below 2.4, its counterpart of openai's compression-ratio threshold of 2.4) and flags a window that runs into the token limit without advancing.
- The prompt and the text decoded so far condition each window within a request, and are dropped above temperature 0.5 (openai's `condition_on_previous_text`). The prompt stays in front of every window (`carry_initial_prompt`) and the text so far fills what is left of the 223 tokens; as plain context the vocabulary would be pushed out after about a minute of speech (2 minutes into a request, "Parakeet" and "Qwen" came back as "Paraket" and "QVN"). Each request starts fresh.
- Blank output at the start, openai's non-speech symbol tokens (`suppress_nst`) and the task and control tokens are suppressed. Timestamps are decoded; a window that ends on a single timestamp has no speech after it, so the next window starts after it.
- The no-speech probability is openai's (the softmax of `<|nospeech|>` after `<|startoftranscript|>`). whisper.cpp 1.9.6 reads it from the first row of its logits buffer, which it only fills when the decoder is given a single token; with a prompt in front, or after a language detection, that row holds something else. A patch (`patches/whisper.cpp-no-speech-row.patch`) requests the logits after `<|startoftranscript|>` and normalizes that row alone. whisper.cpp drops a window only when it is also unsure; the helper drops every segment above 0.6, as LocalVoice did.
- A segment whose text still fails openai's repetition test (zlib compression ratio above 2.4) after the ladder is decoded again from scratch, without the prompt. The retry gets the segment's own samples, cut out of the request and padded with silence to one second, and its own spectrogram: limiting the duration alone would still let the encoder read 30 seconds from the segment's start, and the retry could return the following speech a second time. The retry is trusted, silence included, and its segments are timed back into the request for the per-segment silence gate below; if it fails, the original stays.
- Whisper Large V3 Turbo never scores silence as non-speech: its no-speech probability stays near 1e-10, in mlx-whisper too. A request without a single 100 ms frame at an RMS of 0.01 (about -40 dBFS, the level LocalVoice's recorder treats as speech without its VAD) is therefore answered with empty text and not decoded. The same holds per segment: one whose own time span has no such frame is dropped. `whisper_full` decodes what is left after a window's last timestamp as a window of its own, without prompt or context when it is under 5 seconds, and when that leftover is the quiet end of a recording Whisper writes "Vielen Dank." there (a 57-second dictation followed by a second of silence did). In a request longer than 30 seconds a segment that starts in the last 5 seconds, after other text, also needs 0.3 s at speech level: the tail of the previous word is not a segment of its own.

The log-mel spectrogram is computed once per request; language detection and the decode read it from whisper.cpp's state (a loop repair computes its own, see above). Auto adds the language-scoring decoder step and no second encoder pass: the decode that follows reuses the encoding the detection made (`patches/whisper.cpp-reuse-encoding.patch`). Later windows of a request and loop repairs encode as usual. Collapsing short loops and the prompt-echo filter run in the app's client. Before ready, the helper detects the language of and decodes a second of quiet noise with a short prompt, so Metal has compiled its shader library and built every pipeline before the first dictation.

## Offline Smoke Test

Provide a verified model directory and a speech fixture in the same raw PCM format:

```sh
/usr/bin/ruby providers/engine/smoke-worker.rb \
  build/engine/dist/localvoice-engine ultra "$model_directory" "$pcm_fixture" "expected phrase"
```

Run for each variant on a supported OS. The smoke test blocks network access for the helper, checks recovery from malformed input, and requires a matching transcription twice in one session. It reports timing without printing transcripts.

For `nemotron-unified`, optionally pass `de`, `en`, or `auto` after the expected phrase; the test starts the helper with it. For `qwen` and `whisper`, pass the language the same way (default `auto`); the request carries it with an empty context or prompt.
