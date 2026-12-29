# FFI 接口与本地模型契约

## 1. Rust ↔ Flutter 核心接口（`rust/src/api/mod.rs`）

所有接口标注 `#[frb]`，执行 `flutter_rust_bridge_codegen generate` 后生成 Dart 绑定至 `lib/src/rust/`：

| 函数名 | 参数 | 返回值 | 职责 |
| :--- | :--- | :--- | :--- |
| `switch_active_engine` | `kind: TtsEngineKind`, `model_dir: String` | `Result<bool>` | 先原子释放旧引擎权重，再加载指定目录模型 |
| `init_kokoro_engine` | `model_dir: String` | `Result<bool>` | `switch_active_engine(KokoroV11, ...)` 快捷封装 |
| `init_qwen3_custom_engine` | `model_dir: String` | `Result<bool>` | `switch_active_engine(Qwen3Tts06BCustom, ...)` 快捷封装 |
| `unload_tts_engine` | 无 | `()` | 主动释放常驻内存的 TTS 权重 |
| `cancel_tts_synthesis` | 无 | `()` | 递增 `SYNTH_EPOCH` 立即取消在途 Qwen3 合成 |
| `get_engine_diagnostics` | 无 | `EngineDiagnostics` | 查询当前已加载引擎、加速后端与采样率 |
| `list_voices_for_engine` | `kind: TtsEngineKind` | `Vec<VoiceProfile>` | 返回对应引擎内置音色清单（Kokoro 全部 103 位 / Qwen3 9 位） |
| `synthesize_sentence` | `text, voice_id, speaker_sid, speed, enable_denoise` | `Result<SynthesizedAudio>` | 合成单句 24kHz PCM16 WAV（含清洗、保守裁剪、RMS 均衡、呼吸留白与舒适底噪） |
| `benchmark_active_engine` | `sample_text, voice_id, speaker_sid, enable_denoise` | `Result<BenchmarkResult>` | 实测音频时长、合成耗时与 RTF |
| `analyze_paragraph_roles` | `paragraphs: Vec<(u32, String)>` | `Vec<RoleSegment>` | 规则切分旁白与人物对话片段 |

## 2. 本地模型目录结构约定

模型下载至 `<AppDocuments>/models/<model_id>/`（iOS 已设置 `isExcludedFromBackup = true`）：

### 2.1 `kokoro-multi-lang-v1_1-fp32`（全端唯一 Kokoro 精度）
- 必需文件：`model.onnx`（310.48 MB，81.15M FP32 参数）、`voices.bin`、`tokens.txt`、`espeak-ng-data/`。
- 可选资源：`lexicon-us-en.txt`、`lexicon-zh.txt`、`dict/` 以及中文 FST（按官方顺序加载：`date-zh.fst`、`number-zh.fst`、`phone-zh.fst`）。
- **FST 正则化已启用**：`SafeKokoroTts` 直调 `sherpa-rs-sys` C API 并自行托管所有 `CString` 生命周期，已规避 `sherpa-rs 0.6.8` 的 `rule_fsts` 悬垂指针崩溃。
- **推理运行时**：Android / iOS 使用预置 **`ORT 1.29.0`（KleidiAI + `allow_spinning=0`）**；macOS / Windows 使用桌面端 `sherpa-onnx` 动态库。
- **线程与优先级**：macOS / 桌面端 `cores.clamp(2, 4)`；Android `6`（≥8 核）/ `4`（≥6 核）+ `NI=+4`；iOS `2` + `QOS_CLASS_USER_INITIATED`。
- **关键参数**：
  - `silence_scale: 0.75`（避免 `sherpa-onnx` `ScaleSilence` 导致停顿倒挂）。
  - `trim_edge_silence_conservative(0.0012, head_ms, tail_ms)` + `kokoro_outer_tail_ms`。
  - 分层呼吸停顿 `pause_ms_after_chunk`（`…` `320ms` / `。！？` `240ms` / `；` `190ms` / `，、` `120ms`）+ `-65 dBFS` 确定性舒适底噪。
  - `process_pcm`：`80Hz` 高通、`0.0015 / 0.55` 软噪声门、RMS 响度均衡（`0.085`、`0.15~3.0` 增益限幅、`tanh` 软拐点）、`12ms` 余弦淡入淡出。
  - 调用端固定 **`speed = 1.0`** 合成，由播放端保音高变速。
