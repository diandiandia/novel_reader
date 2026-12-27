# 跨平台现代阅读与本地多角色听书软件 — 系统与软件设计方案

**版本**：v1.0（一期 MVP 架构基线）  
**目标平台**：Android / iOS / Windows / macOS  
**核心技术栈**：Flutter（UI 与自绘分页）+ Rust（解析、多角色调度、本地 TTS 推理，经 `flutter_rust_bridge` 桥接）

## 1. 项目概述与范围边界

### 1.1 产品定位
面向网络小说与长篇阅读场景的现代化跨平台电子书阅读器，强调克制优雅的视觉排版、触屏与键鼠一致的操作体验，以及**纯本地、离线可用的多角色 AI 朗读**能力。软件主程序保持轻量，所有 AI 语音模型均在应用内按需下载并进程内直接加载，无需用户配置外部 Python 环境或独立后端服务。

### 1.2 一期（MVP）与二期边界

| 模块维度 | 一期（MVP）交付范围 | 二期演进预留 |
| :--- | :--- | :--- |
| 平台适配 | Android、iOS、Windows、macOS 四端统一代码库 | Linux 桌面端适配 |
| 文档格式 | TXT（大文件流式索引）、EPUB（网文/常规排版提取） | MOBI / AZW3 / PDF |
| 排版与阅读 | 自绘分页引擎（单栏/大屏双栏）、四套护眼主题、排版精细调节 | 仿真翻页物理特效、自定义字体导入 |
| 本地朗读 | 移动端与桌面端 `Kokoro multi-lang 1.1` | 桌面端 `Qwen3-TTS-12Hz-0.6B-CustomVoice`（开发中）与 `Qwen3-TTS 1.7B` / 音色克隆（`Base`） |
| 多角色分析 | 规则切分（旁白/对话）+ 上下文引导词匹配 + 本书角色音色表 | 内嵌 `llama.cpp` 运行 `Qwen3-0.6B/1.7B` GGUF 后台整章预分析 |
| 辅助功能 | 划线高亮、笔记、书签、系统原生查词、定时关闭、锁屏与媒体栏控制 | 自定义离线词典（MDX/StarDict） |
| 数据与同步 | 纯本地 SQLite（Drift），所有表预留 `uuid` 与 `updated_at` | WebDAV / iCloud / 局域网多端同步 |

## 2. 系统总体架构

系统严格遵循 **UI 表现层与核心计算层解耦** 的设计原则：Flutter 负责跨端一致的渲染、动画、手势/键鼠事件与系统壳交互；Rust 负责高耗时的文本解析、分页前置预处理、多角色调度、音频缓冲和本地神经网络推理。

```mermaid
flowchart TB
    subgraph UI["Flutter 跨端应用层 (Android / iOS / Windows / macOS)"]
        Shelf["书架与导入模块"]
        Reader["自绘分页阅读器 (TextPainter)"]
        Input["统一交互控制器 (Touch / Mouse / Keyboard)"]
        TtsUI["悬浮听书胶囊与角色音色面板"]
        ModelUI["模型下载与存储管理中心"]
        Platform["系统原生桥接 (锁屏媒体 / AVAudioSession / 系统词典)"]
    end

    subgraph Data["本地持久化层"]
        DB["SQLite (Drift) 书籍 / 笔记 / 角色 / 进度"]
        FS["本地文件存储 (原书 / 封面 / 模型权重)"]
    end

    subgraph Bridge["FFI 桥接层 (flutter_rust_bridge)"]
        API["异步命令与流式事件通道 (Stream / Future)"]
    end

    subgraph Core["Rust 核心引擎层"]
        Parser["格式解析引擎 (TXT / EPUB)"]
        Role["多角色切分与分配流水线"]
        Buffer["流式 PCM 预缓冲与音频后处理"]
        Down["模型断点续传与 SHA-256 校验器"]
        subgraph TTS["统一 TtsEngine Trait"]
            Kokoro["KokoroEngine (sherpa-onnx, 四端)"]
            Qwen["Qwen3TtsEngine (ONNX/Candle, 桌面端)"]
        end
    end

    Shelf --> DB
    Reader --> Input
    Reader --> DB
    Reader --> Platform
    TtsUI --> Platform
    Reader --> API
    TtsUI --> API
    ModelUI --> API
    API --> Parser
    API --> Role
    API --> Down
    Role --> TTS
    TTS --> Buffer
    Buffer --> Platform
    Down --> FS
    TTS --> FS
```

