# 开发者交接手册与二期路线图

## 1. 15 分钟快速上手

1. 环境要求：Flutter（当前工程基于 `3.50.1` / Dart `3.14`，兼容 `>= 3.3`）、Rust stable、Android 需 NDK `28.2.13676358` + SDK `36` + CMake `3.22.1`，iOS/macOS 需 `Xcode.app`，Windows 需 VS C++ 生成工具。
2. 基础命令：
   ```bash
   flutter pub get
   cd rust && cargo test --no-default-features
   cd .. && flutter analyze && flutter test
   ```
3. 各端构建命令详见 [`RELEASE_CHECKLIST.md`](../RELEASE_CHECKLIST.md)。

## 2. 核心目录职责速查

- `lib/core/database/`：SQLite v4 表与 DAO（含 `book_pronunciations` 无损迁移与 `clearAllCustomBookRoles`）。
- `lib/core/i18n/`：运行时中英文切换（`app_locale.dart`）。
- `lib/core/theme/`：四套护眼主题、排版、常亮模式与字体预设/自定义导入（`reader_fonts.dart`）。
- `lib/core/parser/`：TXT 零拷贝字节偏移解析、EPUB 文本与插图提取。
- `lib/core/platform/`：`audio_handler.dart`、`screen_awake.dart`、`system_dictionary.dart`、`thermal_monitor.dart`。
- `lib/features/settings/`：独立全局设置页（语言、默认主题、字体管理、模型中心入口）。
- `lib/features/reader/`：自绘分页、目录定位、后台 `Isolate` 搜索、划词「读音」/笔记/书签（已移除段落悬停圆形播放按钮）。
- `lib/features/tts_player/`：`ConcatenatingAudioSource` 无缝队列、智能回溯与睡眠 30s 淡出（`tts_controller.dart`）、自定义读音替换（`pronunciation_dict.dart`）、103 位 Kokoro 音色搜索收藏（`kokoro_voices.dart` / `role_voice_sheet.dart`）、12 MB LRU 缓存与 Rust 桥接。
- `rust/src/tts/`：Kokoro FP32（`kokoro.rs`）、Qwen3 0.6B CustomVoice（`qwen3_custom.rs`）、清洗/保守裁剪/RMS/舒适底噪/回归基准（`dsp.rs`）。
- `rust/third_party/qwen3-tts/`：vendored `qwen3-tts 0.3.0`（CPU `Q4K` + 零 `im2col` `gemm` 优化 + `non_streaming_mode=True`）。
- `third_party/just_audio_media_kit/`：Windows `libmpv` 播放补丁。
- `android/third_party/sherpa_ort129/`、`ios/third_party/sherpa_ort129/`：预置优化版 `sherpa-onnx` 与 `ORT 1.29.0`。

## 3. 已知坑位与排障提示

1. **`.gitignore` 目录锚定**：根目录规则须为 `/models/`，避免误忽略 `rust/third_party/qwen3-tts/src/models/` 与 `lib/core/models/book_models.dart`。
2. **Windows 0 字节残缺 DLL**：`windows/CMakeLists.txt` 已强制校验 `novel_reader_core.dll >= 1,000,000 bytes`。
3. **Windows 提前跳句与换角色竞态**：`just_audio_media_kit` 忽略 `completed=false`；`reloadRoles`/`togglePlayPause`/`skipNext` 必须**先递增 `_sessionNonce` 再取消在途合成/completer**。
4. **Qwen3-TTS 0.6B 音色与笑声限制**：无官方 `instruct` 情绪指令控制，`Uncle_Fu` 波动偏大已取消默认推荐，首选 `Serena`/`Vivian`；已收紧至 `temperature: 0.35 / top_k: 12 / top_p: 0.70 / repetition_penalty: 1.12` 并配合 Windows `<20 → 48` 字合并缓解极短句轻笑。
5. **`cargo clean` 后 `sherpa-rs-sys 0.6.8` 报拷贝动态库失败**：需先 `mkdir -p rust/target/release/deps`（Android 为 `rust/target/aarch64-linux-android/release/deps`）。
6. **Android 勿设置 `SHERPA_SKIP_GENERATE_BINDINGS=1`**；国内 Gradle 依赖需配合阿里云镜像 init script。
7. **iOS Release 朗读无声**：须保留 `STRIP_STYLE = "non-global"`、`DEAD_CODE_STRIPPING = NO`，并用 `nm -gU Runner.app/Runner | grep _frb_` 校验。
8. **iOS 切换 `ORT 1.29.0` 静态库**：`scripts/build_ios_rust.sh` 会自动清理 `sherpa-rs-sys` 缓存；`rust/build.rs` 自动链接 `UIKit`/`Network`。
9. **iOS ATS 与 iCloud 备份**：`Info.plist` 保持 `NSAllowsLocalNetworking = true`；`Documents/models/` 保持 `isExcludedFromBackup = true`。
10. **macOS `Release.entitlements` 勿添加 `network.server`**：Release 自动回退无 fsync 临时 WAV。
11. **后台播放报 `AnyhowException`**：`didHaveMemoryPressure()` 绝不能在 `isPlaying == true` 时卸载 Rust 引擎。
12. **不要启用 `mlas.enable_gemm_fastmath_arm64_bfloat16=1`**：`PLC110` 实测更慢且句长漂移 `±120ms`。
13. **Kokoro 英文怪声与节奏倒挂**：保持 `sanitize_for_kokoro()` 与 `silence_scale: 0.75`。
14. **iOS `xctrace` 无法挂载 `iOS 27.3`**：已内置轻量 `Documents/tts_perf.log` 供 `devicectl` 拉取。

## 4. 近期已完成 & 后续待办

### 已完成
- [x] 四端合流：Windows（`just_audio_media_kit` + vendored `qwen3-tts` `Q4K`/`gemm` + 全局设置/字体/中英 i18n）+ macOS/iOS/Android（`ORT 1.29.0` + `allow_spinning=0` + `NI=+4` / `QOS_CLASS_USER_INITIATED`）
- [x] 解锁 Kokoro 全部 103 位音色（21 精选推荐 + 10 英文推荐 + 搜索/收藏）
- [x] 本书自定义发音词典（`book_pronunciations` + 划词「读音」入口）
- [x] 动态呼吸留白 + `-65 dBFS` 舒适底噪 + RMS 响度均衡 + 10 句中文回归基准
- [x] 智能听觉回溯（暂停 ≥10 分钟 / 中断恢复 `300ms` 渐入）+ 睡眠定时最后 `30s` 平滑淡出
- [x] 收紧 Qwen3 采样参数（`0.35 / 12 / 0.70 / 1.12`）与 `SYNTH_EPOCH` 可取消合成

### 待办 / 跟踪项
1. **Windows 同步验证**：在 Windows 拉取合并分支后复测 `0.35 / 12 / 0.70` 下 `Serena` 读「汴京城内很热闹。」是否彻底消除轻笑及无静音塌缩。
2. **Android / iOS 同步重编**：重新打包安装含 103 音色、RMS、舒适底噪、自定义读音与智能回溯的最新移动端安装包并复测。
3. **iOS 输入法 `Scan Text` 复核**：确认系统「备忘录 / 微信」是否正常。
4. **二期桌面引擎评估**：`ZipVoice`、`Qwen3-TTS-0.6B-Base` 或 `Qwen3-TTS-1.7B-CustomVoice`（含 `instruct`）。
5. **工程收尾与二期特性**：`book_roles.is_deleted`、本地 `llama.cpp` 离线角色预分析与 WebDAV / iCloud 增量同步、Git LFS 托管大型 `.a` 文件。
