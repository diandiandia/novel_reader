# 跨平台现代阅读与本地多角色听书软件 — 系统与软件设计方案

**版本**：v1.1（按当前代码库同步）  
**目标平台**：Android / iOS / macOS / Windows  
**核心技术栈**：Flutter（UI 与自绘分页）+ Rust（本地 TTS 推理、DSP 与角色切分，经 `flutter_rust_bridge` 桥接）

## 1. 项目概述与范围边界

### 1.1 产品定位
面向网络小说与长篇阅读场景的现代化跨平台电子书阅读器，强调克制优雅的视觉排版、触屏与键鼠一致的操作体验，以及**纯本地、离线可用的多角色 AI 朗读**能力。软件仅保留**原版高精度模型**（已移除量化 `int8` 模型设计），所有权重均在应用内按需下载并进程内直接加载。

### 1.2 一期已交付与二期演进

| 模块维度 | 当前代码库已交付 | 二期演进预留 |
| :--- | :--- | :--- |
| 平台适配 | Android、iOS、macOS 已实机/真机验证；Windows 源码预留 | Windows 实机构建、Linux 桌面端 |
| 文档格式 | TXT（全编码 + 零拷贝字节偏移）、EPUB（正文与插图提取） | MOBI / AZW3 / PDF |
| 排版与阅读 | `TextPainter` 自绘分页（单栏/大屏双栏）、四套护眼主题、智能屏幕常亮 | 仿真翻页物理特效、自定义字体导入 |
| 本地朗读 | 四端 `Kokoro multi-lang 1.1 FP32` + 桌面端 `Qwen3-TTS-12Hz-0.6B-CustomVoice`（Candle + Metal） | `Qwen3-TTS 1.7B` / 音色克隆（`Base`） |
| 多角色分析 | 规则切分 + 纯旁白单音色锁定 + 按引擎独立角色音色表 | 内嵌 `llama.cpp` 后台整章预分析 |
| 辅助功能 | 划线高亮、笔记、书签、本章/全书异步搜索、系统原生查词、定时关闭、锁屏媒体控制 | 自定义离线词典（MDX/StarDict） |
| 数据与同步 | 本地 SQLite（`sqflite` + 桌面端 `sqflite_common_ffi`），预留 `id(UUID)` 与 `updated_at` | WebDAV / iCloud / 局域网多端同步 |

## 2. 系统总体架构

系统严格遵循 **UI 表现层与核心计算层解耦** 的设计原则：

```mermaid
flowchart TB
    subgraph UI["Flutter 跨端应用层 (Android / iOS / macOS / Windows)"]
        Shelf["书架与导入模块"]
        Reader["自绘分页阅读器 (TextPainter)"]
        TtsUI["悬浮朗读胶囊 / 悬浮球 / 角色音色面板"]
        ModelUI["模型下载与存储管理中心"]
        Platform["原生桥接 (锁屏媒体 / AudioSession / 系统词典 / 热状态 / 阅读常亮 / iCloud 排除备份)"]
    end

    subgraph Data["本地持久化层"]
        DB["SQLite (sqflite / sqflite_common_ffi)"]
        FS["本地文件存储 (原书 / 封面 / 模型权重 / tts_perf.log)"]
    end

    subgraph Bridge["FFI 桥接层 (flutter_rust_bridge 2.7.0)"]
        API["异步命令与 WAV 字节流"]
    end

    subgraph Core["Rust 核心引擎层 (novel_reader_core)"]
        Role["多角色规则切分 (role_engine)"]
        DSP["文本清洗 / 静音裁剪 / DSP 后处理 (dsp.rs)"]
        subgraph TTS["统一 TtsEngine Trait"]
            Kokoro["KokoroEngine (sherpa-onnx C API + ORT 1.29.0)"]
            Qwen["Qwen3CustomVoiceEngine (Candle + Metal/Accelerate, 桌面端)"]
        end
    end

    Shelf --> DB
    Reader --> DB
    Reader --> Platform
    TtsUI --> Platform
    Reader --> API
    TtsUI --> API
    ModelUI --> FS
    API --> Role
    Role --> TTS
    TTS --> DSP
    DSP --> Platform
    TTS --> FS
```