### 架构关键约束
1. **零外部依赖**：推理运行时（`sherpa-onnx` C/Rust 库、桌面端 ONNX Runtime / Candle）随应用静态或动态打包，用户下载模型权重文件后即可直接加载运行。
2. **异步非阻塞**：所有文档解析、模型加载、音频合成均在 Rust 独立工作线程池执行，通过 `flutter_rust_bridge` 的 `Stream` 向 Flutter 推送状态与播放进度，确保 UI 稳定维持 60/120fps。
3. **内存隔离**：模型按需加载（Lazy Load），停止听书超时（默认 5 分钟）或切换引擎时自动释放模型权重内存，防止移动端因后台内存超标被系统回收。

## 3. 统一文档模型与格式解析子系统

为保证「阅读排版」「划线定位」「任意位置起播」「朗读高亮跟随」共用同一套坐标体系，所有导入书籍在进入阅读器前均归一化为三级寻址结构。

### 3.1 三级统一坐标模型
`Location = (chapter_idx: u32, paragraph_idx: u32, char_offset: u32)`

- **Chapter（章节）**：包含章节索引、标题、原文定位信息（TXT 为字节偏移量，EPUB 为内部 XHTML 路径）。
- **Paragraph（段落）**：章节内的最小视觉与交互单元，分为 `TextParagraph`（正文/标题/引用）和 `ImageBlock`（插图）。
- **Sentence（句子）**：在段落内部按中文标点（`。！？；…` 及引号边界）动态切分的朗读最小单元，记录 `[start_char, end_char)` 区间，供 TTS 合成与屏幕高亮精确对齐。

### 3.2 TXT 解析策略
- **编码自动探测**：读取文件头部 64KB 样本，使用 `chardetng` 识别 UTF-8、GB18030、GBK、Big5、UTF-16 等编码，统一转为 UTF-8 流式读取。
- **零拷贝分章索引**：针对 10MB–50MB 的超长网络小说，导入时仅扫描换行符与常见章节标题正则（如 `第[零一二三四五六七八九十百千万\d]+[章回节卷]`、`Chapter \d+`），将每章的 `(byte_offset, byte_len)` 存入 SQLite，打开章节时按字节区间按需读取，实现毫秒级开书。

### 3.3 EPUB 解析策略
- 解压解析 `META-INF/container.xml` → `content.opf`（元数据、Spine 顺序）→ `nav.xhtml` / `toc.ncx`（目录树）。
- 对每个 Spine 对应的 XHTML 使用轻量 XML/HTML 解析器清洗，保留 `h1–h6`、`p`、`blockquote`、`br`、`img` 语义节点，剔除冗余内联样式，转换为统一的 `Vec<Paragraph>` 结构并缓存封面与插图路径。

## 4. 自绘分页引擎与现代化 UI/交互规范

### 4.1 Flutter 自绘分页引擎
面向网络小说场景，放弃重型 WebView，采用 Flutter `TextPainter` 实现高可控性的原生分页引擎：

- **自适应栏数**：
  - 视口宽度 `< 840dp`（手机/竖屏平板）：单栏分页。
  - 视口宽度 `>= 840dp`（桌面端/横屏平板）：支持居中单栏（限制最大栏宽为每行 35–42 个汉字）或双栏对开分页，用户可一键切换。
- **精确排版与分页缓存**：
  - 按当前视口尺寸、字体、字号、行高（默认 1.8）、段间距（默认字号 × 0.8）计算当前章的分页切片，每页记录起止 `(paragraph_idx, char_offset)`。
  - 后台预计算上一章与下一章的分页结果，翻页切换零闪烁。
  - 中文排版细节：启用段首两字符缩进开关、中西文混排轻量留白、避头尾标点处理。
