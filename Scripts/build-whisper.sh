#!/usr/bin/env bash
# Build the local speech helper and fetch its voice detector, both pinned, into .build/whisper-helper.
# Usage: Scripts/build-whisper.sh
# Does nothing when the result is already there for this version. Needs git, cmake and the Command Line Tools.
set -euo pipefail

VERSION="v1.9.6"
COMMIT="96ec4d9823e9d0211944172da35f9f29134af990"
VAD_FILE="ggml-silero-v6.2.0.bin"
VAD_URL="https://huggingface.co/ggml-org/whisper-vad/resolve/9ffd54a1e1ee413ddf265af9913beaf518d1639b/${VAD_FILE}"
VAD_SHA256="2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE="${ROOT_DIR}/Helper/whisper-helper.cpp"
WORK="${ROOT_DIR}/.build/whisper.cpp-${VERSION}"
OUT="${ROOT_DIR}/.build/whisper-helper"
STAMP="${OUT}/built-from"

if [[ "$(uname -m)" != "arm64" ]]; then
  echo "Error: the speech helper needs Apple Silicon." >&2
  exit 1
fi

WANTED="${COMMIT} $(shasum -a 256 "$SOURCE" | cut -d' ' -f1)"
if [[ -x "${OUT}/whisper-helper" && -f "${OUT}/${VAD_FILE}" && "$(cat "$STAMP" 2>/dev/null)" == "$WANTED" ]]; then
  echo "      Speech helper is up to date"
  exit 0
fi
command -v cmake >/dev/null || { echo "Error: cmake is missing. Install it with: brew install cmake" >&2; exit 1; }

mkdir -p "$OUT"
rm -f "$STAMP"
if [[ "$(git -C "$WORK" rev-parse HEAD 2>/dev/null)" != "$COMMIT" ]]; then
  rm -rf "$WORK"
  git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$VERSION" https://github.com/ggml-org/whisper.cpp.git "$WORK"
fi
# A tag can be moved; a commit cannot.
if [[ "$(git -C "$WORK" rev-parse HEAD)" != "$COMMIT" ]]; then
  echo "Error: whisper.cpp ${VERSION} is not the expected commit." >&2
  exit 1
fi

echo "      Building whisper.cpp ${VERSION} with Metal..."
cmake -S "$WORK" -B "$WORK/build" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF \
  -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_EXAMPLES=OFF -DWHISPER_BUILD_SERVER=OFF >"$OUT/build.log" 2>&1 \
  && cmake --build "$WORK/build" --target whisper -j "$(sysctl -n hw.ncpu)" >>"$OUT/build.log" 2>&1 \
  || { tail -20 "$OUT/build.log" >&2; exit 1; }
G="$WORK/build/ggml/src"
clang++ -std=c++17 -O2 -mmacosx-version-min=14.0 -I"$WORK/include" -I"$WORK/ggml/include" "$SOURCE" \
  "$WORK/build/src/libwhisper.a" "$G/libggml.a" "$G/libggml-cpu.a" "$G/ggml-blas/libggml-blas.a" "$G/ggml-metal/libggml-metal.a" \
  "$G/libggml-base.a" -framework Accelerate -framework Metal -framework MetalKit -framework Foundation -o "${OUT}/whisper-helper"
strip -x "${OUT}/whisper-helper"

curl -fsSL --proto '=https' --retry 3 -o "${OUT}/${VAD_FILE}.partial" "$VAD_URL"
echo "${VAD_SHA256}  ${OUT}/${VAD_FILE}.partial" | shasum -a 256 -c - >/dev/null \
  || { rm -f "${OUT}/${VAD_FILE}.partial"; echo "Error: the voice detector has the wrong checksum." >&2; exit 1; }
mv "${OUT}/${VAD_FILE}.partial" "${OUT}/${VAD_FILE}"
cp "$WORK/LICENSE" "${OUT}/whisper.cpp-LICENSE.txt"
printf '%s' "$WANTED" >"$STAMP"
echo "      Speech helper built"
