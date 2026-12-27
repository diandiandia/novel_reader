# 四端构建与验收清单（Android / iOS / Windows / macOS）

## 1. 初始化工程与生成 Rust FFI 绑定

```bash
flutter create . --platforms=android,ios,windows,macos
flutter pub get
dart run flutter_launcher_icons
flutter_rust_bridge_codegen generate
```

## 2. 按平台开启 Rust 本地推理特性

- **Android / iOS（仅 Kokoro 1.1）**：
  - 在 `rust/Cargo.toml` 中启用 `sherpa-kokoro` 特性（`default = ["sherpa-kokoro"]`）。
  - 移动端默认在模型中心按需下载 `kokoro-multi-lang-v1_1-fp32`（约 348MB）。
  - iOS 交叉编译前置：
    ```bash
    sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
    rustup target add aarch64-apple-ios aarch64-apple-ios-sim
    ./scripts/build_ios_rust.sh
    ```
    另需准备对应平台的 `sherpa-onnx` / `onnxruntime` iOS 静态库或 XCFramework 并在 Xcode 中链接。
- **Windows / macOS（Kokoro 1.1 FP32 + Qwen3-TTS 0.6B CustomVoice 双引擎已就绪）**：
  - macOS Apple Silicon 构建命令：`cd rust && cargo build --release --features "sherpa-kokoro,desktop-qwen3"`（自动启用 **Candle Metal + Accelerate** GPU 加速）。
  - macOS 构建阶段已接入 `Embed Rust Libraries`（调用 `scripts/build_macos_rust.sh`），自动拷贝并签名 `libonnxruntime.1.17.1.dylib`、`libsherpa-onnx-c-api.dylib`、`libnovel_reader_core.dylib` 至 `.app/Contents/Frameworks/` 并修正 `@rpath`。
  - **实测参考**：macOS Apple Silicon 上 4 线程 `FP32` 实测 `RTF = 0.239`（快于实时 4 倍以上）。

## 3. 各端必备系统权限配置

- **iOS (`ios/Runner/Info.plist`)**：
  - 已配置 `UIBackgroundModes` 包含 `audio`（保证锁屏连续朗读不被挂起）、`CFBundleDisplayName`、`UIFileSharingEnabled` 与 `LSSupportsOpeningDocumentsInPlace`。
  - 已将 `SystemDictionaryPlugin.swift` 接入 `ios/Runner/` 并在 `AppDelegate.swift` 的 `didInitializeImplicitFlutterEngine` 中注册（兼容 `SceneDelegate`）。
  - 已生成去透明通道的 19 张 iOS `AppIcon.appiconset`。
- **Android (`android/app/src/main/AndroidManifest.xml`)**：
  - 按 `audio_service` 文档声明 `FOREGROUND_SERVICE` 与 `FOREGROUND_SERVICE_MEDIA_PLAYBACK`，并将 `MainActivity` 继承 `AudioServiceActivity`。
  - 注册 `native_bridges/android/SystemDictionaryPlugin.kt`。
- **macOS (`macos/Runner/*.entitlements`)**：
  - 已开启 `com.apple.security.network.client` 与 `com.apple.security.files.user-selected.read-only`。
  - 已将 `SystemDictionaryPlugin.swift` 接入 `macos/Runner/` 并在 `MainFlutterWindow.swift` 中注册，同时设置默认窗口尺寸（`1080×740`）、最小尺寸（`460×560`）与中文标题。

## 4. 关键验收测试项

1. **大文件与编码**：导入 20MB GBK/GB18030 TXT 与带插图 EPUB，确认章节秒开、无乱码、插图正常分页并可点击缩放。
2. **底噪与音质调优**：在阅读器底栏「角色配置」抽屉中切换 DSP 降噪开关并试听各角色音色，确认 `kokoro-multi-lang-v1_1-fp32` 播放清晰无爆音。
3. **桌面端双引擎切换**：在模型中心下载 `Qwen3-TTS 0.6B CustomVoice`（官方 Safetensors 权重约 2.5GB）后，于阅读器底栏「角色配置」抽屉顶部切换 `Kokoro 1.1 FP32 ↔ Qwen3 0.6B`，验证旧模型权重自动释放、Metal 加速加载与对应角色音色正常试听朗读。
4. **iOS 锁屏长时稳定性**：切换 `xcode-select` 至 `Xcode.app` 并接入 iOS Rust/sherpa-onnx XCFramework 后，开启 Kokoro 1.1 连续锁屏播放 ≥ 60 分钟，确认锁屏切句/暂停响应正常且无 OOM 闪退。
5. **交互与防溢出回归**：验证开书默认纯净阅读模式、4s 无操作工具栏自动隐藏、宽屏左侧滑出目录/窄屏底部居中目录、朗读悬浮菜单 4.5s 自动收起为右侧可拖动悬浮球，以及多字号/多视口下无底部 `RenderFlex` 溢出。