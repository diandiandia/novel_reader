#!/usr/bin/env bash
set -euo pipefail

# 将 Rust 编译好的动态库（libnovel_reader_core.dylib 及 sherpa-onnx / onnxruntime 依赖）
# 打包进 macOS .app 的 Contents/Frameworks/，修正 @rpath 并进行签名，以兼容 App Sandbox。

SRC_DIR="${PROJECT_DIR}/../rust/target/release"
FRAMEWORKS_DIR="${TARGET_BUILD_DIR}/${FRAMEWORKS_FOLDER_PATH}"

if [ ! -f "${SRC_DIR}/libnovel_reader_core.dylib" ]; then
  echo "warning: 未找到 ${SRC_DIR}/libnovel_reader_core.dylib，跳过打包 Rust 动态库（应用将以静默预览模式运行）。"
  exit 0
fi

mkdir -p "${FRAMEWORKS_DIR}"

SIGN_IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:--}"
if [ -z "${SIGN_IDENTITY}" ]; then
  SIGN_IDENTITY="-"
fi

copy_and_sign() {
  local name="$1"
  local src="${SRC_DIR}/${name}"
  local dst="${FRAMEWORKS_DIR}/${name}"
  if [ ! -f "${src}" ]; then
    echo "warning: 缺少依赖动态库 ${src}"
    return 0
  fi
  cp -f "${src}" "${dst}"
  chmod u+w "${dst}"
  if [ "${name}" = "libnovel_reader_core.dylib" ]; then
    install_name_tool -id "@rpath/${name}" "${dst}"
  fi
  /usr/bin/codesign --force --sign "${SIGN_IDENTITY}" --timestamp=none "${dst}"
  echo "Embedded & signed ${name}"
}

copy_and_sign "libonnxruntime.1.17.1.dylib"
copy_and_sign "libsherpa-onnx-c-api.dylib"
copy_and_sign "libnovel_reader_core.dylib"
