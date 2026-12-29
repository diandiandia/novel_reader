# 跨平台现代阅读与本地多角色听书软件 — 系统与软件设计方案

**版本**：v1.0（M1–M4 交付基线，对应 `pubspec.yaml` `1.0.0+4`）  
**目标平台**：Android / iOS / Windows / macOS  
**核心技术栈**：Flutter（UI、解析、下载、自绘分页与播放调度）+ Rust（本地 TTS 推理、DSP 后处理与规则多角色切分，经 `flutter_rust_bridge` 2.7.0 桥接）

## 1. 项目概述与范围边界

### 1.1 产品定位
面向网络小说与长篇阅读场景的现代化跨平台电子书阅读器，强调克制优雅的视觉排版、触屏与键鼠一致的操作体验，以及**纯本地、离线可用的多角色 AI 朗读**能力。软件主程序保持轻量，所有 AI 语音模型均在应用内按需下载并进程内直接加载，无需用户配置外部 Python 环境或独立后端服务。

### 1.2 一期（M1–M4 已交付）与二期边界

| 模块维度 | 一期（已交付） | 二期演进预留 |
| :--- | :--- | :--- |
| 平台适配 | Android、iOS、Windows、macOS 四端统一代码库（Windows 与 macOS 已实测跑通） | Linux 桌面端适配 |
| 文档格式 | TXT（UTF-8/UTF-16/`fast_gbk` 探测 + 字节偏移按需读章）、EPUB（正文与插图提取） | Big5 增强、MOBI / AZW3 / PDF |
| 排版与设置 | 自绘分页引擎（单栏/大屏双栏）、四套护眼主题、**全局设置页**、**自定义字体导入（`.ttf/.otf/.ttc`）**、**中英文/跟随系统界面切换** | 仿真翻页物理特效、后台预分页、EPUB 复杂表格/脚注 |
| 本地朗读 | 全端 `Kokoro multi-lang 1.1`（精选 23 音色）+ 桌面端 **`Qwen3-TTS-12Hz-0.6B-CustomVoice`**（9 音色，纯 Rust Candle，已上线） | 评估 `Qwen3-TTS-0.6B-Base`、`ZipVoice` 或 `1.7B-CustomVoice`（`instruct`） |
| 多角色分析 | 规则切分（旁白/对话）+ 上下文引导词匹配 + 本书角色音色表（默认纯旁白锁定） | 内嵌 `llama.cpp` 运行 `Qwen3-0.6B/1.7B` GGUF 后台整章预分析 |
| 辅助功能 | 划线高亮、笔记、书签、系统原生查词（Windows 为轻量回退）、定时关闭、锁屏与媒体栏控制 | 自定义离线词典（MDX/StarDict） |
| 数据与同步 | 纯本地 SQLite（`sqflite` + 桌面端 `sqflite_common_ffi`），主表预留 UUID 与 `updated_at` | WebDAV / iCloud / 局域网多端同步（补齐 `book_roles.is_deleted`） |

## 2. 系统总体架构

系统遵循 **UI 交互/IO 编排与计算密集推理分离** 的设计原则：Flutter 负责跨端渲染、自绘分页、书籍解析（`BookParser`）、模型下载解压（`ModelManagerService`）与音频播放队列（`just_audio` / `just_audio_media_kit`）；Rust 负责本地神经网络 TTS 推理、文本清洗、DSP 后处理与规则多角色切分。

