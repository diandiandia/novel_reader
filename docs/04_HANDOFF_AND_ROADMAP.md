# 开发者交接手册与二期路线图

## 1. 15 分钟快速上手

1. 环境要求：Flutter（当前工程基于 `3.50.1` / Dart `3.14`，兼容 `>= 3.3`）、Rust stable、Android 需 NDK `28.2.13676358` + SDK `36` + CMake `3.22.1`，iOS/macOS 需 `Xcode.app`。
2. 基础命令：
   ```bash
   flutter pub get
   cd rust && cargo test --no-default-features
   cd .. && flutter analyze && flutter test
   ```
3. 各端构建命令详见 [`RELEASE_CHECKLIST.md`](../RELEASE_CHECKLIST.md)（`build_android_rust.sh`、`build_ios_rust.sh`、`build_macos_rust.sh`）。

## 2. 核心目录职责速查

- `lib/core/theme/`：四套护眼主题、排版与阅读常亮模式持久化（`SharedPreferences`）。
- `lib/core/database/`：SQLite（`sqflite` + 桌面端 `sqflite_common_ffi`）表结构与 DAO（含 `clearAllCustomBookRoles`）。
- `lib/core/parser/`：TXT 全编码零拷贝字节偏移解析、EPUB 文本与插图提取。
- `lib/core/platform/`：`audio_handler.dart`（`AudioService` / `AudioSession`）、`screen_awake.dart`、`system_dictionary.dart`、`thermal_monitor.dart`。
- `lib/features/reader/`：自绘分页、目录自动定位（`_TocChapterList`）、后台 `Isolate` 全书搜索、划词菜单与笔记弹窗、窄屏 `StatefulBuilder` 刷新。
- `lib/features/tts_player/`：`ConcatenatingAudioSource` 无缝队列与 `10s/24s` 迟滞缓冲（`tts_controller.dart`）、12 MB LRU 缓存与 WAV 时长解析（`tts_audio_cache.dart`）、角色音色抽屉（`role_voice_sheet.dart`）、Rust 桥接（`rust_tts_bridge.dart`）。
- `lib/features/model_manager/`：模型清单（国内镜像/官方源）、断点续传、iOS 排除 iCloud 备份。
- `rust/src/tts/`：Kokoro FP32（`kokoro.rs`）、Qwen3 0.6B CustomVoice（`qwen3_custom.rs`）、清洗/静音裁剪/DSP（`dsp.rs`）。
- `scripts/`：三端 Rust 构建脚本与 Android/iOS **`ORT 1.29.0` + `allow_spinning=0`** 同源构建脚本。
- `android/third_party/sherpa_ort129/`、`ios/third_party/sherpa_ort129/`：预置编译好的优化版 `sherpa-onnx` 与 `ORT 1.29.0`。

## 3. 已知坑位与排障提示（全部踩坑实录）