### 架构关键约束
1. **零外部依赖**：推理运行时（Android/iOS `ORT 1.29.0` + 补丁版 `sherpa-onnx`；macOS `sherpa-onnx` + `Candle` Metal）随应用打包，下载模型即可离线运行。
2. **异步非阻塞**：文档全书搜索在 Dart `Isolate.run` 中以单 `RandomAccessFile` 句柄执行；Rust 推理运行在独立工作线程并调低优先级（Android `NI=+4`、iOS `QOS_CLASS_USER_INITIATED`），保障 UI 120Hz 流畅。
3. **内存与生命周期保护**：
   - `didHaveMemoryPressure()` 始终清空 12 MB `TtsAudioLruCache`，**但正在播放时绝不卸载 Rust 引擎**（避免后台触发 `AnyhowException`）。
   - 停止听书后按引擎体量自动释放权重：`Qwen3` 闲置 **`60s`**、`Kokoro` 闲置 **`120s`**；且合成前 `_ensureEngineLoaded()` 具备自动重载兜底。

## 3. 统一文档模型与格式解析

- **三级坐标**：`Location = (chapter_idx, paragraph_idx, char_offset)`。
- **TXT 解析**：按 UTF-8 BOM → UTF-16LE/BE → 严格 UTF-8 → `fast_gbk` 探测编码并规范化为 UTF-8，SQLite `chapters` 仅存 `(content_offset, content_len)`，`RandomAccessFile` 按需读章。
- **EPUB 解析**：解析 `container.xml` → `content.opf` → `nav.xhtml` / `toc.ncx`，清洗提取语义段落与插图块。

## 4. 阅读器排版与统一交互规范

- **自适应栏数**：`< 840dp` 单栏，`>= 840dp` 支持居中单栏或双栏对开分页。
- **主题同步**：纯白 / 暖宣纸 / 雾灰绿 / 深邃墨黑四套低饱和色板，通过 `ThemeData`（`bottomSheetTheme`、`dialogTheme`、`popupMenuTheme`、`snackBarTheme`）与 `Consumer` 实时同步全部浮层与下载提示条。
- **工具栏与悬浮朗读**：
  - 开书默认纯净阅读模式（停止其他书的残留朗读）；顶/底栏 4 秒无操作自动淡出。
  - 目录/书签/笔记：宽屏（`>= 840dp`）左侧毛玻璃侧栏，窄屏底部居中 `DraggableScrollableSheet`（`StatefulBuilder` 即时刷新删除）；打开目录自动定位当前章（固定 `itemExtent: 48.0`，O(1) 跳转至视口 ~30% 处，滚离后显示「定位当前」浮标）。
  - 底栏拆分「朗读」与「角色配置」；精简悬浮朗读菜单 4.5 秒无操作自动缩为右侧可上下拖动贴边悬浮球；打开「角色配置」自动暂停朗读，关闭后若之前正在播报则自动续播。
- **搜索与快捷键**：`Focus.onKeyEvent` 拦截空格/方向键/翻页键，任意输入框聚焦时一律放行；搜索带 IME composing 守卫与防抖（本章 `140ms` / 全书 `280ms`）。
- **智能屏幕常亮**：`ScreenKeepAwakeMode`（`system` / `min3` / `min5` 默认 / `min10` / `always`），触摸/翻页/朗读自动翻页/回前台续期，超时、退后台或退出阅读页即释放。
- **退后台省电**：`!_appInForeground` 时跳过 `ReaderPage` 自动跟页 `setState()` 与常亮续期，回前台一次性对齐到当前播放句所在页。
- **划线笔记输入**：打开笔记弹窗前先释放阅读页焦点并等待悬浮菜单路由退场，弹窗内以独立 `FocusNode` 在路由动画完成后请求焦点并辅以 `onTap` 兜底唤起键盘。
- **系统原生查词**：`com.novelreader/system_dictionary`（iOS `UIReferenceLibraryViewController`、macOS Dictionary Services、Android `ACTION_PROCESS_TEXT`）。

## 5. 本地多角色 TTS 与音频调度子系统

### 5.1 统一引擎抽象（`rust/src/tts/engine.rs`）

