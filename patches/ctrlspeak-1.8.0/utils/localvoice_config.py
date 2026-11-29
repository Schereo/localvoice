"""
LocalVoice's user settings, as the service sees them.

The LocalVoice app owns every setting. It keeps them in macOS user defaults
(domain com.localvoice.app), passes them to the service at start in
LOCALVOICE_SETTINGS (a JSON object of string values), and sends each change
over the command channel as "set <key> <value>" (see app_control.py). The
service never reads or writes a file of its own.

Run without the app, the service starts from the defaults below plus whatever
LOCALVOICE_SETTINGS holds.
"""

import json
import logging
import os
import re
import threading

logger = logging.getLogger("ctrlspeak.localvoice_config")

DEFAULTS = {
    "hotkey": "ctrl,3",
    "language": "de",
    "mic-standby": "off",
    "microphone": "built-in",
    "menubar": "on",
    "pause-media": "off",
    "vocabulary": "",
    "live-preview": "off",
    "sounds": "on",
    "idle-unload": "off",
}

VALID_LANGUAGES = {"de", "en", "auto"}
VALID_HOTKEY_MODIFIERS = {"ctrl", "cmd", "alt", "shift"}
_TRUTHY = {"on", "true", "1", "yes"}
_FALSY = {"off", "false", "0", "no"}

_lock = threading.Lock()


def _from_environment():
    """The settings the app passed at start, as a {key: value} dict."""
    raw = os.environ.get("LOCALVOICE_SETTINGS")
    if not raw:
        return {}
    try:
        parsed = json.loads(raw)
    except ValueError:
        logger.warning("Ignoring LOCALVOICE_SETTINGS: it is not valid JSON.")
        return {}
    if not isinstance(parsed, dict):
        logger.warning("Ignoring LOCALVOICE_SETTINGS: it is not a JSON object.")
        return {}
    return {str(key).strip().lower(): str(value).strip()
            for key, value in parsed.items() if str(value).strip()}


_values = _from_environment()


def load():
    """A copy of the current settings as a raw {key: value} dict."""
    with _lock:
        return dict(_values)


def update(key, value):
    """Apply one setting sent by the app. An empty value restores the default."""
    key = str(key).strip().lower()
    value = str(value).strip()
    if not key:
        return
    with _lock:
        if value:
            _values[key] = value
        else:
            _values.pop(key, None)


def effective(key):
    """Raw value for a key: the app's setting, else the default."""
    return load().get(key) or DEFAULTS.get(key)


def as_bool(key):
    return str(effective(key)).strip().lower() in _TRUTHY


def sounds():
    """Whether recordings start and stop with a sound (default on).

    Only an explicit off value silences them; a typo keeps the default.
    """
    return str(effective("sounds")).strip().lower() not in _FALSY


def idle_unload_minutes():
    """Minutes of inactivity before unloading the speech model (0 = never)."""
    raw = str(effective("idle-unload") or "off").strip().lower()
    if raw in {"", "off", "false", "0", "no", "never"}:
        return 0
    try:
        minutes = int(raw)
    except ValueError:
        return 0
    return max(0, min(minutes, 1440))


def language():
    """The configured transcription language, validated."""
    value = str(effective("language")).strip().lower()
    return value if value in VALID_LANGUAGES else DEFAULTS["language"]


# Managed models that take a language; Parakeet detects it by itself.
LANGUAGE_MODELS = frozenset({
    "whisper-turbo-fp16", "whisper-turbo-q4", "nemotron-unified-0.6b", "qwen3-asr-1.7b",
})


def model_language(model_id):
    """Read a managed model's preference; Parakeet does not accept a hint."""
    if model_id in LANGUAGE_MODELS:
        value = str(effective(f"language.{model_id}") or "").lower()
        if value in VALID_LANGUAGES:
            return value
    return "auto"


def parse_hotkey(raw):
    """Parse '<modifier>,<taps>' into (modifier, taps), or None if invalid."""
    if not raw:
        return None
    modifier, _, taps_text = str(raw).strip().lower().partition(",")
    try:
        taps = int(taps_text)
    except ValueError:
        return None
    if modifier in VALID_HOTKEY_MODIFIERS and 2 <= taps <= 4:
        return modifier, taps
    return None


def hotkey():
    """The configured (modifier, taps) activation gesture, validated.

    "dictate" is the app's key since 1.5 and wins when it holds a tap gesture.
    A key combination there is the app's business (Carbon hotkeys); this
    listener then keeps the "hotkey" gesture, which Settings leaves alone.
    """
    return (parse_hotkey(load().get("dictate")) or parse_hotkey(effective("hotkey"))
            or parse_hotkey(DEFAULTS["hotkey"]))


# A Whisper special-token string in the vocabulary ("<|endoftext|>" and
# friends) would make the tokenizer refuse the whole prompt — every recording
# would fail with nothing pointing at the vocabulary setting.
_SPECIAL_TOKEN_RE = re.compile(r"<\|[^<>|]*\|>")


def vocabulary():
    """User-taught words the transcriber should spell correctly, as a list.

    Parsed the way people actually write such lists: an inline " # ..."
    annotation is dropped (a space before the # keeps words like "C#" safe),
    fullwidth and ideographic commas separate entries like ASCII ones, and
    Whisper special-token strings are stripped rather than crashing every
    transcription.
    """
    raw = str(effective("vocabulary") or "")
    raw = re.split(r"\s+#", raw, maxsplit=1)[0]

    words = []
    for entry in re.split(r"[,，、]", raw):
        entry = entry.strip()
        if not entry:
            continue
        cleaned = _SPECIAL_TOKEN_RE.sub("", entry).strip()
        if cleaned != entry:
            logger.warning("Removed a Whisper special token from the vocabulary.")
        if cleaned:
            words.append(cleaned)
    return words