1. **`cargo clean` 后 `sherpa-rs-sys 0.6.8` 报拷贝动态库失败**：`build.rs` 假设 `deps` 目录已存在，需先 `mkdir -p rust/target/release/deps`（Android 为 `rust/target/aarch64-linux-android/release/deps`）。
2. **Android 勿设置 `SHERPA_SKIP_GENERATE_BINDINGS=1`**：`sherpa-rs-sys 0.6.8` 无预生成 `src/bindings.rs`。
3. **Android Gradle 下载依赖 TLS 断开 / `:file_picker` `compileSdk` 报错**：国内网络需使用阿里云 Maven 镜像 init script；`android/build.gradle.kts` 已自动将 `compileSdk < 36` 的插件子工程抬升至 `36`。
4. **iOS Release 朗读无声**：Xcode 默认会 strip 掉仅通过 `dlsym` 访问的 `_frb_*` 符号，导致 `_initRustBridge()` 静默退回预览模式。**务必保留** `STRIP_STYLE = "non-global"`、`DEAD_CODE_STRIPPING = NO`，并在发包后用 `nm -gU Runner.app/Runner | grep _frb_` 校验。
5. **iOS 替换 `ORT 1.29.0` 静态库后的缓存与框架依赖**：`sherpa-rs-sys` 会将静态库内联进 rlib，切换版本须 `cargo clean -p sherpa-rs-sys --release --target ...`（已写入 `scripts/build_ios_rust.sh`）；`ORT 1.29.0` 引用 `UIKit` 与 `Network`，已写入 `rust/build.rs`。
6. **iOS 本地内存流被 ATS 拦截**：`Info.plist` 必须包含 `NSAppTransportSecurity.NSAllowsLocalNetworking = true`。
7. **iOS 400 MB 模型拖垮 iCloud 备份**：`Documents/models/` 须保持 `isExcludedFromBackup = true`（`AppDelegate.swift` + `model_manager_service.dart`）。
8. **macOS `Release.entitlements` 勿添加 `network.server`**：`tts_controller.dart` 已自动在 macOS Release 回退无 fsync 临时 WAV 文件播放。
9. **后台播放报 `AnyhowException`（引擎未加载）**：`didHaveMemoryPressure()` 绝不能在 `isPlaying == true` 时卸载 Rust 引擎；`RustTtsBridge.unload()` 必须先同步置空状态再 `await` 原生卸载。
10. **窄屏删除书签/划线/笔记不立即消失**：`showModalBottomSheet` 位于独立 Overlay Route，必须用 `StatefulBuilder` 包裹并通过回调刷新弹层自身状态。
11. **不要启用 `mlas.enable_gemm_fastmath_arm64_bfloat16=1`**：`PLC110` 实测比纯 FP32 **更慢**且导致句长漂移 `±120ms`。
12. **Kokoro 读出英文词 `"exclamation"` / `"colon"` 等怪声**：上游 `KokoroMultiLangLexicon` 会将部分符号交给 `espeak-ng`，务必保持调用 `sanitize_for_kokoro()`（切勿改回 `sanitize_tts_text()`）。
13. **iOS 真机 `xctrace` 无法挂载 `iOS 27.3`**：CLI 暂时报 `Timed out waiting for device to boot`；已内置轻量 `Documents/tts_perf.log`（保留最近 200 行），可用 `xcrun devicectl device copy from` 直接拉取分析。
14. **iOS 免费 Personal Team**：每 7 天需重新签装一次；首次安装需在手机「设置 → 通用 → VPN 与设备管理」信任证书。

## 4. 近期已完成 & 后续待办

### 已完成
- [x] Android / iOS 双端升级 **`ORT 1.29.0`（KleidiAI）+ `allow_spinning=0`**（Android 省 338 MB 峰值内存，16KB 页对齐）
- [x] 无缝 `ConcatenatingAudioSource`、`10s/24s` 迟滞缓冲、高热 `8s/20s` + `350ms` 冷却
- [x] Android `NI=+4`（6 线程）与 iOS `QOS_CLASS_USER_INITIATED`（2 线程），iOS 真机实测 `RTF = 0.358`
- [x] Kokoro 固定 `1.0x` 合成 + 播放端保音高变速、`18–55` 字合并、`trim_edge_silence`、温和噪声门（`0.0015 / 0.55`）、`silence_scale: 0.35`、`sanitize_for_kokoro()`
- [x] `AudioSession` 释放焦点与中断自动恢复、iOS 模型目录排除 iCloud 备份、全量主题同步（含 `snackBarTheme`）、阅读常亮、后台 Isolate 搜索、目录定位、窄屏笔记删除即时刷新、笔记键盘焦点优化

### 待办 / 跟踪项
1. **iOS 输入法 `Scan Text` 复核**：确认系统「备忘录 / 微信」是否正常；若仅本 App 异常，需抓 Debug 控制台日志排查 `Flutter 3.50.1` + `iOS 27.3` + `UIScene` 响应链。
2. **Android `PLC110` 复测**：插上手机后安装最新 Release APK，拉取 `top -H` 与 `logcat [TTS]` 验证 `NI=+4`、`trim_edge_silence`、`silence_scale: 0.35` 与 `10s/24s` 休眠周期。
3. **iOS 长时发热观察**：锁屏连续听书 20–30 分钟后拉取 `Documents/tts_perf.log`，确认 `thermalState` 表现。
4. **Windows 构建与实机验证**：验证 `sherpa-kokoro,desktop-qwen3` 打包、系统查词、常亮与播放链路。
5. **工程收尾与二期特性**：清理调试用 `[TTS]` `debugPrint`（或仅留开关）、Kokoro 国内加速镜像、`book_roles.is_deleted`、本地 `llama.cpp` 角色预分析与 WebDAV / iCloud 增量同步。
