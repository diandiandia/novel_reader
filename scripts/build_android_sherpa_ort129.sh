#!/usr/bin/env bash
set -euo pipefail

# 使用与 sherpa-rs-sys 0.6.8 同源的 sherpa-onnx 源码，链接 onnxruntime-android 1.29.0
#（内置 ARM KleidiAI + 16KB 页对齐），并在 Android 上启用 session.intra_op.allow_spinning=0
# 消除线程池算子间隙空转忙等。产物缓存在 android/third_party/sherpa_ort129/arm64-v8a/。

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ORT_VERSION="${ORT_VERSION:-1.29.0}"
SDK_ROOT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
NDK_VERSION="${NDK_VERSION:-28.2.13676358}"
NDK_HOME="${ANDROID_NDK_HOME:-$SDK_ROOT/ndk/$NDK_VERSION}"
CMAKE_BIN="${CMAKE_BIN:-$SDK_ROOT/cmake/3.22.1/bin/cmake}"
NINJA_BIN="${NINJA_BIN:-$SDK_ROOT/cmake/3.22.1/bin/ninja}"
API_LEVEL="${ANDROID_API_LEVEL:-24}"
OUT_DIR="$REPO_ROOT/android/third_party/sherpa_ort129/arm64-v8a"
WORK_DIR="${WORK_DIR:-${TMPDIR:-/tmp}/novel_reader_sherpa_ort${ORT_VERSION}}"

HOST_OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
HOST_TAG="linux-x86_64"
if [[ "$HOST_OS" == "darwin" ]]; then
  HOST_TAG="darwin-x86_64"
fi
TOOLCHAIN="$NDK_HOME/toolchains/llvm/prebuilt/$HOST_TAG"
if [[ ! -d "$TOOLCHAIN" ]]; then
  TOOLCHAIN="$NDK_HOME/toolchains/llvm/prebuilt/darwin-arm64"
fi

SHERPA_SRC="$(ls -d "${CARGO_HOME:-$HOME/.cargo}"/registry/src/*/sherpa-rs-sys-0.6.8/sherpa-onnx 2>/dev/null | head -n 1 || true)"
if [[ -z "$SHERPA_SRC" || ! -d "$SHERPA_SRC" ]]; then
  echo "error: 未找到 sherpa-rs-sys-0.6.8/sherpa-onnx 源码，请先执行一次 cargo fetch" >&2
  exit 1
fi

rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR/ort" "$WORK_DIR/build" "$OUT_DIR"

ORT_AAR="$WORK_DIR/onnxruntime-android-${ORT_VERSION}.aar"
echo "==> Downloading onnxruntime-android ${ORT_VERSION}..."
curl -fSL -o "$ORT_AAR" \
  "https://maven.aliyun.com/repository/central/com/microsoft/onnxruntime/onnxruntime-android/${ORT_VERSION}/onnxruntime-android-${ORT_VERSION}.aar" \
  || curl -fSL -o "$ORT_AAR" \
  "https://repo1.maven.org/maven2/com/microsoft/onnxruntime/onnxruntime-android/${ORT_VERSION}/onnxruntime-android-${ORT_VERSION}.aar"

unzip -q -o "$ORT_AAR" "jni/arm64-v8a/libonnxruntime.so" "headers/*" -d "$WORK_DIR/ort"

cp -R "$SHERPA_SRC" "$WORK_DIR/sherpa-onnx"
python3 - "$WORK_DIR/sherpa-onnx/sherpa-onnx/csrc/session.cc" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
needle = "  sess_opts.SetInterOpNumThreads(num_threads);"
patch = needle + """
#if defined(__ANDROID__)
  // Avoid busy-spin CPU burn between tiny ops on mobile (PLC110: RTF 0.567 -> 0.572, big power win)
  sess_opts.AddConfigEntry("session.intra_op.allow_spinning", "0");
#endif"""
assert needle in s, "needle not found in session.cc"
s = s.replace(needle, patch, 1)
open(p, "w").write(s)
PY

export SHERPA_ONNXRUNTIME_INCLUDE_DIR="$WORK_DIR/ort/headers"
export SHERPA_ONNXRUNTIME_LIB_DIR="$WORK_DIR/ort/jni/arm64-v8a"

"$CMAKE_BIN" -S "$WORK_DIR/sherpa-onnx" -B "$WORK_DIR/build" -G Ninja \
  -DCMAKE_MAKE_PROGRAM="$NINJA_BIN" \
  -DCMAKE_TOOLCHAIN_FILE="$NDK_HOME/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI=arm64-v8a \
  -DANDROID_PLATFORM="android-${API_LEVEL}" \
  -DANDROID_STL=c++_static \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=ON \
  -DSHERPA_ONNX_ENABLE_TTS=ON \
  -DSHERPA_ONNX_ENABLE_C_API=ON \
  -DSHERPA_ONNX_ENABLE_PORTAUDIO=OFF \
  -DSHERPA_ONNX_ENABLE_WEBSOCKET=OFF \
  -DSHERPA_ONNX_ENABLE_BINARY=OFF \
  -DSHERPA_ONNX_ENABLE_JNI=OFF \
  -DSHERPA_ONNX_ENABLE_CHECK=OFF \
  -DSHERPA_ONNX_ENABLE_GPU=OFF \
  -DSHERPA_ONNX_BUILD_C_API_EXAMPLES=OFF \
  -DSHERPA_ONNX_USE_PRE_INSTALLED_ONNXRUNTIME_IF_AVAILABLE=ON

"$CMAKE_BIN" --build "$WORK_DIR/build" --target sherpa-onnx-c-api -j 8

cp -f "$WORK_DIR/build/lib/libsherpa-onnx-c-api.so" "$OUT_DIR/libsherpa-onnx-c-api.so"
"$TOOLCHAIN/bin/llvm-strip" --strip-unneeded "$OUT_DIR/libsherpa-onnx-c-api.so"
cp -f "$WORK_DIR/ort/jni/arm64-v8a/libonnxruntime.so" "$OUT_DIR/libonnxruntime.so"
rm -rf "$WORK_DIR"
ls -lh "$OUT_DIR"
