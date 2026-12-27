# 开发者交接手册与二期路线图

## 1. 15 分钟快速上手

1. 安装环境：Flutter `>= 3.24`（Dart `>= 3.3`）、Rust stable、以及 `cargo install flutter_rust_bridge_codegen`。
2. 在项目根目录执行：
   ```bash
   flutter create . --platforms=android,ios,windows,macos
   flutter pub get
   dart run flutter_launcher_icons
   flutter_rust_bridge_codegen generate
   ```
3. 桌面端构建（macOS / Windows）会自动将 `rust/target/release/` 下的动态库打包签名进应用（macOS 通过 `scripts/build_macos_rust.sh`），`lib/main.dart` 启动时自动调用 `NovelReaderRust.init(...)` 并注册 `GeneratedRustTtsBackend()`；未编译原生库的环境（如单元测试或无交叉编译的模拟器）会自动平滑回退至静默预览模式。

## 2. 核心目录职责速查

- `lib/core/theme/`：四套低饱和护眼主题与排版设置持久化（`SharedPreferences`）。
- `lib/core/database/`：SQLite（`sqflite` + 桌面端 `sqflite_common_ffi`）全套表定义与 DAO。
- `lib/core/parser/`：TXT 全编码零拷贝解析、EPUB 文本与插图提取、内置样章。
- `lib/features/reader/`：自绘分页引擎（`pagination_engine.dart`）与统一触屏/键鼠阅读页面（`reader_page.dart`）。
- `lib/features/tts_player/`：多角色调度与预缓冲队列（`tts_controller.dart`）、角色音色与降噪设置抽屉（`role_voice_sheet.dart`）、Rust 桥接层。
- `lib/features/model_manager/`：模型清单（含国内镜像/官方源）、断点续传下载器与管理页面。
- `rust/src/`：Kokoro v1.1 FP32、Qwen3-TTS 0.6B CustomVoice（`desktop-qwen3` 特性，Candle + Metal / CPU）、DSP 降噪管线与多角色切分。

## 3. 已知坑位与排障提示

- **Kokoro 合成底噪与版本选择**：项目统一采用 `kokoro-multi-lang-v1_1-fp32` 全精度权重，若部分说话人出现轻微底噪，保持开启 DSP 降噪（80Hz 高通 + 噪声门 + 15ms 淡入淡出）。在 macOS Apple Silicon 上 4 线程 `FP32` 实测 `RTF = 0.239`。
- **中文 FST 正则化已恢复**：`rust/src/tts/kokoro.rs` 已改为直调 `sherpa-rs-sys` C API（`SafeKokoroTts`）并自行托管所有 `CString` 生命周期，彻底规避 `sherpa-rs 0.6.8` 的 `rule_fsts` 悬垂指针崩溃，安全启用 `date-zh.fst`、`number-zh.fst`、`phone-zh.fst`。
- **iOS 构建报错 `objective_c` `build.dart` 找不到 `iphonesimulator` SDK**：若全局 `xcode-select -p` 指向 `/Library/Developer/CommandLineTools`，Flutter `build_hooks` 不会透传 `DEVELOPER_DIR`；执行 `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer` 即可恢复。
- **iOS 锁屏播放被杀**：务必确认 `Info.plist` 已配置 `UIBackgroundModes: audio`（已完成），且 Rust 与 Dart 两侧单句长度严格 `<= 80` 字（已强制实施）。
- **macOS 沙盒加载 Rust 动态库失败**：勿依赖相对路径 `rust/target/release/`；须通过 Xcode `Embed Rust Libraries`（`scripts/build_macos_rust.sh`）将 3 个 `.dylib` 打包进 `Contents/Frameworks/` 并重写 `@rpath`、完成签名。
- **Windows 数据库初始化**：`lib/main.dart` 已针对桌面端调用 `sqfliteFfiInit()`，请勿删除，否则 Windows/macOS 无法打开 SQLite。
- **老旧网文 TXT 乱码**：`BookParser._decodeTextBytes` 已按 UTF-8 BOM → UTF-16LE/BE → 严格 UTF-8 → `fast_gbk` 顺序回退，若遇到极少数 Big5 繁体小说，可在二期扩展 Big5 映射表。
- **Qwen3-TTS 0.6B CustomVoice（桌面端）**：已通过 `desktop-qwen3` 接入纯 Rust Candle（Apple Silicon 自动启用 Metal GPU），国内镜像从 **ModelScope**（`modelscope.cn`）、官方源从 HuggingFace 下载 Safetensors 权重（约 2.49GB，支持断点续传、自动重试与跳过已下载文件）。macOS 构建时需启用 `--features "sherpa-kokoro,desktop-qwen3"`。

## 4. 二期（v1.1+）演进待办

1. **Kokoro 后续体验升级**：补全 103 说话人音色池（含更多英文男/女声）、RMS/LUFS 响度均衡与无缝播放队列；并在 iPhone 真机实测 `CoreML` EP 与内存压力释放。
2. **模型国内镜像与工程收尾**：为 Kokoro 补充真实国内加速镜像地址；统一 Dart/Rust 角色切分规则（原生库就绪时委托 Rust）；为 `book_roles` 补齐 `is_deleted` 列；完善跨章上一句/下一句跳转与角色别名合并 UI。
3. **多端增量同步**：所有核心 SQLite 表已预留 `id (UUID v4)`、`updated_at` 与 `is_deleted` 软删除字段，可接入 WebDAV / iCloud / 局域网同步器。
4. **本地小 LLM 离线角色预分析**：在 Rust 侧集成 `llama.cpp` 运行 `Qwen3-0.6B` / `Qwen3-1.7B`（Q4_K_M GGUF），关闭思考模式（`enable_thinking=False`）对当前章及下一章做后台角色归属标注，写入已预留的 `chapter_role_segments` 表。
5. **桌面端音色克隆与高级排版**：按需开放 `Qwen3-TTS-12Hz-0.6B-Base` 参考音频克隆，以及 EPUB 复杂表格/脚注增强渲染、后台预分页。