- **任意点起播与高亮绘制**：
  - 由于每页持有精确的 `TextPainter` 布局树，朗读引擎每推送当前句子的 `(paragraph_idx, start_char, end_char)`，阅读器在正文底层绘制「聚光灯式」句级高亮（左侧强调竖条 + 左→右渐隐柔光 + 精确到当前句的半透明底色），并在跨页时自动平滑翻页。

### 4.2 现代化视觉语言与主题色板
参考 Apple Books 与 Readwise Reader 的克制美学，界面采用大留白、低饱和纸感色板与轻度毛玻璃浮层（BackdropFilter）：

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
| 唤出工具栏 | 单击屏幕中央 40% 热区 | 鼠标移至窗口顶部/底部边缘自动淡入，或单击空白处 | 顶栏（返回/搜索/书签）与底栏（章节滑块 + `目录/笔记` · `朗读` · `角色配置` · `排版/主题`，宽屏限宽居中）滑入，**4 秒无操作自动淡出**（悬停或拖拽滑块期间暂停计时） |
| 目录 / 书签 / 笔记 | 屏幕**下方居中**弹出 `DraggableScrollableSheet` | 宽屏（`>= 840dp`）从**左侧滑出** `312dp` 毛玻璃侧栏 | 点击遮罩、`Esc` 或关闭按钮收起 |
| **从指定位置朗读** | **长按任意段落/句子 → 菜单点「从此处朗读」；听书状态下单击任意段落直接跳播；或底栏点「朗读」** | **宽屏（`>= 560dp`）鼠标悬停段落左侧出现播放句柄，点击即起播；或右键/底栏点「朗读」** | 弹出精简悬浮朗读菜单（不含角色配置与模型中心），**4.5 秒无操作自动缩小为右侧贴边可上下拖动悬浮球**，点击悬浮球可再次展开 |
| **角色配置与试听** | 底栏点「角色配置」 | 底栏点「角色配置」 | 自动预扫描当前章角色，支持配置绑定音色、实时**试听**与开关 DSP 降噪 |
| 划词与笔记 | 长按拖动选择文本 | 鼠标左键拖选文本 | 浮出紧凑胶囊菜单：高亮、笔记、系统查词、复制、从此处朗读 |
| 听书时自由翻阅 | 朗读中任意翻页浏览其他章节，不打断朗读 | 朗读中自由滚动或切换目录 | 界面右下角浮现「回到朗读处」胶囊按钮，点击瞬移回当前句 |
| 默认状态 | 每次打开书籍默认进入纯净阅读模式（工具栏/目录收起，且自动停止另一本书的后台朗读） | 同左 | 保持阅读画面零干扰 |
| 桌面端快捷方式 | 无 | `Space` 播放/暂停朗读，`Cmd/Ctrl+F` 本书搜索，`Esc` 退出浮层 | 轻量 Toast 提示 |

### 4.4 一期辅助功能实现方案
- **划线高亮、笔记与书签**：基于统一 `Location` 持久化到 SQLite，支持 4 种柔和荧光色；侧边栏/底部抽屉提供「目录 / 书签 / 笔记」三栏切换与按关键词检索。
- **系统原生查词**：通过 Flutter Platform Channel 调用各端系统内置能力，无需维护本地词库：
  - **iOS**：`UIReferenceLibraryViewController` 原生弹窗。
  - **macOS**：系统 `DCSCopyTextDefinition` / Dictionary Services 浮窗。
  - **Android**：触发系统 `Intent.ACTION_PROCESS_TEXT` 菜单（自动调用系统词典或已安装的查词应用）。
  - **Windows**：调用系统默认查词协议或轻量内嵌系统释义查询回退。
- **锁屏与系统媒体控制**：通过 `audio_service` 接入 Android MediaSession、iOS `MPNowPlayingInfoCenter`、macOS Now Playing 与 Windows SMTC，展示书名、当前章节名、封面，支持锁屏暂停/继续及上一句/下一句跳转；支持定时关闭（15/30/60 分钟或播完本章停止）。

## 5. 本地多角色 TTS 与音频调度子系统

### 5.1 统一引擎抽象（Rust Trait）

