# 跨平台现代阅读与本地多角色听书软件 — 系统与软件设计方案

**版本**：v1.2（按双端合并后代码库同步）  
**目标平台**：Android / iOS / macOS / Windows  
**核心技术栈**：Flutter（UI 与自绘分页）+ Rust（本地 TTS 推理、DSP 与角色切分，经 `flutter_rust_bridge` 桥接）

## 1. 项目概述与范围边界

### 1.1 产品定位
面向网络小说与长篇阅读场景的现代化跨平台电子书阅读器，强调克制优雅的视觉排版、触屏与键鼠一致的操作体验，以及**纯本地、离线可用的多角色 AI 朗读**能力。软件仅保留**原版高精度模型**（已移除量化 `int8` 模型设计），所有权重均在应用内按需下载并进程内直接加载。

### 1.2 一期已交付与二期演进

| 模块维度 | 当前代码库已交付 | 二期演进预留 |
| :--- | :--- | :--- |
| 平台适配 | Android、iOS、macOS、Windows 四端均已编译验证 | Linux 桌面端 |
| 文档格式 | TXT（全编码 + 零拷贝字节偏移）、EPUB（正文与插图提取） | MOBI / AZW3 / PDF |
| 排版与设置 | `TextPainter` 自绘分页（单栏/大屏双栏）、四套护眼主题、独立全局设置页（中英语言、5 款字体预设、导入 `.ttf/.otf/.ttc`）、智能常亮 | 仿真翻页物理特效 |
| 本地朗读 | 四端 `Kokoro multi-lang 1.1 FP32`（解锁全部 103 位音色）+ 桌面端 vendored `Qwen3-TTS-12Hz-0.6B-CustomVoice`（Candle 0.9 + Metal / CPU `Q4K`） | `Qwen3-TTS 1.7B` / `0.6B-Base` / `ZipVoice` |
| 多角色与读音 | 规则切分 + 纯旁白单音色锁定 + 按引擎独立角色音色表 + 本书自定义读音词典（`book_pronunciations`） | 内嵌 `llama.cpp` 后台整章预分析 |
| 辅助功能 | 划线高亮、笔记、书签、本章/全书异步搜索、原生查词、定时关闭（30s 淡出）、智能听觉回溯、锁屏媒体控制 | 自定义离线词典（MDX/StarDict） |
| 数据与同步 | 本地 SQLite v4（`sqflite` + 桌面端 `sqflite_common_ffi`），预留 `id(UUID)` 与 `updated_at` | WebDAV / iCloud / 局域网多端同步 |

## 2. 系统总体架构

```mermaid
flowchart TB
    subgraph UI["Flutter 跨端应用层 (Android / iOS / macOS / Windows)"]
        Shelf["书架与导入模块"]
        Settings["全局设置 (中英 i18n / 主题 / 字体导入)"]
        Reader["自绘分页阅读器 (TextPainter)"]
        TtsUI["悬浮朗读胶囊 / 悬浮球 / 103音色与读音面板"]
        ModelUI["模型下载与存储管理中心"]
        Platform["原生桥接 (锁屏媒体 / AudioSession / 系统词典 / 热状态 / 阅读常亮 / iCloud 排除备份)"]
    end

    subgraph Data["本地持久化层"]
        DB["SQLite v4 (sqflite / sqflite_common_ffi)"]
        FS["本地文件存储 (原书 / 封面 / 自定义字体 / 模型权重 / tts_perf.log)"]
    end

    subgraph Bridge["FFI 桥接层 (flutter_rust_bridge 2.7.0)"]
        API["异步命令、SYNTH_EPOCH 取消与 WAV 字节流"]
    end

    subgraph Core["Rust 核心引擎层 (novel_reader_core)"]
        Role["多角色规则切分 (role_engine)"]
        DSP["文本清洗 / 保守静音裁剪 / RMS 均衡 / 舒适底噪 (dsp.rs)"]
        subgraph TTS["统一 TtsEngine Trait"]
            Kokoro["KokoroEngine (sherpa-onnx C API + ORT 1.29.0)"]
            Qwen["Qwen3CustomVoiceEngine (vendored qwen3-tts 0.3.0 + Candle 0.9)"]
        end
    end

    Shelf --> DB
    Settings --> DB
    Reader --> DB
    Reader --> Platform
    TtsUI --> Platform
    Reader --> API
    TtsUI --> API
    ModelUI --> FS
    API --> Role
    Role --> TTS
    TTS --> DSP
    TTS --> FS
```

