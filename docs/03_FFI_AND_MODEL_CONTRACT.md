# FFI 接口与本地模型契约

## 1. Rust ↔ Flutter 核心接口（`rust/src/api/mod.rs`）

所有接口均已标注 `#[frb]`，执行 `flutter_rust_bridge_codegen generate` 后自动生成 Dart 绑定至 `lib/src/rust/`：

| 函数名 | 参数 | 返回值 | 职责 |
| :--- | :--- | :--- | :--- |
| `switch_active_engine` | `kind: TtsEngineKind`, `model_dir: String` | `Result<bool>` | 先卸载旧引擎释放内存，再加载指定目录模型 |
| `unload_tts_engine` | 无 | `()` | 主动释放常驻内存的 TTS 权重 |
| `get_engine_diagnostics` | 无 | `EngineDiagnostics` | 查询当前已加载引擎、加速后端（Metal/DirectML/CPU）与采样率 |
| `list_voices_for_engine` | `kind: TtsEngineKind` | `Vec<VoiceProfile>` | 返回对应引擎内置音色清单 |
| `synthesize_sentence` | `text, voice_id, speaker_sid, speed, enable_denoise` | `Result<SynthesizedAudio>` | 合成单句 24kHz PCM16 WAV（含 DSP 后处理） |
| `benchmark_active_engine` | `sample_text, voice_id, speaker_sid, enable_denoise` | `Result<BenchmarkResult>` | 实测音频时长、合成耗时与 RTF |
| `analyze_paragraph_roles` | `paragraphs: Vec<(u32, String)>` | `Vec<RoleSegment>` | 规则切分旁白与人物对话片段 |

## 2. 本地模型目录结构约定

模型默认下载至 `<AppDocuments>/models/<model_id>/`：

### 2.1 `kokoro-multi-lang-v1_1-fp32`
- 必需文件：`model.onnx`、`voices.bin`、`tokens.txt`、`espeak-ng-data/`；可选资源：`lexicon-us-en.txt`、`lexicon-zh.txt`、`dict/`。
- 运行时参数：桌面端 `num_threads = 4`、移动端 `num_threads = 2`；`KokoroEngine::synthesize` 与 Dart `RuleBasedRoleSplitter` 均强制 `<= 80` 字分句以控制移动端峰值内存。
- 已知上游限制：`sherpa-rs 0.6.8` 的 `CommonTtsConfig::to_raw()` 传入 `rule_fsts` 会提前释放 `CString` 造成悬垂指针崩溃，当前暂不挂载 `date-zh.fst` / `number-zh.fst` / `phone-zh.fst`。
- 说话人索引：共 103 位（`0–2` 英文女声、`3–57` 中文女声 `zf_*`、`58–102` 中文男声 `zm_*`），默认精选池定义见 `rust/src/tts/kokoro.rs` 与 `lib/features/tts_player/kokoro_voices.dart`。
- Apple Silicon 实测参考（同一句 ~9s 音频，4 线程 + DSP 降噪）：`FP32` 加载 `1407ms` / 合成 `2144ms` / **`RTF = 0.239`**。

### 2.2 `qwen3-tts-0.6b-customvoice`（桌面端，Candle + Metal / CPU）

> **状态**：**已实现**（Rust `desktop-qwen3` 特性接入 `qwen3-tts` 0.3.0 / Candle 0.9，macOS Apple Silicon 自动启用 Metal + Accelerate）。直接加载官方 `Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice` Safetensors 权重，无需 ONNX 导出。

- 必需文件：`config.json`、`model.safetensors`、`speech_tokenizer/model.safetensors`、以及分词器文件（`tokenizer.json` 或 `vocab.json` + `merges.txt`）；清单同时拉取 `generation_config.json`、`preprocessor_config.json`、`tokenizer_config.json`、`speech_tokenizer/*.json`（总计约 2.49GB）。
- 自动语种识别：根据字符集自动映射 `zh` / `ja` / `ko` / `en`，强制 `<= 80` 字分句，支持线性重采样调速与 DSP 后处理。
- 官方 9 种内置音色 ID（区分大小写）：`Uncle_Fu (0)`、`Dylan (1)`、`Eric (2)`、`Serena (3)`、`Vivian (4)`、`Ryan (5)`、`Aiden (6)`、`Ono_Anna (7)`、`Sohee (8)`。

## 3. 原生平台桥接与动态库加载契约

- **Rust 原生库加载（`lib/main.dart`）**：
  - **macOS**：沙盒 `.app` 通过 `scripts/build_macos_rust.sh` 将 `libnovel_reader_core.dylib`、`libsherpa-onnx-c-api.dylib`、`libonnxruntime.1.17.1.dylib` 嵌入并签名至 `Contents/Frameworks/`，Dart 侧以 `ExternalLibrary.open(...)` 加载。
  - **iOS**：通过 `ExternalLibrary.process(iKnowHowToUseIt: true)` 加载静态链接库（未链接时平滑回退预览模式）。
- **系统查词 Channel**：`com.novelreader/system_dictionary`，方法 `lookup(word: String)`；macOS 与 iOS 均已接入 `Runner/` 并分别在 `MainFlutterWindow.swift` 与 `AppDelegate.swift`（`didInitializeImplicitFlutterEngine`）注册，插件模板同步保存在 `native_bridges/{ios,android,macos}/`。
- **锁屏媒体与后台音频**：`lib/core/platform/audio_handler.dart` 通过 `AudioService.init` 注册全局 `ReaderAudioHandler` 单例并注入 `TtsController`；配置 `AudioSessionConfiguration.speech()` 并监听音频中断与拔耳机（`becomingNoisyEventStream`）自动暂停。