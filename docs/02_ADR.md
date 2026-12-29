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

## ADR-005：移动端单引擎（Kokoro 1.1 FP32）+ 桌面端双引擎（+ Qwen3-TTS 0.6B CustomVoice）
- **背景**：移动端受内存/发热/后台保活约束；桌面端算力充裕。
- **决策**：统一 `TtsEngine` Trait；桌面端通过 `desktop-qwen3` 接入纯 Rust **Candle + Metal / Accelerate**（`qwen3-tts` 0.3.0）直载官方 Safetensors 权重。`book_roles` 按 `engine_kind` 独立存储，切换引擎先原子释放旧权重再加载新权重。

## ADR-006：多角色采用「一期规则引擎 + 二期本地小 LLM 缓存」两级混合
- **背景**：朗读时实时跑 LLM 会与 TTS 争抢内存与 CPU。
- **决策**：一期用零延迟引号切分 + 引号外引导词匹配，且**无自定义角色时强制纯旁白单音色锁定（`splitDialogue: false`）**；SQLite 预留 `chapter_role_segments` 表供二期接入离线 LLM 预分析。

## ADR-007：移动端升级至 `ONNX Runtime 1.29.0`（KleidiAI + `allow_spinning=0`），放弃 BF16 fast-math / NNAPI / GPU / MLX-Swift
- **背景**：`sherpa-rs-sys 0.6.8` 预编译的移动端 `ORT 1.17.1` 内存偏高（`PLC110` 峰值 `1148 MB`）、API 21 禁用 NNAPI 且无 KleidiAI。
- **决策**：通过 `scripts/build_{android,ios}_sherpa_ort129.sh` 同源编译 `sherpa-onnx` 并链接 **`ORT 1.29.0`** + 注入 **`session.intra_op.allow_spinning = 0`**，同步支持 Android 16KB 页对齐与 iOS 静态库瘦身（`-14 MB`）。
- **实测排除项**：
  - `mlas.enable_gemm_fastmath_arm64_bfloat16=1`：在 `PLC110` 上实测**更慢**（6t `0.567 → 0.598`、4t `0.715 → 0.832`）且句长漂移 `±120ms`（因 Kokoro 为 `Conv/InstanceNorm/Sin/LSTM` 混合图而非大矩阵 GEMM 主导）。
  - Android NNAPI / GPU & NPU：动态 shape + 控制/随机算子碎片化且 NPU 强制量化会引入底噪。
  - `mlx-swift` / `kokoro-ios`：iOS 锁屏后台 Metal 受限且中文 FST/G2P 生态较弱；当前 iOS 纯 FP32 已达 **`RTF = 0.358`**，暂无需引入 `FluidAudio` CoreML 拆分模型。

## ADR-008：无缝队列播放、固定 `1.0x` 合成 + 播放端变速、迟滞缓冲与线程能效调优
- **背景**：旧版每句 `stop() → setAudioSource() → play()` 导致 Android 句间卡顿；改变模型 `length_scale` 易引发语速与字距波动；固定 2 句预取导致 CPU 高频升降频；FRB 推理线程默认继承 UI 高优先级（Android `NI=-10`）。
- **决策**：
  - 内存流模式（Android / iOS / macOS Debug）统一采用 `ConcatenatingAudioSource(useLazyPreparation: false)` + `MemoryWavAudioSource`。
  - Kokoro 与 Qwen3 均固定 **`1.0x`** 合成，由 `AVPlayer` / `ExoPlayer` 保音高变速（切倍速零重合成、直中 LRU 缓存）。
  - 移动端采用高低水位迟滞缓冲（常态 `10s / 24s`，高热 `8s / 20s` + 句间 `350ms` 冷却）及 `18–55` 字短句合并。
  - 推理线程调低优先级：Android `setpriority(PRIO_PROCESS, 0, 4)`（`NI=+4`），iOS `pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0)`。