### 架构关键约束
1. **零外部依赖**：推理运行时（Android/iOS `ORT 1.29.0` + 补丁版 `sherpa-onnx`；macOS `sherpa-onnx` + `Candle` Metal；Windows `sherpa-onnx` + `Candle` CPU `Q4K` + `just_audio_media_kit`）随应用打包，下载模型即可离线运行。
2. **异步非阻塞与可取消合成**：全书搜索在 Dart `Isolate.run` 中执行；Rust 推理运行在独立工作线程并调低优先级（Android `NI=+4`、iOS `QOS_CLASS_USER_INITIATED`）；通过 `SYNTH_EPOCH` 原子版本号支持切句/换角色/暂停时即时取消在途 Qwen3 推理。
3. **内存与生命周期保护**：
   - `didHaveMemoryPressure()` 始终清空 12 MB `TtsAudioLruCache`，**但正在播放时绝不卸载 Rust 引擎**（避免后台触发 `AnyhowException`）。
   - 停止听书后按引擎体量自动释放权重：`Qwen3` 闲置 **`60s`**、`Kokoro` 闲置 **`120s`**；且合成前 `_ensureEngineLoaded()` 具备自动重载兜底。

## 3. 统一文档模型与格式解析

- **三级坐标**：`Location = (chapter_idx, paragraph_idx, char_offset)`。
- **TXT 解析**：按 UTF-8 BOM → UTF-16LE/BE → 严格 UTF-8 → `fast_gbk` 探测编码并规范化为 UTF-8，SQLite `chapters` 仅存 `(content_offset, content_len)`，`RandomAccessFile` 按需读章。
- **EPUB 解析**：解析 `container.xml` → `content.opf` → `nav.xhtml` / `toc.ncx`，清洗提取语义段落与插图块。

## 4. 阅读器排版与统一交互规范

- **自适应栏数**：`< 840dp` 单栏，`>= 840dp` 支持居中单栏或双栏对开分页。
- **主题、字体与语言**：纯白 / 暖宣纸 / 雾灰绿 / 深邃墨黑四套低饱和色板，全部浮层与下载提示条实时跟随主题；独立 `SettingsPage` 支持运行时切换简体中文 / English / 跟随系统，内置「系统默认」+ 5 款预设及自定义 `.ttf`/`.otf`/`.ttc` 字体导入。
- **工具栏与悬浮朗读**：
  - 开书默认纯净阅读模式（停止其他书残留朗读）；顶/底栏 4 秒无操作自动淡出；**已移除段落左侧悬停圆形播放按钮**，保留底栏与右键/长按菜单「从此处朗读」。
  - 目录/书签/笔记：宽屏（`>= 840dp`）左侧毛玻璃侧栏，窄屏底部居中 `DraggableScrollableSheet`（`StatefulBuilder` 即时刷新删除）；打开目录自动定位当前章（固定 `itemExtent: 48.0`）。
  - 底栏拆分「朗读」与「角色配置」；精简悬浮朗读菜单 4.5 秒无操作自动缩为右侧可上下拖动贴边悬浮球；打开「角色配置」自动暂停、关闭后自动续播。
  - 划词悬浮菜单提供**「朗读 / 查询 / 读音 / 复制 / 笔记」**（选中 `≤ 16` 字单行词时显示「读音」）。
- **智能屏幕常亮、后台省电与键盘焦点**：默认 `5 分钟` 无操作释放常亮；`!_appInForeground` 时跳过自动跟页重绘；`Focus.onKeyEvent` 在任意输入框聚焦时放行按键。
- **系统原生查词**：`com.novelreader/system_dictionary`（iOS `UIReferenceLibraryViewController`、macOS Dictionary Services、Android `ACTION_PROCESS_TEXT`）。

## 5. 本地多角色 TTS 与音频调度子系统

