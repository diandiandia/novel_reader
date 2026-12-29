use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use anyhow::{anyhow, Result};
use crate::role_engine::{split_long_text, MAX_TTS_SENTENCE_CHARS};
#[cfg(feature = "desktop-qwen3")]
use super::dsp::pause_ms_after_chunk;
use super::dsp::{
    apply_cosine_fade, encode_wav_pcm16, process_qwen3_pcm, sanitize_for_qwen3,
    trim_trailing_silence,
};
use super::engine::{SynthesisRequest, SynthesizedAudio, TtsEngine, TtsEngineKind, VoiceProfile};

/// 全局合成代次计数：用户切句/停止/切引擎时自增，使已过期的 Qwen3 推理立即在下一帧中断释放互斥锁
static SYNTH_EPOCH: AtomicU64 = AtomicU64::new(0);

/// 取消当前正在进行的或排队中的 Qwen3 合成请求
pub fn cancel_active_synthesis() {
    SYNTH_EPOCH.fetch_add(1, Ordering::SeqCst);
}
/// Qwen3-TTS 单片上限与全局 80 字对齐，避免过短切片反复重置韵律并产生额外 decode 开销
const QWEN3_MAX_CHUNK_CHARS: usize = MAX_TTS_SENTENCE_CHARS;

/// 根据文本长度动态估算最大生成帧数（12.5 Hz，每帧 80ms）。
/// Qwen3-TTS 0.6B 默认 `max_length=2048`（约 164 秒音频），偶发漏触发 EOS 时会导致单句卡死 ~98 秒
/// 并占用数 GB 显存；按文本估算合理上限可避免无限转圈，同时为 80 字内正常语速留足余量。
pub fn estimate_max_frames(text: &str) -> usize {
    let mut est_secs = 2.0f32;
    for ch in text.chars() {
        let code = ch as u32;
        if (0x4E00..=0x9FFF).contains(&code)
            || (0x3040..=0x30FF).contains(&code)
            || (0xAC00..=0xD7AF).contains(&code)
        {
            est_secs += 0.44;
        } else if ch.is_ascii_alphanumeric() {
            est_secs += 0.12;
        } else if matches!(
            ch,
            '，' | '。' | '！' | '？' | '；' | '：' | ',' | '.' | '!' | '?' | ';' | ':'
        ) {
            est_secs += 0.50;
        } else if !ch.is_whitespace() {
            est_secs += 0.08;
        }
    }
    ((est_secs * 12.5).ceil() as usize).clamp(48, 320)
}

/// Qwen3-TTS-12Hz-0.6B-CustomVoice 官方内置 9 种精品多语种音色
/// 注意：官方 config.json 中 Dylan 为北京话方言，Eric 为四川话方言；
/// 实测 Serena / Vivian 在 0.6B + Q4K + non_streaming 下音色最稳定、无叹气怪音，故默认旁白首选 Serena；
/// Uncle_Fu 在 0.6B 中情绪与气声起伏较大，保留可选。
pub fn official_qwen3_custom_voices() -> Vec<VoiceProfile> {
    vec![
        VoiceProfile { voice_id: "Serena".into(),   speaker_sid: 3, display_name: "温柔女声 · Serena（普通话 · 最稳）".into(),  gender: "female".into(), language: "zh".into(), recommended: true },
        VoiceProfile { voice_id: "Vivian".into(),   speaker_sid: 4, display_name: "明快女声 · Vivian（普通话 · 稳定）".into(),  gender: "female".into(), language: "zh".into(), recommended: true },
        VoiceProfile { voice_id: "Uncle_Fu".into(), speaker_sid: 0, display_name: "沉稳大叔 · Uncle_Fu（普通话 · 0.6B 易波动）".into(), gender: "male".into(), language: "zh".into(), recommended: false },
        VoiceProfile { voice_id: "Dylan".into(),    speaker_sid: 1, display_name: "北京话男声 · Dylan（方言）".into(),   gender: "male".into(), language: "zh".into(), recommended: false },
        VoiceProfile { voice_id: "Eric".into(),     speaker_sid: 2, display_name: "四川话男声 · Eric（方言）".into(),    gender: "male".into(), language: "zh".into(), recommended: false },
        VoiceProfile { voice_id: "Ryan".into(),     speaker_sid: 5, display_name: "动感英文男声 · Ryan".into(), gender: "male".into(), language: "en".into(), recommended: false },
        VoiceProfile { voice_id: "Aiden".into(),    speaker_sid: 6, display_name: "自然英文男声 · Aiden".into(), gender: "male".into(), language: "en".into(), recommended: false },
        VoiceProfile { voice_id: "Ono_Anna".into(), speaker_sid: 7, display_name: "日语女声 · Ono_Anna".into(), gender: "female".into(), language: "ja".into(), recommended: false },
        VoiceProfile { voice_id: "Sohee".into(),    speaker_sid: 8, display_name: "韩语女声 · Sohee".into(),    gender: "female".into(), language: "ko".into(), recommended: false },
    ]
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DesktopAccelerator {
    Metal,
    Cuda,
    Cpu,
}

impl DesktopAccelerator {
    pub fn as_str(&self) -> &'static str {
        match self {
            DesktopAccelerator::Metal => "macOS Metal (Candle)",
            DesktopAccelerator::Cuda => "CUDA (Candle)",
            DesktopAccelerator::Cpu => {
                if cfg!(all(target_arch = "x86_64", target_feature = "avx2")) {
                    "CPU (Candle Q4_K AVX2)"
                } else {
                    "CPU (Candle Q4_K)"
                }
            }
        }
    }
}