```mermaid
flowchart TB
    subgraph UI["Flutter 跨端应用层 (Android / iOS / Windows / macOS)"]
        Shelf["书架与导入模块 (BookshelfPage)"]
        Settings["全局设置页 (语言 / 主题 / 字体 / 模型入口)"]
        Reader["自绘分页阅读器 (TextPainter)"]
        Input["统一交互控制器 (Touch / Mouse / Keyboard)"]
        TtsUI["TtsController / 悬浮听书菜单 / 角色面板"]
        ModelUI["模型中心与下载器 (HTTP Range + Isolate 解压)"]
        Platform["系统原生桥接 (audio_service / 系统词典 / 温控)"]
    end

    subgraph Data["本地持久化层"]
        DB["SQLite (sqflite + sqflite_common_ffi)"]
        Prefs["SharedPreferences (语言 / 主题 / 自定义字体 / 引擎偏好)"]
        FS["本地文件存储 (原书 / 导入字体 / 模型权重 / 试听音频)"]
    end

    subgraph Bridge["FFI 桥接层 (flutter_rust_bridge 2.7.0)"]
        API["同步/异步命令接口 (rust/src/api/mod.rs)"]
    end

    subgraph Core["Rust 核心引擎层 (novel_reader_core)"]
        Role["规则多角色切分 (role_engine/mod.rs)"]
        DSP["文本清洗 / 静音裁剪 / RMS 均衡 / WAV 编码 (tts/dsp.rs)"]
        subgraph TTS["统一 TtsEngine Trait"]
            Kokoro["KokoroEngine (sherpa-rs-sys C API, 四端)"]
            Qwen["Qwen3CustomVoiceEngine (Candle + gemm, 桌面端)"]
        end
    end

    Shelf --> DB
    Settings --> Prefs
    Settings --> FS
    Reader --> Input
    Reader --> DB
    Reader --> Platform
    TtsUI --> Platform
    TtsUI --> Prefs
    ModelUI --> DB
    ModelUI --> FS
    TtsUI --> API
    API --> Role
    API --> TTS
    TTS --> DSP
    TTS --> FS
```

### 架构关键约束
1. **零外部依赖**：推理运行时（`sherpa-onnx` C API / `onnxruntime` / 纯 Rust Candle）随应用静态或动态打包，用户下载模型权重后进程内直接加载。
2. **异步非阻塞与取消机制**：Rust 推理通过 `flutter_rust_bridge` 在工作线程执行；Qwen3 推理内置 `SYNTH_EPOCH` 全局代次取消机制（哨兵文本 `__NOVEL_READER_CANCEL__`），切句、换角色或卸载引擎时立即中断旧合成。
3. **内存隔离**：模型按需加载（Lazy Load），切换引擎时先卸载旧权重再加载新权重；停止听书空闲超时后自动释放常驻权重（**Qwen3 `60s`、Kokoro `120s`**）。

## 3. 统一文档模型与格式解析子系统（Dart 侧 `lib/core/parser/`）

为保证「阅读排版」「划线定位」「任意位置起播」「朗读高亮跟随」共用同一套坐标体系，所有导入书籍归一化为三级寻址结构：

### 3.1 三级统一坐标模型
`Location = (chapter_idx, paragraph_idx, char_offset)`

- **Chapter（章节）**：章节索引、标题、原文定位（TXT 为字节偏移量与长度，EPUB 存储提取正文）。
- **Paragraph（段落）**：分为 `TextParagraph`（正文/标题/引用）和 `ImageBlock`（插图）。
- **Sentence（句子）**：在段落内按中文标点与引号边界切分，记录 `[start_char, end_char)` 区间，供 TTS 合成与屏幕高亮对齐。

### 3.2 TXT 解析策略
- **编码自动探测**：`BookParser._decodeTextBytes` 按 `UTF-8 BOM → UTF-16LE/BE → 严格 UTF-8 → fast_gbk` 顺序探测解码并写为规范化 UTF-8 缓存。
- **零拷贝分章索引**：导入时扫描常见章节标题正则，将每章 `(content_offset, content_len)` 存入 SQLite `chapters` 表，打开章节时按字节区间按需读取。

### 3.3 EPUB 解析策略
- 使用 Dart `archive` 与 `xml` 解析 `META-INF/container.xml` → `content.opf` → `nav.xhtml` / `toc.ncx`。
- 提取章节语义节点与内嵌插图路径，生成统一的 `ParagraphNode` 列表。

## 4. 自绘分页引擎与现代化 UI/交互规范

