"""Whisper Large V3 Turbo through the native engine helper (whisper.cpp).

The helper owns the model and the decoding rules LocalVoice relies on (the
no-speech gate, German/English-only detection, the temperature ladder and the
re-decode of looped segments). This process sends PCM, the language and the
vocabulary, and cleans up the text: residual loops and prompt read-backs.
"""

import base64
import json
import logging
import re
import struct

from models.parakeet_coreml import ParakeetCoreMLModel, split_at_quiet_points

logger = logging.getLogger("whisper_cpp_model")

_BINARY_WHISPER_TAG = 0x04
# The helper's limit for the prompt text, in UTF-8 bytes. It tokenizes the
# prompt itself and keeps the last tokens that fit Whisper's prompt budget.
MAX_PROMPT_BYTES = 16 * 1024

# A word or short phrase this many times in a row is a decoder loop, not
# dictation. Catches the milder runs the helper's repetition check lets pass.
REPEAT_RUN_MIN = 4
_REPEAT_PATTERN = re.compile(
    r"(?<![\w])"
    r"((?:[^\s,.;:!?]+)(?:\s+[^\s,.;:!?]+){0,3}?)"
    rf"(?:[\s,.;:!?]+\1){{{REPEAT_RUN_MIN - 1},}}"
    r"(?![\w])",
    flags=re.IGNORECASE,
)


def _prompt(vocabulary):
    """The vocabulary as Whisper's prompt, newest words last.

    Whisper keeps the end of an oversized prompt, so the oldest entries are
    the ones that fall off; the byte cap here drops whole words the same way.
    """
    prompt = ""
    for word in reversed(vocabulary):
        candidate = f"{word}, {prompt}" if prompt else word
        if len(candidate.encode("utf-8")) > MAX_PROMPT_BYTES:
            logger.warning("Vocabulary exceeds the Whisper prompt limit; the oldest words are left out.")
            break
        prompt = candidate
    return prompt


def collapse_repetition(text):
    """Collapse a word or short phrase looped many times to one copy.

    Independent of the vocabulary: the loop can be any token the decoder
    latches onto. Phrases up to four words are matched so "das ist das ist
    das ist ..." folds too. Three repeats stay untouched: "nein, nein, nein"
    is real dictation.
    """
    if not text:
        return text
    return _REPEAT_PATTERN.sub(r"\1", text)


class WhisperCppModel(ParakeetCoreMLModel):
    """Run a verified local whisper.cpp (ggml) model in localvoice-engine."""

    supports_streaming = False
    supports_forced_language = True
    # The helper loads the model and warms up on first use, off the hotkey path.
    deferred_load = True

    AUTOMATIC = "auto"
    LANGUAGES = ("de", "en")

    variant = "whisper"

    def __init__(self, model_path, worker=None):
        super().__init__(None, model_path, worker=worker)

    def _request(self, samples, language, prompt):
        """Decode one part; returns (text, the language Whisper used)."""
        self._ensure_process()
        if self._binary:
            raw = self._raw_pcm(samples)
            header = json.dumps({"language": language, "prompt": prompt},
                                separators=(",", ":")).encode("utf-8")
            body = struct.pack("<I", len(header)) + header + raw
            reply = self._exchange_reply(struct.pack("<BI", _BINARY_WHISPER_TAG, len(body)) + body)
        else:
            reply = self._exchange_reply(json.dumps({
                "pcm": base64.b64encode(self._raw_pcm(samples)).decode("ascii"),
                "language": language,
                "prompt": prompt,
            }, separators=(",", ":")).encode("utf-8") + b"\n")
        used = reply.get("language")
        return reply["text"].strip(), used if used in self.LANGUAGES else None

    def transcribe_pcm(self, samples, source_lang, target_lang):
        """Decode the recorder's mono 16 kHz float PCM without writing it to disk."""
        source_lang = str(source_lang).lower()
        if source_lang not in self.LANGUAGES and source_lang != self.AUTOMATIC:
            raise ValueError("Whisper language must be 'de', 'en' or 'auto'.")
        if str(target_lang).lower() != source_lang:
            raise ValueError("Translation is disabled; target language must match source language.")
        if not len(samples):
            return ""

        from utils import localvoice_config
        from utils.prompt_echo import suppress_prompt_echo

        # The user's vocabulary rides in as Whisper's prompt: the decoder
        # conditions on it as if those words had just been said, and then
        # reuses their spelling. Read per call so edits apply at once.
        vocabulary = localvoice_config.vocabulary()
        prompt = _prompt(vocabulary)
        language = source_lang
        texts = []
        for chunk in split_at_quiet_points(samples):
            text, used = self._request(chunk, language, prompt)
            # "auto" is decided once per recording, on its first part.
            if language == self.AUTOMATIC and used is not None:
                language = used
            texts.append(text)
        text = collapse_repetition(" ".join(filter(None, texts)))
        # A prompt can still be read back on near-silent audio.
        return suppress_prompt_echo(text, vocabulary)

    def transcribe_batch(self, audio_paths, source_lang="de", target_lang="de", **kwargs):
        import soundfile as sf

        transcripts = []
        for path in audio_paths:
            samples, rate = sf.read(str(path), dtype="float32")
            if rate != 16_000 or samples.ndim != 1:
                raise ValueError("Whisper expects mono 16 kHz audio.")
            transcripts.append(self.transcribe_pcm(samples, source_lang, target_lang))
        return transcripts

    @property
    def name(self):
        return f"whisper.cpp-{self.model_path.name}"