```rust
pub enum TtsEngineKind {
    KokoroV11,        // 移动端 & 桌面端通用
    Qwen3Tts06BCustom // 仅 Windows / macOS 桌面端
}

pub struct SynthesisRequest {
    pub text: String,
    pub voice_id: String,
    pub speed: f32,
}

pub trait TtsEngine: Send + Sync {
    fn kind(&self) -> TtsEngineKind;
    fn sample_rate(&self) -> u32; // 统一 24000 Hz
    fn list_voices(&self) -> Vec<VoiceProfile>;
    fn synthesize_stream(
        &self,
        req: SynthesisRequest,
        on_chunk: Box<dyn FnMut(&[f32]) -> bool + Send>,
    ) -> Result<(), TtsError>;
}
```

### 5.2 双引擎技术规格

> **状态**：Kokoro 1.1 FP32 全端可用；桌面端 **Qwen3-TTS 0.6B CustomVoice** 已基于纯 Rust **Candle + Metal / Accelerate**（`qwen3-tts` / `TrevorS/qwen3-tts-rs`）实现并开放模型下载，国内镜像直连 **ModelScope**（`modelscope.cn`），官方源直连 HuggingFace Safetensors 权重。

| 维度 | 移动端 & 桌面端：Kokoro multi-lang 1.1 | 桌面端高表现力：Qwen3-TTS 0.6B CustomVoice |
| :--- | :--- | :--- |
| 模型标识 | `kokoro-multi-lang-v1_1` | `Qwen3-TTS-12Hz-0.6B-CustomVoice` |
| 推理后端 | `sherpa-onnx`（Rust/C FFI） | 纯 Rust `Candle`（Apple Silicon 自动启用 Metal + Accelerate，其他平台回退 CPU） |
| 下载体积 | FP32 约 348MB | 官方 Safetensors 完整权重约 2.49GB（含 `speech_tokenizer`） |
| 音色资源 | 103 个说话人（55 中文女声 `zf_*`、45 中文男声 `zm_*`、3 英文女声） | 9 种内置精品多语种音色，自然度与韵律表现更强 |
| 多角色开销 | 单模型权重常驻，切换 `sid` 零额外内存开销 | 单模型权重常驻，按 speaker token 切换 |

### 5.3 多角色切分与分配流水线
一期采用**纯本地确定性规则引擎**，保证四端零延迟、零额外内存开销，同时为二期预留 LLM 缓存查询口：

1. **查表优先（二期预留）**：检查 SQLite `chapter_role_segments` 是否存在当前章的预分析结果，命中则直接使用。
2. **引号切分**：按中文引号（`“...”`、`「...」`）将段落拆分为有序片段列表，标记 `Narrator`（旁白）或 `Dialogue`（对话）。
3. **说话人推断**：
   - 在对话前后的相邻旁白句中，通过正则匹配引导动词（如 `道/说/笑/问/喊/低声/冷哼/叹`）前的主语候选词。
   - 若命中本书 `book_roles` 角色表，直接分配该角色绑定音色；若出现新高频人名（如在当前章出现 ≥ 3 次），自动加入候选角色列表并从可用男/女音色池中稳定哈希分配一个固定音色，防止同一人物声音乱跳。
   - 无法识别具体人名的对话，按代词线索（“他/她”）回退至默认男声/女声对话音色，与旁白清晰区分。
4. **用户可控修正**：阅读器内置「本书角色表」面板，列出已识别角色与默认旁白，用户可随时试听并手动更改任意角色的绑定音色、语速或合并别名（例如将“林哥”合并到“林墨”）。

### 5.4 音频稳定性、降噪与后台保活设计
- **生产者-消费者双队列预缓冲**：独立推理线程始终提前合成接下来 2–3 个句子并写入环形 PCM 缓冲区（24kHz 单声道 Float32/Int16），播放线程持续平滑消费，避免翻页或角色切换时出现听感停顿。
- **拼接防爆音与 Kokoro 底噪抑制**：
  - 每个音频片段首尾施加 15ms 余弦淡入淡出（Cross-fade / Fade-in-out），消除切片边界咔哒声。
  - 在 `audio_post.rs` 中提供轻量 DSP 后处理管线：80Hz 高通滤波（去除低频嗡嗡底噪）+ 静音段噪声门限（Noise Gate，温和衰减极低电平底噪）+ 峰值归一化，并提供实时开关。
