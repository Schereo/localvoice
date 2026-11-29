import importlib.util
import json
import os
from pathlib import Path
import unittest
from unittest.mock import patch


PATCH = Path(__file__).resolve().parents[1] / "patches" / "ctrlspeak-1.8.0"


def load_config(settings=None):
    """A fresh copy of the settings module, started from LOCALVOICE_SETTINGS."""
    environment = {} if settings is None else {"LOCALVOICE_SETTINGS": settings}
    with patch.dict(os.environ, environment, clear=False):
        if settings is None:
            os.environ.pop("LOCALVOICE_SETTINGS", None)
        spec = importlib.util.spec_from_file_location(
            "localvoice_config_under_test", PATCH / "utils" / "localvoice_config.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
    return module


class SettingsSourceTests(unittest.TestCase):
    """The app passes the settings at start and sends each change; no file."""

    def test_starts_from_the_environment(self):
        config = load_config(json.dumps({"vocabulary": "Ada, MLX", "Sounds": " off "}))
        self.assertEqual(config.vocabulary(), ["Ada", "MLX"])
        self.assertFalse(config.sounds())

    def test_defaults_without_settings(self):
        config = load_config()
        self.assertEqual(config.effective("microphone"), "built-in")
        self.assertEqual(config.load(), {})

    def test_invalid_environment_falls_back_to_defaults(self):
        for raw in ["not json", "[1, 2]"]:
            with self.subTest(raw=raw):
                self.assertEqual(load_config(raw).load(), {})

    def test_update_sets_and_an_empty_value_restores_the_default(self):
        config = load_config(json.dumps({"microphone": "Shure MV7"}))
        config.update("Microphone", "  Yeti Nano ")
        self.assertEqual(config.effective("microphone"), "Yeti Nano")
        config.update("microphone", "")
        self.assertEqual(config.effective("microphone"), "built-in")


class HotkeyConfigTests(unittest.TestCase):
    """The service's own listener (standalone fallback) follows the app's keys."""

    def config(self, **settings):
        return load_config(json.dumps(settings))

    def test_dictate_tap_gesture_wins_over_hotkey(self):
        self.assertEqual(self.config(hotkey="cmd,2", dictate="alt,3").hotkey(), ("alt", 3))

    def test_key_combination_leaves_the_listener_on_hotkey(self):
        self.assertEqual(self.config(hotkey="cmd,2", dictate="alt+space").hotkey(), ("cmd", 2))

    def test_default_without_either(self):
        self.assertEqual(self.config().hotkey(), ("ctrl", 3))


if __name__ == "__main__":
    unittest.main()
