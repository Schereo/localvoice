#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
usage() {
  printf '%s\n' \
    'Usage: scripts/check-nvidia.sh --download /path/to/localvoice-engine' \
    '       scripts/check-nvidia.sh --reuse-store /path/to/Models /path/to/localvoice-engine' \
    'Explicit --download fetches about 1.48 GB into a disposable directory.' \
    'Both modes transcribe synthetic German and English with networking blocked.'
}
case "${1:-}" in
  --download) [[ $# -eq 2 ]] || { usage >&2; exit 2; }; WORKER="$2" ;;
  --reuse-store) [[ $# -eq 3 && -d "$2" ]] || { usage >&2; exit 2; }; WORKER="$3" ;;
  --help|-h) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
[[ "$(uname -sm)" == "Darwin arm64" && -x "$WORKER" ]] || {
  echo 'Apple Silicon and an executable Core ML worker are required.' >&2
  exit 2
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/localvoice-nvidia.XXXXXXXX")"
trap 'rm -r "$WORK"' EXIT
WORKER_DIR="$(cd "$(dirname "$WORKER")" && pwd)"
HELPERS="$WORK/Moved LocalVoice.app/Contents/Helpers"
mkdir -p "$HELPERS"
cp "$WORKER" "$HELPERS/localvoice-engine"
# What the helper loads from beside itself, as the app bundles it: the Span runtime
# macOS 15 does not have (a newer system's own copy would hide a missing one) and the
# MLX kernels.
for companion in libswiftCompatibilitySpan.dylib mlx.metallib; do
  if [[ -f "$WORKER_DIR/$companion" ]]; then
    cp "$WORKER_DIR/$companion" "$HELPERS/"
  fi
done
if otool -L "$WORKER" | grep -q '@rpath/libswiftCompatibilitySpan.dylib' &&
   [[ ! -f "$HELPERS/libswiftCompatibilitySpan.dylib" ]]; then
  echo "The engine loads libswiftCompatibilitySpan.dylib; it must be beside $WORKER." >&2
  exit 2
fi
if [[ -d "$WORKER_DIR/FluidAudio_FluidAudio.bundle" ]]; then
  cp -R "$WORKER_DIR/FluidAudio_FluidAudio.bundle" "$HELPERS/"
fi
export LOCALVOICE_ENGINE="$HELPERS/localvoice-engine"
export LOCALVOICE_MODELS_DIR="$WORK/Models"
if [[ "$1" == "--reuse-store" ]]; then
  LOCALVOICE_MODELS_DIR="$(cd "$2" && pwd)"
fi

MODELS=(parakeet-ultra parakeet-redux nemotron-unified-0.6b)
# The app's model store and engine client, as command-line tools.
xcrun swiftc -O -parse-as-library -module-cache-path "$WORK/module-cache" \
  "$ROOT/src/localvoice-model-catalog.swift" "$ROOT/src/localvoice-model-store.swift" \
  "$ROOT/scripts/localvoice-models.swift" -o "$WORK/localvoice-models"
xcrun swiftc -O -parse-as-library -module-cache-path "$WORK/module-cache" \
  "$ROOT/src/localvoice-pipeline-support.swift" "$ROOT/src/localvoice-dictation-settings.swift" \
  "$ROOT/src/localvoice-engine-client.swift" "$ROOT/scripts/localvoice-transcribe.swift" \
  -o "$WORK/localvoice-transcribe"
if [[ "$1" == "--download" ]]; then
  echo 'Downloading 1.48 GB of pinned assets into the temporary model store.'
  for model in "${MODELS[@]}"; do
    echo "Downloading $model"
    "$WORK/localvoice-models" download "$model" > /dev/null
  done
fi

say -v Anna -o "$WORK/de.aiff" 'Guten Morgen. Das ist ein Test für die lokale Spracherkennung.'
say -v Samantha -o "$WORK/en.aiff" 'Good morning. This is a test of local speech recognition.'
for lang in de en; do
  afconvert -f WAVE -d LEI16@16000 -c 1 "$WORK/$lang.aiff" "$WORK/$lang.wav"
done

for model in "${MODELS[@]}"; do
  # On its own line: a failing command substitution inside an argument list does not
  # stop the script, and the check would run on an empty path.
  model_dir="$("$WORK/localvoice-models" resolve "$model")"
  [[ "$model_dir" == /* && -d "$model_dir" ]] || { echo "$model is not installed and verified." >&2; exit 1; }
  sandbox-exec -p '(version 1) (allow default) (deny network*)' \
    "$WORK/localvoice-transcribe" "$model" \
    --engine "$LOCALVOICE_ENGINE" --model-dir "$model_dir" \
    --wav "$WORK/de.wav" --expect 'Guten Morgen' --wav "$WORK/en.wav" --expect 'Good morning'
done
