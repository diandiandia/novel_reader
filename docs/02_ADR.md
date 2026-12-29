# 架构决策记录（ADR）

本文档记录项目关键技术选型的背景、取舍与当前演进状态，避免后续交接或迭代时误推翻核心设计。

## ADR-001：采用 Flutter + Rust（flutter_rust_bridge）跨四端
- **背景**：需要同时适配 Android、iOS、Windows、macOS，兼顾现代化优雅 UI、触屏/键鼠一致交互与本地神经网络推理。
- **决策**：UI、文件解析、模型下载与播放调度统一使用 Flutter；本地 TTS 推理、文本清洗、DSP 后处理与规则多角色切分下沉至 Rust 核心库，经 `flutter_rust_bridge 2.7.0` 调用。
- **取舍**：相比 Tauri v2，Flutter 在移动端翻页手感、自定义手势与高帧率动画上更可控，且避免了四端 WebView 行为差异。

## ADR-002：网文优先采用 Flutter TextPainter 自绘分页，而非 WebView
- **背景**：目标内容以中文网络小说（TXT / 常规 EPUB）为主，核心体验依赖「任意段落起播」与「朗读句级高亮跟随」。
- **决策**：基于 `TextPainter` 自绘单栏/双栏分页引擎，直接持有 `(chapter_idx, paragraph_idx, char_offset)` 精确坐标，EPUB 插图以 `ImageBlock` 混排。
- **取舍**：放弃极少数复杂出版级 CSS 动画/交互式 EPUB，换取四端毫秒级分页、精准句级高亮和极低内存占用。

## ADR-003：TXT 字节偏移索引 + `sqflite` 持久化，不将大文件全文塞入数据库
- **背景**：中文网文 TXT 常达 10MB–50MB，若整本正文写入 SQLite 会导致数据库臃肿与切章卡顿；同时需要轻量零 codegen 的跨端 SQLite 依赖。
- **决策**：采用 `sqflite` + 桌面端 `sqflite_common_ffi`（数据库 `novel_reader_v3.db`）；TXT 导入时用 `UTF-8 / UTF-16 / fast_gbk` 探测转为规范化 UTF-8 缓存，SQLite `chapters` 表仅存 `(content_offset, content_len)`，读章时按字节区间按需读取。

## ADR-004：AI 语音模型全部按需下载、纯进程内加载与空闲自动卸载
- **背景**：`kokoro-multi-lang-v1_1-fp32`（约 `348MB`）与 `qwen3-tts-0.6b-customvoice`（官方 Safetensors 约 **`2494MB`**）体积较大，直接打包会导致分发困难，且不能要求用户配置外部 Python 或本地服务。
- **决策**：App 内置模型管理中心（HTTP Range 断点续传、HTTP `416` 重下、`Isolate` 解压、国内镜像/官方源切换与可选 SHA-256 校验），下载后由 Rust 进程内直接加载；切换引擎时先卸载旧权重，停止听书后定时自动卸载释放内存（**Qwen3 `60s`、Kokoro `120s`**）。

## ADR-005：移动端单引擎（Kokoro 1.1）+ 桌面端双引擎（Kokoro 1.1 + Qwen3-TTS 0.6B CustomVoice）
- **背景**：移动端受内存、发热与 iOS 后台保活限制，需要轻量模型；桌面端算力充裕，追求更高自然度与多语种表现。
- **决策**：统一抽象句级 `TtsEngine` Trait，四端共用 Kokoro v1.1 FP32（直调 `sherpa-rs-sys` C API `SafeKokoroTts` 规避悬垂指针并启用中文 FST；应用层精选 23 推荐音色）；桌面端额外通过 `desktop-qwen3` 接入 vendored 纯 Rust **`qwen3-tts` 0.3.0 / Candle 0.9** 直载官方 Safetensors 权重。
- **优化现状**：已落地 `non_streaming_mode=True`、`TextProjection` FP32 保留、CPU 默认 `Q4K` 量化（支持 `QWEN3_CPU_QUANT` 覆盖）、零 `im2col` `gemm` 卷积与 `rayon` 深度卷积优化（Windows CPU `Decoder12Hz` 提速 `2.34×–2.67×`）；倍速播放不再由 Rust 线性重采样，改由播放端保音高变速。

## ADR-006：多角色采用「一期规则引擎 + 二期本地小 LLM 缓存」两级混合，默认纯旁白锁音
- **背景**：朗读时实时同步调用 LLM 会与 TTS 争抢资源；同时纯旁白听书用户不希望音色随引号对话发生意外漂移。
- **决策**：一期用零延迟引号切分 + 引导动词匹配 + `book_roles` 角色表，并**在无自定义角色时默认锁定纯旁白模式（`splitDialogue = false`）**；SQLite 预建 `chapter_role_segments` 表，二期按需挂接内嵌 `llama.cpp` 后台整章预分析并落盘缓存。

## ADR-007：Windows 播放防提前跳句守卫与 Qwen3 0.6B 模型演进边界
- **背景**：
  1. Windows 上 `just_audio_media_kit`（`libmpv`）在 Qwen3 高 CPU 占用打开 WASAPI 时存在 `completed=false` 清空进度、提前报 `completed` 与残留 `positionSubject` 问题；换角色取消协程时若未先递增 `_sessionNonce`，会产生双协程竞争导致中途跳句。
  2. `Qwen3-TTS-12Hz-0.6B-CustomVoice` 无 `instruct` 情绪指令控制，`Uncle_Fu` 在 0.6B 下起伏较大，`Serena` 在极短孤立情绪句上偶发副语言轻笑。
- **决策**：
  1. 维护本地补丁 `third_party/just_audio_media_kit`（忽略 `completed=false`）；`tts_controller.dart` 采用 `_sessionNonce` 先行递增、墙钟锚定真实起播、`pos>=96%` + `elapsed>=90%` 校验与 WASAPI 排空缓冲（Qwen3 `380ms` / Kokoro `220ms`）；CMake 强制校验 `novel_reader_core.dll >= 1MB`；预置 bad `.m4a` 试听替换为干净 `.wav`，试听前先查 `AssetManifest`。
  2. Qwen3 默认旁白改为 **`Serena`**（`Vivian` 同为推荐，`Uncle_Fu` 标记 `recommended: false`），并采用 `<20→48` 字合并、禁用首句短切。
  3. **后续替代评估方向**（不盲目魔改 0.6B）：若追求零副语言波动或指令控情，优先评估 **`ZipVoice`**（非自回归，`sherpa-onnx` 生态）、**`Qwen3-TTS-0.6B-Base`**（参考音频零样本克隆，vendored crate 已支持）或 **`Qwen3-TTS-1.7B-CustomVoice`**（带 `instruct`，适合 CUDA/Metal 桌面端）。

## ADR-008：全局设置页、自定义字体管理与零依赖双语方案
- **背景**：字体导入与软件界面语言属于应用级配置，放在阅读器排版弹窗中会增加阅读打扰、语义不清；且仅需简洁中英文文案切换，无需引入重型 `intl` / ARB 代码生成流水线。
- **决策**：新增独立 [`SettingsPage`](../lib/features/settings/settings_page.dart) 集中承载语言、默认主题、字体导入/删除/预览与模型中心入口；书架顶栏精简为搜索、排序、设置齿轮与桌面端导入；阅读器排版面板仅保留字体选择与「管理」跳转链接。语言采用 `AppLanguageMode { zh, en, system }`（`SharedPreferences` 持久化），自定义字体复制至 `<AppDocuments>/fonts/` 并用 `FontLoader` 动态注册。
