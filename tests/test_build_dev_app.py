"""Offline tests for the portable app build's updater pieces; nothing is built."""

import base64
import importlib.util
import tempfile
import unittest
from pathlib import Path


SPEC = importlib.util.spec_from_file_location(
    "build_dev_app", Path(__file__).resolve().parents[1] / "scripts/build-dev-app.py"
)
build = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(build)


def framework(root):
    """Sparkle.framework as its release ships it: versioned, with top-level links."""
    source = root / "sparkle"
    version = source / "Sparkle.framework/Versions/B"
    for folder in ("Resources", "XPCServices/Installer.xpc", "Headers", "PrivateHeaders", "Modules",
                   "Updater.app/Contents/MacOS"):
        (version / folder).mkdir(parents=True)
    (version / "Sparkle").write_bytes(b"binary")
    (version / "Autoupdate").write_bytes(b"binary")
    (version / "Resources/Info.plist").write_bytes(b"plist")
    (version / "Headers/Sparkle.h").write_text("header")
    (source / "Sparkle.framework/Versions/Current").symlink_to("B")
    for name in ("Sparkle", "Autoupdate", "Updater.app", "Resources", "XPCServices", "Headers",
                 "PrivateHeaders", "Modules"):
        (source / "Sparkle.framework" / name).symlink_to(f"Versions/Current/{name}")
    return source


class SparkleEmbeddingTests(unittest.TestCase):
    def test_embeds_the_runtime_parts_only(self):
        root = Path(tempfile.mkdtemp())
        embedded = build.embed_sparkle(framework(root), root / "App.app/Contents/Frameworks")
        names = sorted(path.name for path in embedded.iterdir())
        self.assertEqual(names, ["Autoupdate", "Resources", "Sparkle", "Updater.app", "Versions"])
        self.assertEqual(sorted(path.name for path in (embedded / "Versions/B").iterdir()),
                         ["Autoupdate", "Resources", "Sparkle", "Updater.app"])
        self.assertTrue((embedded / "Versions/Current").is_symlink())
        self.assertTrue((embedded / "Sparkle").is_symlink())


