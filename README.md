# Novel Reader（v1.0 · M1–M4 完整工程）

面向 **Android / iOS / Windows / macOS** 的现代化跨平台阅读与本地多角色听书软件。

## 全阶段功能总览

- **M1 跨端阅读器与自绘分页**：TXT（UTF-8/UTF-16/GBK/GB18030 全编码 + 零拷贝字节偏移按需读章）与 EPUB（正文与内嵌插图提取 + 点击全屏缩放）；Flutter `TextPainter` 自绘单栏/宽屏双栏分页；统一触屏与键鼠交互。
- **M2 现代化 UI 与辅助功能**：纯白 / 暖宣纸 / 雾灰绿 / 深邃墨黑四套护眼主题；4 色划线高亮、段落笔记、书签、本章搜索、定时关闭以及 iOS / Android / macOS 原生查词桥接（macOS 与 iOS 已接入 Runner 工程）。阅读器每次开书默认纯净阅读模式，工具栏 4 秒无操作自动淡出，目录/笔记在宽屏（`>= 840dp`）以左侧滑出毛玻璃侧栏呈现、窄屏从底部居中弹出。
- **M3 模型按需下载与 Kokoro 1.1 多角色朗读**：HTTP Range 断点续传（含 416 自动重下）+ `Isolate` 后台解压 + 文件完整性校验模型中心（统一使用 `kokoro-multi-lang-v1_1-fp32`）；底栏拆分「朗读」与「角色配置」（支持音色试听）；精简悬浮朗读菜单 4.5 秒无操作自动缩为可上下拖动的右侧贴边悬浮球；Rust 核心库接入 `sherpa-onnx` 运行 `kokoro-multi-lang-v1_1`（103 说话人，严格 `<= 80` 字分句）与 DSP 降噪管线；通过 `AudioService.init` 接入系统媒体控制与音频中断/拔耳机自动暂停。
- **M4 桌面端双引擎（Kokoro 1.1 FP32 + Qwen3-TTS 0.6B CustomVoice）**：Kokoro 1.1 FP32 全端可用（macOS Apple Silicon 实测 4 线程 **`RTF = 0.239`**）；桌面端已基于纯 Rust **Candle + Metal / Accelerate** 完整实现 `Qwen3-TTS-12Hz-0.6B-CustomVoice`（直载官方 Safetensors 权重，9 种官方精品音色，支持自动语种检测、`<= 80` 字分句与线性调速），模型中心已开放按需下载，「角色配置」抽屉支持双引擎热切换与试听。

## 平台当前状态

- **macOS**：已完成开发、动态库打包签名（`scripts/build_macos_rust.sh`）、系统查词插件接入与测试验证，可直接运行真实 Kokoro v1.1 FP32 朗读。
- **iOS**：已完成工程骨架、`UIBackgroundModes: audio`、正式去透明图标、`SystemDictionaryPlugin`（适配 `SceneDelegate` / `FlutterImplicitEngineDelegate`）与交叉编译脚本（`scripts/build_ios_rust.sh`）；本地完整打包需将 `xcode-select` 切换至 `Xcode.app`，真实本地推理需补充 `aarch64-apple-ios` / `aarch64-apple-ios-sim` 静态库及 `sherpa-onnx` XCFramework。
- **Android / Windows**：按 `RELEASE_CHECKLIST.md` 执行构建与插件注册。

## 快速构建与上线指南

详细四端构建命令、权限配置与压测验收步骤请直接查阅项目根目录的 [`RELEASE_CHECKLIST.md`](RELEASE_CHECKLIST.md)。

## 工程交接文档（`docs/`）

- [`docs/01_SYSTEM_DESIGN.md`](docs/01_SYSTEM_DESIGN.md)：系统与软件设计方案 + 量化工程验收红线（SLO）
- [`docs/02_ADR.md`](docs/02_ADR.md)：核心架构决策记录（ADR-001 ~ ADR-006）
- [`docs/03_FFI_AND_MODEL_CONTRACT.md`](docs/03_FFI_AND_MODEL_CONTRACT.md)：Rust FFI 接口契约、模型目录与张量约定
- [`docs/04_HANDOFF_AND_ROADMAP.md`](docs/04_HANDOFF_AND_ROADMAP.md)：开发者 15 分钟上手指南、已知坑位与二期路线图