### 4.1 Flutter 自绘分页引擎
放弃重型 WebView，采用 Flutter `TextPainter` 实现高可控性的原生分页引擎（`lib/features/reader/pagination/pagination_engine.dart`）：

- **自适应栏数**：`< 840dp` 单栏分页；`>= 840dp` 支持居中单栏（最佳行宽约 35–42 字）或双栏对开分页。
- **精确排版与句级高亮**：按当前视口、字体、字号、行高（默认 `1.8`）与段间距实时分页；朗读推送 `(paragraph_idx, start_char, end_char)` 时在底层绘制「聚光灯式」句级高亮并自动跨页。

### 4.2 现代化视觉语言、全局设置与主题色板
采用大留白、低饱和纸感色板与轻度毛玻璃浮层（BackdropFilter）；**字体管理与软件语言属于全局配置**，已统一收敛至独立 [`SettingsPage`](../lib/features/settings/settings_page.dart)（由书架顶栏齿轮进入）：

- **界面语言**：`简体中文 / English / 跟随系统`（`lib/core/i18n/app_locale.dart`，零外部 `intl` 依赖）。
- **阅读字体**：内置 `system`（系统默认）与 5 款预设（`song` / `kaiti` / `fangsong` / `yahei` / `georgia`），并支持导入 `.ttf` / `.otf` / `.ttc` 自定义字体至 `<AppDocuments>/fonts/`（`lib/core/theme/reader_fonts.dart`）。阅读器排版面板仅保留字体选择与简洁的「管理」跳转入口。

| 主题名称 | 背景色 | 主文字色 | 次要文字色 | 朗读句高亮底色 | 适用场景 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| 纯白（Day） | `#FFFFFF` | `#1C1C1E` | `#6E6E73` | `#E8F0FE` | 日间清晰阅读 |
| 暖宣纸（Sepia） | `#F5EFE6` | `#2C241B` | `#7A6F62` | `#EADCC8` | 长时间护眼阅读 |
| 雾灰绿（Sage） | `#EBF1EC` | `#1F2922` | `#5C6B60` | `#D5E3D8` | 低眩光柔和环境 |
| 深邃墨黑（Night） | `#121214` | `#D1D1D6` | `#8E8E93` | `#273244` | 夜间与 OLED 省电 |

### 4.3 触屏与鼠标统一操作规范

| 交互意图 | 触屏手势（Android / iOS） | 键鼠操作（Windows / macOS） | 视觉与状态反馈 |
| :--- | :--- | :--- | :--- |
| 翻页 | 左右滑动，或点击屏幕左/右 30% 热区 | 滚轮、左右方向键、空格翻页，或点击页边热区 | 平滑覆盖或无动画即时切页 |
| 唤出工具栏 | 单击屏幕中央 40% 热区 | 鼠标移至窗口顶部/底部边缘自动淡入，或单击空白处 | 顶栏与底栏滑入，**4 秒无操作自动淡出**（悬停或拖拽期间暂停计时） |
| 目录 / 书签 / 笔记 | 屏幕**下方居中**弹出 `DraggableScrollableSheet` | 宽屏（`>= 840dp`）从**左侧滑出** `312dp` 毛玻璃侧栏 | 点击遮罩、`Esc` 或关闭按钮收起 |
| **从指定位置朗读** | 长按段落/句子 → 「从此处朗读」；听书态单击任意段落跳播；或底栏点「朗读」 | 右键菜单、听书态单击段落，或底栏点「朗读」（**已移除句首悬停播放三角标志**） | 弹出精简悬浮朗读菜单，**4.5 秒无操作自动缩为右侧贴边可上下拖动悬浮球** |
| **角色配置与试听** | 底栏点「角色配置」 | 底栏点「角色配置」 | 自动扫描章节角色，支持切换双引擎、音色试听与 DSP 降噪开关 |
| 划词与笔记 | 长按拖动选择文本 | 鼠标左键拖选文本 | 浮出紧凑胶囊菜单：高亮、笔记、系统查词、复制、从此处朗读 |
| 听书时自由翻阅 | 朗读中自由翻页浏览其他章节，不打断朗读 | 同左 | 界面右下角浮现「回到朗读处」胶囊按钮 |
| 默认状态 | 每次开书默认进入纯净阅读模式，自动停止另一本书的后台朗读 | 同左 | 保持阅读画面零干扰 |
| 桌面端快捷方式 | 无 | `Space` 播放/暂停朗读，`Cmd/Ctrl+F` 本书搜索，`Esc` 退出浮层 | 轻量 Toast 提示 |