class DevOverrideTests(unittest.TestCase):
    def test_only_non_release_identities_get_the_dev_build_flag(self):
        self.assertNotIn("LOCALVOICE_DEV_BUILD", build.swift_flags("com.localvoice.app"))
        self.assertIn("LOCALVOICE_DEV_BUILD", build.swift_flags("com.localvoice.dev"))
        self.assertIn("OVERLAY_EMBEDDED", build.swift_flags("com.localvoice.app"))

    def test_release_identity_matches_the_workflow(self):
        workflow = (Path(__file__).resolve().parents[1] / ".github/workflows/build.yml").read_text()
        self.assertIn(f"bundle_id={build.RELEASE_IDENTIFIER}", workflow)

    def test_finds_overrides_in_an_executable(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "LocalVoice"
            binary.write_bytes(b"\0LOCALVOICE_DATA_DIR\0other\0")
            self.assertEqual(build.dev_overrides(binary), ["LOCALVOICE_DATA_DIR"])
            binary.write_bytes(b"nothing")
            self.assertEqual(build.dev_overrides(binary), [])


def engine_dist(root, span=True):
    """build-engine.sh's dist/ folder, with or without the Span runtime."""
    dist = root / "dist"
    (dist / "licenses").mkdir(parents=True)
    (dist / "licenses/mlx-LICENSE").write_text("MIT")
    for name in ("localvoice-engine", "mlx.metallib", "FluidAudio-LICENSE"):
        (dist / name).write_bytes(b"x")
    if span:
        (dist / build.staging.SPAN_RUNTIME).write_bytes(b"dylib")
    helpers, legal = root / "Helpers", root / "Legal"
    helpers.mkdir()
    legal.mkdir()
    return dist / "localvoice-engine", helpers, legal


SPAN_LINK = "\t@rpath/libswiftCompatibilitySpan.dylib (compatibility version 0.0.0, current version 0.0.0)\n"
SYSTEM_LINK = "\t/usr/lib/libc++.1.dylib (compatibility version 1.0.0, current version 2000.0.0)\n"


class EngineEmbeddingTests(unittest.TestCase):
    def test_a_helper_that_loads_the_span_runtime_is_not_packaged_without_it(self):
        with tempfile.TemporaryDirectory() as tmp:
            engine, helpers, legal = engine_dist(Path(tmp), span=False)
            with self.assertRaisesRegex(ValueError, "libswiftCompatibilitySpan.dylib"):
                build.embed_engine(engine, helpers, legal, links=SYSTEM_LINK + SPAN_LINK)
            self.assertEqual(list(helpers.iterdir()), [], "nothing is staged from an incomplete dist")
            # A helper that does not load it needs none.
            build.embed_engine(engine, helpers, legal, links=SYSTEM_LINK)
            self.assertEqual(sorted(path.name for path in helpers.iterdir()), ["localvoice-engine", "mlx.metallib"])

    def test_the_span_runtime_goes_beside_the_helper(self):
        with tempfile.TemporaryDirectory() as tmp:
            engine, helpers, legal = engine_dist(Path(tmp))
            build.embed_engine(engine, helpers, legal, links=SYSTEM_LINK + SPAN_LINK)
            self.assertEqual(sorted(path.name for path in helpers.iterdir()),
                             ["libswiftCompatibilitySpan.dylib", "localvoice-engine", "mlx.metallib"])
            self.assertTrue((legal / "mlx-LICENSE").is_file())

    def test_what_keeps_a_bundled_executable_from_starting_on_macos_15(self):
        span = "@rpath/libswiftCompatibilitySpan.dylib"
        beside = {"localvoice-engine", "libswiftCompatibilitySpan.dylib"}
        ok = ("15.0", ["/usr/lib/libc++.1.dylib", "/System/Library/Frameworks/Metal.framework/Versions/A/Metal", span],
              ["/usr/lib/swift", "@loader_path"], "EXECUTE")
        self.assertEqual(build.native_problems("localvoice-engine", ok, beside), [])
        # Built for a newer system than the app promises.
        self.assertIn("needs macOS 26.0", build.native_problems("localvoice-engine", ("26.0", [], [], "EXECUTE"), beside)[0])
        self.assertEqual(build.native_problems("x", ("14.4", [], [], "EXECUTE"), beside), [])
        # The library is referenced but was not bundled, or the helper would not look beside itself.
        self.assertIn("not bundled beside it", build.native_problems("localvoice-engine", ok, {"localvoice-engine"})[0])
        no_rpath = (ok[0], ok[1], ["/usr/lib/swift"], ok[3])
        self.assertIn("not bundled beside it", build.native_problems("localvoice-engine", no_rpath, beside)[0])
        # A toolchain or Homebrew path that only exists on the build machine.
        stray = ("15.0", ["/opt/homebrew/lib/libomp.dylib"], [], "EXECUTE")
        self.assertIn("neither bundled nor part of macOS", build.native_problems("localvoice-engine", stray, beside)[0])
        # The app executable finds Sparkle through its own rpath.
        app = ("15.0", ["@rpath/Sparkle.framework/Versions/B/Sparkle"], ["@executable_path/../Frameworks"], "EXECUTE")
        self.assertEqual(build.native_problems("LocalVoice", app, set()), [])

    def test_the_helper_must_reach_its_own_usage_error(self):
        usage = b'{"event":"error","error":"Parakeet startup failed: Usage: localvoice-engine <v3|...>"}\n'
        self.assertTrue(build.helper_started(1, usage))
        # dyld could not load a library: no output, killed by a signal.
        self.assertFalse(build.helper_started(-6, b""))
        self.assertFalse(build.helper_started(1, b"dyld[1]: Library not loaded\n"))
        self.assertFalse(build.helper_started(0, usage))
        self.assertFalse(build.helper_started(1, b'{"event":"ready"}\n'))


class LicenseTests(unittest.TestCase):
    def test_the_silero_license_ships_with_the_weights_on_the_release_path(self):
        """build.yml builds releases with this script; build-app.py already bundles the license."""
        source = (Path(__file__).resolve().parents[1] / "scripts/build-dev-app.py").read_text()
        self.assertIn('legal / "Silero-VAD-LICENSE"', source)
        self.assertEqual(len(build.VAD_LICENSE_SHA256), 64)
        self.assertIn("v6.2.1", build.VAD_SOURCE)

    def test_a_changed_download_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "source"
            source.write_bytes(b"not the pinned file")
            with self.assertRaisesRegex(ValueError, "Pinned asset verification failed"):
                build.fetch_checked(source.as_uri(), Path(tmp) / "Silero-VAD-LICENSE", build.VAD_LICENSE_SHA256, 16_384)
            self.assertFalse((Path(tmp) / "Silero-VAD-LICENSE").exists())


class WorkflowTests(unittest.TestCase):
    workflow = (Path(__file__).resolve().parents[1] / ".github/workflows/build.yml").read_text()

    def test_the_checks_run_with_the_real_vad_weights(self):
        """A fresh runner has no weights; without them the vector test would be skipped."""
        fetch = self.workflow.index("scripts/build-dev-app.py --fetch-vad")
        checks = self.workflow.index("run: ./scripts/check.sh")
        self.assertLess(fetch, checks)
        self.assertIn('LOCALVOICE_REQUIRE_VAD: "1"', self.workflow)

    def test_the_app_is_started_on_macos_15_before_it_is_signed(self):
        self.assertIn("runs-on: macos-15", self.workflow)
        self.assertIn("needs: [build, launch-check]", self.workflow)


class UpdateKeyTests(unittest.TestCase):
    def test_no_feed_no_updater(self):
        self.assertEqual(build.update_keys(None), {})

    def test_feed_turns_on_the_updater(self):
        keys = build.update_keys("https://github.com/Schereo/localvoice/releases/latest/download/appcast.xml")
        self.assertEqual(keys["SUPublicEDKey"], build.SPARKLE_PUBLIC_KEY)
        self.assertFalse(keys["SUEnableSystemProfiling"])
        # On by default: Sparkle checks daily without asking first.
        self.assertIs(keys["SUEnableAutomaticChecks"], True)

    def test_public_key_is_an_ed25519_key(self):
        self.assertEqual(len(base64.b64decode(build.SPARKLE_PUBLIC_KEY, validate=True)), 32)


if __name__ == "__main__":
    unittest.main()
