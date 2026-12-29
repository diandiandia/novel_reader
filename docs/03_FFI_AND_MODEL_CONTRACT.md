# FFI 接口与本地模型契约

## 1. Rust ↔ Flutter 核心接口（`rust/src/api/mod.rs`）

所有接口标注 `#[frb]`，执行 `flutter_rust_bridge_codegen generate` 后生成 Dart 绑定至 `lib/src/rust/`：

| 函数名 | 参数 | 返回值 | 职责 |
| :--- | :--- | :--- | :--- |
| `switch_active_engine` | `kind: TtsEngineKind`, `model_dir: String` | `Result<bool>` | 先原子释放旧引擎权重，再加载指定目录模型 |
| `init_kokoro_engine` | `model_dir: String` | `Result<bool>` | `switch_active_engine(KokoroV11, ...)` 快捷封装 |
| `init_qwen3_custom_engine` | `model_dir: String` | `Result<bool>` | `switch_active_engine(Qwen3Tts06BCustom, ...)` 快捷封装 |
| `unload_tts_engine` | 无 | `()` | 主动释放常驻内存的 TTS 权重 |
| `get_engine_diagnostics` | 无 | `EngineDiagnostics` | 查询当前已加载引擎、加速后端与采样率 |
| `list_voices_for_engine` | `kind: TtsEngineKind` | `Vec<VoiceProfile>` | 返回对应引擎内置音色清单 |
| `synthesize_sentence` | `text, voice_id, speaker_sid, speed, enable_denoise` | `Result<SynthesizedAudio>` | 合成单句 24kHz PCM16 WAV（含清洗、静音裁剪与可选 DSP） |
| `benchmark_active_engine` | `sample_text, voice_id, speaker_sid, enable_denoise` | `Result<BenchmarkResult>` | 实测音频时长、合成耗时与 RTF |
| `analyze_paragraph_roles` | `paragraphs: Vec<(u32, String)>` | `Vec<RoleSegment>` | 规则切分旁白与人物对话片段 |

## 2. 本地模型目录结构约定

模型下载至 `<AppDocuments>/models/<model_id>/`（iOS 已设置 `isExcludedFromBackup = true`）：

### 2.1 `kokoro-multi-lang-v1_1-fp32`（全端唯一 Kokoro 精度）
- 必需文件：`model.onnx`（310.48 MB，81.15M FP32 参数）、`voices.bin`、`tokens.txt`、`espeak-ng-data/`。
- 可选资源：`lexicon-us-en.txt`、`lexicon-zh.txt`、`dict/` 以及中文 FST（按官方顺序加载：`date-zh.fst`、`number-zh.fst`、`phone-zh.fst`）。
- **FST 正则化已启用**：`rust/src/tts/kokoro.rs` 中的 `SafeKokoroTts` 直调 `sherpa-rs-sys` C API 并自行托管所有 `CString` 生命周期，已彻底规避 `sherpa-rs 0.6.8` 的 `rule_fsts` 悬垂指针崩溃。
- **推理运行时**：
  - Android / iOS：预置 **`ORT 1.29.0`（KleidiAI）** + 同源重编 `sherpa-onnx`（注入 `session.intra_op.allow_spinning = 0`）。
  - macOS / Windows：桌面端 `sherpa-onnx` 动态库。
- **线程与优先级**：
  - macOS / 桌面端：`cores.clamp(2, 4)`（实测 Apple Silicon 4 线程 **`RTF = 0.239`**）。
  - Android：`cores >= 8` 取 **`6`**、`cores >= 6` 取 `4`、其余 `2–4`，并调用 `setpriority(PRIO_PROCESS, 0, 4)`（`NI=+4`）。
  - iOS：`2` 线程，并调用 `pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0)`。
- **分句、清洗与音频参数**：
  - Rust 硬上限 `MAX_TTS_SENTENCE_CHARS = 80`；移动端 Kokoro 使用 `maxChars: 55` + `mergeShortSegments(18, 55)`。
  - `sanitize_for_kokoro()`：保留数字语境下的 `:`、`/`、`$`、`%`、`+`、`=`，转换 `！`/`!` → `。`、非数字冒号 → `，`，剥离会被 `espeak-ng` 念成英文单词的符号。
  - `silence_scale: 0.35`；`trim_edge_silence`（阈值 `0.004`，保留前 `35ms` / 后 `85ms`）；可开关 DSP（`80Hz` 高通、`noise_gate_threshold: 0.0015`、`noise_gate_attenuation: 0.55`、`target_peak: 0.92`、`fade_ms: 12.0`）。
  - 调用端固定以 **`speed = 1.0`** 合成，由 `AVPlayer` / `ExoPlayer` 保音高变速。
