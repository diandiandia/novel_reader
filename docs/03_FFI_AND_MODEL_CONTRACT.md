# FFI 接口与本地模型契约

## 1. Rust ↔ Flutter 核心接口（`rust/src/api/mod.rs`）

所有接口均标注 `#[frb]`，通过 `flutter_rust_bridge 2.7.0` 生成 Dart 绑定至 `lib/src/rust/`（当前 `rustContentHash = 650284463`，修改 Rust API 后必须重新执行 `flutter_rust_bridge_codegen generate`）：

| 函数名 | 参数 | 返回值 | 职责 |
| :--- | :--- | :--- | :--- |
| `switch_active_engine` | `kind: TtsEngineKind`, `model_dir: String` | `Result<bool>` | 先取消在途合成并卸载旧引擎释放内存，再加载指定目录模型 |
| `init_kokoro_engine` | `model_dir: String` | `Result<bool>` | `switch_active_engine(KokoroV11, model_dir)` 快捷封装 |
| `init_qwen3_custom_engine` | `model_dir: String` | `Result<bool>` | `switch_active_engine(Qwen3Tts06BCustom, model_dir)` 快捷封装 |
| `unload_tts_engine` | 无 | `()` | 取消在途合成并主动释放常驻内存的 TTS 权重 |
| `get_engine_diagnostics` | 无 | `EngineDiagnostics` | 返回 `is_loaded / engine_kind / model_dir / accelerator / sample_rate` |
| `list_voices_for_engine` | `kind: TtsEngineKind` | `Vec<VoiceProfile>` | 返回对应引擎音色清单（Kokoro 精选 23 位 / Qwen3 官方 9 位） |
| `synthesize_sentence` | `text, voice_id, speaker_sid, speed, enable_denoise` | `Result<SynthesizedAudio>` | 合成单句 24kHz PCM16 WAV（含文本清洗、静音裁剪与 DSP）；传入哨兵 `"__NOVEL_READER_CANCEL__"` 触发 `SYNTH_EPOCH` 取消并返回空音频 |
| `benchmark_active_engine` | `sample_text, voice_id, speaker_sid, enable_denoise` | `Result<BenchmarkResult>` | 实测 `audio_duration_ms / synth_elapsed_ms / rtf / wav_size_bytes` |
| `analyze_paragraph_roles` | `paragraphs: Vec<(u32, String)>` | `Vec<RoleSegment>` | 规则切分旁白与人物对话片段（单段强制 `<= 80` 字） |

### 统一 `TtsEngine` Trait（`rust/src/tts/engine.rs`）

- 枚举 `TtsEngineKind`：`KokoroV11`、`Qwen3Tts06BCustom`。
- 核心方法：`kind(&self)`、`sample_rate(&self) -> u32`（统一 `24_000`）、`list_voices(&self)`、`synthesize(&self, req: &SynthesisRequest) -> Result<SynthesizedAudio>`。
- 输出结构 `SynthesizedAudio`：`sample_rate: u32`、`wav_bytes: Vec<u8>`、`duration_ms: u32`。

## 2. 本地模型目录结构约定

模型默认下载至 `<AppDocuments>/models/<model_id>/`（定义见 `lib/features/model_manager/model_manifest.dart`）：

### 2.1 `kokoro-multi-lang-v1_1-fp32`（约 `348MB`，四端通用）
- 下载包：`kokoro-multi-lang-v1_1.tar.bz2`（在 Dart `Isolate` 中解压）。
- 必需文件：`model.onnx`、`voices.bin`、`tokens.txt`、`espeak-ng-data/`；可选资源：`lexicon-us-en.txt`、`lexicon-zh.txt`、`dict/`。
- **中文 FST 正则化（已启用）**：`rust/src/tts/kokoro.rs` 通过 `SafeKokoroTts` 直调 `sherpa-rs-sys` C API 并托管全部 `CString` 生命周期，已规避 `sherpa-rs 0.6.8` 悬垂指针崩溃；按顺序挂载 `date-zh.fst`、`number-zh.fst`、`phone-zh.fst`。
- 运行时参数：`silence_scale = 0.75`；桌面端 `2..=4` 线程、Android `6` 线程（8 核+，`NI=+4`）、iOS `2` 线程；单句硬上限 `80` 字。
- 说话人索引：模型共 103 位（`0–2` 原生英文女声、`3–57` 中文女声 `zf_*`、`58–102` 中文男声 `zm_*`，**无原生英文男声**）；应用层精选 **23 位**（10 男 10 女普通话 + 3 原生英文女声，详见 `rust/src/tts/kokoro.rs` 与 `lib/features/tts_player/kokoro_voices.dart`，两者严格对齐）。
- 实测参考：macOS Apple Silicon（4 线程 + DSP）`RTF = 0.239`（`load 1407ms` / `synth 2144ms`）；Android 8 核（PLC110）6 线程 `RTF ≈ 0.595`。

