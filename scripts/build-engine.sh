#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "${1:-}" == "--help" ]]; then
  echo 'Usage: scripts/build-engine.sh [scratch-directory]'
  echo 'Build the ARM64 engine helper (localvoice-engine) and the MLX Metal library it loads.'
  echo 'SwiftPM fetches pinned build dependencies, not speech models. Needs the Xcode Metal'
  echo 'toolchain (xcodebuild -downloadComponent MetalToolchain).'
  exit 0
fi
[[ $# -le 1 && "$(uname -sm)" == "Darwin arm64" ]] || {
  echo 'An Apple Silicon Mac is required; pass at most one scratch directory.' >&2
  exit 1
}

SCRATCH="${1:-$ROOT/build/engine}"
mkdir -p "$SCRATCH"
SCRATCH="$(cd "$SCRATCH" && pwd)"
# No keychain or netrc: a GitHub entry there stalls the binary-artifact downloads.
BUILD=(xcrun swift build --package-path "$ROOT/providers/engine" --scratch-path "$SCRATCH/build"
       --cache-path "$SCRATCH/cache" --disable-keychain --disable-netrc -c release)
"${BUILD[@]}" --force-resolved-versions --product localvoice-engine
PRODUCTS="$("${BUILD[@]}" --show-bin-path)"
CHECKOUTS="$SCRATCH/build/checkouts"

# MLX loads its kernels from mlx.metallib next to the executable. speech-swift's pinned
# script compiles them from the pinned mlx-swift checkout and skips an unchanged library.
if ! xcrun -sdk macosx metal --version >/dev/null 2>&1; then
  echo 'The Metal toolchain is missing: run xcodebuild -downloadComponent MetalToolchain' >&2
  exit 1
fi
TMPDIR="$SCRATCH" BUILD_DIR="$SCRATCH/build" MACOSX_DEPLOYMENT_TARGET=15.0 \
  bash "$CHECKOUTS/speech-swift/scripts/build_mlx_metallib.sh" release >&2

# What the app bundles, staged in one place.
DIST="$SCRATCH/dist"
rm -rf "$DIST"
mkdir -p "$DIST/licenses"
cp "$PRODUCTS/localvoice-engine" "$SCRATCH/build/release/mlx.metallib" "$DIST/"
ENGINE="$DIST/localvoice-engine"
# SwiftPM adds the toolchain's directories as rpaths; they do not exist on other Macs.
# The Span back-deployment runtime the binary loads from there (macOS 26 has it in
# /usr/lib/swift) goes next to the helper, where @loader_path finds it on macOS 15.
SPAN=""
while read -r rpath; do
  if [[ "$rpath" == /* && "$rpath" != /usr/lib/* && "$rpath" != /System/* ]]; then
    [[ -z "$SPAN" && -f "$rpath/libswiftCompatibilitySpan.dylib" ]] && SPAN="$rpath/libswiftCompatibilitySpan.dylib"
    install_name_tool -delete_rpath "$rpath" "$ENGINE"
  fi
done < <(otool -l "$ENGINE" | awk '$1 == "path" { print $2 }')
if otool -L "$ENGINE" | grep -q '@rpath/libswiftCompatibilitySpan.dylib'; then
  [[ -n "$SPAN" ]] || { echo 'libswiftCompatibilitySpan.dylib not found in the toolchain' >&2; exit 1; }
  cp "$SPAN" "$DIST/"
fi
codesign --force --sign - "$ENGINE"

# License texts of the packages linked into the helper besides FluidAudio. CSpeechCore,
# the binary target speech-swift's manifest declares, is fetched but never linked.
notice() {
  [[ -s "$CHECKOUTS/$2" ]] || { echo "Missing license: $2" >&2; exit 1; }
  cp "$CHECKOUTS/$2" "$DIST/licenses/$1"
}
notice speech-swift-LICENSE speech-swift/LICENSE
notice mlx-swift-LICENSE mlx-swift/LICENSE
notice mlx-swift-ACKNOWLEDGMENTS.md mlx-swift/ACKNOWLEDGMENTS.md
notice mlx-LICENSE mlx-swift/Source/Cmlx/mlx/LICENSE
notice mlx-c-LICENSE mlx-swift/Source/Cmlx/mlx-c/LICENSE
notice metal-cpp-LICENSE.txt mlx-swift/Source/Cmlx/metal-cpp/LICENSE.txt
notice fmt-LICENSE mlx-swift/Source/Cmlx/fmt/LICENSE
notice nlohmann-json-LICENSE.MIT mlx-swift/Source/Cmlx/json/LICENSE.MIT
notice swift-transformers-LICENSE swift-transformers/LICENSE
notice swift-huggingface-LICENSE swift-huggingface/LICENSE
notice swift-jinja-LICENSE swift-jinja/LICENSE
notice swift-collections-LICENSE.txt swift-collections/LICENSE.txt
notice swift-crypto-LICENSE.txt swift-crypto/LICENSE.txt
notice swift-crypto-NOTICE.txt swift-crypto/NOTICE.txt
notice swift-numerics-LICENSE.txt swift-numerics/LICENSE.txt
notice eventsource-LICENSE.md eventsource/LICENSE.md
notice yyjson-LICENSE yyjson/LICENSE

# FluidAudio's license and the notices it ships, as build-app.sh expects them.
cp "$CHECKOUTS/FluidAudio/LICENSE" "$DIST/FluidAudio-LICENSE"
if [[ -d "$CHECKOUTS/FluidAudio/ThirdPartyLicenses" ]]; then
  cp -R "$CHECKOUTS/FluidAudio/ThirdPartyLicenses" "$DIST/ThirdPartyLicenses"
fi
chmod -R u+w "$DIST"

printf 'Engine: %s\n' "$ENGINE"
printf 'Metallib: %s/mlx.metallib\n' "$DIST"
printf 'License: %s/FluidAudio-LICENSE\n' "$DIST"
printf 'Notices: %s/licenses\n' "$DIST"
if [[ -d "$PRODUCTS/FluidAudio_FluidAudio.bundle" ]]; then
  printf 'Resources: %s/FluidAudio_FluidAudio.bundle\n' "$PRODUCTS"
fi
