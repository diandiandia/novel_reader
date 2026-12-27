$ErrorActionPreference = "Stop"

Write-Host "[1/4] 生成 Android / iOS / Windows / macOS 原生工程壳..."
flutter create . --platforms=android,ios,windows,macos

Write-Host "[2/4] 安装 Flutter 依赖..."
flutter pub get

Write-Host "[3/4] 生成四端专属应用图标..."
dart run flutter_launcher_icons

if (Get-Command flutter_rust_bridge_codegen -ErrorAction SilentlyContinue) {
    Write-Host "[4/4] 生成 Rust <-> Flutter FFI 绑定..."
    flutter_rust_bridge_codegen generate
} else {
    Write-Host "[4/4] 未检测到 flutter_rust_bridge_codegen，跳过 FFI 生成（可执行: cargo install flutter_rust_bridge_codegen）"
}

Write-Host "初始化完成，运行 flutter run 即可启动应用。"
