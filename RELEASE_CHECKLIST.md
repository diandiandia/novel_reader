# 四端构建与验收清单（Android / iOS / macOS / Windows）

## 1. 初始化与基础检查

```bash
flutter pub get
dart run flutter_launcher_icons          # 仅在更换应用图标后执行
flutter_rust_bridge_codegen generate     # 仅在修改 rust/src/api/ 契约后执行
cd rust && cargo test --no-default-features
flutter analyze && flutter test
```

## 2. 按平台构建 Rust 与原生推理库

### Android（`arm64-v8a`，仅 Kokoro 1.1 FP32）
- 预置优化运行时（已缓存在 `android/third_party/sherpa_ort129/arm64-v8a/`，若需重建执行）：
  ```bash
  ./scripts/build_android_sherpa_ort129.sh   # ORT 1.29.0 (KleidiAI + 16KB 页对齐) + allow_spinning=0
  ```
- 交叉编译 `libnovel_reader_core.so` 并同步 3 个 `.so` 到 `android/app/src/main/jniLibs/arm64-v8a/`：
  ```bash
  ./scripts/build_android_rust.sh
  ```
- 打包 Release APK（默认启用 `abiFilters += "arm64-v8a"`，如遇 Maven/Google TLS 断开可追加阿里云镜像 `--init-script`）：
  ```bash
  cd android && ./gradlew assembleRelease -Ptarget-platform=android-arm64 -Ptarget=lib/main.dart
  ```
  产物：`build/app/outputs/flutter-apk/app-release.apk`（约 `62 MB`）。

### iOS（`arm64` 真机 / `arm64-sim` 模拟器，仅 Kokoro 1.1 FP32）
- 前置：`sudo xcode-select -s /Applications/Xcode.app/Contents/Developer` 且安装 `rustup target add aarch64-apple-ios aarch64-apple-ios-sim`。
- 预置优化运行时（已缓存在 `ios/third_party/sherpa_ort129/`，若需重建执行）：
  ```bash
  ./scripts/build_ios_sherpa_ort129.sh       # ORT 1.29.0 静态库 + allow_spinning=0
  ```
- 生成 `ios/Frameworks/NovelReaderCore.xcframework`（自动同步 `ORT 1.29.0` 静态库并触发 `sherpa-rs-sys` 重新打包）：
  ```bash
  ./scripts/build_ios_rust.sh
  ```
- 真机签名编译与安装（`project.pbxproj` 已配置 `DEVELOPMENT_TEAM = 52N6LZJCTY`、`com.zhangyuchao.novelReader`）：
  ```bash
  flutter build ios --config-only --release --no-codesign
  cd ios && xcodebuild -workspace Runner.xcworkspace -scheme Runner -configuration Release \
    -destination "id=<DEVICE_UDID>" -allowProvisioningUpdates build
  ```
  > 关键校验：`nm -gU Runner.app/Runner | grep -E '_frb_get_rust_content_hash|_SherpaOnnxCreateOfflineTts'` 必须非空。

### macOS（Kokoro 1.1 FP32 + Qwen3-TTS 0.6B CustomVoice 双引擎）
- 必须先编好带双特性的 Release dylib，再运行 `flutter build macos`（`scripts/build_macos_rust.sh` 在 Xcode 阶段拷贝并签名 3 个 dylib）：
  ```bash
  mkdir -p rust/target/release/deps
  (cd rust && cargo build --release --features "sherpa-kokoro,desktop-qwen3")
  flutter build macos --debug    # Debug 使用零落盘内存流；Release 自动回退临时 WAV
  ```
  > 勿在 `macos/Runner/Release.entitlements` 添加 `com.apple.security.network.server`。

### Windows（Kokoro 1.1 FP32 + Qwen3-TTS 0.6B CustomVoice）
- 暂未在本机实测构建；编译时启用 `sherpa-kokoro,desktop-qwen3` 并将动态库拷贝至可执行文件同目录。

## 3. 各端必备系统配置