```rust
pub enum TtsEngineKind {
    KokoroV11,         // 四端通用
    Qwen3Tts06BCustom, // 仅 Windows / macOS 桌面端
}

pub trait TtsEngine: Send + Sync {
    fn kind(&self) -> TtsEngineKind;
    fn sample_rate(&self) -> u32; // 统一 24000 Hz
    fn list_voices(&self) -> Vec<VoiceProfile>;
    fn synthesize(&self, req: &SynthesisRequest) -> Result<SynthesizedAudio>;
}
```

### 5.2 双引擎技术规格

| 维度 | Kokoro multi-lang 1.1 FP32 | Qwen3-TTS 0.6B CustomVoice |
| :--- | :--- | :--- |
| 模型标识 | `kokoro-multi-lang-v1_1-fp32` | `qwen3-tts-0.6b-customvoice` |
| 推理后端 | `sherpa-onnx` C API（`SafeKokoroTts`），Android/iOS 使用 **ORT 1.29.0 + KleidiAI + `allow_spinning=0`** | 纯 Rust `Candle`（Apple Silicon Metal + Accelerate，其余平台 CPU） |
| 权重体积 | FP32 约 `348 MB`~`407 MB`（含词典与 FST） | 官方 Safetensors 约 `2.49 GB` |
| 音色池 | 103 说话人（精选 9 个常用中文/英文音色） | 官方 9 种精品多语种音色（确定性 `seed: 42 + speaker_idx`） |
| 采样与调速 | 固定 `1.0x` 合成 + 播放端保音高变速；`silence_scale: 0.35` | 固定 `1.0x` 合成 + 播放端保音高变速；`temperature: 0.35, top_k: 12, top_p: 0.70, rep_penalty: 1.12` |

### 5.3 多角色与纯旁白调度
- **`book_roles` 按 `engine_kind` 独立存储**；切引擎后自动重载当前引擎角色表，角色配置页提示另一引擎的残留角色并提供一键清空。
- **纯旁白模式**：当不存在自定义角色时，`RuleBasedRoleSplitter.splitChapter(..., splitDialogue: false)` 跳过引号拆分，全文严格锁定单一旁白音色。
- **多角色模式**：仅在引号外叙述文本中识别说话人（避免台词里的人名误抢音色），未匹配说话人统一回退「旁白」。

### 5.4 无缝播放、缓冲与 DSP 管线
- **无缝队列播放**：Android / iOS / macOS Debug 通过 `ConcatenatingAudioSource(useLazyPreparation: false)` + `MemoryWavAudioSource` 串联内存 WAV 流，消除每句重建播放器导致的停顿；`sequenceStateStream` 基于 `_SegmentAudioTag(nonce, queueIdx, durationMs)` 精确同步高亮与锁屏信息，并串行裁剪已播前缀防长章内存增长；macOS Release 回退无 fsync 临时 WAV。
- **高低水位迟滞缓冲**：
  - 移动端 Kokoro（常态）：低水位 **`10s`**、高水位 **`24s`**、最多 `8` 句；攒满后推理线程完全休眠。
  - 高热状态（`serious` / `critical`）：**`8s / 20s`**、最多 `6` 句，且余量 `>= 8s` 时每句后主动休眠 `350ms` 利于散热。
  - 桌面 / Qwen3：`6s / 12s`、最多 `2` 句。
- **分句与合并**：Rust 侧硬上限 `MAX_TTS_SENTENCE_CHARS = 80`；移动端 Kokoro 使用 `maxChars: 55` 并经 `mergeShortSegments(minChars: 18, maxMergedChars: 55)` 合并同段同角色碎句，减少段间重起调。
- **文本清洗与 DSP（`rust/src/tts/dsp.rs`）**：
  - `sanitize_for_kokoro()`：保留数字语境下的 `:`、`/`、`$`、`%`、`+`、`=` 供 FST 正则化，将 `！`/`!` → `。`、非数字冒号 → `，`、剥离会被 `espeak-ng` 念成英文词的独立符号。
  - `trim_edge_silence()`：阈值 `0.004`，保留前 **`35ms`** / 后 **`85ms`** 自然余音，缩小短句与长句的语速落差。
  - 可开关 DSP：`80Hz` 高通滤波 + 温和软噪声门（`threshold: 0.0015`、`attenuation: 0.55`）+ 峰值限幅（`0.92`）+ **`12ms`** 余弦淡入淡出。
