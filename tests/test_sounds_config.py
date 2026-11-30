import importlib.util
import json
import os
from pathlib import Path
import unittest
from unittest.mock import patch


PATCH = Path(__file__).resolve().parents[1] / "patches" / "ctrlspeak-1.8.0"


class SoundsConfigTests(unittest.TestCase):
    def setUp(self):
        with patch.dict(os.environ, {"LOCALVOICE_SETTINGS": "{}"}):
            spec = importlib.util.spec_from_file_location(
                "localvoice_config_under_test", PATCH / "utils" / "localvoice_config.py")
            self.config = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(self.config)

    def test_sounds_are_on_unless_switched_off(self):
        for value, expected in [("", True), ("on", True), ("OFF", False), ("no", False), ("onn", True)]:
            with self.subTest(value=value):
                self.config.update("sounds", value)
                self.assertEqual(self.config.sounds(), expected)


if __name__ == "__main__":
    unittest.main()