### 4.4 辅助功能实现方案
- **划线高亮、笔记与书签**：持久化到 SQLite `annotations` 表，支持 4 种柔和荧光色与三栏切换检索。
- **系统原生查词**：`com.novelreader/system_dictionary` Channel — iOS（`UIReferenceLibraryViewController`）、macOS（`DCSCopyTextDefinition`）、Android（`Intent.ACTION_PROCESS_TEXT`），Windows 为轻量弹窗回退提示（`lib/core/platform/system_dictionary.dart`）。
- **锁屏与系统媒体控制**：`lib/core/platform/audio_handler.dart` 通过 `AudioService.init` 接入 Android MediaSession、iOS `MPNowPlayingInfoCenter`、macOS Now Playing，监听音频中断与拔耳机（`becomingNoisyEventStream`）自动暂停，支持定时关闭（15/30/60 分钟或播完本章）。

## 5. 本地多角色 TTS 与音频调度子系统

### 5.1 统一引擎抽象（`rust/src/tts/engine.rs`）

实际实现采用**句级合成接口**（非流式回调），由 Flutter 调度层完成多句预缓冲与无缝队列播放：

```rust
pub enum TtsEngineKind {
    KokoroV11,         // 四端通用
    Qwen3Tts06BCustom, // 仅 Windows / macOS 桌面端
}

pub struct SynthesisRequest {
    pub text: String,
    pub voice_id: String,
    pub speaker_sid: i32,
    pub speed: f32,
    pub enable_denoise: bool,
}

pub struct SynthesizedAudio {
    pub sample_rate: u32, // 统一 24_000 Hz
    pub wav_bytes: Vec<u8>,
    pub duration_ms: u32,
}

pub trait TtsEngine: Send + Sync {
    fn kind(&self) -> TtsEngineKind;
    fn sample_rate(&self) -> u32;
    fn list_voices(&self) -> Vec<VoiceProfile>;
    fn synthesize(&self, req: &SynthesisRequest) -> Result<SynthesizedAudio>;
}
```

### 5.2 双引擎技术规格

| 维度 | 四端通用：Kokoro multi-lang 1.1（FP32） | 桌面端：Qwen3-TTS 0.6B CustomVoice |
| :--- | :--- | :--- |
| 模型标识 | `kokoro-multi-lang-v1_1-fp32` | `qwen3-tts-0.6b-customvoice` |
| 推理后端 | 直调 `sherpa-rs-sys` C API（`SafeKokoroTts`，挂载中文 FST） | Vendored 纯 Rust `qwen3-tts` 0.3.0 / Candle 0.9（Metal + Accelerate 或 CPU `Q4K` + 零 `im2col` `gemm`） |
| 下载体积 | 约 `348MB`（`.tar.bz2`） | 约 `2494MB`（官方 Safetensors + `speech_tokenizer`） |
| 音色资源 | 底层 103 位说话人；应用层精选 **23 个推荐音色**（10 男 10 女标准普通话 + 3 原生英文女声；含 5 男 5 女英文推荐标记） | 官方 **9 个多语种音色**；默认首选 **`Serena`**（`Vivian` 同为推荐）；`Uncle_Fu` 标记 `0.6B 易波动` |
| 推理参数 | `silence_scale: 0.75`；桌面 `2..=4` 线程、Android `6` 线程（8 核+，`NI=+4`）、iOS `2` 线程 | `non_streaming_mode=True`、`TextProjection` FP32；`temperature=0.52 / top_k=18 / top_p=0.78 / repetition_penalty=1.10 / seed=42+sid`；`estimate_max_frames` 上限 `48..=320` |
| 倍速控制 | 传入 `sherpa-onnx` `speed` 参数 | 不再做 Rust 线性重采样，交由播放端保音高变速 |

