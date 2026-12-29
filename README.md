# 静阅 · Novel Reader（v1.0）

面向 **Android / iOS / macOS / Windows** 的现代化跨平台电子书阅读与本地多角色 AI 听书软件。

## 核心特性

- **跨端阅读器与自绘分页**：TXT（UTF-8 / UTF-16 / GBK / GB18030 自动探测 + 字节偏移按需读章）与 EPUB（正文与内嵌插图提取 + 点击全屏缩放）；Flutter `TextPainter` 自绘单栏 / 宽屏双栏分页；统一触屏与键鼠交互；智能阅读常亮（默认 `5 分钟` 无操作释放，支持系统 / 3 / 5 / 10 分钟 / 常亮）。
- **现代化 UI 与辅助功能**：四套低饱和护眼主题，菜单/弹层/`PopupMenu`/`SnackBar` 全量实时跟随主题；4 色划线高亮、段落笔记、书签（窄屏弹层支持即时删除刷新）；目录打开自动定位当前章（含「当前」标识与「定位当前」浮标）；本章 / 全书搜索（后台 `Isolate` + 防抖，不卡顿朗读与打字）；定时关闭与 iOS / Android / macOS 原生查词桥接。
- **模型按需下载与双引擎本地推理**（仅保留原版高精度权重）：
  - **`kokoro-multi-lang-v1_1-fp32`**（全端，约 `348 MB`~`407 MB`，103 位说话人）：Rust 直调 `sherpa-onnx` C API（`SafeKokoroTts`），恢复 `date-zh.fst` / `number-zh.fst` / `phone-zh.fst` 中文正则化，配合 `sanitize_for_kokoro()` 修复上游 `espeak-ng` 误读标点/符号的怪声问题。
  - **`qwen3-tts-0.6b-customvoice`**（桌面端，约 `2.49 GB` 官方 Safetensors）：纯 Rust **Candle + Metal / Accelerate**，9 种官方音色，确定性 per-speaker seed 与收紧采样参数；支持 ModelScope 国内镜像与 HuggingFace 官方源断点续传。
- **多角色与纯旁白一致性**：底栏拆分为「朗读」与「角色配置」（打开配置自动暂停、关闭后自动续播）；无自定义角色时进入纯旁白模式，严格锁定单一标准音色并跳过引号切分；`book_roles` 按引擎独立存储，提供跨引擎残留角色提示与清理入口。
- **无缝播放、音质与功耗优化**：
  - `ConcatenatingAudioSource(useLazyPreparation: false)` + `MemoryWavAudioSource`（Android / iOS / macOS Debug 零落盘无缝衔接；macOS Release 回退无 fsync 临时文件）。
  - Kokoro 与 Qwen3 均固定 **`1.0x`** 甜点语速合成，由播放端 `AVPlayer` / `ExoPlayer` 保音高变速（切倍速零重合成、直中 12 MB LRU 缓存）。
  - 移动端 Kokoro 采用 `18–55` 字短句合并、`silence_scale: 0.35`、`trim_edge_silence`（保留前 `35ms` / 后 `85ms`）及温和 DSP 管线（`80Hz` 高通、`0.0015 / 0.55` 软噪声门、`12ms` 余弦淡入淡出）。
  - 高低水位迟滞缓冲（常规 `10s / 24s`，高热 `8s / 20s` + 句间 `350ms` 冷却），`didHaveMemoryPressure` 播放中仅清 LRU 缓存不卸载引擎，`AudioSession` 停止时释放焦点并支持系统中断结束自动恢复。

## 平台当前状态与真机实测

| 平台 | 状态 | 推理运行时与线程 | 实测表现 |
| :--- | :--- | :--- | :--- |
| **macOS** | ✅ 已编译运行 | `sherpa-kokoro` + `desktop-qwen3`（Metal/Accelerate），`2–4` 线程 | Apple Silicon 4 线程 Kokoro FP32 `RTF = 0.239` |
| **iOS** | ✅ 已真机签装运行（`com.zhangyuchao.novelReader`） | **ORT `1.29.0`（KleidiAI + `allow_spinning=0`）**，`2` 线程 + `QOS_CLASS_USER_INITIATED` | `iPhone 18 Pro Max (iPhone19,7, iOS 27.3)`：`RTF = 0.358`（`32/32 thermal=nominal`，64% 时间休眠）；已排除 iCloud 备份 |
| **Android** | ✅ 已编包并在 `PLC110` 验证 | **ORT `1.29.0`（KleidiAI + `allow_spinning=0` + 16KB 页对齐）**，8 核 `6` 线程 + `NI=+4` | `PLC110 (MT6991, Android 16)`：升级 1.29.0 后峰值内存 `1148 → 810 MB`（-29%），`RTF 0.48–0.57` |
| **Windows** | ⏳ 待构建与实机验证 | 源码已预留桌面双引擎接口 | 待验证 |

> 注：iOS 最新已安装版本内置轻量 `Documents/tts_perf.log` 用于采集真机 RTF 与热状态；iOS 输入法 `Scan Text` 现象待确认是否为系统级状态。

## 快速构建与文档导航

- 四端构建、签名、权限与验收清单：[`RELEASE_CHECKLIST.md`](RELEASE_CHECKLIST.md)
- 系统与软件设计方案 + SLO 指标：[`docs/01_SYSTEM_DESIGN.md`](docs/01_SYSTEM_DESIGN.md)
- 核心架构决策记录（ADR-001 ~ ADR-008）：[`docs/02_ADR.md`](docs/02_ADR.md)
- Rust FFI 接口、模型目录与原生桥接契约：[`docs/03_FFI_AND_MODEL_CONTRACT.md`](docs/03_FFI_AND_MODEL_CONTRACT.md)
- 开发者上手、已知坑位与二期路线图：[`docs/04_HANDOFF_AND_ROADMAP.md`](docs/04_HANDOFF_AND_ROADMAP.md)
