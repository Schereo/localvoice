# Parakeet Worker

Optional Apple Silicon executable for offline Parakeet and Nemotron Unified inference with FluidAudio 0.18.4. Requires Swift 6.2 or later to build. Run Ultra and Nemotron Unified on macOS 14 or later; Redux requires macOS 15 or later.

## Build

From the LocalVoice repository root with `$scratch` set to an absolute temporary directory:

```sh
swift build --package-path providers/parakeet --scratch-path "$scratch/build" \
  --cache-path "$scratch/cache" --build-system native --configuration release \
  --force-resolved-versions --product localvoice-parakeet
swift build --package-path providers/parakeet --scratch-path "$scratch/build" \
  --cache-path "$scratch/cache" --build-system native --configuration release --show-bin-path
swiftc -swift-version 6 providers/parakeet/Sources/ParakeetWorker/Protocol.swift \
  providers/parakeet/Tests/ProtocolTests.swift -o "$scratch/protocol-tests"
"$scratch/protocol-tests"
```

The first build can fetch Swift dependencies and a checksum-pinned NeMo XCFramework. NeMo is disabled and not linked. `FluidAudio_FluidAudio.bundle` is the only resource sidecar; it holds TTS data that the Parakeet worker does not use. Retain the pinned FluidAudio checkout's `LICENSE` and `ThirdPartyLicenses/` with distributed binaries.

## Local Models

Pass a verified, absolute directory containing `parakeet_vocab.json` and the complete `Preprocessor.mlmodelc/`, `Encoder.mlmodelc/`, `Decoder.mlmodelc/`, and `JointDecisionv3.mlmodelc/` directory trees from the chosen variant:

| Variant | Hugging Face repository | Model revision |
| --- | --- | --- |
| `ultra` | `FluidInference/parakeet-ultra-coreml` | `95eaa59a39d4394f047a4dc5cce480388a60d1b6` |
| `redux` | `FluidInference/parakeet-redux-coreml` | `8c5ef97a29cd120dc76b354b3f22b7fec3b486f9` |

The worker never downloads assets. The encoder uses `.cpuAndGPU`; the preprocessor, decoder, and joint use `.cpuOnly`.

For `nemotron-unified`, pass the verified **root** of `FluidInference/nemotron-labs-unified-asr-0.6b-coreml` at revision `bd13ddde81d3134719c520845346b3252daf3175`, and a language (`de`, `en` or `auto`, the default). The worker opens `coreml/` under that root and needs `nemotron_unified_encoder_int8.mlmodelc/`, `nemotron_unified_decoder.mlmodelc/`, `nemotron_unified_joint_decision_single_step.mlmodelc/` and `vocab.json`. FluidAudio computes mel features in Swift, decodes offline in 15 s windows merged on their overlap, keeps the decoder and joint on the CPU and runs the int8 encoder on CPU and Neural Engine. The language prompt is loaded with the encoder, so one worker serves one language.

## Protocol

Start `localvoice-parakeet <ultra|redux> <absolute model directory>` or `localvoice-parakeet nemotron-unified <absolute model directory> [de|en|auto]`. After loading models once, stdout emits `{"event":"ready","binary":true}`. A startup failure instead emits an `error` event and exits nonzero.

Send one newline-terminated `{"pcm":"..."}` per utterance. The payload is base64 of raw little-endian mono float32 PCM sampled at 16 kHz, at most 30 seconds. Each line receives `{"event":"result","text":"..."}` or `{"event":"error","error":"..."}`. Decoder state is fresh for each utterance; the same process handles subsequent requests until stdin closes. Stdout carries only protocol events.

`localvoice-parakeet nemotron <absolute model root>` uses the same response events with a streaming request format:

| Request | Result text |
| --- | --- |
| `{"command":"start","language":"de"}` | Empty. Resets the session and selects `de-DE`; `en` selects `en-US`, and `auto` enables automatic language selection. |
| `{"command":"chunk","pcm":"..."}` | Cumulative partial transcript. PCM encoding and per-request limit are unchanged. |
| `{"command":"finish"}` | Cumulative final transcript. Flushes any audio left in the current window and ends the session. |

The 2240 ms model decodes each full **35,840-sample** window. Smaller requests are buffered until a full window is available; use the returned text to replace the previous partial, not append to it.

## Offline Smoke Test

Provide a verified model directory and a speech fixture in the same raw PCM format:

```sh
/usr/bin/ruby providers/parakeet/smoke-worker.rb \
  "$bin_path/localvoice-parakeet" v3 "$model_directory" "$pcm_fixture" "expected phrase"
```

Run for each variant on a supported OS. The smoke test blocks network access for the worker, checks recovery from malformed input, and requires a matching transcription twice in one session. It reports timing without printing transcripts.

For `nemotron`, use a speech fixture longer than a 2240 ms window and optionally pass `de`, `en`, or `auto` after the expected phrase. The test sends consecutive native windows and requires a partial result before `finish`.
