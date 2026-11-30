"""Verified local Parakeet inference over the private, persistent engine helper."""

import base64
import json
import os
from pathlib import Path
import select
import struct
import subprocess
import threading
import time


VARIANTS = {
    "parakeet-ultra": "ultra",
    "parakeet-redux": "redux",
    "nemotron-unified-0.6b": "nemotron-unified",
}
NEMOTRON_UNIFIED = "nemotron-unified-0.6b"
LANGUAGES = {"de", "en", "auto"}
MAX_SAMPLES = 30 * 16_000
MAX_REPLY = 1024 * 1024
_BINARY_PCM_TAG = 0x01
_SPLIT_WINDOW = 1_600  # 0.1 s
_SPLIT_SEARCH = 2 * 16_000


def split_at_quiet_points(samples):
    """Cut audio longer than one request at quiet points near equal parts."""
    total = len(samples)
    count = -(-total // MAX_SAMPLES)
    if count <= 1:
        return [samples]
    chunks, start = [], 0
    for remaining in range(count, 1, -1):
        target = start + (total - start) // remaining
        # Every part, including the ones still to come, must fit in one request.
        low = max(start + 1, total - (remaining - 1) * MAX_SAMPLES, target - _SPLIT_SEARCH)
        high = min(start + MAX_SAMPLES, target + _SPLIT_SEARCH)
        cut = target if low <= target <= high else low
        if high - low > _SPLIT_WINDOW:
            windows = (high - low) // _SPLIT_WINDOW
            region = samples[low:low + windows * _SPLIT_WINDOW]
            values = region.tolist() if hasattr(region, "tolist") else list(region)
            energy = [sum(v * v for v in values[i * _SPLIT_WINDOW:(i + 1) * _SPLIT_WINDOW])
                      for i in range(windows)]
            cut = low + energy.index(min(energy)) * _SPLIT_WINDOW + _SPLIT_WINDOW // 2
        chunks.append(samples[start:cut])
        start = cut
    chunks.append(samples[start:])
    return chunks


class ParakeetCoreMLModel:
    supports_streaming = False
    supports_forced_language = False
    deferred_load = True
    # The helper's first argument; subclasses for other engine models set it.
    variant = None

    def __init__(self, model_id, model_path, worker=None):
        if self.variant is None:
            self.variant = VARIANTS[model_id]
        self.model_path = Path(model_path)
        self.worker = Path(worker or os.environ.get("LOCALVOICE_ENGINE", ""))
        self.process = None
        self._binary = False
        self._pending = bytearray()
        self._guard = threading.Lock()
        self._closed = False

    def load_model(self):
        with self._guard:
            if self._closed:
                raise RuntimeError("The engine backend has closed.")
            if self.process is not None and self.process.poll() is None:
                return
            # A worker that crashed or was killed is replaced, not mourned.
            stale, self.process = self.process, None
            self._binary = False
            self._pending.clear()
            if not self.worker.is_absolute() or not self.worker.is_file() or not os.access(self.worker, os.X_OK):
                raise RuntimeError("The bundled engine helper is unavailable.")
            if not self.model_path.is_absolute() or not self.model_path.is_dir():
                raise RuntimeError("The verified model directory is unavailable.")
            process = subprocess.Popen(
                self._arguments(),
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                bufsize=0,
            )
            self.process = process
        if stale is not None:
            self._reap(stale)
        try:
            os.set_blocking(process.stdin.fileno(), False)
            ready = self._read(process, time.monotonic() + 110)
            if ready.get("event") != "ready":
                raise RuntimeError("The engine helper could not load the model.")
            self._binary = bool(ready.get("binary"))
        except BaseException:
            self._discard()
            raise

    def _arguments(self):
        return [str(self.worker), self.variant, str(self.model_path)]

    @staticmethod
    def _wait(fd, deadline, *, write=False):
        remaining = max(0, deadline - time.monotonic())
        r, w, _ = select.select([] if write else [fd], [fd] if write else [], [], remaining)
        if not (w if write else r):
            raise TimeoutError("The engine helper timed out.")

    def _read(self, process, deadline):
        fd = process.stdout.fileno()
        while True:
            end = self._pending.find(b"\n")
            if end >= 0:
                if end > MAX_REPLY:
                    raise RuntimeError("The engine helper returned an oversized reply.")
                line = self._pending[:end]
                del self._pending[:end + 1]
                message = json.loads(line)
                if not isinstance(message, dict):
                    raise RuntimeError("The engine helper returned an invalid reply.")
                return message
            if len(self._pending) > MAX_REPLY:
                raise RuntimeError("The engine helper returned an oversized reply.")
            self._wait(fd, deadline)
            chunk = os.read(fd, 65536)
            if not chunk:
                raise RuntimeError("The engine helper exited unexpectedly.")
            self._pending.extend(chunk)

    @staticmethod
    def _raw_pcm(samples):
        if samples.ndim != 1 or len(samples) > MAX_SAMPLES:
            raise ValueError("The engine helper expects at most 30 seconds of mono PCM.")
        return samples.astype("<f4", copy=False).tobytes()

    @classmethod
    def _pcm(cls, samples):
        return base64.b64encode(cls._raw_pcm(samples)).decode("ascii")

    def _ensure_process(self):
        process = self.process
        if process is None or process.poll() is not None:
            # The previous worker died or was dropped after an error. Start a
            # fresh one so one stall does not break every later dictation.
            self.load_model()
            process = self.process
            if process is None:
                raise RuntimeError("The engine helper is unavailable.")
        return process

    def _exchange_bytes(self, payload):
        return self._exchange_reply(payload)["text"].strip()

    def _exchange_reply(self, payload):
        """Send one request; returns the helper's result event."""
        process = self._ensure_process()
        try:
            data = memoryview(payload)
            fd = process.stdin.fileno()
            deadline = time.monotonic() + 45
            while data:
                self._wait(fd, deadline, write=True)
                try:
                    data = data[os.write(fd, data[:65536]):]
                except BlockingIOError:
                    continue
            reply = self._read(process, deadline)
        except (OSError, ValueError, RuntimeError):
            # The pipe may be out of sync; the next request respawns.
            self._discard()
            raise
        if reply.get("event") != "result" or not isinstance(reply.get("text"), str):
            raise RuntimeError("The engine helper could not complete the audio request.")
        return reply

    def _exchange(self, request):
        return self._exchange_bytes(json.dumps(request, separators=(",", ":")).encode("utf-8") + b"\n")

    def _exchange_pcm(self, samples):
        self._ensure_process()
        if self._binary:
            raw = self._raw_pcm(samples)
            header = struct.pack("<BI", _BINARY_PCM_TAG, len(raw))
            return self._exchange_bytes(header + raw)
        return self._exchange({"pcm": self._pcm(samples)})

    def transcribe_pcm(self, samples, source_lang, target_lang):
        # Split long segments into equal parts. A fixed 30 s split can leave a
        # tail below FluidAudio's 0.3 s minimum, which fails the whole segment.
        count = -(-len(samples) // MAX_SAMPLES)
        if count == 0:
            return ""
        size = -(-len(samples) // count)
        chunks = (self._exchange_pcm(samples[offset:offset + size])
                  for offset in range(0, len(samples), size))
        return " ".join(filter(None, chunks))

    def _discard(self):
        """Stop the current worker; the next request starts a fresh one."""
        with self._guard:
            process, self.process = self.process, None
            self._pending.clear()
        if process is not None:
            self._reap(process)

    def unload_model(self):
        """Release the engine helper process to free memory while idle."""
        self._discard()

    def close(self):
        with self._guard:
            self._closed = True
        self._discard()

    @staticmethod
    def _reap(process):
        try:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
        finally:
            process.stdin.close()
            process.stdout.close()


class NemotronUnifiedCoreMLModel(ParakeetCoreMLModel):
    """Nemotron Unified 0.6B: offline decoding with a language prompt.

    FluidAudio loads the prompt together with the encoder, so one worker
    serves one language and a different language starts a new worker.
    """

    supports_forced_language = True
    # Warm up in the configured language, not a stand-in for "auto".
    language_bound_to_worker = True

    def __init__(self, model_id, model_path, worker=None):
        super().__init__(model_id, model_path, worker)
        self.language = None

    @staticmethod
    def _checked_language(language):
        language = str(language).lower()
        if language not in LANGUAGES:
            raise ValueError("Nemotron language must be 'de', 'en' or 'auto'.")
        return language

    def _arguments(self):
        return [*super()._arguments(), self.language]

    def load_model(self):
        if self.language is None:
            import state

            self.language = self._checked_language(state.source_lang)
        super().load_model()

    def transcribe_pcm(self, samples, source_lang, target_lang):
        language = self._checked_language(source_lang)
        if str(target_lang).lower() != language:
            raise ValueError("Translation is disabled; target language must match source language.")
        if language != self.language:
            self._discard()
            self.language = language
        return super().transcribe_pcm(samples, source_lang, target_lang)