> **诚实边界说明**：`Qwen3-TTS-12Hz-0.6B-CustomVoice` 不支持 `instruct` 风格指令，在极短孤立情绪句上仍可能触发副语言笑声或叹息（如 `Serena` 偶发轻笑）；当前通过短句合并与默认推荐 `Serena`/`Vivian` 缓解，长期替代方案见 ADR-007 与路线图。

### 5.3 多角色切分与纯旁白锁音策略
- **纯旁白默认锁定（`_hasCustomRoles`）**：当本书当前引擎未配置自定义角色时，关闭对话切分（`splitDialogue = false`），全章严格锁定为旁白音色，杜绝无意切换导致的音色漂移。
- **多角色模式**：用户添加至少 1 个自定义角色后，启用 `RuleBasedRoleSplitter`（Dart 侧）与 `rust/src/role_engine/mod.rs` 规则切分引号对话与引导动词（`道/说/笑/问/...`），命中 `book_roles` 后切换音色。
- **竞态保护**：`reloadRoles` 与 `togglePlayPause` 在取消 `_completionCompleter` / 在途合成前先递增 `_sessionNonce`，消除换角色瞬间双协程同代次竞争造成的跳句。

### 5.4 切句策略、DSP 后处理与跨端播放防吞字

| 策略项 | Kokoro v1.1 | Qwen3-TTS 0.6B |
| :--- | :--- | :--- |
| 文本清洗 | `sanitize_for_kokoro`（避免 `espeak-ng` 误读标点/空格） | `sanitize_for_qwen3`（剥离 Emoji/装饰符号、句尾逗号收口为 `。`） |
| 切句长度 | Rust 硬上限 `80` 字；移动端上限 `56` 字；全平台短句合并 `<18→52` 字；首句快切 `14..32` 字 | Rust 硬上限 `80` 字；Windows 上限 `48` 字；短句合并 `<20→48` 字；**禁用首句快切** |
| 静音裁剪 | 自适应低门限 `0.0012`，首保留 `35/25ms`，外尾 `180/120/110ms`、内尾 `75ms` | 自适应低门限 `min(0.0015, peak*0.006).max(0.0005)`，尾音 cushion `280ms` |
| DSP 管线（`dsp.rs`） | `65Hz` HPF + 可选温和 `-56dBFS` 门限（`0.0015 / 0.55x`）+ 有声段 RMS 均衡（`0.145 / 0.35..3.5 / 限幅 0.92`）+ `6ms` 余弦淡入淡出 | 可选 `60Hz` HPF（无强噪声门）+ 有声段 RMS 均衡（`0.145 / 0.4..3.0 / 限幅 0.92`）+ `6ms` 余弦淡入淡出 |
| 预缓冲与播放对齐 | 移动端 `ConcatenatingAudioSource` + `MemoryWavAudioSource`，迟滞水位 `10s–24s`（最多 8 段）；Windows `flush: true` + `220ms` 排空缓冲 | 桌面端 `media_kit` 忽略 `completed=false`、校验 `pos>=96%` 且 `elapsed>=90%`（异常早报 `+450ms` 兜底）、`380ms` WASAPI 排空缓冲、延迟 `300ms` 预取下一句 |

- **iOS 后台保活**：配置 `UIBackgroundModes: audio` 与 `AudioSessionConfiguration.speech()`，严格限制单句推理长度 `<= 80` 字控制峰值内存，温控高负载时自动收紧预缓冲预算（`4s–10s`，最多 3 段）。