/// 根据文本字符特征粗略识别语种（与 Qwen3-TTS 支持的主流阅读语种对齐）
pub fn detect_language_tag(text: &str, voice_id: &str) -> &'static str {
    let mut has_kana = false;
    let mut has_hangul = false;
    let mut has_cjk = false;
    for ch in text.chars() {
        let code = ch as u32;
        if (0x3040..=0x30FF).contains(&code) {
            has_kana = true;
            break;
        }
        if (0xAC00..=0xD7AF).contains(&code) {
            has_hangul = true;
            break;
        }
        if (0x4E00..=0x9FFF).contains(&code) {
            has_cjk = true;
        }
    }
    if has_kana {
        "ja"
    } else if has_hangul {
        "ko"
    } else if has_cjk {
        "zh"
    } else {
        match voice_id {
            "Ono_Anna" => "ja",
            "Sohee" => "ko",
            "Ryan" | "Aiden" => "en",
            _ => "en",
        }
    }
}

#[cfg(feature = "desktop-qwen3")]
fn map_speaker(voice_id: &str) -> qwen3_tts::Speaker {
    match voice_id {
        "Uncle_Fu" => qwen3_tts::Speaker::UncleFu,
        "Dylan" => qwen3_tts::Speaker::Dylan,
        "Eric" => qwen3_tts::Speaker::Eric,
        "Serena" => qwen3_tts::Speaker::Serena,
        "Vivian" => qwen3_tts::Speaker::Vivian,
        "Ryan" => qwen3_tts::Speaker::Ryan,
        "Aiden" => qwen3_tts::Speaker::Aiden,
        "Ono_Anna" => qwen3_tts::Speaker::OnoAnna,
        "Sohee" => qwen3_tts::Speaker::Sohee,
        _ => qwen3_tts::Speaker::UncleFu,
    }
}

#[cfg(feature = "desktop-qwen3")]
fn map_language(tag: &str) -> qwen3_tts::Language {
    match tag {
        "ja" => qwen3_tts::Language::Japanese,
        "ko" => qwen3_tts::Language::Korean,
        "en" => qwen3_tts::Language::English,
        _ => qwen3_tts::Language::Chinese,
    }
}

pub struct Qwen3CustomVoiceEngine {
    model_dir: PathBuf,
    sample_rate: u32,
    accelerator: DesktopAccelerator,
    #[cfg(feature = "desktop-qwen3")]
    model: parking_lot::Mutex<qwen3_tts::Qwen3TTS>,
}

