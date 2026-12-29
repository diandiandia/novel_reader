# 静阅 · Novel Reader（v1.0）

面向 **Android / iOS / macOS / Windows** 的现代化跨平台电子书阅读与本地多角色 AI 听书软件（当前版本 `1.0.0+4`）。

## 核心特性

- **跨端阅读器与自绘分页**：TXT（UTF-8 / UTF-16 / GBK / GB18030 自动探测 + 字节偏移按需读章）与 EPUB（正文与内嵌插图提取 + 点击全屏缩放）；Flutter `TextPainter` 自绘单栏 / 宽屏双栏（`>= 840dp`）分页；统一触屏与键鼠交互；智能阅读常亮（默认 `5 分钟` 无操作释放，支持系统 / 3 / 5 / 10 分钟 / 常亮）。
- **现代化 UI、全局设置与辅助功能**：四套低饱和护眼主题，菜单/弹层/`PopupMenu`/`SnackBar` 全量实时跟随主题；独立**全局设置页**（[`SettingsPage`](lib/features/settings/settings_page.dart)）统一管理中英文界面语言切换、默认主题、5 款阅读字体预设与自定义 `.ttf`/`.otf`/`.ttc` 字体导入及模型中心入口；4 色划线高亮、段落笔记、书签（窄屏弹层支持即时删除刷新）；目录打开自动定位当前章；本章 / 全书异步搜索（后台 `Isolate` + 防抖，不卡顿朗读与打字）；定时关闭与 iOS / Android / macOS 原生查词桥接（Windows 提供轻量提示）。
- **模型按需下载与双引擎本地推理**（仅保留原版高精度权重）：
  - **`kokoro-multi-lang-v1_1-fp32`**（全端，约 `348 MB`~`407 MB`，**全部 103 位说话人已解锁**，其中人工听审精选 21 位推荐 + 10 位英文推荐，支持搜索与星标收藏）：Rust 直调 `sherpa-onnx` C API（`SafeKokoroTts`），恢复 `date-zh.fst` / `number-zh.fst` / `phone-zh.fst` 中文正则化，配合 `sanitize_for_kokoro()` 修复上游 `espeak-ng` 误读标点/符号的怪声问题，并设置 `silence_scale: 0.75` 避免 `ScaleSilence` 节奏倒挂。
  - **`qwen3-tts-0.6b-customvoice`**（桌面端，约 `2.49 GB` 官方 Safetensors）：基于 vendored 纯 Rust **`qwen3-tts` 0.3.0 / Candle 0.9**（Apple Silicon Metal / Accelerate，Windows CPU 默认 `Q4K` + 零 `im2col` `gemm` 优化，`Decoder12Hz` 提速 `2.34×–2.67×`），9 种官方音色（默认首选 `Serena`），支持 `SYNTH_EPOCH` 立即取消、收紧采样参数（`temperature: 0.35 / top_k: 12 / top_p: 0.70 / repetition_penalty: 1.12`）与确定性 per-speaker seed；支持 ModelScope 国内镜像与 HuggingFace 官方源断点续传。
- **多角色、纯旁白与自定义读音**：底栏拆分为「朗读」与「角色配置」（打开自动暂停、关闭自动续播）；无自定义角色时进入纯旁白模式并严格锁定单一标准音色；`book_roles` 按引擎独立存储；新增**本书自定义读音词典**（`book_pronunciations`，阅读页划词点「读音」或角色面板管理，最长匹配仅替换 TTS 文本不改原文）。
- **无缝播放、音质与功耗优化**：
  - `ConcatenatingAudioSource(useLazyPreparation: false)` + `MemoryWavAudioSource`（Android / iOS / macOS Debug 零落盘无缝衔接；macOS Release 回退无 fsync 临时文件；Windows 使用 `just_audio_media_kit` / `libmpv` 补丁）。
  - Kokoro 与 Qwen3 均固定 **`1.0x`** 合成，由播放端保音高变速（切倍速零重合成、直中 12 MB LRU 缓存）；已移除段落左侧悬停圆形播放按钮，保持正文纯净。
  - 分层动态呼吸留白（`…` `320ms` / `。！？` `240ms` / `；` `190ms` / `，、` `120ms`）+ 约 `-65 dBFS` 确定性舒适底噪 + 自适应保守静音裁剪（`0.0012`）+ **RMS 响度均衡与软拐点限幅**（macOS 10 句回归基准 `active_rms_std = 0.0006`、`total_clipped = 0`）。
  - 高低水位迟滞缓冲（常规 `10s / 24s`，高热 `8s / 20s` + 句间 `350ms` 冷却）；**智能听觉回溯**（暂停 ≥10 分钟或中断恢复回退句首并 `300ms` 渐入）+ **睡眠定时最后 `30s` 平滑淡出**；`AudioSession` 停止时释放焦点并支持中断自动恢复。

## 平台当前状态与真机实测

| 平台 | 状态 | 推理运行时与线程 | 实测表现 |
| :--- | :--- | :--- | :--- |
| **macOS** | ✅ 已编译运行 | `sherpa-kokoro` + vendored `desktop-qwen3`（Metal/Accelerate），`2–4` 线程 | Apple Silicon 4 线程 Kokoro FP32 `avg_rtf = 0.222` |
| **Windows** | ✅ 已编译验证 | `just_audio_media_kit`（`libmpv`）+ `sherpa-kokoro` + vendored `qwen3-tts`（CPU `Q4K` + `gemm`） | `Decoder12Hz` 提速 `2.34×–2.67×`，`Serena` `RTF ≈ 1.05`；CMake 守卫 `novel_reader_core.dll >= 1MB` |
| **iOS** | ✅ 已真机签装运行（`com.zhangyuchao.novelReader`） | **ORT `1.29.0`（KleidiAI + `allow_spinning=0`）**，`2` 线程 + `QOS_CLASS_USER_INITIATED` | `iPhone 18 Pro Max (iPhone19,7, iOS 27.3)`：`RTF = 0.358`（`32/32 thermal=nominal`，64% 休眠）；已排除 iCloud 备份 |
| **Android** | ✅ 已编包并在 `PLC110` 验证 | **ORT `1.29.0`（KleidiAI + `allow_spinning=0` + 16KB 页对齐）**，8 核 `6` 线程 + `NI=+4` | `PLC110 (MT6991, Android 16)`：峰值内存 `1148 → 810 MB`（-29%），`RTF 0.48–0.57` |

## 快速构建与文档导航

- 四端构建、签名、权限与验收清单：[`RELEASE_CHECKLIST.md`](RELEASE_CHECKLIST.md)
- 系统与软件设计方案 + SLO 指标：[`docs/01_SYSTEM_DESIGN.md`](docs/01_SYSTEM_DESIGN.md)
- 核心架构决策记录（ADR-001 ~ ADR-009）：[`docs/02_ADR.md`](docs/02_ADR.md)
- Rust FFI 接口、模型目录与原生桥接契约：[`docs/03_FFI_AND_MODEL_CONTRACT.md`](docs/03_FFI_AND_MODEL_CONTRACT.md)
- 开发者上手、已知坑位与二期路线图：[`docs/04_HANDOFF_AND_ROADMAP.md`](docs/04_HANDOFF_AND_ROADMAP.md)
