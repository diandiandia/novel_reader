# 开发者交接手册与二期路线图

## 1. 15 分钟快速上手

1. 安装环境：Flutter `>= 3.24`（Dart `>= 3.3`）、Rust stable、以及 `cargo install flutter_rust_bridge_codegen`（Windows 需 MSVC Build Tools 与 LLVM/`LIBCLANG_PATH`）。
2. 初始化与生成绑定：
   ```bash
   flutter create . --platforms=android,ios,windows,macos
   flutter pub get
   dart run flutter_launcher_icons
   flutter_rust_bridge_codegen generate
   ```
3. 构建与运行：
   - **Windows**：先编译 `cd rust && cargo build --release --offline --features "sherpa-kokoro,desktop-qwen3"`（注意 `windows/CMakeLists.txt` 会校验 `novel_reader_core.dll >= 1MB`），再执行 `flutter build windows --release` 或 `flutter run -d windows`。
   - **macOS**：通过 `scripts/build_macos_rust.sh` 与 Xcode `Embed Rust Libraries` 自动打包签名 3 个 `.dylib`。
   - **无原生库环境**（单元测试/无交叉编译模拟器）：应用会自动回退至静默预览模式，并提示未加载原生推理库。

## 2. 核心目录职责速查

- `lib/core/theme/`：四套低饱和护眼主题（`reader_theme.dart`）与 6 项内置预设 + `.ttf/.otf/.ttc` 自定义字体管理（`reader_fonts.dart`）。
- `lib/core/i18n/`：零外部依赖中英文/跟随系统文案切换（`app_locale.dart`）。
- `lib/core/database/`：SQLite（`sqflite` + 桌面端 `sqflite_common_ffi`）全套表定义与 DAO（`novel_reader_v3.db`）。
- `lib/core/parser/`：TXT 全编码按偏移读取、EPUB 文本与插图提取、内置样章。
- `lib/features/settings/`：独立全局设置页（语言、默认主题、字体管理、模型中心入口）。
- `lib/features/reader/`：自绘分页引擎（`pagination_engine.dart`）与统一触屏/键鼠阅读页面（`reader_page.dart`，已移除句首悬停播放三角标志）。
- `lib/features/tts_player/`：双引擎调度与防跳句守卫（`tts_controller.dart`）、角色音色与试听抽屉（`role_voice_sheet.dart`）、Kokoro 23 音色与 Qwen3 9 音色定义、Rust 桥接层。
- `lib/features/model_manager/`：模型清单（官方源 / ModelScope 国内镜像）、HTTP Range 断点续传与 `Isolate` 解压下载器。
- `rust/src/`：Kokoro v1.1 FP32（`SafeKokoroTts`）、Qwen3-TTS 0.6B CustomVoice（`desktop-qwen3`）、DSP/RMS 后处理管线与规则多角色切分。
- `rust/third_party/qwen3-tts/`：vendored `qwen3-tts 0.3.0`（含 `gemm 0.19.0` 零 `im2col` CPU 卷积优化与 `non_streaming_mode=True`）。
- `third_party/just_audio_media_kit/`：Windows `media_kit` 本地适配补丁（忽略 `completed=false` 避免清空播放进度）。

## 3. 已知坑位与排障提示

- **`.gitignore` 目录锚定**：根目录 `models/` 规则已改为 `/models/`，避免误忽略 `rust/third_party/qwen3-tts/src/models/` 与 `lib/core/models/book_models.dart`。
- **Windows 0 字节残缺 DLL 陷阱**：早期异常链接可能产出 0 字节 `novel_reader_core.dll`，导致试听提示「静默预览模式」。现已由 `windows/CMakeLists.txt` 强制校验 `>= 1,000,000` 字节；若触发报错，删除残缺 DLL 后重新 `cargo build --release` 即可。
- **Windows 提前跳句与换角色竞态**：
  - `just_audio_media_kit` 忽略 `completed=false` 事件，防止打开新文件时清零 `_position`。
  - `tts_controller.dart` 中 `reloadRoles` / `togglePlayPause` 必须**先递增 `_sessionNonce` 再取消在途合成/completer**，否则换角色瞬间会引发双协程跳句。
  - Windows `positionStream` 过滤 `play()` 之前的残留历史值，并要求 `pos>=96%` 且 `elapsed>=90%`（Qwen3 排空缓冲 `380ms` / Kokoro `220ms`）。
