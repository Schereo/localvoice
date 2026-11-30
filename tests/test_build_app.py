"""Offline tests for the LocalVoice app verifier; no app is launched."""

import importlib.util
import json
import os
import plistlib
import shutil
import sys
import tempfile
import unittest
from pathlib import Path


SPEC = importlib.util.spec_from_file_location(
    "build_app", Path(__file__).resolve().parents[1] / "scripts/build-app.py"
)
build = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(build)


def write(path, value="synthetic fixture"):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(value)


class SourceListTests(unittest.TestCase):
    def test_app_sources_exist_and_hold_the_pipeline(self):
        sources = build.app_sources()
        self.assertTrue(all(path.is_file() for path in sources))
        names = {path.name for path in sources}
        self.assertIn("ctrlspeak-launcher.swift", names)
        self.assertIn("localvoice-dictation.swift", names)
        self.assertNotIn("ctrlspeak-mic.swift", names, "the microphone helper is its own executable")


@unittest.skipUnless(sys.platform == "darwin" and os.uname().machine == "arm64",
                     "requires Apple Silicon and Xcode CLT")
class NativeTests(unittest.TestCase):
    def fixture(self, path, minimum="15.0"):
        """A stage with stand-in executables that verify() accepts."""
        app = path / "Fixture.app"
        resources = app / build.RESOURCES
        source = path / "fixture.c"
        write(source, "int main(void) { return 0; }\n")
        executable = path / "fixture"
        build.run("xcrun", "clang", "-target", f"arm64-apple-macosx{minimum}", str(source), "-o", str(executable))
        for entry in build.ENTRYPOINTS:
            (app / entry).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(executable, app / entry)
        for name in (*build.SOUNDS, "LocalVoice.icns", *(f"Legal/{item}" for item in build.LEGAL),
                     *(f"Legal/{item}" for item in build.ENGINE_NOTICES)):
            write(resources / name)
        write(resources / "launch.conf", build.LAUNCH_CONFIG)
        metallib = app / build.MLX_METALLIB
        metallib.write_bytes(b"MTLB kernels")
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "LSMinimumSystemVersion": minimum,
            "CFBundleIdentifier": build.SERVICE_ID,
            "CFBundleExecutable": "LocalVoice",
            "CFBundleVersion": "1.0.0",
            "CFBundleShortVersionString": "1.0.0",
        }))
        records = build.inventory(app)
        manifest = {
            "schema": 2, "architecture": "arm64",
            "status": "staged-unverified-for-distribution", "min_macos": minimum,
            "localvoice_version": "1.0.0", "silero_vad": None,
            "mlx_metallib": build.sha256(metallib),
            "native_arm64_min_macos": build.verify_native(app, records, minimum),
            "files": records,
        }
        write(app / build.MANIFEST, json.dumps(manifest))
        return app, manifest, source

    def test_dyld_paths_must_resolve_inside_bundle(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory).resolve()
            app, _, _ = self.fixture(path)
            library = path / "library.c"
            caller = path / "caller.c"
            write(library, "int fixture(void) { return 0; }\n")
            write(caller, "int fixture(void);\nint main(void) { return fixture(); }\n")
            dylib = app / "Contents/Helpers/libfixture.dylib"
            flags = ("-target", "arm64-apple-macosx15.0")
            build.run("xcrun", "clang", *flags, "-dynamiclib", str(library),
                      "-install_name", "@rpath/libfixture.dylib", "-o", str(dylib))
            build.run("xcrun", "clang", *flags, str(caller), str(dylib),
                      "-Wl,-rpath,@loader_path", "-o", str(app / build.ENGINE_HELPER))
            build.verify_native(app, build.inventory(app), "15.0")
            dylib.unlink()
            with self.assertRaisesRegex(ValueError, "Unresolved dyld dependency"):
                build.verify_native(app, build.inventory(app), "15.0")

    def test_relocated_app_and_real_deployment_gate(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory).resolve()
            app, manifest, source = self.fixture(path)
            target = path / "With spaces" / "Moved.app"
            target.parent.mkdir()
            app.rename(target)
            self.assertEqual(manifest, build.verify(target))

            metallib = target / build.MLX_METALLIB
            metallib.write_bytes(b"MTLB other kernels")
            write(target / build.MANIFEST, json.dumps(dict(manifest, files=build.inventory(target))))
            with self.assertRaisesRegex(ValueError, "mlx.metallib"):
                build.verify(target)
            metallib.write_bytes(b"MTLB kernels")
            write(target / build.MANIFEST, json.dumps(manifest))

            build.run("xcrun", "clang", "-target", "arm64-apple-macosx15.1",
                      str(source), "-o", str(target / build.ENTRYPOINTS[1]))
            with self.assertRaisesRegex(ValueError, "files, modes or hashes"):
                build.verify(target)
            with self.assertRaisesRegex(ValueError, "above declared macOS 15.0"):
                build.verify_native(target, build.inventory(target), "15.0")

    def test_python_in_the_bundle_is_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory).resolve()
            app, manifest, _ = self.fixture(path)
            write(app / build.RESOURCES / "service.py")
            write(app / build.MANIFEST, json.dumps(dict(manifest, files=build.inventory(app))))
            with self.assertRaisesRegex(ValueError, "must not contain Python"):
                build.verify(app)


if __name__ == "__main__":
    unittest.main()