## 6. 模型按需下载与生命周期管理

应用不内置任何模型权重。下载与校验逻辑位于 Dart 侧 `lib/features/model_manager/`：

- **清单驱动（`model_manifest.dart`）**：声明 `id`、`version`、`engineKind`、`approxSizeMb`、`desktopOnly` 与各文件官方源/国内镜像 URL（Qwen3 国内镜像直连 **ModelScope**，官方源直连 **HuggingFace**）。
- **可靠下载器（`model_manager_service.dart`）**：HTTP Range 断点续传（`416` 自动清残片重下）、`.tar.bz2` 在独立 `Isolate` 中解压、关键文件完整性与可选 SHA-256 校验。
- **空间与生命周期**：支持删除闲置模型释放磁盘；切换或空闲超时（Qwen3 `60s` / Kokoro `120s`）释放内存权重。

## 7. 本地数据存储设计（SQLite / `sqflite`）

使用 **`sqflite`**（桌面端通过 `sqflite_common_ffi` 初始化），数据库文件为 `<AppDocuments>/novel_reader_v3.db`（schema version `3`）：

| 表名 | 实际字段（以 `app_database.dart` 为准） | 说明与索引 |
| :--- | :--- | :--- |
| `books` | `id, title, author, format, file_path, total_chapters, last_chapter_idx, last_paragraph_idx, last_char_offset, last_read_at, updated_at, is_deleted` | 书架主表，索引 `idx_books_last_read(last_read_at DESC)` |
| `chapters` | `id, book_id, chapter_idx, title, content_offset, content_len, content` | 章节表，唯一索引 `idx_chapters_book_idx(book_id, chapter_idx)` |
| `annotations` | `id, book_id, chapter_idx, paragraph_idx, start_offset, end_offset, type, color_value, quote_text, note_text, updated_at, is_deleted` | 书签/高亮/笔记表，索引 `idx_annotations_book_ch(book_id, chapter_idx)` |
| `book_roles` | `id, book_id, role_name, aliases_json, role_type, engine_kind, voice_id, speed, updated_at` | 角色音色表，唯一索引 `idx_book_roles_unique(book_id, engine_kind, role_name)`（二期补齐 `is_deleted`） |
| `chapter_role_segments` | `id, book_id, chapter_idx, paragraph_idx, sentence_idx, role_name, confidence, source` | 二期预留表，缓存离线 LLM 角色分析结果 |
| `model_packages` | `model_id, version, engine_kind, local_dir, size_bytes, status, installed_at` | 本地已安装模型状态表 |

## 8. 工程目录结构与状态管理

采用 Feature-First 目录组织，状态管理使用 `Riverpod`：

```text
novel_reader/
├── pubspec.yaml
├── assets/voice_previews/             # 预置音色试听音频（Kokoro 9×.m4a + Qwen3 3×.m4a / 6×.wav）
├── scripts/                           # 四端 Rust / sherpa-onnx 构建脚本
├── native_bridges/{android,ios,macos}/# 系统查词 / 常亮 / 温控原生插件模板
├── third_party/just_audio_media_kit/  # Windows media_kit 适配补丁（忽略 completed=false）
├── lib/
│   ├── main.dart
│   ├── core/
│   │   ├── database/app_database.dart # sqflite Schema 与 DAO
│   │   ├── i18n/app_locale.dart       # 零依赖 zh/en/system 切换
│   │   ├── models/book_models.dart
│   │   ├── parser/                    # book_parser.dart, demo_novel.dart
│   │   ├── platform/                  # audio_handler, interaction_mode, screen_awake, system_dictionary, thermal_monitor
│   │   └── theme/                     # reader_theme.dart, reader_fonts.dart
│   ├── features/
│   │   ├── bookshelf/                 # 书架、搜索排序、导入与全局设置入口
│   │   ├── settings/settings_page.dart# 全局设置（语言 / 默认主题 / 字体管理 / 模型中心入口）
│   │   ├── reader/                    # reader_page.dart + pagination/pagination_engine.dart
│   │   ├── tts_player/                # tts_controller, role_voice_sheet, kokoro_voices, qwen3_voices, rust_tts_bridge, tts_audio_cache
│   │   └── model_manager/             # model_manifest, model_manager_service, model_manager_page
│   └── src/rust/                      # flutter_rust_bridge 自动生成绑定
└── rust/
    ├── Cargo.toml
    ├── third_party/qwen3-tts/         # vendored qwen3-tts 0.3.0（gemm 零 im2col 卷积与 non_streaming）
    └── src/
        ├── api/mod.rs                 # 9 个 #[frb] 暴露函数
        ├── role_engine/mod.rs         # 规则多角色切分与 80 字分句上限
        └── tts/                       # engine.rs, kokoro.rs, qwen3_custom.rs, dsp.rs
```

