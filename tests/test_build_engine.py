import re
import subprocess
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = (ROOT / "scripts/build-engine.sh").read_text()

OTOOL = """\
Load command 12
          cmd LC_LOAD_DYLIB
      cmdsize 56
         name /usr/lib/libc++.1.dylib (offset 24)
Load command 30
          cmd LC_RPATH
      cmdsize 80
         path /Applications/Xcode 26.4.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift-6.2/macosx (offset 12)
Load command 31
          cmd LC_RPATH
      cmdsize 32
         path @loader_path (offset 12)
Load command 32
          cmd LC_RPATH
      cmdsize 40
         path /usr/lib/swift (offset 12)
Load command 33
          cmd LC_SEGMENT_64
      cmdsize 72
      segname path /not/an/rpath (offset 12)
"""


class BuildEngineTests(unittest.TestCase):
    def test_rpaths_keep_spaces(self):
        """An Xcode in a folder with a space: the whole LC_RPATH value, not its first word."""
        program = re.search(r"RPATH_AWK='(.*?)'\n", SCRIPT, re.DOTALL)
        self.assertIsNotNone(program)
        output = subprocess.run(["awk", program[1]], input=OTOOL, capture_output=True, text=True, check=True).stdout
        self.assertEqual(output.splitlines(), [
            "/Applications/Xcode 26.4.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift-6.2/macosx",
            "@loader_path",
            "/usr/lib/swift",
        ])
        self.assertIn('while IFS= read -r rpath; do', SCRIPT)

    def test_stamp_covers_the_build_options(self):
        """Changing an option, a patch or the toolchain rebuilds the archives and relinks the helper."""
        stamp = re.search(r'WHISPER_STAMP="\$\(\{(.*?)\} \|', SCRIPT, re.DOTALL)
        self.assertIsNotNone(stamp)
        for part in ("$WHISPER_CPP_COMMIT", "${WHISPER_PATCHES[@]}", "${WHISPER_OPTIONS[@]}", "clang --version",
                     "cmake --version"):
            self.assertIn(part, stamp[1])
        options = re.search(r"WHISPER_OPTIONS=\((.*?)\)\n", SCRIPT, re.DOTALL)[1]
        configure = re.search(r"cmake -S .*?>&2", SCRIPT, re.DOTALL)[0]
        self.assertIn('"${WHISPER_OPTIONS[@]}"', configure)
        # Nothing that changes the archives is passed outside the stamped options.
        self.assertEqual(re.findall(r"-D(\w+)", configure), ["CMAKE_INSTALL_PREFIX"])
        self.assertIn("-DGGML_METAL_USE_BF16=ON", options)
        self.assertIn("-name localvoice-engine -delete", SCRIPT)

    def test_every_patch_is_applied(self):
        listed = re.search(r"WHISPER_PATCHES=\((.*?)\)", SCRIPT)[1].split()
        present = sorted(path.name for path in (ROOT / "providers/engine/patches").glob("*.patch"))
        self.assertEqual(sorted(listed), present)


if __name__ == "__main__":
    unittest.main()