impl Qwen3CustomVoiceEngine {
    pub fn load(model_dir: impl AsRef<Path>) -> Result<Self> {
        let dir = model_dir.as_ref().to_path_buf();
        if !dir.exists() {
            return Err(anyhow!("Qwen3-TTS 0.6B 模型目录不存在: {}", dir.display()));
        }

        // 校验官方 Safetensors 权重目录完整性
        let config_path = dir.join("config.json");
        let weights_path = dir.join("model.safetensors");
        let speech_tok_path = dir.join("speech_tokenizer").join("model.safetensors");
        for required in [&config_path, &weights_path, &speech_tok_path] {
            if !required.exists() {
                return Err(anyhow!("缺少必要模型文件: {}", required.display()));
            }
        }
        let has_tokenizer = dir.join("tokenizer.json").exists()
            || (dir.join("vocab.json").exists() && dir.join("merges.txt").exists());
        if !has_tokenizer {
            return Err(anyhow!(
                "缺少分词器文件：需包含 tokenizer.json 或 vocab.json + merges.txt"
            ));
        }

        #[cfg(feature = "desktop-qwen3")]
        let (model, accelerator) = {
            qwen3_tts::init_optimal_cpu_threads();
            let device = qwen3_tts::auto_device()
                .map_err(|e| anyhow!("初始化 Qwen3-TTS 计算设备失败: {e}"))?;
            let accel = if device.is_metal() {
                DesktopAccelerator::Metal
            } else if device.is_cuda() {
                DesktopAccelerator::Cuda
            } else {
                DesktopAccelerator::Cpu
            };
            let dir_str = dir.to_string_lossy().into_owned();
            let tts = qwen3_tts::Qwen3TTS::from_pretrained(&dir_str, device)
                .map_err(|e| anyhow!("加载 Qwen3-TTS 0.6B 权重失败: {e}"))?;
            (parking_lot::Mutex::new(tts), accel)
        };

        #[cfg(not(feature = "desktop-qwen3"))]
        let accelerator = if cfg!(target_os = "macos") && cfg!(target_arch = "aarch64") {
            DesktopAccelerator::Metal
        } else {
            DesktopAccelerator::Cpu
        };

        Ok(Self {
            model_dir: dir,
            sample_rate: 24_000,
            accelerator,
            #[cfg(feature = "desktop-qwen3")]
            model,
        })
    }

    pub fn model_dir(&self) -> &Path {
        &self.model_dir
    }

    pub fn accelerator(&self) -> DesktopAccelerator {
        self.accelerator
    }

    pub fn resolve_speaker_id(voice_id: &str) -> (&'static str, i64) {
        match voice_id {
            "Uncle_Fu" => ("Uncle_Fu", 0),
            "Dylan" => ("Dylan", 1),
            "Eric" => ("Eric", 2),
            "Serena" => ("Serena", 3),
            "Vivian" => ("Vivian", 4),
            "Ryan" => ("Ryan", 5),
            "Aiden" => ("Aiden", 6),
            "Ono_Anna" => ("Ono_Anna", 7),
            "Sohee" => ("Sohee", 8),
            _ => ("Serena", 3),
        }
    }
}

impl TtsEngine for Qwen3CustomVoiceEngine {
    fn kind(&self) -> TtsEngineKind {
        TtsEngineKind::Qwen3Tts06BCustom
    }

    fn sample_rate(&self) -> u32 {
        self.sample_rate
    }

    fn list_voices(&self) -> Vec<VoiceProfile> {
        official_qwen3_custom_voices()
    }

