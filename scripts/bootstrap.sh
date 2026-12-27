#!/usr/bin/env bash
set -euo pipefail

echo "[1/4] 生成 Android / iOS / Windows / macOS 原生工程壳..."
flutter create . --platforms=android,ios,windows,macos

echo "[2/4] 安装 Flutter 依赖..."
flutter pub get

echo "[3/4] 生成四端专属应用图标..."
dart run flutter_launcher_icons

if command -v flutter_rust_bridge_codegen >/dev/null 2>&1; then
  echo "[4/4] 生成 Rust <-> Flutter FFI 绑定..."
  flutter_rust_bridge_codegen generate
else
  echo "[4/4] 未检测到 flutter_rust_bridge_codegen，跳过 FFI 生成（可执行: cargo install flutter_rust_bridge_codegen）"
fi

echo "初始化完成，运行 flutter run 即可启动应用。"