- **说话人索引（全部 103 位已解锁）**：`0–1` 美式英文女声 `af_*`、`2` 英式英文女声 `bf_vale`、`3–57` 中文女声 `zf_*`（55 位）、`58–102` 中文男声 `zm_*`（45 位），无原生英文男声。人工听审精选 21 位推荐 + 10 位英文推荐见 `rust/src/tts/kokoro.rs` 与 `lib/features/tts_player/kokoro_voices.dart`。
- **真机实测参考**：
  - macOS Apple Silicon（4t, 10 句回归基准）：**`avg_rtf = 0.222`**、`active_rms_std = 0.0006`、`clipped = 0`
  - Android `PLC110 (MT6991)`（6t, `ORT 1.29.0` + `allow_spinning=0`）：`VmHWM = 810 MB` / live **`RTF = 0.48–0.57`**
  - iOS `iPhone 18 Pro Max (iPhone19,7, iOS 27.3)`（2t, `ORT 1.29.0` + `QOS_CLASS_USER_INITIATED`）：32 句/166s 加权 **`RTF = 0.358`**、`32/32 thermal=nominal`

### 2.2 `qwen3-tts-0.6b-customvoice`（桌面端，vendored `qwen3-tts 0.3.0` / `Candle 0.9`）
- 必需文件：`config.json`、`model.safetensors`、`speech_tokenizer/model.safetensors`、分词器文件（`tokenizer.json` 或 `vocab.json` + `merges.txt`），总计约 `2.49 GB`。
- 加速与优化：macOS Apple Silicon 启用 Metal + Accelerate（`BF16`）；Windows CPU 启用默认 `Q4K` 量化与零 `im2col` `gemm` 卷积优化（`Decoder12Hz` 提速 `2.34×–2.67×`，`Serena` `RTF ≈ 1.05`）。
- 稳定性参数：`non_streaming_mode=True`，固定 per-speaker `seed: Some(42 + speaker_idx as u64)`，`temperature: 0.35`、`top_k: 12`、`top_p: 0.70`、`repetition_penalty: 1.12`；动态帧上限 `estimate_max_frames()` + 自适应 `trim_trailing_silence(0.0015, 280)` + `SYNTH_EPOCH` 可取消。
- 官方 9 种音色 ID（区分大小写）：`Serena (3, 默认推荐)`、`Vivian (4, 推荐)`、`Uncle_Fu (0)`、`Dylan (1)`、`Eric (2)`、`Ryan (5)`、`Aiden (6)`、`Ono_Anna (7)`、`Sohee (8)`。

## 3. 原生平台桥接与库加载契约

- **Rust 原生库加载（`lib/main.dart`）**：
  - **macOS**：`scripts/build_macos_rust.sh` 嵌入并签名 3 个 dylib 至 `Contents/Frameworks/`，`ExternalLibrary.open(...)` 加载。
  - **iOS**：`NovelReaderCore.xcframework`（内联 `ORT 1.29.0` + `sherpa-onnx.a`，`rust/build.rs` 自动链接 `UIKit`/`Network`）静态链接；Xcode 须配置 `STRIP_STYLE = "non-global"` 与 `DEAD_CODE_STRIPPING = NO`；`ExternalLibrary.process(iKnowHowToUseIt: true)` 加载。
  - **Android**：`scripts/build_android_rust.sh` 将 3 个 `.so`（`ORT 1.29.0`，16KB 页对齐）放入 `jniLibs/arm64-v8a/`，由 FRB 自动 `dlopen`。
  - **Windows**：`windows/CMakeLists.txt` 强制校验 `novel_reader_core.dll >= 1,000,000 bytes` 并拷贝至产物目录。
- **MethodChannel / EventChannel 契约**：
  - `com.novelreader/system_dictionary`：`lookup(word: String)`（macOS / iOS / Android）。
  - `com.novelreader/screen_awake`：智能屏幕常亮（Android / iOS / macOS）。
  - `com.novelreader/thermal_state`（EventChannel）与 `com.novelreader/thermal_state/query`（MethodChannel）：iOS / macOS `ProcessInfo.thermalState`。
  - `com.novelreader/storage`：`excludeFromBackup(path: String)`（iOS 排除 `Documents/models` 的 iCloud 备份）。
- **锁屏媒体与音频会话（`lib/core/platform/audio_handler.dart`）**：
  - `AudioService.init` 注册全局 `ReaderAudioHandler`，`AudioSessionConfiguration.speech()`，`stop()` 时归还音频焦点并支持中断自动恢复。
