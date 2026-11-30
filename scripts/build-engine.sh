#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "${1:-}" == "--help" ]]; then
  echo 'Usage: scripts/build-engine.sh [scratch-directory]'
  echo 'Build the ARM64 engine helper (localvoice-engine) and the MLX Metal library it loads.'
  echo 'SwiftPM fetches pinned build dependencies and the script the pinned whisper.cpp release,'
  echo 'not speech models. Needs CMake and the Xcode Metal toolchain'
  echo '(xcodebuild -downloadComponent MetalToolchain).'
  exit 0
fi
[[ $# -le 1 && "$(uname -sm)" == "Darwin arm64" ]] || {
  echo 'An Apple Silicon Mac is required; pass at most one scratch directory.' >&2
  exit 1
}

SCRATCH="${1:-$ROOT/build/engine}"
mkdir -p "$SCRATCH"
SCRATCH="$(cd "$SCRATCH" && pwd)"
if ! xcrun -sdk macosx metal --version >/dev/null 2>&1; then
  echo 'The Metal toolchain is missing: run xcodebuild -downloadComponent MetalToolchain' >&2
  exit 1
fi
command -v cmake >/dev/null || { echo 'CMake is missing: brew install cmake' >&2; exit 1; }

# whisper.cpp (MIT) is not a Swift package. Build the pinned release from source into
# static libraries: Metal on, its shader source embedded in libggml-metal (no shader
# files beside the helper), no OpenMP, and a CPU baseline every Apple Silicon Mac runs
# instead of this Mac's own. Two patches (providers/engine/patches), applied in this
# order: whisper_full reuses the encoding language detection just made, and reads the
# no-speech probability from the logits after <|startoftranscript|>.
WHISPER_CPP_VERSION=v1.9.6
WHISPER_CPP_COMMIT=96ec4d9823e9d0211944172da35f9f29134af990
WHISPER_PATCHES=(whisper.cpp-reuse-encoding.patch whisper.cpp-no-speech-row.patch)
WHISPER="$SCRATCH/whisper.cpp"
WHISPER_OPTIONS=(-DCMAKE_BUILD_TYPE=Release
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 -DBUILD_SHARED_LIBS=OFF
  -DWHISPER_BUILD_EXAMPLES=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF
  -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_METAL_USE_BF16=ON -DGGML_BLAS=ON
  -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF -DGGML_CCACHE=OFF)
generator=()
command -v ninja >/dev/null && generator=(-G Ninja)
# Everything the archives depend on: the commit, the patches, the options and the
# toolchain. Rebuilt when any of it changes, not only the first two.
WHISPER_STAMP="$({
  echo "$WHISPER_CPP_COMMIT"
  for patch in "${WHISPER_PATCHES[@]}"; do shasum -a 256 < "$ROOT/providers/engine/patches/$patch"; done
  printf '%s\n' "${WHISPER_OPTIONS[@]}" "${generator[*]:-make}"
  xcrun clang --version
  xcrun --sdk macosx --show-sdk-version
  cmake --version | head -n 1
} | shasum -a 256 | cut -d' ' -f1)"
if [[ "$(cat "$WHISPER/install/.stamp" 2>/dev/null)" != "$WHISPER_STAMP" ]]; then
  rm -rf "$WHISPER"
  # SwiftPM does not watch the archives it links: without this, a helper linked against
  # the previous ones would be taken for current.
  find "$SCRATCH/build" -maxdepth 3 -type f -name localvoice-engine -delete 2>/dev/null || true
  git init -q "$WHISPER/src"
  git -C "$WHISPER/src" fetch -q --depth 1 https://github.com/ggml-org/whisper.cpp.git "$WHISPER_CPP_COMMIT"
  git -C "$WHISPER/src" -c advice.detachedHead=false checkout -q FETCH_HEAD
  [[ "$(git -C "$WHISPER/src" rev-parse HEAD)" == "$WHISPER_CPP_COMMIT" ]] || {
    echo "whisper.cpp $WHISPER_CPP_VERSION is not commit $WHISPER_CPP_COMMIT" >&2
    exit 1
  }
  for patch in "${WHISPER_PATCHES[@]}"; do
    git -C "$WHISPER/src" apply "$ROOT/providers/engine/patches/$patch"
  done
  # (An empty array is "unbound" to bash 3.2 under set -u.)
  cmake -S "$WHISPER/src" -B "$WHISPER/build" ${generator[@]+"${generator[@]}"} "${WHISPER_OPTIONS[@]}" \
    -DCMAKE_INSTALL_PREFIX="$WHISPER/install" >&2
  cmake --build "$WHISPER/build" --config Release -j "$(sysctl -n hw.ncpu)" >&2
  cmake --install "$WHISPER/build" >&2
  echo "$WHISPER_STAMP" > "$WHISPER/install/.stamp"
fi

# No keychain or netrc: a GitHub entry there stalls the binary-artifact downloads.
BUILD=(xcrun swift build --package-path "$ROOT/providers/engine" --scratch-path "$SCRATCH/build"
       --cache-path "$SCRATCH/cache" --disable-keychain --disable-netrc -c release
       -Xcc -I"$WHISPER/install/include" -Xlinker -L"$WHISPER/install/lib")
"${BUILD[@]}" --force-resolved-versions --product localvoice-engine
PRODUCTS="$("${BUILD[@]}" --show-bin-path)"
CHECKOUTS="$SCRATCH/build/checkouts"

# MLX loads its kernels from mlx.metallib next to the executable. speech-swift's pinned
# script compiles them from the pinned mlx-swift checkout and skips an unchanged library.
TMPDIR="$SCRATCH" BUILD_DIR="$SCRATCH/build" MACOSX_DEPLOYMENT_TARGET=15.0 \
  bash "$CHECKOUTS/speech-swift/scripts/build_mlx_metallib.sh" release >&2

# The LC_RPATH entries of a Mach-O file, one per line and whole: a path may contain
# spaces (/Applications/Xcode 26.4.app), so the value is everything between "path " and
# the trailing " (offset N)".
# (tests/test_build_engine.py runs this program on such a path.)
RPATH_AWK='
  $1 == "cmd" { rpath = ($2 == "LC_RPATH") }
  rpath && $1 == "path" {
    sub(/^[[:space:]]*path /, "")
    sub(/ \(offset [0-9]+\)$/, "")
    print
  }'
rpaths() { otool -l "$1" | awk "$RPATH_AWK"; }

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
while IFS= read -r rpath; do
  if [[ "$rpath" == /* && "$rpath" != /usr/lib/* && "$rpath" != /System/* ]]; then
    [[ -z "$SPAN" && -f "$rpath/libswiftCompatibilitySpan.dylib" ]] && SPAN="$rpath/libswiftCompatibilitySpan.dylib"
    install_name_tool -delete_rpath "$rpath" "$ENGINE"
  fi
done < <(rpaths "$ENGINE")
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
# whisper.cpp and the ggml library it builds (both MIT, one license file).
[[ -s "$WHISPER/src/LICENSE" ]] || { echo 'Missing license: whisper.cpp/LICENSE' >&2; exit 1; }
cp "$WHISPER/src/LICENSE" "$DIST/licenses/whisper.cpp-LICENSE"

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
