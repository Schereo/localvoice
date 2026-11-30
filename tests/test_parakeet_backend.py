import importlib.util
from pathlib import Path
import sys
import tempfile
import types
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "parakeet_coreml", ROOT / "patches/ctrlspeak-1.8.0/models/parakeet_coreml.py"
)
backend = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(backend)


class Samples(list):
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


class BackendTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)

    def worker(self, content):
        executable = self.root / "decoder"
        executable.write_text(f"#!{sys.executable}\n{content}")
        executable.chmod(0o700)
        return executable

    def test_pipe_round_trip_and_process_cleanup(self):
        worker = self.worker("""
import base64, json, struct, sys
assert sys.argv[1] == 'ultra'
print('{"event":"ready"}', flush=True)
for line in sys.stdin:
    audio = base64.b64decode(json.loads(line)['pcm'])
    assert struct.unpack('<3f', audio) == (0.0, 0.5, -0.5)
    print('{"event":"result","text":" decoded "}', flush=True)
""")
        model = backend.ParakeetCoreMLModel("parakeet-ultra", self.root, worker=worker)
        self.addCleanup(model.close)
        model.load_model()
        process = model.process
        for _ in range(2):
            self.assertEqual(model.transcribe_pcm(Samples([0.0, 0.5, -0.5]), "auto", "auto"),
                             "decoded")
        self.assertIs(model.process, process)
        model.close()
        self.assertIsNotNone(process.poll())

    def test_dead_worker_is_respawned_on_next_request(self):
        worker = self.worker("""
import sys
print('{"event":"ready"}', flush=True)
sys.stdin.readline()
print('{"event":"result","text":"once"}', flush=True)
""")
        model = backend.ParakeetCoreMLModel("parakeet-ultra", self.root, worker=worker)
        self.addCleanup(model.close)
        model.load_model()
        first = model.process
        self.assertEqual(model.transcribe_pcm(Samples([0.1]), "auto", "auto"), "once")
        first.wait(timeout=5)
        self.assertEqual(model.transcribe_pcm(Samples([0.2]), "auto", "auto"), "once")
        self.assertIsNot(model.process, first)

    def test_bad_reply_drops_worker_and_next_request_recovers(self):
        marker = self.root / "spawned"
        worker = self.worker(f"""
import os, sys
first = not os.path.exists({str(marker)!r})
open({str(marker)!r}, 'a').close()
print('{{"event":"ready"}}', flush=True)
for line in sys.stdin:
    print('garbage' if first else '{{"event":"result","text":"ok"}}', flush=True)
""")
        model = backend.ParakeetCoreMLModel("parakeet-ultra", self.root, worker=worker)
        self.addCleanup(model.close)
        model.load_model()
        with self.assertRaises(ValueError):
            model.transcribe_pcm(Samples([0.1]), "auto", "auto")
        self.assertIsNone(model.process)
        self.assertEqual(model.transcribe_pcm(Samples([0.1]), "auto", "auto"), "ok")

    def test_long_audio_is_split_evenly_without_a_tiny_tail(self):
        worker = self.worker("""
import base64, json, sys
print('{"event":"ready"}', flush=True)
for line in sys.stdin:
    n = len(base64.b64decode(json.loads(line)['pcm'])) // 4
    print(json.dumps({'event': 'result', 'text': str(n)}), flush=True)
""")
        original = backend.MAX_SAMPLES
        backend.MAX_SAMPLES = 4
        self.addCleanup(setattr, backend, "MAX_SAMPLES", original)
        model = backend.ParakeetCoreMLModel("parakeet-ultra", self.root, worker=worker)
        self.addCleanup(model.close)
        model.load_model()
        self.assertEqual(model.transcribe_pcm(Samples([0.0] * 9), "auto", "auto"), "3 3 3")
        self.assertEqual(model.transcribe_pcm(Samples([]), "auto", "auto"), "")

    def test_closed_backend_does_not_respawn(self):
        worker = self.worker('print(\'{"event":"ready"}\', flush=True)\nimport sys; sys.stdin.read()')
        model = backend.ParakeetCoreMLModel("parakeet-ultra", self.root, worker=worker)
        model.load_model()
        model.close()
        with self.assertRaisesRegex(RuntimeError, "closed"):
            model.transcribe_pcm(Samples([0.1]), "auto", "auto")
        self.assertIsNone(model.process)

    def test_initialization_failure_reaps_child(self):
        worker = self.worker('print(\'{"event":"error"}\', flush=True)')
        model = backend.ParakeetCoreMLModel("parakeet-ultra", self.root, worker=worker)
        with self.assertRaisesRegex(RuntimeError, "could not load"):
            model.load_model()
        self.assertIsNone(model.process)

    def test_nemotron_unified_binds_language_to_worker_and_restarts_on_change(self):
        log = self.root / "spawns"
        worker = self.worker(f"""
import base64, json, sys
assert sys.argv[1] == 'nemotron-unified' and len(sys.argv) == 4
language = sys.argv[3]
open({str(log)!r}, 'a').write(language + '\\n')
print('{{"event":"ready"}}', flush=True)
for line in sys.stdin:
    assert json.loads(line)['pcm']
    print(json.dumps({{'event': 'result', 'text': language}}), flush=True)
""")
        # The worker starts in the service's configured language.
        fake_state = types.SimpleNamespace(source_lang="auto")
        modules = patch.dict(sys.modules, {"state": fake_state})
        modules.start()
        self.addCleanup(modules.stop)
        model = backend.NemotronUnifiedCoreMLModel(backend.NEMOTRON_UNIFIED, self.root, worker=worker)
        self.addCleanup(model.close)
        model.load_model()
        self.assertEqual(model.transcribe_pcm(Samples([0.1]), "auto", "auto"), "auto")
        first = model.process
        self.assertEqual(model.transcribe_pcm(Samples([0.1]), "auto", "auto"), "auto")
        self.assertIs(model.process, first)
        self.assertEqual(model.transcribe_pcm(Samples([0.1]), "de", "de"), "de")
        self.assertIsNot(model.process, first)
        self.assertEqual(log.read_text().split(), ["auto", "de"])
        with self.assertRaisesRegex(ValueError, "language"):
            model.transcribe_pcm(Samples([0.1]), "fr", "fr")
        with self.assertRaisesRegex(ValueError, "Translation"):
            model.transcribe_pcm(Samples([0.1]), "de", "en")

    def test_binary_pcm_frames(self):
        parakeet_worker = self.worker("""
import json, struct, sys
print('{"event":"ready","binary":true}', flush=True)
buf = sys.stdin.buffer
while True:
    hdr = buf.read(5)
    if not hdr:
        break
    tag, length = struct.unpack('<BI', hdr)
    assert tag == 1
    pcm = buf.read(length)
    vals = struct.unpack(f'<{length // 4}f', pcm)
    print(json.dumps({'event': 'result', 'text': f'{vals[0]:.1f},{vals[-1]:.1f}'}), flush=True)
""")
        model = backend.ParakeetCoreMLModel("parakeet-ultra", self.root, worker=parakeet_worker)
        self.addCleanup(model.close)
        model.load_model()
        self.assertTrue(model._binary)
        self.assertEqual(model.transcribe_pcm(Samples([0.5, -0.5]), "auto", "auto"), "0.5,-0.5")
