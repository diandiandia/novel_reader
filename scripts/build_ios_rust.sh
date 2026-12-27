#!/usr/bin/env bash
set -euo pipefail

# 构建 iOS 真机 (arm64) 与 iOS 模拟器 (arm64-sim) 的 Rust 静态库并打包为 XCFramework。
# sherpa-rs-sys 0.6.8 会自动下载 sherpa-onnx v1.12.9 iOS 静态库并内联进 libnovel_reader_core.a。
# 前置条件：
#   1. sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
#   2. rustup target add aarch64-apple-ios aarch64-apple-ios-sim

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
RUST_DIR="${ROOT_DIR}/rust"
OUT_DIR="${ROOT_DIR}/ios/Frameworks"
IOS_MIN="15.0"

if ! command -v xcodebuild >/dev/null 2>&1 || [[ "$(xcode-select -p)" == *"CommandLineTools"* ]]; then
  echo "error: 请先执行 sudo xcode-select -s /Applications/Xcode.app/Contents/Developer" >&2
  exit 1
fi

for target in aarch64-apple-ios aarch64-apple-ios-sim; do
  if ! rustup target list --installed | grep -q "^${target}$"; then
    echo "error: 缺少 Rust target ${target}，请先执行: rustup target add ${target}" >&2
    exit 1
  fi
done

mkdir -p "${OUT_DIR}"

thin_sim_cache_if_fat() {
  local cache_root="${HOME}/Library/Caches/sherpa-rs/aarch64-apple-ios-sim"
  if [ ! -d "${cache_root}" ]; then
    return 0
  fi
  find "${cache_root}" -path "*/ios-arm64_x86_64-simulator/*.a" -print0 | while IFS= read -r -d '' lib; do
    if lipo -info "${lib}" 2>/dev/null | grep -q "Architectures in the fat file"; then
      echo "抽离 arm64 切片（避免 rustc 拒绝 universal 静态库）: ${lib}"
      lipo -thin arm64 "${lib}" -output "${lib}.arm64"
      mv "${lib}.arm64" "${lib}"
    fi
  done
}

sync_ort129_if_available() {
  local target="$1"          # aarch64-apple-ios | aarch64-apple-ios-sim
  local src_slice="$2"       # ios-arm64 | ios-arm64-simulator
  local cache_slice="$3"     # ios-arm64 | ios-arm64_x86_64-simulator
  local src_dir="${ROOT_DIR}/ios/third_party/sherpa_ort129/${src_slice}"
  local cache_root="${HOME}/Library/Caches/sherpa-rs/${target}"
  if [[ ! -f "${src_dir}/sherpa-onnx.a" || ! -f "${src_dir}/onnxruntime.a" || ! -d "${cache_root}" ]]; then
    return 0
  fi
  local changed=0
  while IFS= read -r build_ios_dir; do
    local s_dst="${build_ios_dir}/sherpa-onnx.xcframework/${cache_slice}"
    local o_dst="${build_ios_dir}/ios-onnxruntime/1.17.1/onnxruntime.xcframework/${cache_slice}"
    local stamp="${build_ios_dir}/.novel_reader_ort129_stamp"
    if [[ -d "${s_dst}" && -d "${o_dst}" ]]; then
      if [[ ! -f "${stamp}" || "${src_dir}/sherpa-onnx.a" -nt "${stamp}" || "${src_dir}/onnxruntime.a" -nt "${stamp}" ]]; then
        echo "同步 ORT 1.29.0 + allow_spinning=0 静态库到缓存: ${build_ios_dir}"
        cp -f "${src_dir}/sherpa-onnx.a" "${s_dst}/sherpa-onnx.a"
        ln -sf sherpa-onnx.a "${s_dst}/libsherpa-onnx.a"
        cp -f "${src_dir}/onnxruntime.a" "${o_dst}/onnxruntime.a"
        ln -sf onnxruntime.a "${o_dst}/libonnxruntime.a"
        touch "${stamp}"
        changed=1
      fi
    fi
  done < <(find "${cache_root}" -maxdepth 3 -type d -name "build-ios" 2>/dev/null)
  if [[ "${changed}" -eq 1 ]]; then
    # sherpa-rs-sys 会在 rlib 中内联静态库，必须清掉其 build 产物才能重新打包新版 .a
    rm -rf "${RUST_DIR}/target/${target}/release/deps/libsherpa_rs_sys"* \
           "${RUST_DIR}/target/${target}/release/.fingerprint/sherpa-rs-sys-"* \
           "${RUST_DIR}/target/${target}/release/libnovel_reader_core.a"
    touch "${RUST_DIR}/src/lib.rs"
  fi
}

echo "[1/3] 构建 iOS 模拟器静态库 (aarch64-apple-ios-sim)..."
thin_sim_cache_if_fat
sync_ort129_if_available "aarch64-apple-ios-sim" "ios-arm64-simulator" "ios-arm64_x86_64-simulator"
if ! (cd "${RUST_DIR}" && IPHONEOS_DEPLOYMENT_TARGET="${IOS_MIN}" cargo build --release --target aarch64-apple-ios-sim); then
  # 首次运行可能刚下载完 universal .a；抽离 arm64 后重试一次
  thin_sim_cache_if_fat
  sync_ort129_if_available "aarch64-apple-ios-sim" "ios-arm64-simulator" "ios-arm64_x86_64-simulator"
  (cd "${RUST_DIR}" && IPHONEOS_DEPLOYMENT_TARGET="${IOS_MIN}" cargo build --release --target aarch64-apple-ios-sim)
fi

echo "[2/3] 构建 iOS 真机静态库 (aarch64-apple-ios)..."
sync_ort129_if_available "aarch64-apple-ios" "ios-arm64" "ios-arm64"
(cd "${RUST_DIR}" && IPHONEOS_DEPLOYMENT_TARGET="${IOS_MIN}" cargo build --release --target aarch64-apple-ios)

echo "[3/3] 生成 NovelReaderCore.xcframework..."
rm -rf "${OUT_DIR}/NovelReaderCore.xcframework"
xcodebuild -create-xcframework \
  -library "${RUST_DIR}/target/aarch64-apple-ios/release/libnovel_reader_core.a" \
  -library "${RUST_DIR}/target/aarch64-apple-ios-sim/release/libnovel_reader_core.a" \
  -output "${OUT_DIR}/NovelReaderCore.xcframework"

echo "完成：${OUT_DIR}/NovelReaderCore.xcframework"
echo "Xcode Runner 目标已通过 OTHER_LDFLAGS -force_load 静态链接该库（支持真机与 Apple Silicon 模拟器）。"