### 5.1 双引擎技术规格

| 维度 | Kokoro multi-lang 1.1 FP32 | Qwen3-TTS 0.6B CustomVoice |
| :--- | :--- | :--- |
| 模型标识 | `kokoro-multi-lang-v1_1-fp32` | `qwen3-tts-0.6b-customvoice` |
| 推理后端 | `sherpa-onnx` C API（`SafeKokoroTts`），Android/iOS 使用 **ORT 1.29.0 + KleidiAI + `allow_spinning=0`** | vendored `qwen3-tts 0.3.0` / `Candle 0.9`（macOS Metal/Accelerate；Windows CPU `Q4K` + 零 `im2col` `gemm`） |
| 权重体积 | FP32 约 `348 MB`~`407 MB`（含词典与 FST） | 官方 Safetensors 约 `2.49 GB` |
| 音色池 | **全部 103 说话人已解锁**（21 位精选推荐 + 10 位英文推荐，支持搜索/筛选/星标收藏） | 官方 9 种精品多语种音色（默认首选 `Serena`，确定性 `seed: 42 + speaker_idx`） |
| 采样与调速 | 固定 `1.0x` 合成 + 播放端保音高变速；`silence_scale: 0.75`（防止 `ScaleSilence` 节奏倒挂） | 固定 `1.0x` 合成 + 播放端保音高变速；`temperature: 0.35, top_k: 12, top_p: 0.70, rep_penalty: 1.12`；`non_streaming_mode=True`；`SYNTH_EPOCH` 可取消 |

### 5.2 多角色、纯旁白与自定义读音词典
- **`book_roles` 按 `engine_kind` 独立存储**；无自定义角色时强制 `splitDialogue: false` 锁定单一旁白音色。
- **`book_pronunciations`**：按最长匹配单次替换（`pronunciation_dict.dart`），仅在送入 TTS 与构造 `cacheKey` 前应用，不影响 UI 显示与高亮偏移。

### 5.3 无缝播放、缓冲与 DSP 管线
- **无缝队列播放**：Android / iOS / macOS Debug 通过 `ConcatenatingAudioSource(useLazyPreparation: false)` + `MemoryWavAudioSource`；macOS Release 回退无 fsync 临时 WAV；Windows 通过补丁版 `just_audio_media_kit`（忽略 `completed=false`、历史进度过滤与自适应排空缓冲）防提前跳句。
- **防竞态准则**：`reloadRoles`、`togglePlayPause`、`skipNext/Prev` 与 `stop` 均**先递增 `_sessionNonce` 再取消在途合成/completer**。
- **高低水位迟滞缓冲**：移动端 Kokoro 常态 `10s / 24s`（最多 8 句）；高热 `8s / 20s`（最多 6 句 + `350ms` 冷却）；桌面 / Qwen3 `6s / 12s`（最多 2 句）。
- **分句与合并**：Rust 硬上限 `80` 字；Kokoro 全平台 `18–55` 字合并；Windows Qwen3 `<20 → 48` 字合并且禁用首句快切，降低孤立短句触发副语言笑声的概率。
- **清洗、呼吸留白与 DSP（`rust/src/tts/dsp.rs`）**：
  - `sanitize_for_kokoro()` / `sanitize_for_qwen3()`：防止 `espeak-ng` 误读符号与 Qwen3 幻觉语气词。
  - `trim_edge_silence_conservative(0.0012)` + `kokoro_outer_tail_ms`：保护轻柔句尾字音与跨段排空。
  - 分层呼吸停顿 `pause_ms_after_chunk`（`…` `320ms` / `。！？` `240ms` / `；` `190ms` / `，、` `120ms`）+ 约 `-65 dBFS` 确定性舒适底噪 `generate_comfort_noise`。
  - `process_pcm`：`80Hz` 高通 + 温和软噪声门（`0.0015 / 0.55`）+ **RMS 有效响度均衡（`0.085` ≈ `-21.4 dBFS`）与 `tanh` 软拐点限幅** + `12ms` 余弦淡入淡出。
- **智能听觉回溯与睡眠淡出**：暂停 ≥10 分钟或系统中断恢复时回退至句首并 `300ms` 渐入；睡眠定时器最后 `30s` 平滑淡出至 `0.0`，取消/停止时恢复 `1.0`。