- **iOS 锁屏长时后台保活**：
  - 配置 `AVAudioSessionCategoryPlayback` 与后台 `audio` 权限；音频队列由原生 AudioEngine 持续驱动。
  - 单次送入 Kokoro 合成的句子严格切分在 60–80 字以内，控制峰值内存平稳，避免触发 iOS 后台 Jetsam 强杀机制。

## 6. 模型按需下载与生命周期管理

应用首次安装不内置任何模型权重（安装包体积控制在轻量级）。当用户首次点击「听书」或进入「模型中心」时，展示清晰的模型卡片（名称、适用端、体积、推荐标签）：

- **清单驱动（`models_manifest.json`）**：记录每个模型包的 `id`、`version`、`files[]`（URL、镜像源、文件名、字节数、`sha256`）及最低内存建议。
- **可靠下载器**：实现 HTTP Range 断点续传（HTTP `416` 自动清理残片重下）、进度流推送、取消与删除连带清理；`.tar.bz2` 解压运行在独立 `Isolate` 并防路径穿越，启动时校验关键模型文件完整性，可选校验 SHA-256。
- **空间与版本管理**：支持用户一键删除闲置模型释放空间，或在同引擎存在多个已安装模型时通过 **「设为当前使用」** 切换并持久化偏好。

## 7. 本地数据存储设计（SQLite / Drift）

使用 `Drift` 管理本地 SQLite 数据库，所有业务主键采用 `TEXT (UUID v4)` 并附带 `updated_at (INTEGER, Unix ms)` 与 `is_deleted (INTEGER)` 软删除标记，保证未来接入 WebDAV/iCloud 同步时可无缝做增量合并。

| 表名 | 核心字段 | 说明与索引 |
| :--- | :--- | :--- |
| `books` | `id, title, author, format, file_path, cover_path, total_chapters, last_chapter_idx, last_paragraph_idx, last_char_offset, last_read_at, updated_at` | 书架主表，按 `last_read_at DESC` 建立索引 |
| `chapters` | `id, book_id, chapter_idx, title, content_offset, content_len, epub_href` | 章节索引表，联合唯一索引 `(book_id, chapter_idx)` |
| `annotations` | `id, book_id, chapter_idx, paragraph_idx, start_offset, end_offset, type, color_hex, quote_text, note_text, updated_at, is_deleted` | 统一承载书签、划线高亮与笔记，索引 `(book_id, chapter_idx)` |
| `book_roles` | `id, book_id, role_name, aliases_json, role_type, engine_kind, voice_id, speed, updated_at` | 本书角色与音色映射表，`role_type` 为 `narrator` / `character` |
| `chapter_role_segments` | `id, book_id, chapter_idx, paragraph_idx, sentence_idx, role_name, confidence, source` | 二期预留表，缓存离线 LLM 角色分析结果（`source`: `rule` / `llm`） |
| `model_packages` | `model_id, version, engine_kind, local_dir, size_bytes, status, installed_at` | 本地已下载模型状态表 |

## 8. 工程目录结构与状态管理

采用 Feature-First 目录组织，Flutter 状态管理推荐 `Riverpod`（编译期安全、易做依赖注入与生命周期自动释放）：

```text
novel_reader/
├── pubspec.yaml
├── lib/
│   ├── main.dart
│   ├── core/
│   │   ├── theme/                 # 4 套主题 Token、排版参数模型
│   │   ├── database/              # Drift Schema、DAO、迁移脚本
│   │   └── platform/              # 原生查词、媒体控制、窗口适配
│   ├── features/
│   │   ├── bookshelf/             # 书架网格/列表、TXT/EPUB 文件导入
│   │   ├── reader/                # TextPainter 分页引擎、手势/键鼠控制器、划线与笔记浮层
│   │   ├── tts_player/            # 悬浮听书胶囊、任意段起播调度、角色音色面板、定时关闭
│   │   └── model_manager/         # 模型列表、下载进度与磁盘清理
│   └── src/rust/                  # flutter_rust_bridge 自动生成代码
└── rust/
    ├── Cargo.toml
    └── src/
        ├── api/                   # FRB 暴露给 Dart 的顶层接口
        ├── parser/                # txt.rs, epub.rs, sentence.rs
        ├── role_engine/           # splitter.rs, matcher.rs, cache.rs
        ├── tts/                   # engine.rs, kokoro.rs, qwen3_custom.rs, buffer.rs, dsp.rs
        └── downloader/            # manifest.rs, transfer.rs, verify.rs
```