- **Qwen3-TTS 0.6B 音色稳定性限制**：
  - `Uncle_Fu` 在 0.6B + `Q4K` 下波动与气声较大，已标记 `recommended: false`；默认首选 **`Serena`**（`Vivian` 同为推荐）。
  - `Serena` 在极短孤立情绪句（如 `"汴京城内很热闹。"`）上仍可能触发副语言轻笑；当前通过短句合并（`<20→48` 字）与禁用 Qwen3 首句快切显著降低概率。
  - 独立修改 `rust/third_party/qwen3-tts` 时使用主 crate 的 `Cargo.lock` 并带 `--offline` 构建（避免意外拉取/版本漂移）。
- **试听音频与 `AssetManifest`**：6 份旧版损坏的 Qwen3 `.m4a` 试听已替换为干净 `.wav`（`assets/voice_previews/`）；`role_voice_sheet.dart` 会先查 `AssetManifest`（`.m4a` → `.wav`），避免 `setAsset` 抛错拦截实时合成。
- **Kokoro 中文 FST 与音色上限**：已通过 `SafeKokoroTts` 托管 `CString` 生命周期安全启用 `date/number/phone-zh.fst`；注意 `kokoro-multi-lang-v1_1` 官方权重仅含 3 个原生英文女声（**无原生英文男声**），英文男声由 5 个双语表现最佳的中文男声标记推荐。
- **iOS 构建报错 `objective_c` 找不到 `iphonesimulator` SDK**：执行 `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`。
- **iOS 锁屏保活与桌面 SQLite**：保持 `Info.plist` 中 `UIBackgroundModes: audio` 与单句 `<= 80` 字约束；勿删除 `lib/main.dart` 中的 `sqfliteFfiInit()`。

## 4. 二期（v1.1+）演进待办

1. **评估替代 Qwen3-TTS 0.6B CustomVoice 的下一代桌面引擎**：
   - **`ZipVoice`**：非自回归方案（`sherpa-onnx` 生态），预期无自回归笑声/叹息/漏 EOS 问题（需参考音频）。
   - **`Qwen3-TTS-12Hz-0.6B-Base`**：vendored crate 已支持参考音频零样本克隆，可固定单一参考音色锁定全书旁白。
   - **`Qwen3-TTS-1.7B-CustomVoice`**：具备官方 `instruct` 风格指令控制（面向 CUDA/Metal 桌面端）。
2. **移动端真机验收与镜像补全**：iPhone 真机补充 `sherpa-onnx` XCFramework 并实测锁屏 60 分钟与 CoreML/内存峰值；为 Kokoro 补充真实国内加速镜像地址。
3. **工程收尾与多端体验增强**：为 `book_roles` 补齐 `is_deleted` 列；统一 Dart/Rust 角色切分规则；完善跨章上一句/下一句跳转与角色别名合并 UI；Linux 桌面端适配。
4. **多端增量同步**：基于现有 UUID + `updated_at` + `is_deleted` 字段接入 WebDAV / iCloud / 局域网同步器。
5. **本地小 LLM 离线角色预分析**：在 Rust 侧集成 `llama.cpp` 运行 `Qwen3-0.6B` / `1.7B`（Q4_K_M GGUF），关闭思考模式后台预标注整章并写入 `chapter_role_segments` 表。
6. **高级排版**：EPUB 复杂表格/脚注增强渲染、Big5 编码扩展与后台预分页。
