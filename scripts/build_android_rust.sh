#!/usr/bin/env bash
set -euo pipefail

# 交叉编译 Android arm64-v8a 版 novel_reader_core（启用 sherpa-kokoro 本地 FP32 推理），
# 并将 libnovel_reader_core.so / libsherpa-onnx-c-api.so / libonnxruntime.so 放入 jniLibs/arm64-v8a/。

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SDK_ROOT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
NDK_VERSION="${NDK_VERSION:-28.2.13676358}"
NDK_HOME="${ANDROID_NDK_HOME:-$SDK_ROOT/ndk/$NDK_VERSION}"
API_LEVEL="${ANDROID_API_LEVEL:-24}"

if [[ ! -d "$NDK_HOME" ]]; then
  echo "error: 未找到 Android NDK: $NDK_HOME" >&2
  exit 1
fi

HOST_OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
HOST_ARCH="$(uname -m)"
if [[ "$HOST_OS" == "darwin" ]]; then
  HOST_TAG="darwin-x86_64"
else
  HOST_TAG="linux-x86_64"
fi
TOOLCHAIN="$NDK_HOME/toolchains/llvm/prebuilt/$HOST_TAG"
if [[ ! -d "$TOOLCHAIN" ]]; then
  TOOLCHAIN="$NDK_HOME/toolchains/llvm/prebuilt/darwin-arm64"
fi

TARGET="aarch64-linux-android"
CLANG="$TOOLCHAIN/bin/${TARGET}${API_LEVEL}-clang"
CLANGXX="$TOOLCHAIN/bin/${TARGET}${API_LEVEL}-clang++"
AR="$TOOLCHAIN/bin/llvm-ar"
READELF="$TOOLCHAIN/bin/llvm-readelf"

export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$CLANG"
export CC_aarch64_linux_android="$CLANG"
export CXX_aarch64_linux_android="$CLANGXX"
export AR_aarch64_linux_android="$AR"
export ANDROID_NDK_HOME="$NDK_HOME"

echo "==> Building novel_reader_core for $TARGET (API $API_LEVEL, NDK $NDK_VERSION)..."
cd "$REPO_ROOT/rust"
mkdir -p "$REPO_ROOT/rust/target/$TARGET/release/deps"
cargo build --release --target "$TARGET" --no-default-features --features sherpa-kokoro

OUT_DIR="$REPO_ROOT/rust/target/$TARGET/release"
JNI_DIR="$REPO_ROOT/android/app/src/main/jniLibs/arm64-v8a"
mkdir -p "$JNI_DIR"

cp -f "$OUT_DIR/libnovel_reader_core.so" "$JNI_DIR/"
# 优先使用自编的 ORT 1.29.0 (KleidiAI + allow_spinning=0 + 16KB 页对齐) 预置包，
# 未生成时回退 sherpa-rs-sys 默认下载的 1.17.1 动态库。
ORT129_DIR="$REPO_ROOT/android/third_party/sherpa_ort129/arm64-v8a"
for dep_so in libsherpa-onnx-c-api.so libonnxruntime.so; do
  if [[ -f "$ORT129_DIR/$dep_so" ]]; then
    cp -f "$ORT129_DIR/$dep_so" "$JNI_DIR/"
  elif [[ -f "$OUT_DIR/$dep_so" ]]; then
    cp -f "$OUT_DIR/$dep_so" "$JNI_DIR/"
  else
    echo "error: 未在 $ORT129_DIR 或 $OUT_DIR 找到 $dep_so" >&2
    exit 1
  fi
done

# 若动态库依赖 libc++_shared.so，则一并打包进 APK
if "$READELF" -d "$JNI_DIR/libnovel_reader_core.so" "$JNI_DIR/libsherpa-onnx-c-api.so" "$JNI_DIR/libonnxruntime.so" 2>/dev/null | grep -q "libc++_shared.so"; then
  CPP_SHARED="$TOOLCHAIN/sysroot/usr/lib/aarch64-linux-android/libc++_shared.so"
  if [[ -f "$CPP_SHARED" ]]; then
    cp -f "$CPP_SHARED" "$JNI_DIR/"
  fi
fi

ls -lh "$JNI_DIR"