## 6. 本地数据存储（SQLite v4）

核心表：`books`、`chapters`、`annotations`、`book_roles`（按 `engine_kind` 隔离）、`book_pronunciations`（v4 新增，含 `onUpgrade` 无损迁移）、`chapter_role_segments`（二期预留）、`model_packages`。

## 7. 工程目录结构

```text
novel_reader/
├── lib/
│   ├── main.dart                      # Rust 初始化、主题（含 snackBarTheme）、内存压力策略
│   ├── core/
│   │   ├── database/                  # SQLite v4 表与 DAO（含 book_pronunciations）
│   │   ├── i18n/                      # 运行时中英文切换 (app_locale.dart)
│   │   ├── parser/                    # TXT 零拷贝解析、EPUB 提取
│   │   ├── platform/                  # audio_handler, screen_awake, system_dictionary, thermal_monitor
│   │   └── theme/                     # 4 套主题、字体预设与自定义导入 (reader_fonts.dart)
│   └── features/
│       ├── bookshelf/                 # 书架、导入、编辑与搜索
│       ├── settings/                  # 独立全局设置页 (settings_page.dart)
│       ├── reader/                    # 自绘分页、目录定位、搜索 Isolate、划词「读音」/笔记/书签
│       ├── tts_player/                # 无缝队列、智能回溯、睡眠淡出、103 音色搜索收藏、发音词典
│       └── model_manager/             # 清单、断点续传下载、iOS 排除备份
├── rust/
│   ├── build.rs                       # iOS 自动链接 UIKit / Network
│   ├── third_party/qwen3-tts/         # vendored qwen3-tts 0.3.0 (cpu_ops Q4K + gemm 零 im2col)
│   └── src/
│       ├── api/mod.rs                 # FRB 导出接口（含 cancel_synthesis）
│       ├── role_engine/mod.rs         # 分句（<=80字）与规则角色切分
│       └── tts/                       # engine.rs, kokoro.rs, qwen3_custom.rs, dsp.rs
├── third_party/just_audio_media_kit/  # Windows libmpv 播放补丁
├── native_bridges/{android,ios,macos}/# 系统查词、常亮、热状态原生插件模板
├── scripts/                           # build_{android,ios}_sherpa_ort129.sh, build_{android,ios,macos}_rust.sh
├── android/third_party/sherpa_ort129/ # 预置 Android ORT 1.29.0 + 补丁版 sherpa-onnx
└── ios/third_party/sherpa_ort129/     # 预置 iOS ORT 1.29.0 + 补丁版 sherpa-onnx
```

## 8. 实测性能基线（SLO）

| 维度 | 指标 | 实测结果 |
| :--- | :--- | :--- |
| macOS Kokoro | Apple Silicon 4 线程（10 句回归基准） | **`avg_rtf = 0.222`**、`cps_cv = 12.6%`、`active_rms_std = 0.0006`、`total_clipped = 0` |
| Windows Qwen3 | CPU `Q4K` + 零 `im2col` `gemm` | `Decoder12Hz` 提速 **`2.34×–2.67×`**，`Serena` 独立合成 **`RTF ≈ 1.05`** |
| iOS Kokoro | `iPhone 18 Pro Max (iPhone19,7, iOS 27.3)` · `ORT 1.29.0` · 2t · `QOS_CLASS_USER_INITIATED` | 加权 **`RTF = 0.358`**（32 句/166s 音频），**`32/32 thermal=nominal`**，超 64% 时间休眠 |
| Android Kokoro | `PLC110 (MT6991, Android 16)` · `ORT 1.29.0` · 6t · `allow_spinning=0` | **`RTF = 0.48–0.57`**；峰值内存 `VmHWM` **`810 MB`**（较 ORT 1.17.1 **-29%**） |
| 音频与内存基线 | 采样率 / RMS 目标 / 舒适底噪 / LRU / 闲置卸载 | `24kHz` / `0.085`（-21.4 dBFS）/ `-65 dBFS` / `12 MB` / Qwen3 `60s`、Kokoro `120s` |