### 2.2 `qwen3-tts-0.6b-customvoice`（约 `2494MB`，桌面端 Candle）
- 启用特性：`desktop-qwen3`（vendored `rust/third_party/qwen3-tts` 0.3.0 / Candle 0.9；Apple Silicon 自动启用 `metal + accelerate`，其他平台启用 `cpu`）。
- 必需文件：`config.json`、`model.safetensors`、`speech_tokenizer/model.safetensors` 以及分词器文件（`tokenizer.json` 或 `vocab.json` + `merges.txt`）；清单同时拉取 `generation_config.json`、`preprocessor_config.json`、`tokenizer_config.json`、`speech_tokenizer/{config,configuration,preprocessor_config}.json`（官方源 HuggingFace，国内镜像 **ModelScope**）。
- 环境变量：`QWEN3_CPU_QUANT` 可选 `none` | `q8` | `q4k`（CPU 默认 **`Q4K`**，`TextProjection` 保持 `F32`）。
- 推理模式：默认官方 `non_streaming_mode=True`（`prefill_custom_voice_non_streaming`），自动按字符集识别 `zh / ja / ko / en`，强制 `<= 80` 字分句，**不做 Rust 线性调速**（倍速由播放端保音高处理）。
- 官方 9 种内置音色 ID（区分大小写，`resolve_speaker_id` 未知 ID 回退至 `Serena`）：
  - 推荐默认：`Serena (3)`（温柔女声 · 默认最稳）、`Vivian (4)`（明快女声 · 稳定）
  - 可选音色：`Uncle_Fu (0)`（普通话 · 0.6B 易波动，`recommended: false`）、`Dylan (1)`（北京话方言）、`Eric (2)`（四川话方言）、`Ryan (5)`（英文男）、`Aiden (6)`（英文男）、`Ono_Anna (7)`（日语女）、`Sohee (8)`（韩语女）

## 3. 预置试听音频资源契约（`assets/voice_previews/`）

- 命名约定：`<engine_key>_<voice_id>.m4a` 或 `.wav`（`kokoro_v11_*` / `qwen3_06b_*`）。
- `role_voice_sheet.dart` 在调用 `setAsset()` 前**必须先查 `AssetManifest`**，按 `.m4a` → `.wav` 顺序匹配；未命中的音色直接走 Rust 实时合成试听，避免 `setAsset` 抛出错误吞掉实时试听链路。
- 当前打包资源：Kokoro 9 份 `.m4a`；Qwen3 9 份（`Serena / Vivian / Dylan` 为 `.m4a`，`Aiden / Eric / Ono_Anna / Ryan / Sohee / Uncle_Fu` 为重新合成的干净 `.wav`）。

## 4. 原生平台桥接与动态库加载契约

- **Rust 原生库加载（`lib/main.dart`）**：
  - **Windows**：`windows/CMakeLists.txt` 强制校验 `rust/target/release/novel_reader_core.dll` 存在且体积 `>= 1,000,000` 字节，并将 `novel_reader_core.dll`、`cargs.dll`、`onnxruntime.dll`、`onnxruntime_providers_shared.dll`、`sherpa-onnx-c-api.dll`、`sherpa-onnx-cxx-api.dll` 拷贝至可执行文件同级目录。
  - **macOS**：`scripts/build_macos_rust.sh` 将 `libnovel_reader_core.dylib`、`libsherpa-onnx-c-api.dylib`、`libonnxruntime.1.17.1.dylib` 嵌入并签名至 `Contents/Frameworks/`，Dart 侧以 `ExternalLibrary.open(...)` 加载。
  - **iOS**：通过 `ExternalLibrary.process(iKnowHowToUseIt: true)` 加载静态链接库（未链接时平滑回退静默预览模式）。
- **系统查词 Channel**：`com.novelreader/system_dictionary`，方法 `lookup(word: String)`；macOS 与 iOS 已接入 `Runner/` 并注册，插件模板位于 `native_bridges/{ios,android,macos}/`，Windows 走轻量回退弹窗。
- **锁屏媒体与后台音频**：`lib/core/platform/audio_handler.dart` 通过 `AudioService.init` 注册全局 `ReaderAudioHandler` 单例；配置 `AudioSessionConfiguration.speech()` 并监听音频中断与拔耳机自动暂停。
