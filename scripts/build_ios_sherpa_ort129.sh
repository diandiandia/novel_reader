#!/usr/bin/env bash
set -euo pipefail

# 使用与 sherpa-rs-sys 0.6.8 同源的 sherpa-onnx 源码，链接 onnxruntime 1.29.0 iOS 静态库
#（内置 ARM KleidiAI，且体积比 1.17.1 小 16MB），并启用 session.intra_op.allow_spinning=0
# 降低移动端空转功耗与发热。产物缓存在 ios/third_party/sherpa_ort129/{ios-arm64,ios-arm64-simulator}/。

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ORT_VERSION="${ORT_VERSION:-1.29.0}"
SDK_ROOT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
CMAKE_BIN="${CMAKE_BIN:-$(command -v cmake || echo "$SDK_ROOT/cmake/3.22.1/bin/cmake")}"
NINJA_BIN="${NINJA_BIN:-$(command -v ninja || echo "$SDK_ROOT/cmake/3.22.1/bin/ninja")}"
IOS_MIN="${IOS_MIN:-15.0}"
REPO_OUT="$REPO_ROOT/ios/third_party/sherpa_ort129"
WORK_DIR="${WORK_DIR:-${TMPDIR:-/tmp}/novel_reader_ios_sherpa_ort${ORT_VERSION}}"

SHERPA_SRC="$(ls -d "${CARGO_HOME:-$HOME/.cargo}"/registry/src/*/sherpa-rs-sys-0.6.8/sherpa-onnx 2>/dev/null | head -n 1 || true)"
if [[ -z "$SHERPA_SRC" || ! -d "$SHERPA_SRC" ]]; then
  echo "error: 未找到 sherpa-rs-sys-0.6.8/sherpa-onnx 源码，请先执行一次 cargo fetch" >&2
  exit 1
fi

rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR/ort_thin/ios-arm64" "$WORK_DIR/ort_thin/ios-arm64-simulator" \
  "$REPO_OUT/ios-arm64" "$REPO_OUT/ios-arm64-simulator"

ORT_ZIP="$WORK_DIR/onnxruntime-ios-static-xcframework-${ORT_VERSION}.xcframework.zip"
echo "==> Downloading onnxruntime-ios-static-xcframework-${ORT_VERSION}..."
curl -fSL -o "$ORT_ZIP" \
  "https://github.com/csukuangfj/onnxruntime-libs/releases/download/v${ORT_VERSION}/onnxruntime-ios-static-xcframework-${ORT_VERSION}.xcframework.zip"
unzip -q -o "$ORT_ZIP" -d "$WORK_DIR/ort"

lipo -thin arm64 \
  "$WORK_DIR/ort/onnxruntime.xcframework/ios-arm64/onnxruntime.framework/onnxruntime" \
  -output "$WORK_DIR/ort_thin/ios-arm64/libonnxruntime.a"
lipo -thin arm64 \
  "$WORK_DIR/ort/onnxruntime.xcframework/ios-arm64_x86_64-simulator/onnxruntime.framework/onnxruntime" \
  -output "$WORK_DIR/ort_thin/ios-arm64-simulator/libonnxruntime.a"

cp -R "$SHERPA_SRC" "$WORK_DIR/sherpa-onnx"
python3 - "$WORK_DIR/sherpa-onnx/sherpa-onnx/csrc/session.cc" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
needle = "  sess_opts.SetInterOpNumThreads(num_threads);"
patch = needle + """
#if defined(__ANDROID__) || defined(NOVEL_READER_DISABLE_SPINNING)
  // Avoid busy-spin CPU burn between tiny ops on mobile (big power/heat win)
  sess_opts.AddConfigEntry("session.intra_op.allow_spinning", "0");
#endif"""
assert needle in s, "needle not found in session.cc"
s = s.replace(needle, patch, 1)
open(p, "w").write(s)
PY

build_slice() {
  local SLICE="$1"
  local SYSROOT="$2"
  local BUILD_DIR="$WORK_DIR/build-${SLICE}"
  mkdir -p "$BUILD_DIR"

  export SHERPA_ONNXRUNTIME_INCLUDE_DIR="$WORK_DIR/ort/onnxruntime.xcframework/ios-arm64/onnxruntime.framework/Headers"
  export SHERPA_ONNXRUNTIME_LIB_DIR="$WORK_DIR/ort_thin/${SLICE}"

  "$CMAKE_BIN" -S "$WORK_DIR/sherpa-onnx" -B "$BUILD_DIR" -G Ninja \
    -DCMAKE_MAKE_PROGRAM="$NINJA_BIN" \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$SYSROOT" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_MIN" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_CXX_FLAGS="-DNOVEL_READER_DISABLE_SPINNING=1" \
    -DBUILD_SHARED_LIBS=OFF \
    -DSHERPA_ONNX_ENABLE_TTS=ON \
    -DSHERPA_ONNX_ENABLE_C_API=ON \
    -DSHERPA_ONNX_ENABLE_PORTAUDIO=OFF \
    -DSHERPA_ONNX_ENABLE_WEBSOCKET=OFF \
    -DSHERPA_ONNX_ENABLE_BINARY=OFF \
    -DSHERPA_ONNX_ENABLE_JNI=OFF \
    -DSHERPA_ONNX_ENABLE_CHECK=OFF \
    -DSHERPA_ONNX_ENABLE_GPU=OFF \
    -DSHERPA_ONNX_ENABLE_PYTHON=OFF \
    -DSHERPA_ONNX_BUILD_C_API_EXAMPLES=OFF \
    -DSHERPA_ONNX_USE_PRE_INSTALLED_ONNXRUNTIME_IF_AVAILABLE=ON

  "$CMAKE_BIN" --build "$BUILD_DIR" --target sherpa-onnx-c-api -j 8

  local LIBS=()
  while IFS= read -r f; do
    LIBS+=("$f")
  done < <(find "$BUILD_DIR/lib" "$BUILD_DIR/_deps" -name "*.a" ! -name "*onnxruntime*" ! -name "*test*" ! -name "*example*" 2>/dev/null | sort -u)
  libtool -static -o "$REPO_OUT/${SLICE}/sherpa-onnx.a" "${LIBS[@]}"
  ln -sf sherpa-onnx.a "$REPO_OUT/${SLICE}/libsherpa-onnx.a"
  cp -f "$WORK_DIR/ort_thin/${SLICE}/libonnxruntime.a" "$REPO_OUT/${SLICE}/onnxruntime.a"
  ln -sf onnxruntime.a "$REPO_OUT/${SLICE}/libonnxruntime.a"
}

build_slice "ios-arm64" "iphoneos"
build_slice "ios-arm64-simulator" "iphonesimulator"
rm -rf "$WORK_DIR"
ls -lh "$REPO_OUT/ios-arm64/" "$REPO_OUT/ios-arm64-simulator/"
