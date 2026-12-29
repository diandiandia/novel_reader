# 四端构建与验收清单（Android / iOS / Windows / macOS）

## 1. 初始化工程与生成 Rust FFI 绑定

```bash
flutter create . --platforms=android,ios,windows,macos
flutter pub get
dart run flutter_launcher_icons
flutter_rust_bridge_codegen generate
```

> 修改 `rust/src/api/` 后必须重新生成绑定，确保 `lib/src/rust/frb_generated.dart` 的 `rustContentHash`（当前 `650284463`）与原生动态库导出一致。

## 2. 按平台构建 Rust 本地推理核心

- **Android / iOS（仅 Kokoro 1.1）**：
  - `rust/Cargo.toml` 默认启用 `sherpa-kokoro`（`default = ["sherpa-kokoro"]`），移动端在模型中心按需下载 `kokoro-multi-lang-v1_1-fp32`（约 348MB）。
  - Android 构建脚本：`./scripts/build_android_rust.sh`（8 核 ARM64 自动采用 6 线程并降级工作线程优先级 `NI=+4`）。
  - iOS 交叉编译前置：
    ```bash
    sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
    rustup target add aarch64-apple-ios aarch64-apple-ios-sim
    ./scripts/build_ios_rust.sh
    ```
    另需准备对应平台的 `sherpa-onnx` / `onnxruntime` iOS 静态库或 XCFramework 并在 Xcode 中链接。
- **macOS（Kokoro 1.1 FP32 + Qwen3-TTS 0.6B CustomVoice）**：
  - Apple Silicon 构建命令：`cd rust && cargo build --release --features "sherpa-kokoro,desktop-qwen3"`（自动启用 **Candle Metal + Accelerate** GPU 加速）。
  - Xcode 构建阶段已接入 `Embed Rust Libraries`（调用 `scripts/build_macos_rust.sh`），自动拷贝并签名 `libonnxruntime.1.17.1.dylib`、`libsherpa-onnx-c-api.dylib`、`libnovel_reader_core.dylib` 至 `.app/Contents/Frameworks/` 并修正 `@rpath`。
  - **实测参考**：Apple Silicon 4 线程 `Kokoro FP32` 实测 `RTF = 0.239`（`load 1407ms`，~9s 音频 `synth 2144ms`）。
- **Windows（Kokoro 1.1 FP32 + Qwen3-TTS 0.6B CustomVoice）**：
  - 先构建 Rust Release 核心（支持可选环境变量 `QWEN3_CPU_QUANT=none|q8|q4k`，默认 `Q4K`）：
    ```powershell
    cd rust
    cargo build --release --offline --features "sherpa-kokoro,desktop-qwen3"
    ```
  - 再构建 Flutter Release 产物：
    ```powershell
    flutter build windows --release
    ```
  - `windows/CMakeLists.txt` 已内置**构建期 DLL 守卫**：校验 `rust/target/release/novel_reader_core.dll` 存在且体积 `>= 1,000,000` 字节（防止 0 字节残缺库混入 Release 导致静默预览模式），并自动拷贝 `novel_reader_core.dll`、`cargs.dll`、`onnxruntime.dll`、`onnxruntime_providers_shared.dll`、`sherpa-onnx-c-api.dll`、`sherpa-onnx-cxx-api.dll` 至可执行文件同级目录。
  - Windows 播放后端采用仓库内维护的 `third_party/just_audio_media_kit` + `media_kit_libs_windows_audio`（已忽略开播瞬间的 `completed=false` 事件以保留有效播放进度）。
  - **实测参考**：Windows CPU 上 `Qwen3-TTS 0.6B`（`Q4K` + 零 `im2col` `gemm` 卷积优化）`Serena` 独立 `RTF ≈ 1.05`（并行 CPU 争用下约 `1.13–1.24`），`Decoder12Hz` `decode` 提速 **2.34×–2.67×**。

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
- **Windows**：
  - 桌面端 SQLite 依赖 `lib/main.dart` 中的 `sqfliteFfiInit()`，请勿移除。
  - 确保 `assets/voice_previews/` 完整打包进 `flutter_assets`（当前含 9 份 Kokoro `.m4a` 与 9 份 Qwen3 试听文件：3 份 `.m4a` + 6 份重新合成的干净 `.wav`）。

## 4. 自动化回归检查

每次发版或改动 TTS/播放/设置模块后执行：

```bash
flutter analyze
flutter test
cd rust && cargo test --release --offline --features "sherpa-kokoro,desktop-qwen3"
```

当前基线：`flutter analyze` 无问题、`flutter test` **37/37 通过**、Rust Release 单元测试 **17/17 通过**。

## 5. 关键验收测试项

1. **大文件与编码**：导入 20MB GBK/GB18030 TXT 与带插图 EPUB，确认章节秒开、无乱码、插图正常分页并可点击缩放。
2. **全局设置、字体与语言**：从书架右上角齿轮进入「设置」页，验证 `简体中文 / English / 跟随系统` 实时切换、4 套默认主题生效、`.ttf/.otf/.ttc` 字体导入/预览/删除（删除当前选用字体自动回退系统默认），以及阅读器排版面板仅保留字体选择与「管理」入口。
3. **音质、试听与底噪**：在阅读器底栏「角色配置」抽屉试听 Kokoro 精选 23 音色（10 男 10 女普通话 + 3 原生英文女声）与 Qwen3 官方 9 音色，确认无「静默预览模式」报错、无坏音/破音，开启 DSP 降噪后无明显吞字与音量跳变。
4. **纯旁白稳定性与防提前跳句**：
   - 默认不添加自定义角色时，连续播放多句确认严格锁定为旁白音色（不切换角色）。
   - 在 Windows 上切换任意 Kokoro / Qwen3 角色后连续播放，确认不出现一句未读完即跳到下一句、不吞尾字，且界面高亮句与实际声音同步。
5. **桌面端双引擎热切换**：下载 `Qwen3-TTS 0.6B CustomVoice`（约 2.49GB）后于「角色配置」顶部切换 `Kokoro 1.1 ↔ Qwen3 0.6B`，验证旧权重先卸载再加载新模型、停止听书超时自动卸载（Qwen3 `60s`、Kokoro `120s`）。
6. **iOS 锁屏长时稳定性**：切换 `xcode-select` 至 `Xcode.app` 并接入 iOS Rust/sherpa-onnx XCFramework 后，开启 Kokoro 1.1 连续锁屏播放 ≥ 60 分钟，确认锁屏切句/暂停响应正常且无 OOM 闪退。
7. **交互与防溢出回归**：验证开书默认纯净阅读模式、4s 无操作工具栏自动隐藏、宽屏左侧滑出目录/窄屏底部居中目录、无句首悬停播放三角标志、朗读悬浮菜单 4.5s 自动收起为右侧可拖动悬浮球，以及多字号/多视口下无 `RenderFlex` 溢出。
