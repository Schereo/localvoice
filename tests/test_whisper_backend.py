import importlib
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

PATCH = Path(__file__).resolve().parents[1] / "patches/ctrlspeak-1.8.0"


class Samples(list):
    """Enough of a float32 NumPy vector for the backend, without NumPy."""

    ndim = 1

    def __getitem__(self, index):
        value = super().__getitem__(index)
        return Samples(value) if isinstance(index, slice) else value

    def astype(self, dtype, *, copy):
        assert dtype == "<f4" and not copy
        return self

    def tobytes(self):
        import struct
        return struct.pack(f"<{len(self)}f", *self)


def full(count, value):
    return Samples([value] * count)


SIZE_REPLY = ('json.dumps({"event": "result", "text": " " + str(len(samples)) + " samples ", '
              '"language": "de" if header["language"] == "auto" else header["language"]})')


class WhisperBackendTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.model_dir = self.root / "whisper-turbo-q5"
        self.model_dir.mkdir()
        self.log = self.root / "requests.jsonl"
        path = patch.object(sys, "path", [str(PATCH), *sys.path])
        path.start()
        self.addCleanup(path.stop)
        modules = patch.dict(sys.modules)
        modules.start()
        self.addCleanup(modules.stop)
        for name in [name for name in sys.modules if name == "models" or name.startswith(("models.", "utils"))]:
            del sys.modules[name]
        self.backend = importlib.import_module("models.whisper_cpp")
        self.engine_client = importlib.import_module("models.parakeet_coreml")
        self.config = importlib.import_module("utils.localvoice_config")
        self.vocabulary = ["LocalVoice", "Kubernetes"]
        self.parse_vocabulary = self.config.vocabulary
        vocabulary = patch.object(self.config, "vocabulary", side_effect=lambda: list(self.vocabulary))
        vocabulary.start()
        self.addCleanup(vocabulary.stop)

    def engine(self, reply=SIZE_REPLY, binary=True):
        """A stand-in for localvoice-engine that logs each request and answers with `reply`."""
        executable = self.root / "localvoice-engine"
        executable.write_text(f"""#!{sys.executable}
import base64, json, struct, sys
assert sys.argv[1:] == ['whisper', {str(self.model_dir)!r}], sys.argv
out = sys.stdout
out.write(json.dumps({{"event": "ready", "binary": {binary!r}}}) + "\\n"); out.flush()
data = sys.stdin.buffer
log = open({str(self.log)!r}, "a")
while True:
    tag = data.read(1)
    if not tag:
        break
    if tag == b"\\x04":
        size, = struct.unpack("<I", data.read(4))
        body = data.read(size)
        length, = struct.unpack("<I", body[:4])
        header = json.loads(body[4:4 + length])
        pcm = body[4 + length:]
        header["framing"] = "binary"
    else:
        request = json.loads(tag + data.readline())
        pcm = base64.b64decode(request.pop("pcm"))
        header = dict(request, framing="json")
    samples = struct.unpack(f"<{{len(pcm) // 4}}f", pcm)
    header["samples"] = len(samples)
    log.write(json.dumps(header) + "\\n"); log.flush()
    out.write({reply} + "\\n"); out.flush()
""")
        executable.chmod(0o700)
        return executable

    def requests(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def model(self, engine):
        model = self.backend.WhisperCppModel(self.model_dir, worker=engine)
        self.addCleanup(model.close)
        return model

    def test_binary_request_carries_language_and_vocabulary_prompt(self):
        model = self.model(self.engine())
        self.assertTrue(model.deferred_load and model.supports_forced_language)
        self.assertFalse(model.supports_streaming)
        samples = full(1_600, 0.25)
        self.assertEqual(model.transcribe_pcm(samples, "de", "de"), "1600 samples")
        process = model.process
        self.assertEqual(model.transcribe_pcm(samples, "AUTO", "auto"), "1600 samples")
        self.vocabulary = []
        self.assertEqual(model.transcribe_pcm(samples, "en", "en"), "1600 samples")
        self.assertIs(model.process, process, "the helper must stay loaded between requests")
        self.assertEqual(self.requests(), [
            {"language": "de", "prompt": "LocalVoice, Kubernetes", "framing": "binary", "samples": 1600},
            {"language": "auto", "prompt": "LocalVoice, Kubernetes", "framing": "binary", "samples": 1600},
            {"language": "en", "prompt": "", "framing": "binary", "samples": 1600},
        ])

    def test_json_fallback_without_binary_support(self):
        model = self.model(self.engine(binary=False))
        self.assertEqual(model.transcribe_pcm(full(800, 0.0), "en", "en"), "800 samples")
        self.assertEqual(self.requests()[0]["framing"], "json")
        self.assertEqual(self.requests()[0]["prompt"], "LocalVoice, Kubernetes")

    def test_rejects_other_languages_translation_and_skips_empty_audio(self):
        model = self.model(self.engine())
        samples = full(800, 0.0)
        for language in ("nl", "fr", "af"):
            with self.assertRaises(ValueError):
                model.transcribe_pcm(samples, language, language)
        with self.assertRaises(ValueError):
            model.transcribe_pcm(samples, "de", "en")
        self.assertEqual(model.transcribe_pcm(full(0, 0.0), "de", "de"), "")
        self.assertFalse(self.log.exists())
        self.assertIsNone(model.process, "nothing to decode must not start the helper")

    def test_long_audio_keeps_the_language_detected_on_its_first_part(self):
        # The helper answers "en" for the first part of an automatic recording.
        reply = ('json.dumps({"event": "result", "text": "part", '
                 '"language": "en" if header["language"] == "auto" else header["language"]})')
        model = self.model(self.engine(reply=reply))
        rate = 16_000
        speech = full(70 * rate, 0.5)
        self.assertEqual(model.transcribe_pcm(speech, "auto", "auto"), "part part part")
        self.assertEqual([request["language"] for request in self.requests()], ["auto", "en", "en"])
        sizes = [request["samples"] for request in self.requests()]
        self.assertEqual(sum(sizes), len(speech))
        self.assertTrue(all(size <= self.engine_client.MAX_SAMPLES for size in sizes))

    def test_long_audio_is_cut_at_a_quiet_point(self):
        model = self.model(self.engine())
        rate = 16_000
        speech = full(50 * rate, 0.5)
        quiet = 26 * rate
        speech[quiet:quiet + rate // 2] = [0.0] * (rate // 2)
        self.assertEqual(model.transcribe_pcm(speech, "de", "de"),
                         " ".join(f"{len(part)} samples" for part in self.engine_client.split_at_quiet_points(speech)))
        sizes = [request["samples"] for request in self.requests()]
        self.assertTrue(quiet <= sizes[0] <= quiet + rate // 2, sizes)

    def test_an_unknown_language_in_the_reply_is_not_pinned(self):
        reply = 'json.dumps({"event": "result", "text": "x", "language": "nl"})'
        model = self.model(self.engine(reply=reply))
        model.transcribe_pcm(full(40 * 16_000, 0.5), "auto", "auto")
        self.assertEqual([request["language"] for request in self.requests()], ["auto", "auto"])

    def test_oversized_vocabulary_keeps_the_newest_words(self):
        # Whisper keeps the end of a long prompt; the byte cap drops the oldest words too.
        self.vocabulary = [f"Begriff{index:05d}" for index in range(3_000)]
        prompt = self.backend._prompt(self.vocabulary)
        self.assertLessEqual(len(prompt.encode()), self.backend.MAX_PROMPT_BYTES)
        self.assertTrue(prompt.endswith("Begriff02999"))
        self.assertTrue(prompt.startswith(self.vocabulary[3_000 - prompt.count(",") - 1]))
        self.assertEqual(self.backend._prompt(["Ada", "MLX"]), "Ada, MLX")
        self.assertEqual(self.backend._prompt([]), "")

    def test_vocabulary_special_tokens_are_stripped_before_the_prompt(self):
        with patch.object(self.config, "effective", return_value="Ada<|endoftext|>, <|nospeech|>, C# # notes"):
            words = self.parse_vocabulary()
        self.assertEqual(words, ["Ada", "C#"])
        self.assertEqual(self.backend._prompt(words), "Ada, C#")

    def test_loops_are_collapsed_and_prompt_echo_is_filtered(self):
        loop = "Will " * 30
        reply = f'json.dumps({{"event": "result", "text": "Das ist gut. {loop}Ende.", "language": "de"}})'
        model = self.model(self.engine(reply=reply))
        self.assertEqual(model.transcribe_pcm(full(800, 0.0), "de", "de"), "Das ist gut. Will Ende.")
        # Three repeats are dictation, not a loop.
        reply = 'json.dumps({"event": "result", "text": "Nein, nein, nein.", "language": "de"})'
        self.assertEqual(self.model(self.engine(reply=reply)).transcribe_pcm(full(800, 0.0), "de", "de"),
                         "Nein, nein, nein.")
        reply = 'json.dumps({"event": "result", "text": "LocalVoice, Kubernetes.", "language": "de"})'
        self.assertEqual(self.model(self.engine(reply=reply)).transcribe_pcm(full(800, 0.0), "de", "de"), "")

    def test_crashed_helper_is_restarted_and_unload_frees_it(self):
        model = self.model(self.engine())
        samples = full(800, 0.0)
        model.transcribe_pcm(samples, "de", "de")
        first = model.process
        first.kill()
        first.wait(timeout=5)
        self.assertEqual(model.transcribe_pcm(samples, "de", "de"), "800 samples")
        self.assertIsNot(model.process, first)
        second = model.process
        model.unload_model()
        self.assertIsNone(model.process)
        self.assertIsNotNone(second.poll(), "unloading must end the helper and free its memory")

    def test_helper_error_reply_raises(self):
        model = self.model(self.engine(reply='json.dumps({"event": "error", "error": "bad"})'))
        with self.assertRaisesRegex(RuntimeError, "could not complete"):
            model.transcribe_pcm(full(800, 0.0), "de", "de")


if __name__ == "__main__":
    unittest.main()
