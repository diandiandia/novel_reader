# 架构决策记录（ADR）

本文档记录项目关键技术选型的背景与取舍，避免后续迭代误推翻已实测验证的设计。

## ADR-001：采用 Flutter + Rust（flutter_rust_bridge）跨四端
- **背景**：需适配 Android、iOS、macOS、Windows，兼顾流畅 UI 与本地神经网络推理。
- **决策**：UI 与分页使用 Flutter 自绘；TTS 推理、DSP 与角色切分下沉至 Rust，经 `flutter_rust_bridge` 2.7.0 异步桥接。

## ADR-002：采用 Flutter `TextPainter` 自绘分页，而非 WebView
- **背景**：中文网文阅读强依赖「任意位置起播」与「精准句级高亮」。
- **决策**：持有 `(chapter_idx, paragraph_idx, char_offset)` 精确坐标，EPUB 插图以 `ImageBlock` 混排，毫秒级重排且低内存。

## ADR-003：TXT 零拷贝字节偏移索引，不将大文件全文塞入 SQLite
- **背景**：中文网文 TXT 常达 10MB–50MB。
- **决策**：探测编码后规范化为 UTF-8 缓存文件，SQLite `chapters` 仅存 `(content_offset, content_len)`，读章及全书搜索（后台 `Isolate`）均通过 `RandomAccessFile` 按需读取。

## ADR-004：AI 语音模型全部按需下载、原版精度进程内加载
- **背景**：用户实测量化版（如 Kokoro `int8`）与部分 MLX 模型底噪明显，故仅保留 **`kokoro-multi-lang-v1_1-fp32`**（约 `348 MB`~`407 MB`）与 **`qwen3-tts-0.6b-customvoice`**（约 `2.49 GB` 官方 Safetensors）。
- **决策**：通过模型中心断点续传下载；iOS 标记 `isExcludedFromBackup = true` 排除 iCloud 备份；停止听书后按体量自动卸载（Qwen3 **`60s`** / Kokoro **`120s`**），播放中收到内存压力仅清 12 MB LRU 缓存，不卸载推理引擎。

## ADR-005：移动端单引擎（Kokoro 1.1 FP32）+ 桌面端双引擎（vendored `qwen3-tts`）
- **背景**：移动端受内存/发热/后台保活约束；桌面端算力充裕且 Windows CPU 需针对性优化卷积性能。
- **决策**：统一 `TtsEngine` Trait；桌面端使用 vendored `rust/third_party/qwen3-tts`（`qwen3-tts 0.3.0` / `Candle 0.9`），macOS 启用 Metal + Accelerate，Windows CPU 启用默认 `Q4K` 量化与零 `im2col` `gemm` 优化（`Decoder12Hz` 提速 `2.34×–2.67×`），并提供 `SYNTH_EPOCH` 可取消推理。`book_roles` 按 `engine_kind` 独立存储。

## ADR-006：多角色采用「一期规则引擎 + 二期本地小 LLM 缓存」两级混合
- **背景**：朗读时实时跑 LLM 会与 TTS 争抢内存与 CPU。
- **决策**：一期用零延迟引号切分 + 引号外引导词匹配，且**无自定义角色时强制纯旁白单音色锁定（`splitDialogue: false`）**；SQLite 预留 `chapter_role_segments` 表供二期接入离线 LLM 预分析。

## ADR-007：移动端升级至 `ONNX Runtime 1.29.0`（KleidiAI + `allow_spinning=0`），放弃 BF16 fast-math / NNAPI / GPU / MLX-Swift
- **背景**：`sherpa-rs-sys 0.6.8` 预编译的移动端 `ORT 1.17.1` 内存偏高（`PLC110` 峰值 `1148 MB`）、API 21 禁用 NNAPI 且无 KleidiAI。
- **决策**：通过 `scripts/build_{android,ios}_sherpa_ort129.sh` 同源编译 `sherpa-onnx` 并链接 **`ORT 1.29.0`** + 注入 **`session.intra_op.allow_spinning = 0`**，同步支持 Android 16KB 页对齐与 iOS 静态库瘦身（`-14 MB`）。
- **实测排除项**：`mlas.enable_gemm_fastmath_arm64_bfloat16=1`（`PLC110` 实测更慢且句长漂移 `±120ms`）、Android NNAPI / NPU（算子碎片化或强制量化底噪）、`mlx-swift` / `kokoro-ios`（iOS 纯 FP32 已达 **`RTF = 0.358`**）。

## ADR-008：无缝队列播放、固定 `1.0x` 合成、迟滞缓冲、线程能效与智能回溯/淡出
- **决策**：
  - 内存流模式（Android / iOS / macOS Debug）统一采用 `ConcatenatingAudioSource(useLazyPreparation: false)` + `MemoryWavAudioSource`；Windows 使用补丁版 `third_party/just_audio_media_kit`。
  - Kokoro 与 Qwen3 均固定 **`1.0x`** 合成，由播放端保音高变速；移动端采用 `10s / 24s`（高热 `8s / 20s` + `350ms` 冷却）迟滞缓冲。
  - 推理线程调低优先级：Android `setpriority(PRIO_PROCESS, 0, 4)`（`NI=+4`），iOS `pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0)`。
  - 暂停 ≥10 分钟或中断恢复执行句首回溯 + `300ms` 渐入；睡眠定时器最后 `30s` 平滑淡出。

## ADR-009：解锁 Kokoro 全部 103 位音色、动态呼吸留白 + 舒适底噪 + RMS 均衡与自定义读音词典
- **背景**：精选 9/23 音色难以覆盖长篇多角色书；固定峰值归一化导致短叹词与长叙述响度起伏；网文专有名词/多音字偶发误读；`sherpa-onnx` 的 `silence_scale: 0.2` 会引发停顿长短倒挂。
- **决策**：解锁 `voices.bin` 全部 103 位说话人（保留 21 位人工听审推荐与 10 位英文推荐标记，支持搜索与星标收藏）；`silence_scale` 调至 `0.75`，配合自适应保守静音裁剪、分层呼吸留白 + `-65 dBFS` 舒适底噪、RMS 响度均衡（`0.085`）与 `book_pronunciations` 最长匹配词典。
- **回归保障**：内置 `regression_sentences()` 10 句固定评测集与 `test_kokoro_regression_benchmark`。
