"""Measure a verified local Whisper model through the engine helper, without LocalVoice or its mic."""

import argparse
import json
import os
from pathlib import Path
import re
import statistics
import sys
import time
import wave


def words(text):
    return re.findall(r"\w+", text.casefold())


def word_errors(reference, actual):
    row = list(range(len(actual) + 1))
    for index, expected in enumerate(reference, start=1):
        previous = row
        row = [index]
        for column, result in enumerate(actual, start=1):
            row.append(min(
                previous[column] + 1,
                row[column - 1] + 1,
                previous[column - 1] + (expected != result),
            ))
    return row[-1]


def read_wav(path, np):
    with wave.open(str(path), "rb") as speech:
        if (speech.getframerate(), speech.getnchannels(), speech.getsampwidth()) != (16000, 1, 2):
            raise ValueError(f"{path.name}: expected a 16 kHz mono PCM16 WAV")
        pcm = np.frombuffer(speech.readframes(speech.getnframes()), dtype="<i2")
    return pcm.astype(np.float32) / 32768


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", choices=["whisper-turbo", "whisper-turbo-q5"])
    parser.add_argument("--engine", type=Path, required=True, help="localvoice-engine from build-engine.sh")
    parser.add_argument("--model-dir", type=Path, required=True,
                        help="the verified model directory (localvoice-models resolve MODEL)")
    parser.add_argument(
        "--manifest", type=Path,
        help="JSON array of {path, language, reference} clips (16 kHz mono WAV, DE/EN, paths relative "
             "to the manifest). Without it, run a synthetic silence smoke test.",
    )
    parser.add_argument("--vocabulary", default="", help="comma-separated words sent as the Whisper prompt")
    args = parser.parse_args()

    patch_path = Path(__file__).resolve().parents[1] / "patches/ctrlspeak-1.8.0"
    sys.path.insert(0, str(patch_path))
    os.environ["LOCALVOICE_ENGINE"] = str(args.engine.resolve())
    from models.whisper_cpp import WhisperCppModel
    from utils import localvoice_config
    import numpy as np

    if not args.model_dir.is_dir():
        parser.exit(2, f"Not a model directory: {args.model_dir}\n")
    directory = args.model_dir.resolve()
    # The smoke test never reads the user's settings.
    vocabulary = [word.strip() for word in args.vocabulary.split(",") if word.strip()]
    localvoice_config.vocabulary = lambda: list(vocabulary)

    if args.manifest:
        entries = json.loads(args.manifest.read_text(encoding="utf-8"))
        if not entries:
            parser.error("the manifest must have at least one clip")
        clips = []
        for entry in entries:
            language = entry["language"]
            if language not in {"de", "en", "auto"}:
                parser.error("manifest languages must be de, en or auto")
            clips.append((read_wav(args.manifest.parent / entry["path"], np), language, words(entry["reference"])))
    else:
        clips = [(np.zeros(16_000, dtype=np.float32), "de", [])]

    model = WhisperCppModel(directory, worker=args.engine.resolve())
    try:
        started = time.perf_counter()
        model.load_model()
        load_seconds = time.perf_counter() - started
        durations = []
        errors = 0
        reference_words = 0
        spurious_words = 0
        for samples, language, reference in clips:
            started = time.perf_counter()
            text = model.transcribe_pcm(samples, language, language)
            durations.append(time.perf_counter() - started)
            actual = words(text)
            if reference:
                reference_words += len(reference)
                errors += word_errors(reference, actual)
            else:
                spurious_words += len(actual)
    finally:
        model.close()

    print(json.dumps({
        "model": args.model,
        "clips": len(clips),
        "load_seconds": round(load_seconds, 3),
        "decode_median_seconds": round(statistics.median(durations), 3),
        "decode_max_seconds": round(max(durations), 3),
        "normalized_word_error_rate": round(errors / reference_words, 4) if reference_words else None,
        "words_from_empty_reference": spurious_words,
    }, indent=2))


if __name__ == "__main__":
    main()
