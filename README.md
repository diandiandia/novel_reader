# Novel Reader（v1.0 · M1–M4 完整工程）

面向 **Android / iOS / Windows / macOS** 的现代化跨平台阅读与本地多角色听书软件（当前版本 `1.0.0+4`）。

## 全阶段功能总览

- **M1 跨端阅读器与自绘分页**：TXT（UTF-8 BOM / UTF-16 / UTF-8 / `fast_gbk` 编码探测 + 零拷贝字节偏移按需读章）与 EPUB（正文与内嵌插图提取 + 点击全屏缩放）；Flutter `TextPainter` 自绘单栏/宽屏双栏（`>= 840dp`）分页；统一触屏与键鼠交互。
- **M2 现代化 UI、全局设置与辅助功能**：纯白 / 暖宣纸 / 雾灰绿 / 深邃墨黑四套护眼主题；4 色划线高亮、段落笔记、书签、本章搜索、定时关闭以及 iOS / Android / macOS 原生查词桥接（Windows 提供轻量回退提示）。新增独立**全局设置页**（[`SettingsPage`](lib/features/settings/settings_page.dart)），统一管理：
  - **界面语言**：零外部依赖的运行时切换（简体中文 / English / 跟随系统，默认中文）。
  - **默认主题**：4 套低饱和护眼色板。
  - **阅读字体**：内置「系统默认」与 5 款阅读字体预设（书卷宋体 / 温润楷体 / 清雅仿宋 / 现代黑体 / Georgia），支持导入与管理自定义 `.ttf` / `.otf` / `.ttc` 字体；阅读器排版面板仅负责选用字体并提供「管理」直达入口。
  - **语音与模型中心**：集中入口进入模型下载与管理。
  - 阅读器每次开书默认纯净阅读模式，工具栏 4 秒无操作自动淡出，目录/笔记在宽屏以左侧滑出毛玻璃侧栏呈现、窄屏从底部居中弹出。
- **M3 模型按需下载与 Kokoro 1.1 多角色朗读**：HTTP Range 断点续传（含 `416` 自动重下）+ `Isolate` 后台解压 + 完整性/可选 SHA-256 校验模型中心（`kokoro-multi-lang-v1_1-fp32`，约 348MB）；底栏拆分「朗读」与「角色配置」（支持音色试听，**默认仅旁白模式**锁定单一音色，添加自定义角色后才按角色切换）；已移除宽屏悬停句首播放三角标志，改由长按/听书态单击/右键/底栏起播，精简悬浮朗读菜单 4.5 秒无操作自动缩为可上下拖动的右侧贴边悬浮球；Rust 侧直调 `sherpa-onnx` C API（`SafeKokoroTts`，安全挂载中文 `date/number/phone-zh.fst`），精选 **23 个推荐音色**（10 男 10 女标准普通话 + 3 原生英文女声，标记 5 男 5 女英文推荐），内置有声段 RMS 响度均衡、温和降噪与 `6ms` 余弦淡入淡出。移动端通过 `ConcatenatingAudioSource` 无缝预缓冲与 `AudioService.init` 接入锁屏媒体控制、音频中断/拔耳机自动暂停。
- **M4 桌面端双引擎（Kokoro 1.1 FP32 + Qwen3-TTS 0.6B CustomVoice）**：Kokoro 1.1 FP32 全端可用（macOS Apple Silicon 实测 4 线程 **`RTF = 0.239`**，Android 8 核 6 线程 **`RTF ≈ 0.595`**）；桌面端基于 vendored 纯 Rust **`qwen3-tts` 0.3.0 / Candle 0.9**（`desktop-qwen3` 特性）直载官方 `Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice` Safetensors 权重（约 2.49GB，9 种官方音色，默认旁白 **`Serena`**），已启用官方 `non_streaming_mode=True`、`TextProjection` FP32 保留、CPU 默认 `Q4K` 量化与零 `im2col` `gemm` 卷积优化（Windows CPU `Decoder12Hz` 提速 **2.34×–2.67×**，`Serena` 独立合成 `RTF` 从 `1.45–1.60` 降至 **`1.05`** 左右）；倍速播放交由播放端（`just_audio` / `AVPlayer` / `media_kit`）做保音高变速。

> **Qwen3-TTS 0.6B 已知局限**：0.6B CustomVoice 无官方 `instruct` 情绪指令控制，偶发副语言先验（例如 `Serena` 在极短孤立情绪句上轻笑，`Uncle_Fu` 在 0.6B 下起伏较大）。当前通过短句合并（`<20 → 48` 字）、默认首选 `Serena` / `Vivian` 与禁用首句短切缓解；二期计划评估 `0.6B-Base`、`ZipVoice` 或 `1.7B-CustomVoice`（详情见 [`docs/02_ADR.md`](docs/02_ADR.md) 与 [`docs/04_HANDOFF_AND_ROADMAP.md`](docs/04_HANDOFF_AND_ROADMAP.md)）。

## 平台当前状态

- **Windows**：已完成开发、构建与实测验证，通过 `just_audio_media_kit`（`libmpv`）播放音频并配备 CMake `novel_reader_core.dll`（`>= 1MB`）构建守卫、WASAPI 排空缓冲与提前跳句/换角色竞态修复；双引擎均可运行，当前 Release 构建已通过 `flutter analyze`、`flutter test`（37 项）与 Rust Release 测试。
- **macOS**：已完成开发、动态库打包签名（`scripts/build_macos_rust.sh`）、系统查词插件接入与测试验证，可直接运行 Kokoro v1.1 FP32 与 Qwen3-TTS 0.6B（Metal + Accelerate）。
- **iOS**：已完成工程骨架、`UIBackgroundModes: audio`、正式去透明图标、`SystemDictionaryPlugin`（适配 `SceneDelegate` / `FlutterImplicitEngineDelegate`）与交叉编译脚本（`scripts/build_ios_rust.sh`）；真机/完整打包需切换 `xcode-select` 至 `Xcode.app` 并补充对应平台的 Rust 静态库与 `sherpa-onnx` XCFramework。
- **Android**：已接入 Rust 交叉编译脚本（`scripts/build_android_rust.sh`）、原生插件模板（`native_bridges/android/`）与 6 线程/低优先级能效调优，按 `RELEASE_CHECKLIST.md` 完成打包验收。

## 快速构建与上线指南

详细四端构建命令、Windows DLL 守卫、权限配置与回归测试步骤请查阅 [`RELEASE_CHECKLIST.md`](RELEASE_CHECKLIST.md)。

## 工程交接文档（`docs/`）

- [`docs/01_SYSTEM_DESIGN.md`](docs/01_SYSTEM_DESIGN.md)：系统与软件设计方案 + 量化工程验收红线（SLO）
- [`docs/02_ADR.md`](docs/02_ADR.md)：核心架构决策记录（ADR-001 ~ ADR-008）
- [`docs/03_FFI_AND_MODEL_CONTRACT.md`](docs/03_FFI_AND_MODEL_CONTRACT.md)：Rust FFI 接口契约、模型清单、试听资源与动态库加载约定
- [`docs/04_HANDOFF_AND_ROADMAP.md`](docs/04_HANDOFF_AND_ROADMAP.md)：开发者 15 分钟上手指南、已知坑位与二期路线图
