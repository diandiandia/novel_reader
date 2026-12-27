# 架构决策记录（ADR）

本文档记录项目关键技术选型的背景与取舍，避免后续交接或迭代时误推翻核心设计。

## ADR-001：采用 Flutter + Rust（flutter_rust_bridge）跨四端
- **背景**：需要同时适配 Android、iOS、Windows、macOS，兼顾现代化优雅 UI、触屏/键鼠一致交互与本地神经网络推理。
- **决策**：UI 与交互统一使用 Flutter 自绘；本地 TTS 推理、DSP 后处理与多角色调度下沉至 Rust 核心库，经 `flutter_rust_bridge` 异步调用。
- **取舍**：相比 Tauri v2，Flutter 在移动端翻页手感、自定义手势与高帧率动画上更可控，且避免了四端 WebView 行为差异。

## ADR-002：网文优先采用 Flutter TextPainter 自绘分页，而非 WebView
- **背景**：目标内容以中文网络小说（TXT / 常规 EPUB）为主，且核心体验依赖「点击任意段落起播」与「朗读句级高亮跟随」。
- **决策**：基于 `TextPainter` 自绘单栏/双栏分页引擎，直接持有 `(chapter_idx, paragraph_idx, char_offset)` 精确坐标，EPUB 插图以 `ImageBlock` 混排。
- **取舍**：放弃极少数复杂出版级 CSS 动画/交互式 EPUB，换取四端毫秒级分页、精准句级高亮和极低内存占用。

## ADR-003：TXT 零拷贝字节偏移索引，不将大文件全文塞入 SQLite
- **背景**：中文网文 TXT 常达 10MB–50MB，若整本正文写入 SQLite 会导致数据库臃肿与切章卡顿。
- **决策**：导入时用 `fast_gbk` + UTF-8/UTF-16 探测转为规范化 UTF-8 缓存文件，SQLite `chapters` 表仅存 `(content_offset, content_len)`，读章时通过 `RandomAccessFile` 精确读取对应字节区间。

## ADR-004：AI 语音模型全部按需下载、纯进程内加载
- **背景**：Kokoro v1.1 FP32（约 348MB）与 Qwen3-TTS 0.6B（~780MB）体积较大，直接打包进安装包会导致分发困难；同时不希望普通用户配置外部 Python 或本地 HTTP 服务。
- **决策**：App 内置轻量模型管理中心（HTTP Range 断点续传 + 国内镜像/官方源切换 + SHA-256 校验），下载后由 Rust 进程内直接加载，停止听书 5 分钟自动卸载释放权重内存。

## ADR-005：移动端单引擎（Kokoro 1.1）+ 桌面端双引擎（Kokoro 1.1 + Qwen3-TTS 0.6B CustomVoice）
- **背景**：移动端受内存、发热与 iOS 后台保活限制，需要超轻量 82M 级别模型；桌面端算力充裕，追求更高自然度。
- **决策**：统一抽象 `TtsEngine` Trait，四端共用 Kokoro v1.1（103 说话人，零额外内存切角色），桌面端额外支持 `Qwen3-TTS-12Hz-0.6B-CustomVoice`（9 种官方预置音色），切引擎时先卸载旧权重再加载新权重。

> **现状**：已通过 `desktop-qwen3` 特性接入纯 Rust **Candle + Metal / Accelerate**（`qwen3-tts` / `TrevorS/qwen3-tts-rs`）直载官方 Safetensors 权重，放弃脆弱的第三方 ONNX 导出路径，详见 `03_FFI_AND_MODEL_CONTRACT.md` §2.2。

## ADR-006：多角色采用「一期规则引擎 + 二期本地小 LLM 缓存」两级混合
- **背景**：朗读时实时同步调用 LLM 会与 TTS 争抢内存与 CPU，且移动端易被系统回收。
- **决策**：一期用零延迟引号切分 + 引导词匹配 + 手动角色音色表跑通体验，同时在 SQLite 预建 `chapter_role_segments` 表；二期挂接内嵌 `llama.cpp`（`Qwen3-0.6B/1.7B` GGUF）后台整章预分析并落盘缓存。