- **音频会话与中断**：`AudioSessionConfiguration.speech()`，`stop()` 时调用 `setActive(false, notifyOthersOnDeactivation)` 归还焦点；支持系统中断（电话/闹钟）结束自动恢复（仅限系统打断暂停场景）。

## 6. 模型管理与存储合规

- HTTP Range 断点续传（含 `416` 自动重下）、跳过已完整文件、独立 `Isolate` 解压与完整性校验。
- iOS `Documents/models/` 通过 `NSURLIsExcludedFromBackupKey`（`isExcludedFromBackup = true`）排除 iCloud 备份。

## 7. 本地数据存储（`sqflite` + `sqflite_common_ffi`）

核心表包括 `books`、`chapters`、`annotations`（承载书签/高亮/笔记）、`book_roles`（按 `engine_kind` 隔离）、`chapter_role_segments`（二期预留）及 `model_packages`，主键使用 UUID v4 并预留 `updated_at` / `is_deleted`。

## 8. 工程目录结构

```text
novel_reader/
├── lib/
│   ├── main.dart                      # Rust 初始化、主题（含 snackBarTheme）、内存压力策略
│   ├── core/
│   │   ├── theme/                     # 4 套主题、排版与常亮模式持久化
│   │   ├── database/                  # sqflite / FFI 表与 DAO
│   │   ├── parser/                    # TXT 零拷贝解析、EPUB 提取
│   │   └── platform/                  # audio_handler, screen_awake, system_dictionary, thermal_monitor
│   └── features/
│       ├── bookshelf/                 # 书架、导入、编辑与搜索
│       ├── reader/                    # 自绘分页、目录定位、搜索 Isolate、笔记/书签/菜单
│       ├── tts_player/                # 无缝队列调度、10s/24s 缓冲、角色面板、12MB LRU 缓存
│       └── model_manager/             # 清单、断点续传下载、iOS 排除备份
├── rust/
│   ├── build.rs                       # iOS 自动链接 UIKit / Network
│   └── src/
│       ├── api/mod.rs                 # FRB 导出接口
│       ├── role_engine/mod.rs         # 分句（<=80字）与规则角色切分
│       └── tts/                       # engine.rs, kokoro.rs, qwen3_custom.rs, dsp.rs
├── native_bridges/{android,ios,macos}/# 系统查词、常亮、热状态原生插件模板
├── scripts/                           # build_{android,ios}_sherpa_ort129.sh, build_{android,ios,macos}_rust.sh
├── android/third_party/sherpa_ort129/ # 预置 Android ORT 1.29.0 + 补丁版 sherpa-onnx
└── ios/third_party/sherpa_ort129/     # 预置 iOS ORT 1.29.0 + 补丁版 sherpa-onnx
```

## 9. 实测性能基线（SLO）

| 维度 | 指标 | 实测结果（原版 Kokoro FP32，不换模型） |
| :--- | :--- | :--- |
| macOS 吞吐 | Apple Silicon 4 线程 | **`RTF = 0.239`**（快于实时 4.2×） |
| iOS 吞吐与散热 | `iPhone 18 Pro Max (iPhone19,7, iOS 27.3)` · `ORT 1.29.0` · 2 线程 · `QOS_CLASS_USER_INITIATED` | 加权 **`RTF = 0.358`**（范围 `0.334–0.465`，32 句/166s 音频），**`32/32 thermal=nominal`**，超 64% 时间休眠（每轮连睡 `11–23s`） |
| Android 吞吐与内存 | `PLC110 (MT6991, Android 16)` · `ORT 1.29.0` · 6 线程 · `allow_spinning=0` | **`RTF = 0.48–0.57`**（相比旧 2 线程 `1.398` 提速 **2.5–2.9×**）；峰值内存 `VmHWM` **`810 MB`**（相比 ORT 1.17.1 `1148 MB` **-338 MB / -29%**） |
| 音频参数基线 | 采样率 / 淡入淡出 / 高通 / 噪声门 / 边静音裁剪 / `silence_scale` | `24kHz` / `12ms` / `80Hz` / `0.0015 / 0.55` / 前 `35ms` 后 `85ms` / `0.35` |
| 内存策略 | LRU 音频缓存 / 闲置卸载 | `12 MB` / Qwen3 `60s`、Kokoro `120s`（播放中绝不因内存压力卸载） |
