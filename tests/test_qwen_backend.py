import importlib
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


class QwenBackendTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.model_dir = self.root / "qwen3-asr-1.7b"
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
        self.backend = importlib.import_module("models.qwen3_asr_mlx")
        self.engine_client = importlib.import_module("models.parakeet_coreml")
        self.config = importlib.import_module("utils.localvoice_config")
        self.vocabulary = ["LocalVoice", "Qwen"]
        vocabulary = patch.object(self.config, "vocabulary", side_effect=lambda: list(self.vocabulary))
        vocabulary.start()
        self.addCleanup(vocabulary.stop)

    def engine(self, reply="""json.dumps({"event": "result", "text": " " + str(len(samples)) + " samples "})""",
               binary=True):
        """A stand-in for localvoice-engine that logs each request and answers with `reply`."""
        executable = self.root / "localvoice-engine"
        executable.write_text(f"""#!{sys.executable}
import base64, json, struct, sys
assert sys.argv[1:] == ['qwen', {str(self.model_dir)!r}], sys.argv
out = sys.stdout
out.write(json.dumps({{"event": "ready", "binary": {binary!r}}}) + "\\n"); out.flush()
data = sys.stdin.buffer
log = open({str(self.log)!r}, "a")
while True:
    tag = data.read(1)
    if not tag:
        break
    if tag == b"\\x03":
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
    header["first"] = samples[0]
    log.write(json.dumps(header) + "\\n"); log.flush()
    out.write({reply} + "\\n"); out.flush()
""")
        executable.chmod(0o700)
        return executable

    def requests(self):
        import json
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def model(self, engine):
        model = self.backend.Qwen3ASRMLXModel(self.model_dir, worker=engine)
        self.addCleanup(model.close)
        return model

    def test_binary_request_carries_language_and_vocabulary_context(self):
        model = self.model(self.engine())
        self.assertTrue(model.deferred_load and model.supports_forced_language)
        samples = full(1_600, 0.25)
        self.assertEqual(model.transcribe_pcm(samples, "de", "de"), "1600 samples")
        process = model.process
        self.assertEqual(model.transcribe_pcm(samples, "AUTO", "auto"), "1600 samples")
        self.vocabulary = []
        self.assertEqual(model.transcribe_pcm(samples, "en", "en"), "1600 samples")
        self.assertIs(model.process, process, "the helper must stay loaded between requests")
        self.assertEqual(self.requests(), [
            {"language": "de", "context": "LocalVoice, Qwen", "framing": "binary", "samples": 1600, "first": 0.25},
            {"language": "auto", "context": "LocalVoice, Qwen", "framing": "binary", "samples": 1600, "first": 0.25},
            {"language": "en", "context": "", "framing": "binary", "samples": 1600, "first": 0.25},
        ])

    def test_json_fallback_without_binary_support(self):
        model = self.model(self.engine(binary=False))
        self.assertEqual(model.transcribe_pcm(full(800, 0.0), "en", "en"), "800 samples")
        self.assertEqual(self.requests()[0]["framing"], "json")
        self.assertEqual(self.requests()[0]["context"], "LocalVoice, Qwen")

    def test_rejects_other_languages_translation_and_skips_silence(self):
        model = self.model(self.engine())
        samples = full(800, 0.0)
        with self.assertRaises(ValueError):
            model.transcribe_pcm(samples, "fr", "fr")
        with self.assertRaises(ValueError):
            model.transcribe_pcm(samples, "de", "en")
        self.assertEqual(model.transcribe_pcm(full(0, 0.0), "de", "de"), "")
        self.assertFalse(self.log.exists())
        self.assertIsNone(model.process, "nothing to decode must not start the helper")

    def test_prompt_echo_is_filtered_in_python(self):
        model = self.model(self.engine(reply='json.dumps({"event": "result", "text": "LocalVoice, Qwen."})'))
        self.assertEqual(model.transcribe_pcm(full(800, 0.0), "de", "de"), "")
        self.vocabulary = ["Qwen"]
        model = self.model(self.engine(reply='json.dumps({"event": "result", "text": "Qwen Qwen Qwen ist da"})'))
        self.assertEqual(model.transcribe_pcm(full(800, 0.0), "de", "de"), "Qwen ist da")

    def test_long_audio_is_cut_at_a_quiet_point_into_requests_that_fit(self):
        model = self.model(self.engine())
        rate = 16_000
        speech = full(50 * rate, 0.5)
        quiet = 26 * rate
        speech[quiet:quiet + rate // 2] = [0.0] * (rate // 2)
        self.assertEqual(model.transcribe_pcm(speech, "de", "de"),
                         " ".join(f"{len(part)} samples" for part in self.engine_client.split_at_quiet_points(speech)))
        sizes = [request["samples"] for request in self.requests()]
        self.assertEqual(sum(sizes), len(speech))
        self.assertTrue(all(size <= self.engine_client.MAX_SAMPLES for size in sizes))
        self.assertTrue(quiet <= sizes[0] <= quiet + rate // 2, sizes)
        # Without a quiet point the parts stay about equal and still fit.
        parts = self.engine_client.split_at_quiet_points(full(int(89.9 * rate), 1.0))
        self.assertEqual(len(parts), 3)
        self.assertTrue(all(len(part) <= self.engine_client.MAX_SAMPLES for part in parts))
        self.assertEqual(sum(len(part) for part in parts), int(89.9 * rate))

    def test_vocabulary_context_is_cut_at_a_word_to_fit_the_helper(self):
        self.vocabulary = [f"Begriff{index:05d}" for index in range(3_000)]
        context = self.backend._context(self.vocabulary)
        self.assertLessEqual(len(context.encode()), self.backend.MAX_CONTEXT_BYTES)
        self.assertTrue(context.endswith(self.vocabulary[context.count(",")]))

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

    def test_missing_helper_is_reported(self):
        model = self.model(self.root / "missing-engine")
        with self.assertRaisesRegex(RuntimeError, "engine helper is unavailable"):
            model.load_model()


if __name__ == "__main__":
    unittest.main()