- **iOS (`ios/Runner/`)**：
  - `Info.plist`：`UIBackgroundModes: [audio]`、`NSAppTransportSecurity.NSAllowsLocalNetworking = true`、`UIFileSharingEnabled = true`、`LSSupportsOpeningDocumentsInPlace = true`。
  - `project.pbxproj`：必须保留 `STRIP_STYLE = "non-global"` 与 `DEAD_CODE_STRIPPING = NO`（否则 Release 会剥离 `_frb_*` 导致无声预览模式）。
  - `AppDelegate.swift`（`didInitializeImplicitFlutterEngine`）：已注册 `SystemDictionaryPlugin`、`ThermalStatePlugin`、`KeepScreenOnPlugin`、`com.novelreader/storage`（`isExcludedFromBackup = true` 排除 `Documents/models/` 的 iCloud 备份）。
  - `rust/build.rs`：iOS 自动链接 `UIKit` 与 `Network` 框架（`ORT 1.29.0` 所需）。
- **Android (`android/app/src/main/`)**：
  - `AndroidManifest.xml`：应用名 `静阅`，声明 `INTERNET`、`WAKE_LOCK`、`FOREGROUND_SERVICE`、`FOREGROUND_SERVICE_MEDIA_PLAYBACK`、`AudioService`、`MediaButtonReceiver` 与 `network_security_config.xml`（仅允许 `localhost`/`127.0.0.1` 明文流）。
  - `MainActivity.kt`：继承 `AudioServiceActivity`，注册 `SystemDictionaryPlugin` 与 `KeepScreenOnPlugin`。
  - `android/build.gradle.kts`：将 `compileSdk < 36` 的插件子工程自动抬升至 `36`（兼容 `:file_picker` 8.1.7）。
- **macOS (`macos/Runner/`)**：
  - `MainFlutterWindow.swift`：已注册 `SystemDictionaryPlugin`、`ThermalStatePlugin`、`KeepScreenOnPlugin`（IOKit `kIOPMAssertionTypePreventUserIdleDisplaySleep`）。
  - `*.entitlements`：已开启 `com.apple.security.network.client` 与 `com.apple.security.files.user-selected.read-only`。

## 4. 关键验收测试项

1. **大文件与编码**：导入 20MB GBK/UTF-8 TXT 与带插图 EPUB，确认章节秒开、无乱码、插图正常分页并可点击缩放。
2. **无缝播放、倍速与音质**：开启 Kokoro 1.1 FP32 连续听书，确认句间无缝衔接、无 `！`/`:` 英文怪声、轻声字不吞字、切换 `0.7x–2.0x` 倍速即时生效且零重合成。
3. **纯旁白与多角色切换**：无自定义角色时全文统一单音色；有自定义角色时仅按配置替换；打开「角色配置」自动暂停、关闭自动续播。
4. **桌面端双引擎切换**：在 macOS 下载 `Qwen3-TTS 0.6B CustomVoice`（官方 Safetensors ~2.49 GB）后，切换 `Kokoro 1.1 FP32 ↔ Qwen3 0.6B`，确认旧权重释放、Metal 加速加载及确定性音色。
5. **窄屏弹层与主题一致性**：验证窄屏删除书签/划线/笔记立即消失；切换主题时底栏、排版面板、弹窗、`PopupMenu`、`SnackBar`（下载提示条）全量同步变色。
6. **阅读常亮、搜索与后台稳定**：默认 `5 分钟` 无操作后释放常亮；朗读中全书/本章搜索不卡顿、空格不误暂停；模拟内存压力/锁屏后台播放不触发 `AnyhowException` 中断；停止听书后系统音乐焦点正常归还。
7. **真机性能验收**：iOS 可拉取 `Documents/tts_perf.log` 检查 RTF 与 `thermalState`；Android 可通过 `logcat` `[TTS]` 与 `top -H` 确认 `NI=4` 与 `10s/24s` 迟滞休眠周期。