- **说话人索引**：共 103 位（`0–2` 英文女声、`3–57` 中文女声 `zf_*`、`58–102` 中文男声 `zm_*`），精选默认池见 `rust/src/tts/kokoro.rs` 与 `lib/features/tts_player/kokoro_voices.dart`。
- **真机实测参考**：
  - macOS Apple Silicon（4t）：`load 1407ms` / **`RTF = 0.239`**
  - Android `PLC110 (MT6991)`（6t, `ORT 1.29.0` + `allow_spinning=0`）：`VmHWM = 810 MB` / live **`RTF = 0.48–0.57`**（优化前 2t `1.398`，`ORT 1.17.1` `1148 MB`）
  - iOS `iPhone 18 Pro Max (iPhone19,7, iOS 27.3)`（2t, `ORT 1.29.0` + `allow_spinning=0` + `QOS_CLASS_USER_INITIATED`）：32 句/166s 加权 **`RTF = 0.358`**、`32/32 thermal=nominal`

### 2.2 `qwen3-tts-0.6b-customvoice`（桌面端，Candle + Metal / CPU）
- 必需文件：`config.json`、`model.safetensors`、`speech_tokenizer/model.safetensors`、分词器文件（`tokenizer.json` 或 `vocab.json` + `merges.txt`），清单同时拉取对应配置文件（总计约 `2.49 GB`）。
- 自动语种识别：`zh` / `ja` / `ko` / `en`，强制 `<= 80` 字分句。
- 稳定性参数：固定 per-speaker `seed: Some(42 + speaker_idx as u64)`，`temperature: 0.35`、`top_k: 12`、`top_p: 0.70`、`repetition_penalty: 1.12`；固定 `1.0x` 合成 + 播放端保音高变速；尾部静音裁剪与 DSP 后处理。
- 官方 9 种音色 ID（区分大小写）：`Uncle_Fu (0)`、`Dylan (1)`、`Eric (2)`、`Serena (3)`、`Vivian (4)`、`Ryan (5)`、`Aiden (6)`、`Ono_Anna (7)`、`Sohee (8)`。

## 3. 原生平台桥接与库加载契约

- **Rust 原生库加载（`lib/main.dart`）**：
  - **macOS**：`scripts/build_macos_rust.sh` 将 `libnovel_reader_core.dylib`、`libsherpa-onnx-c-api.dylib`、`libonnxruntime.1.17.1.dylib` 嵌入并签名至 `Contents/Frameworks/`，Dart 以 `ExternalLibrary.open(...)` 加载。
  - **iOS**：`NovelReaderCore.xcframework`（内联 `ORT 1.29.0` + 补丁版 `sherpa-onnx.a`，`rust/build.rs` 自动链接 `UIKit` 与 `Network`）通过 `-force_load` 静态链接；Xcode 须配置 `STRIP_STYLE = "non-global"` 与 `DEAD_CODE_STRIPPING = NO` 防止 Release 剥离 `_frb_*`；Dart 以 `ExternalLibrary.process(iKnowHowToUseIt: true)` 加载。
  - **Android**：`scripts/build_android_rust.sh` 将 `libnovel_reader_core.so`、`libsherpa-onnx-c-api.so`、`libonnxruntime.so`（`1.29.0`，16KB 页对齐）放入 `jniLibs/arm64-v8a/`，由 FRB 自动 `dlopen`。
- **MethodChannel / EventChannel 契约**：
  - `com.novelreader/system_dictionary`：`lookup(word: String)`（macOS / iOS / Android 已注册）。
  - `com.novelreader/screen_awake`：阅读页智能屏幕常亮（Android `FLAG_KEEP_SCREEN_ON`、iOS `isIdleTimerDisabled`、macOS IOKit `kIOPMAssertionTypePreventUserIdleDisplaySleep`）。
  - `com.novelreader/thermal_state`（EventChannel）与 `com.novelreader/thermal_state/query`（MethodChannel）：iOS / macOS `ProcessInfo.thermalState` 事件推送。
  - `com.novelreader/storage`：`excludeFromBackup(path: String)`（iOS 将 `Documents/models` 设为 `isExcludedFromBackup = true`）。
- **锁屏媒体与音频会话（`lib/core/platform/audio_handler.dart`）**：
  - `AudioService.init` 注册全局 `ReaderAudioHandler`，配置 `AudioSessionConfiguration.speech()`。
  - 播放时 `setActive(true)`，`stop()` 时 `setActive(false, notifyOthersOnDeactivation)` 归还系统焦点；监听中断开始/结束与拔耳机事件。