    fn synthesize(&self, req: &SynthesisRequest) -> Result<SynthesizedAudio> {
        let cleaned = sanitize_for_qwen3(req.text.trim());
        if cleaned.is_empty() {
            let silence = vec![0.0f32; (self.sample_rate as usize) / 10]; // 100ms 静音跳过纯标点
            return Ok(SynthesizedAudio {
                sample_rate: self.sample_rate,
                wav_bytes: encode_wav_pcm16(&silence, self.sample_rate),
                duration_ms: 100,
            });
        }

        let (speaker_name, speaker_idx) = Self::resolve_speaker_id(&req.voice_id);
        let chunks = split_long_text(&cleaned, QWEN3_MAX_CHUNK_CHARS);

        #[cfg(feature = "desktop-qwen3")]
        let mut samples: Vec<f32> = {
            let my_epoch = SYNTH_EPOCH.load(Ordering::SeqCst);
            let speaker = map_speaker(speaker_name);
            let model_guard = self.model.lock();
            if SYNTH_EPOCH.load(Ordering::SeqCst) != my_epoch {
                return Err(anyhow!("Synthesis cancelled"));
            }
            let mut merged = Vec::new();
            let total_chunks = chunks.len();
            for (idx, (_, _, chunk_text)) in chunks.into_iter().enumerate() {
                if SYNTH_EPOCH.load(Ordering::SeqCst) != my_epoch {
                    return Err(anyhow!("Synthesis cancelled"));
                }
                let lang = map_language(detect_language_tag(&chunk_text, speaker_name));
                // 实测 Qwen3-TTS 0.6B 在过低 temperature (如 0.25) 与过低 repetition_penalty (1.05) 时
                // 会塌缩到高概率静音帧直至撞满 max_length 输出全静音；
                // 使用 temperature=0.52 / top_k=18 / top_p=0.78 / repetition_penalty=1.10
                // 兼顾音色稳定性、清晰度与零静音塌缩。
                let options = qwen3_tts::SynthesisOptions {
                    max_length: estimate_max_frames(&chunk_text),
                    temperature: 0.52,
                    top_k: 18,
                    top_p: 0.78,
                    repetition_penalty: 1.10,
                    seed: Some(42 + speaker_idx as u64),
                    ..Default::default()
                };
                let cancel_pred = || SYNTH_EPOCH.load(Ordering::Relaxed) != my_epoch;
                let mut chunk_samples = model_guard
                    .synthesize_with_voice_cancellable(
                        &chunk_text,
                        speaker,
                        lang,
                        Some(options),
                        Some(&cancel_pred),
                    )
                    .map_err(|e| anyhow!("Qwen3-TTS 合成失败: {e}"))?
                    .samples;
                // 低门限（0.0015）裁剪漏 EOS 拖出的纯静音尾，同时保留 220ms 自然尾音避免吞字
                trim_trailing_silence(&mut chunk_samples, self.sample_rate, 0.0015, 220);
                if total_chunks > 1 {
                    apply_cosine_fade(&mut chunk_samples, self.sample_rate, 6.0);
                }
                merged.extend_from_slice(&chunk_samples);
                if idx + 1 < total_chunks {
                    let pause_ms = pause_ms_after_chunk(&chunk_text);
                    let silence_len =
                        ((self.sample_rate as u64 * pause_ms as u64) / 1000) as usize;
                    merged.resize(merged.len() + silence_len, 0.0);
                }
            }
            // 不再做 Rust 线性重采样调速（会变调且发糙），交由播放端 AVPlayer 保音高变速
            merged
        };

        #[cfg(not(feature = "desktop-qwen3"))]
        let mut samples: Vec<f32> = {
            let _ = (speaker_name, speaker_idx, self.accelerator);
            let total_chars: usize = chunks.iter().map(|(_, _, c)| c.chars().count()).sum();
            let est_secs = ((total_chars as f32) / (5.0 * req.speed.max(0.5))).clamp(0.4, 10.0);
            vec![0.0f32; (est_secs * self.sample_rate as f32) as usize]
        };

        // Qwen3 声码器本身底噪极低：低门限保守裁尾并留足 220ms 余音防吞字，再做有声段 RMS 均衡
        trim_trailing_silence(&mut samples, self.sample_rate, 0.0015, 220);
        process_qwen3_pcm(&mut samples, self.sample_rate, req.enable_denoise);

        let duration_ms =
            ((samples.len() as f64 / self.sample_rate as f64) * 1000.0).round() as u32;
        let wav_bytes = encode_wav_pcm16(&samples, self.sample_rate);
        Ok(SynthesizedAudio {
            sample_rate: self.sample_rate,
            wav_bytes,
            duration_ms,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_official_nine_voices() {
        let voices = official_qwen3_custom_voices();
        assert_eq!(voices.len(), 9);
        assert_eq!(Qwen3CustomVoiceEngine::resolve_speaker_id("Vivian"), ("Vivian", 4));
        assert_eq!(Qwen3CustomVoiceEngine::resolve_speaker_id("Unknown"), ("Serena", 3));
    }

    #[test]
    fn test_language_detection() {
        assert_eq!(detect_language_tag("你好，世界", "Uncle_Fu"), "zh");
        assert_eq!(detect_language_tag("こんにちは", "Ono_Anna"), "ja");
        assert_eq!(detect_language_tag("안녕하세요", "Sohee"), "ko");
        assert_eq!(detect_language_tag("Hello world", "Ryan"), "en");
    }

    #[test]
    fn test_estimate_max_frames_bounds() {
        let tiny = estimate_max_frames("好。");
        assert!(tiny >= 48 && tiny <= 56, "tiny={tiny}");
        let short_zh = estimate_max_frames("你好，这是一段测试语音。");
        assert!(short_zh >= 80 && short_zh <= 120, "short_zh={short_zh}");
        let long_zh = estimate_max_frames(&"雨".repeat(80));
        assert_eq!(long_zh, 320);
    }

    #[test]
    fn test_trim_trailing_silence() {
        let sr = 24_000u32;
        let mut buf = vec![0.5f32; (sr / 2) as usize]; // 500ms 有声
        buf.resize(buf.len() + sr as usize, 0.001); // 1000ms 近静音
        trim_trailing_silence(&mut buf, sr, 0.008, 120);
        // 500ms + 120ms = 620ms
        assert_eq!(buf.len(), ((sr as u64 * 620) / 1000) as usize);
    }
}
