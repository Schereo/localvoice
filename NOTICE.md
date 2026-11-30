# Third-party notice

This repository includes modified files from [ctrlSPEAK](https://github.com/patelnav/ctrlspeak) version 1.8.0.

ctrlSPEAK is Copyright (c) Nav Patel and distributed under the MIT License. The modified files are included under the same terms. The custom Swift recording overlay and installation scripts are also distributed under the repository's MIT License.

## The engine helper

The engine helper (`localvoice-engine`) runs Whisper with [whisper.cpp](https://github.com/ggml-org/whisper.cpp) and the [ggml](https://github.com/ggml-org/ggml) library it includes (MIT, Copyright The ggml authors; ggml's RoPE code contains YaRN code, MIT, Copyright Jeffrey Quesnelle and Bowen Peng), built from source with one small LocalVoice patch, Parakeet and Nemotron with [FluidAudio](https://github.com/FluidInference/FluidAudio) (Apache 2.0) and Qwen3-ASR with [speech-swift](https://github.com/soniqo/speech-swift) (Apache 2.0) on [MLX Swift](https://github.com/ml-explore/mlx-swift) (MIT), which includes MLX, MLX C, metal-cpp, fmt and nlohmann/json. speech-swift also links swift-transformers, swift-huggingface, swift-jinja, swift-collections, swift-crypto, swift-numerics, EventSource and yyjson. The app stages each package's license in `Contents/Resources/Legal`; see those files for the terms. speech-swift's prebuilt `CSpeechCore` library is not linked.

## Whisper

[Whisper Large V3 Turbo](https://huggingface.co/openai/whisper-large-v3-turbo) is by OpenAI under the [MIT License](https://github.com/openai/whisper/blob/main/LICENSE). LocalVoice fetches the [ggml conversions](https://huggingface.co/ggerganov/whisper.cpp) by the whisper.cpp project (MIT): its 8-bit and 5-bit quantizations. Models are installed separately on request, not included in the app download.

## Parakeet

[Parakeet TDT 0.6B v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) is by NVIDIA under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). [Parakeet Ultra](https://huggingface.co/moondream/parakeet-ultra) and [Parakeet Redux](https://huggingface.co/moondream/parakeet-redux) are adaptations by Moondream under the same license. LocalVoice fetches the converted Core ML assets from Fluid Inference, not the original training checkpoints. Models are installed separately on request, not included in the app download.

[Nemotron Labs Unified ASR 0.6B](https://huggingface.co/nvidia/nemotron-labs-unified-asr-0.6b) is by NVIDIA under the [OpenMDW 1.1 license](https://openmdw.ai/license/1-1/); LocalVoice fetches the [Fluid Inference Core ML conversion](https://huggingface.co/FluidInference/nemotron-labs-unified-asr-0.6b-coreml), which carries the same license. Like Parakeet, these weights are not bundled in the app.

[Qwen3-ASR 1.7B](https://huggingface.co/Qwen/Qwen3-ASR-1.7B) is by the Qwen team at Alibaba Cloud under the [Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0). LocalVoice fetches the [8-bit MLX conversion](https://huggingface.co/mlx-community/Qwen3-ASR-1.7B-8bit) from the MLX Community and runs it in the engine helper with speech-swift. Like the other models, these weights are not bundled in the app.
