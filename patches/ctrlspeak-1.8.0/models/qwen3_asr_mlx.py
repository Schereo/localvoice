"""Qwen3-ASR on Apple Silicon through the native engine helper (speech-swift, MLX).

The helper owns the weights and the GPU; this process only sends PCM, the
language and the vocabulary, so the runtime needs no MLX Qwen package.
"""

import base64
import json
import logging
import struct

from models.parakeet_coreml import ParakeetCoreMLModel, split_at_quiet_points

logger = logging.getLogger("qwen3_asr_mlx_model")

_BINARY_QWEN_TAG = 0x03
# The helper's limit for the context prompt, in UTF-8 bytes.
MAX_CONTEXT_BYTES = 16 * 1024


def _context(vocabulary):
    """The vocabulary as Qwen's context prompt, cut at a whole word to fit the helper."""
    context = ""
    for word in vocabulary:
        candidate = f"{context}, {word}" if context else word
        if len(candidate.encode("utf-8")) > MAX_CONTEXT_BYTES:
            logger.warning("Vocabulary exceeds the Qwen3-ASR context limit; later words are left out.")
            break
        context = candidate
    return context


class Qwen3ASRMLXModel(ParakeetCoreMLModel):
    """Run a verified local Qwen3-ASR checkpoint in localvoice-engine."""

    supports_streaming = False
    supports_forced_language = True
    # The helper loads the weights on first use, off the hotkey path.
    deferred_load = True

    AUTOMATIC = "auto"
    LANGUAGES = ("de", "en")

    variant = "qwen"

    def __init__(self, model_path, worker=None):
        super().__init__(None, model_path, worker=worker)

    def _request(self, samples, language, context):
        self._ensure_process()
        if self._binary:
            raw = self._raw_pcm(samples)
            header = json.dumps({"language": language, "context": context},
                                separators=(",", ":")).encode("utf-8")
            body = struct.pack("<I", len(header)) + header + raw
            return self._exchange_bytes(struct.pack("<BI", _BINARY_QWEN_TAG, len(body)) + body)
        return self._exchange({
            "pcm": base64.b64encode(self._raw_pcm(samples)).decode("ascii"),
            "language": language,
            "context": context,
        })

    def transcribe_pcm(self, samples, source_lang, target_lang):
        """Decode the recorder's mono 16 kHz float PCM without writing it to disk."""
        source_lang = str(source_lang).lower()
        if source_lang not in self.LANGUAGES and source_lang != self.AUTOMATIC:
            raise ValueError("Qwen3-ASR language must be 'de', 'en' or 'auto'.")
        if str(target_lang).lower() != source_lang:
            raise ValueError("Translation is disabled; target language must match source language.")
        if not len(samples):
            return ""

        from utils import localvoice_config
        from utils.prompt_echo import suppress_prompt_echo

        # The user's vocabulary becomes Qwen's context prompt, which biases the
        # decoder toward those spellings. Read per call so edits apply at once.
        vocabulary = localvoice_config.vocabulary()
        context = _context(vocabulary)
        text = " ".join(filter(None, (
            self._request(chunk, source_lang, context) for chunk in split_at_quiet_points(samples)
        )))
        # A context prompt can be read back on near-silent audio.
        return suppress_prompt_echo(text, vocabulary)

    def transcribe_batch(self, audio_paths, source_lang="de", target_lang="de", **kwargs):
        import soundfile as sf

        transcripts = []
        for path in audio_paths:
            samples, rate = sf.read(str(path), dtype="float32")
            if rate != 16_000 or samples.ndim != 1:
                raise ValueError("Qwen3-ASR expects mono 16 kHz audio.")
            transcripts.append(self.transcribe_pcm(samples, source_lang, target_lang))
        return transcripts

    @property
    def name(self):
        return f"Qwen3ASR-{self.model_path.name}"