## 9. 分阶段里程碑回顾

| 阶段 | 核心目标 | 当前状态 |
| :--- | :--- | :--- |
| **M1 骨架与分页阅读器** | Flutter + Rust 四端编译、`sqflite` 建库、TXT/EPUB 导入、自绘单/双栏分页与触屏/键鼠交互 | ✅ 已完成 |
| **M2 辅助功能与全局设置** | 划线/笔记/书签、系统查词、四套主题、**全局设置页**、**自定义字体导入**、**中英文切换** | ✅ 已完成 |
| **M3 模型中心 + Kokoro 多角色** | 模型按需下载器、`kokoro-multi-lang-v1_1-fp32`（23 精选音色）、DSP/RMS 均衡、无缝队列与锁屏控制 | ✅ 已完成（iOS 真机待补 XCFramework） |
| **M4 桌面端 Qwen3-TTS 与稳定性打磨** | `Qwen3-TTS-12Hz-0.6B-CustomVoice`（Metal/CPU `Q4K` + `gemm`）、Windows `media_kit` 播放对齐与 DLL 守卫 | ✅ 已完成（0.6B 局限见 §5.2） |

## 10. 量化工程指标与实测基线（SLO）

| 维度 | 指标项 | 目标红线 / 当前实测 | 说明 |
| :--- | :--- | :--- | :--- |
| 排版基线 | 宽屏双栏阈值 / 单栏行宽 / 默认行高 | `>= 840dp` / `35–42 字` / `1.8` | 桌面端缩放回归检查 |
| 合成吞吐（Kokoro FP32） | macOS Apple Silicon（4 线程 + DSP） | **`RTF = 0.239`**（`load 1407ms`，`synth 2144ms` / ~9s） | 实测快于实时 4 倍以上 |
| 合成吞吐（Kokoro FP32） | Android 8 核 ARM64（PLC110） | 2 线程 `RTF ≈ 1.398` → 6 线程 **`RTF ≈ 0.595`** | 已按核心数自动选 6 线程 |
| 合成吞吐（Qwen3 0.6B） | Windows CPU（`Q4K` + `gemm` 零 `im2col`） | `Serena` 独立 **`RTF ≈ 1.05`**（并行争用 `1.13–1.24`） | `Decoder12Hz` `decode` `3933→1678ms`（2.34×）；`seq=180` `12419→4648ms`（2.67×） |
| 空闲卸载 | 停止听书自动释放模型内存 | Qwen3 **`60s`** / Kokoro **`120s`** | `tts_controller.dart` 定时器控制 |
| 音频基线 | 采样率 / 句长上限 / 淡入淡出 / 高通滤波 | `24kHz` / `80 字`（移动 Kokoro `56`、Win Qwen3 `48`）/ `6ms` / Kokoro `65Hz`、Qwen3 `60Hz` | `rust/src/tts/dsp.rs` 单元测试覆盖 |
| 自动化测试 | Flutter 分析与单测 + Rust Release 单测 | `flutter analyze` 0 问题 / **`37/37`** / **`17/17`** | 见 `RELEASE_CHECKLIST.md` §4 |
