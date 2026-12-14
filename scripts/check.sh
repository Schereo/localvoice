#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="$(mktemp -d "${TMPDIR:-/tmp}/localvoice-check.XXXXXXXX")"
trap 'rm -r "$BUILD"' EXIT
cd "$ROOT"
# The app has no Python; the build and release tools in scripts/ do, and so do their tests.
PYTHON="${LOCALVOICE_CHECK_PYTHON:-$(command -v python3)}"
"$PYTHON" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else "Python 3.9+ is required for the build tool tests")'

echo "Checking shell syntax"
for script in scripts/*.sh; do
  bash -n "$script"
done

echo "Checking the build tools' Python sources"
"$PYTHON" - <<'PY'
from pathlib import Path

for root in (Path("scripts"), Path("tests")):
    for path in sorted(root.rglob("*.py")):
        compile(path.read_bytes(), str(path), "exec")
PY

echo "Running the build tool tests"
PYTHONDONTWRITEBYTECODE=1 "$PYTHON" -m unittest discover -v -s tests

if [[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]]; then
  echo "Building macOS UI (no launch)"
  # The app's sources, as build-app.py and build-dev-app.py compile them.
  app_sources=()
  while read -r source; do
    [[ -z "$source" || "$source" == \#* ]] || app_sources+=("src/$source")
  done < src/app-sources.txt
  for product in ctrlspeak-icon ctrlspeak-mic; do
    xcrun swiftc -target arm64-apple-macosx15.0 \
      -module-cache-path "$BUILD/module-cache" \
      "src/$product.swift" -o "$BUILD/$product"
  done
  # The standalone pill scripts/preview-overlay.sh drives.
  xcrun swiftc -parse-as-library -target arm64-apple-macosx15.0 \
    -module-cache-path "$BUILD/module-cache" \
    src/localvoice-theme.swift src/ctrlspeak-overlay.swift -o "$BUILD/ctrlspeak-overlay"
  xcrun swiftc -swift-version 6 -parse-as-library -D OVERLAY_EMBEDDED -target arm64-apple-macosx15.0 \
    -module-cache-path "$BUILD/module-cache" \
    "${app_sources[@]}" -o "$BUILD/LocalVoice"
  # A release build reads none of the dev-only overrides (data and model folders, the
  # file test); the dev build below does, so the check is not vacuous.
  dev_overrides='LOCALVOICE_(DATA_DIR|MODELS_DIR|TEST_WAV|TEST_RESULT|TEST_QUIT)'
  if grep -a -q -E "$dev_overrides" "$BUILD/LocalVoice"; then
    echo "The release build contains dev-only overrides" >&2
    exit 1
  fi
  # The app build scripts compile in the default (Swift 5) language mode; check that too.
  xcrun swiftc -parse-as-library -D OVERLAY_EMBEDDED -D LOCALVOICE_DEV_BUILD -target arm64-apple-macosx15.0 \
    -module-cache-path "$BUILD/module-cache" \
    "${app_sources[@]}" -o "$BUILD/LocalVoice-swift5"
  [[ "$(grep -a -o -E "$dev_overrides" "$BUILD/LocalVoice-swift5" | sort -u | wc -l)" -eq 5 ]]
  # The release build links Sparkle (the in-app updater); without it the updater compiles
  # to a stub. Check the real one too once scripts/fetch-sparkle.sh has run (CI does).
  sparkle="build/sparkle/$(sed -nE 's/^SPARKLE_VERSION="([^"]+)"$/\1/p' scripts/fetch-sparkle.sh)"
  if [[ -f "$sparkle/.unpacked" ]]; then
    xcrun swiftc -swift-version 6 -parse-as-library -D OVERLAY_EMBEDDED -target arm64-apple-macosx15.0 \
      -module-cache-path "$BUILD/module-cache" -F "$sparkle" -framework Sparkle \
      "${app_sources[@]}" \
      -o "$BUILD/LocalVoice-sparkle"
    otool -L "$BUILD/LocalVoice-sparkle" | grep -q "@rpath/Sparkle.framework/"
  else
    echo "Skipping the Sparkle build: run scripts/fetch-sparkle.sh first"
  fi
  xcrun swiftc -parse-as-library -target arm64-apple-macosx15.0 \
    -module-cache-path "$BUILD/module-cache" -D MODEL_LIBRARY_PREVIEW \
    src/localvoice-model-library.swift src/localvoice-model-catalog.swift src/localvoice-model-store.swift -o "$BUILD/model-library"
  xcrun swiftc -swift-version 6 -parse-as-library -D OVERLAY_EMBEDDED -target arm64-apple-macosx15.0 \
    -module-cache-path "$BUILD/module-cache" -D PERMISSIONS_PREVIEW -D LOCALVOICE_DEV_BUILD \
    "${app_sources[@]}" -o "$BUILD/permissions-preview"
  LOCALVOICE_DATA_DIR="$BUILD/permissions-handoff" LOCALVOICE_MODELS_DIR="$BUILD/permissions-models" \
    PERMISSIONS_PREVIEW_SCENARIO=handoff "$BUILD/permissions-preview"
  xcrun swiftc -swift-version 6 -parse-as-library -D OVERLAY_EMBEDDED -target arm64-apple-macosx15.0 \
    -module-cache-path "$BUILD/module-cache" -D SETTINGS_PREVIEW \
    "${app_sources[@]}" -o "$BUILD/settings-preview"
  xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macosx15.0 \
    -module-cache-path "$BUILD/module-cache" \
    src/localvoice-model-library.swift src/localvoice-model-catalog.swift src/localvoice-model-store.swift tests/model_library_smoke.swift -o "$BUILD/model-library-smoke"
  "$BUILD/model-library-smoke"
  # The model store against a fake Hugging Face (a URLProtocol), never the network.
  xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macosx15.0 \
    -module-cache-path "$BUILD/module-cache" \
    src/localvoice-model-catalog.swift src/localvoice-model-store.swift tests/model_store_tests.swift \
    -o "$BUILD/model-store-tests"
  "$BUILD/model-store-tests" "$BUILD"
  # The store's command-line tool (scripts/check-nvidia.sh, the smoke tests); status only.
  xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macosx15.0 \
    -module-cache-path "$BUILD/module-cache" \
    src/localvoice-model-catalog.swift src/localvoice-model-store.swift scripts/localvoice-models.swift \
    -o "$BUILD/localvoice-models"
  LOCALVOICE_MODELS_DIR="$BUILD/no-models" "$BUILD/localvoice-models" status > /dev/null
  # A model through the engine client on the command line (scripts/check-nvidia.sh).
  xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macosx15.0 \
    -module-cache-path "$BUILD/module-cache" \
    src/localvoice-pipeline-support.swift src/localvoice-dictation-settings.swift src/localvoice-engine-client.swift \
    scripts/localvoice-transcribe.swift -o "$BUILD/localvoice-transcribe"
  [[ ! -e "$BUILD/no-models" ]]
  xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macosx15.0 \
    -module-cache-path "$BUILD/module-cache" \
    src/localvoice-shortcuts.swift src/localvoice-dictation-commands.swift \
    src/localvoice-dictation-settings.swift tests/shortcuts_smoke.swift -o "$BUILD/shortcuts-smoke"
  "$BUILD/shortcuts-smoke"
  # The recording pill through whole dictations: its window must always hold the capsule.
  # It shows at the bottom of the screen for a few seconds.
  xcrun swiftc -swift-version 6 -parse-as-library -D OVERLAY_EMBEDDED -target arm64-apple-macosx15.0 \
    -module-cache-path "$BUILD/module-cache" \
    src/localvoice-theme.swift src/ctrlspeak-overlay.swift tests/overlay_smoke.swift -o "$BUILD/overlay-smoke"
  "$BUILD/overlay-smoke"
  # Every pill theme: complete, legible on its own surface, found by its ID.
  xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macosx15.0 \
    -module-cache-path "$BUILD/module-cache" \
    src/localvoice-theme.swift tests/theme_tests.swift -o "$BUILD/theme-tests"
  "$BUILD/theme-tests"
  # The dictation pipeline, suite by suite: each compiles the sources it covers with the
  # shared test support and runs on its own (no microphone, keyboard or model).
  pipeline_suite() {
    local name="$1"
    shift
    xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macosx15.0 \
      -module-cache-path "$BUILD/module-cache" "$@" tests/pipeline_test_support.swift -o "$BUILD/$name"
    LOCALVOICE_TEST_SCRATCH="$BUILD" "$BUILD/$name"
  }
  pipeline_suite settings-tests src/localvoice-dictation-settings.swift tests/dictation_settings_tests.swift
  pipeline_suite vad-tests src/localvoice-vad.swift tests/vad_tests.swift
  pipeline_suite segmenter-tests src/localvoice-pipeline-support.swift src/localvoice-vad.swift \
    src/localvoice-segmenter.swift tests/segmenter_tests.swift
  pipeline_suite engine-client-tests src/localvoice-pipeline-support.swift src/localvoice-engine-client.swift \
    tests/engine_client_tests.swift
  pipeline_suite capture-tests src/localvoice-pipeline-support.swift src/localvoice-capture.swift \
    tests/capture_tests.swift
  pipeline_suite output-tests src/localvoice-pipeline-support.swift src/localvoice-output.swift tests/output_tests.swift
  pipeline=(src/localvoice-pipeline-support.swift src/localvoice-dictation-commands.swift src/localvoice-dictation-settings.swift src/localvoice-vad.swift
            src/localvoice-segmenter.swift src/localvoice-engine-client.swift src/localvoice-capture.swift
            src/localvoice-output.swift src/localvoice-dictation.swift)
  # With the dev seam (the file test), which only dev builds compile.
  pipeline_suite dictation-tests -D LOCALVOICE_DEV_BUILD "${pipeline[@]}" src/localvoice-dev-seam.swift \
    tests/dictation_tests.swift
  # The engine helper's line protocol and framing; the helper itself is built by scripts/build-engine.sh.
  xcrun swiftc -swift-version 6 -target arm64-apple-macosx15.0 \
    -module-cache-path "$BUILD/module-cache" \
    providers/engine/Sources/Engine/Protocol.swift providers/engine/Tests/ProtocolTests.swift -o "$BUILD/engine-protocol-tests"
  "$BUILD/engine-protocol-tests"
else
  echo "Skipping native builds: Apple Silicon macOS required"
fi