## 9. 分阶段里程碑与验收标准

| 阶段 | 核心目标 | 关键验收指标 |
| :--- | :--- | :--- |
| **M1 骨架与分页阅读器** | 跑通 Flutter + Rust 四端编译、Drift 建库、TXT/EPUB 导入、自绘单/双栏分页与统一触屏/键鼠操作 | 20MB TXT 导入耗时 `< 1.5s`；四端翻页帧率稳定，窗口缩放重排无错位 |
| **M2 辅助功能闭环** | 划线高亮、笔记、书签、系统原生查词、四套主题与排版面板、搜索 | 划线与笔记重启后精准还原；四端系统查词均正常唤起 |
| **M3 模型中心 + Kokoro 多角色** | 模型按需下载器、`kokoro-multi-lang-v1_1` 接入、任意段落起播、实时句高亮、规则多角色、锁屏控制与定时关闭 | 点击任意段落 `< 800ms` 内出声；旁白与男女角色音色切换无爆音；iOS 锁屏连续播放 ≥ 1 小时无闪退 |
| **M4 桌面端 Qwen3-TTS 与打磨** | Windows/macOS 接入 `Qwen3-TTS-12Hz-0.6B-CustomVoice`、DSP 底噪调优、四端体验与内存压测 | 桌面端可无感切换 Kokoro 与 Qwen3-TTS；停止听书后内存及时回落 |

### 主要技术风险与缓解措施
1. **Kokoro 合成底噪**：模型中心统一采用全精度 `FP32` 权重，并在 Rust `dsp.rs` 中内置可开关的 80Hz 高通滤波与温和噪声门，实测不同男声/女声 `sid` 筛选出一批干净音色作为默认推荐池。
2. **iOS 后台听书被系统终止**：严格限制单句推理长度、避免与分页缓存同时占满内存，并确保音频播放队列不断流（缓冲为空时输出极短静音帧保活 `AVAudioSession`）。
3. **桌面端 Qwen3-TTS 0.6B 纯本地推理速度**：在 Windows 上支持 ONNX Runtime DirectML/CUDA 加速回退到 CPU，在 macOS Apple Silicon 上优先启用 Metal/CoreML 加速，并配合 2–3 句预缓冲隐藏首包延迟。

## 10. 量化工程验收红线（SLO 与参数基线）

后续任何重构或版本迭代均不得突破以下核心指标红线：

| 维度 | 指标项 | 目标红线 | 测量方法 |
| :--- | :--- | :--- | :--- |
| 导入性能 | 20MB GBK/UTF-8 TXT 首次导入建索引 | `< 1.5s` | 本地实测 `BookParser.parseFile` 耗时 |
| 阅读流畅度 | 单章按偏移读取 + 分页首帧渲染 | `< 50ms` | Flutter DevTools Frame Chart |
| 排版基线 | 宽屏双栏阈值 / 单栏最佳行宽 / 默认行高 | `>= 840dp` / `35–42 字` / `1.8` | 桌面端缩放窗口回归检查 |
| 听书响应 | 点击任意段落到首句出声延迟（TTFA） | Kokoro `< 800ms`；Qwen3 `< 1.5s` | `benchmark_active_engine` 实测 |
| 合成吞吐 | 实时因子 RTF（合成耗时 / 音频时长） | `< 0.8`（快于实时） | Apple Silicon 4 线程实测：FP32 `RTF = 0.239`（`load 1407ms`） |
| 内存控制 | iOS 锁屏播放峰值内存 / 停止 5 分钟后 | `< 450MB` / `< 120MB` | Xcode Instruments Allocations |
| 音频参数 | 统一采样率 / 单句最大长度 / 拼接淡入淡出 / 高通滤波 | `24kHz` / `60–80 字` / `15ms` / `80Hz` | Rust `dsp.rs` 单元测试与听感盲测 |