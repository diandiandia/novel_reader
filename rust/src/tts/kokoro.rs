#[cfg(feature = "sherpa-kokoro")]
use std::ffi::CString;
use std::path::{Path, PathBuf};
use anyhow::{anyhow, Result};
#[cfg(feature = "sherpa-kokoro")]
use super::dsp::{
    kokoro_outer_tail_ms, pause_ms_after_chunk, process_kokoro_pcm,
    trim_edge_silence_conservative,
};
use super::dsp::{encode_wav_pcm16, sanitize_for_kokoro};
use super::engine::{SynthesisRequest, SynthesizedAudio, TtsEngine, TtsEngineKind, VoiceProfile};
use crate::role_engine::{split_long_text, MAX_TTS_SENTENCE_CHARS};

/// 收集目录下存在的中文 FST 正则化文件，顺序遵循 sherpa-onnx 官方建议：
/// 先日期（date-zh.fst），再数字（number-zh.fst），最后拼音/多音字（phone-zh.fst）。
#[cfg(any(feature = "sherpa-kokoro", test))]
fn collect_rule_fsts(dir: &Path) -> Vec<PathBuf> {
    ["date-zh.fst", "number-zh.fst", "phone-zh.fst"]
        .iter()
        .map(|name| dir.join(name))
        .filter(|p| p.exists())
        .collect()
}

/// 能效平衡的 ONNX 推理线程数：
/// - 桌面端（Apple Silicon 等）：4 线程 RTF ≈ 0.231，兼顾静音与低发热
/// - Android：实测 8 核 ARM64（PLC110）上 Kokoro FP32 在 2 线程时 RTF ≈ 1.398（慢于实时），
///   6 线程 RTF ≈ 0.595（快于实时 1.68×，且预留 2 核给 UI/音频播放器，长句比 8 线程更稳）
/// - iOS：保持 2 线程贴合双性能核
#[cfg(any(feature = "sherpa-kokoro", test))]
fn recommended_kokoro_threads() -> i32 {
    let cores = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(if cfg!(any(target_os = "macos", target_os = "windows", target_os = "linux")) {
            4
        } else {
            2
        });
    if cfg!(any(target_os = "macos", target_os = "windows", target_os = "linux")) {
        cores.clamp(2, 4) as i32
    } else if cfg!(target_os = "android") {
        if cores >= 8 {
            6
        } else if cores >= 6 {
            4
        } else {
            cores.clamp(2, 4) as i32
        }
    } else {
        2
    }
}

/// Android 上将 Kokoro 推理相关线程从 UI 高优先级（实测 FRB 线程为 NI=-10）降至 NI=+4，
/// 避免与 Flutter 120Hz 渲染和 ExoPlayer 抢占大核、减少 X925 满频冲刺导致的发热与卡顿。
/// 新建的 ONNX Runtime 工作线程会继承调用线程的 nice 值。
#[cfg(all(feature = "sherpa-kokoro", target_os = "android"))]
fn lower_android_tts_thread_priority() {
    extern "C" {
        fn setpriority(which: i32, who: u32, prio: i32) -> i32;
    }
    const PRIO_PROCESS: i32 = 0;
    const TARGET_NICE: i32 = 4;
    unsafe {
        // Linux/Android 上 who=0 仅作用于当前调用线程（tid），不会影响 UI 主线程或音频播放线程
        let _ = setpriority(PRIO_PROCESS, 0, TARGET_NICE);
    }
}

#[cfg(all(feature = "sherpa-kokoro", not(target_os = "android")))]
fn lower_android_tts_thread_priority() {}

/// 直接托管所有 CString 生命周期的 sherpa-onnx OfflineTts 封装：
/// 修复 sherpa-rs 0.6.8 中 `rule_fsts.map(|v| v.as_ptr())` 提前释放 CString 的悬垂指针 Bug。
#[cfg(feature = "sherpa-kokoro")]
struct SafeKokoroTts {
    ptr: *const sherpa_rs_sys::SherpaOnnxOfflineTts,
}

#[cfg(feature = "sherpa-kokoro")]
unsafe impl Send for SafeKokoroTts {}
#[cfg(feature = "sherpa-kokoro")]
unsafe impl Sync for SafeKokoroTts {}

#[cfg(feature = "sherpa-kokoro")]
impl Drop for SafeKokoroTts {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe {
                sherpa_rs_sys::SherpaOnnxDestroyOfflineTts(self.ptr);
            }
        }
    }
}

#[cfg(feature = "sherpa-kokoro")]
impl SafeKokoroTts {
    #[allow(clippy::too_many_arguments)]
    fn new(
        model: &str,
        voices: &str,
        tokens: &str,
        data_dir: &str,
        dict_dir: &str,
        lexicon: &str,
        rule_fsts: &str,
        num_threads: i32,
        length_scale: f32,
    ) -> Result<Self> {
        let to_cstr = |s: &str, label: &str| -> Result<CString> {
            CString::new(s).map_err(|e| anyhow!("构造 {label} C 字符串失败: {e}"))
        };
        // 所有 CString 必须存活至 SherpaOnnxCreateOfflineTts 返回之后
        let c_model = to_cstr(model, "model")?;
        let c_voices = to_cstr(voices, "voices")?;
        let c_tokens = to_cstr(tokens, "tokens")?;
        let c_data_dir = to_cstr(data_dir, "data_dir")?;
        let c_dict_dir = to_cstr(dict_dir, "dict_dir")?;
        let c_lexicon = to_cstr(lexicon, "lexicon")?;
        let c_lang = to_cstr("", "lang")?;
        let c_provider = to_cstr("cpu", "provider")?;
        let c_rule_fsts = if rule_fsts.is_empty() {
            None
        } else {
            Some(to_cstr(rule_fsts, "rule_fsts")?)
        };

        let ptr = unsafe {
            let mut model_config: sherpa_rs_sys::SherpaOnnxOfflineTtsModelConfig = std::mem::zeroed();
            model_config.num_threads = num_threads;
            model_config.debug = 0;
            model_config.provider = c_provider.as_ptr();
            model_config.kokoro = sherpa_rs_sys::SherpaOnnxOfflineTtsKokoroModelConfig {
                model: c_model.as_ptr(),
                voices: c_voices.as_ptr(),
                tokens: c_tokens.as_ptr(),
                data_dir: c_data_dir.as_ptr(),
                length_scale,
                dict_dir: c_dict_dir.as_ptr(),
                lexicon: c_lexicon.as_ptr(),
                lang: c_lang.as_ptr(),
            };
            let config = sherpa_rs_sys::SherpaOnnxOfflineTtsConfig {
                model: model_config,
                rule_fsts: c_rule_fsts
                    .as_ref()
                    .map(|v| v.as_ptr())
                    .unwrap_or(std::ptr::null()),
                max_num_sentences: 1,
                rule_fars: std::ptr::null(),
                // sherpa-onnx 的 ScaleSilence 对 >=200ms 静音做无淡化硬截断，
                // 0.2 会导致 190ms 微停顿保持原长而 210ms 句间停顿反被压成 42ms，造成节奏倒挂；
                // 调高至 0.75 在收紧冗余空白的同时保持停顿长短单调自然。
                silence_scale: 0.75,
            };
            sherpa_rs_sys::SherpaOnnxCreateOfflineTts(&config)
        };

        if ptr.is_null() {
            return Err(anyhow!("SherpaOnnxCreateOfflineTts 初始化返回空指针（请检查模型与 FST 文件）"));
        }
        Ok(Self { ptr })
    }

    fn create(&mut self, text: &str, sid: i32, speed: f32) -> Result<(Vec<f32>, u32)> {
        let c_text = CString::new(text).map_err(|e| anyhow!("待合成文本含非法空字节: {e}"))?;
        unsafe {
            let audio_ptr =
                sherpa_rs_sys::SherpaOnnxOfflineTtsGenerate(self.ptr, c_text.as_ptr(), sid, speed);
            if audio_ptr.is_null() {
                return Err(anyhow!("sherpa-onnx 合成返回空音频指针"));
            }
            let audio = &*audio_ptr;
            let sample_rate = audio.sample_rate as u32;
            let samples = if audio.samples.is_null() || audio.n <= 0 {
                Vec::new()
            } else {
                std::slice::from_raw_parts(audio.samples, audio.n as usize).to_vec()
            };
            sherpa_rs_sys::SherpaOnnxDestroyOfflineTtsGeneratedAudio(audio_ptr);
            Ok((samples, sample_rate))
        }
    }
}

/// kokoro-multi-lang-v1_1 精选默认音色池：
/// - 经全量 100 个中文音色实测与人工听审精选 10 男 10 女标准普通话
/// - 模型原生英文音色仅包含 3 个女声（af_maple / af_sol / bf_vale，无原生英文男声）
/// 完整模型共 103 个说话人：0-2 英文女声，3-57 中文女声 zf_*，58-102 中文男声 zm_*
pub fn curated_kokoro_v11_voices() -> Vec<VoiceProfile> {
    vec![
        // ── 10 个精选中文普通话男声 ──
        VoiceProfile { voice_id: "zm_009".into(), speaker_sid: 58,  display_name: "沉稳旁白男声 (zm_009)".into(), gender: "male".into(),   language: "zh".into(), recommended: true },
        VoiceProfile { voice_id: "zm_010".into(), speaker_sid: 59,  display_name: "清朗青年男声 (zm_010)".into(), gender: "male".into(),   language: "zh".into(), recommended: true },
        VoiceProfile { voice_id: "zm_011".into(), speaker_sid: 60,  display_name: "低沉磁性男声 (zm_011)".into(), gender: "male".into(),   language: "zh".into(), recommended: true },
        VoiceProfile { voice_id: "zm_012".into(), speaker_sid: 61,  display_name: "温暖叙事男声 (zm_012)".into(), gender: "male".into(),   language: "zh".into(), recommended: true },
        VoiceProfile { voice_id: "zm_013".into(), speaker_sid: 62,  display_name: "醇厚稳重男声 (zm_013)".into(), gender: "male".into(),   language: "zh".into(), recommended: true },
        VoiceProfile { voice_id: "zm_016".into(), speaker_sid: 65,  display_name: "温润少年男声 (zm_016)".into(), gender: "male".into(),   language: "zh".into(), recommended: true },
        VoiceProfile { voice_id: "zm_025".into(), speaker_sid: 67,  display_name: "温和叙事男声 (zm_025)".into(), gender: "male".into(),   language: "zh".into(), recommended: false },
        VoiceProfile { voice_id: "zm_041".into(), speaker_sid: 75,  display_name: "明亮阳光男声 (zm_041)".into(), gender: "male".into(),   language: "zh".into(), recommended: true },
        VoiceProfile { voice_id: "zm_045".into(), speaker_sid: 76,  display_name: "儒雅播音男声 (zm_045)".into(), gender: "male".into(),   language: "zh".into(), recommended: true },
        VoiceProfile { voice_id: "zm_097".into(), speaker_sid: 100, display_name: "浑厚大叔男声 (zm_097)".into(), gender: "male".into(),   language: "zh".into(), recommended: true },
        // ── 10 个精选中文普通话女声 ──
        VoiceProfile { voice_id: "zf_001".into(), speaker_sid: 3,   display_name: "温柔叙事女声 (zf_001)".into(), gender: "female".into(), language: "zh".into(), recommended: true },
        VoiceProfile { voice_id: "zf_002".into(), speaker_sid: 4,   display_name: "温婉知性女声 (zf_002)".into(), gender: "female".into(), language: "zh".into(), recommended: true },
        VoiceProfile { voice_id: "zf_008".into(), speaker_sid: 10,  display_name: "知性御姐女声 (zf_008)".into(), gender: "female".into(), language: "zh".into(), recommended: true },
        VoiceProfile { voice_id: "zf_017".into(), speaker_sid: 11,  display_name: "清甜少女声 (zf_017)".into(),   gender: "female".into(), language: "zh".into(), recommended: true },
        VoiceProfile { voice_id: "zf_018".into(), speaker_sid: 12,  display_name: "轻柔细腻女声 (zf_018)".into(), gender: "female".into(), language: "zh".into(), recommended: false },
        VoiceProfile { voice_id: "zf_021".into(), speaker_sid: 14,  display_name: "明快清亮女声 (zf_021)".into(), gender: "female".into(), language: "zh".into(), recommended: true },
        VoiceProfile { voice_id: "zf_027".into(), speaker_sid: 19,  display_name: "柔和治愈女声 (zf_027)".into(), gender: "female".into(), language: "zh".into(), recommended: true },
        VoiceProfile { voice_id: "zf_036".into(), speaker_sid: 22,  display_name: "沉静端庄女声 (zf_036)".into(), gender: "female".into(), language: "zh".into(), recommended: true },
        VoiceProfile { voice_id: "zf_043".into(), speaker_sid: 27,  display_name: "灵动抒情女声 (zf_043)".into(), gender: "female".into(), language: "zh".into(), recommended: true },
        VoiceProfile { voice_id: "zf_088".into(), speaker_sid: 52,  display_name: "干练播音女声 (zf_088)".into(), gender: "female".into(), language: "zh".into(), recommended: true },
        // ── 模型内置全部 3 个原生英文女声（无原生英文男声）──
        VoiceProfile { voice_id: "af_maple".into(), speaker_sid: 0, display_name: "美式英文女声 · 清晰自然 (af_maple)".into(), gender: "female".into(), language: "en".into(), recommended: true },
        VoiceProfile { voice_id: "af_sol".into(),   speaker_sid: 1, display_name: "美式英文女声 · 温润舒缓 (af_sol)".into(),   gender: "female".into(), language: "en".into(), recommended: true },
        VoiceProfile { voice_id: "bf_vale".into(),  speaker_sid: 2, display_name: "英式英文女声 · 优雅古典 (bf_vale)".into(),  gender: "female".into(), language: "en".into(), recommended: true },
    ]
}

pub struct KokoroEngine {
    model_dir: PathBuf,
    sample_rate: u32,
    #[cfg(feature = "sherpa-kokoro")]
    tts: parking_lot::Mutex<SafeKokoroTts>,
}

impl KokoroEngine {
    pub fn load(model_dir: impl AsRef<Path>) -> Result<Self> {
        let dir = model_dir.as_ref().to_path_buf();
        if !dir.exists() {
            return Err(anyhow!("Kokoro 模型目录不存在: {}", dir.display()));
        }

        // 统一使用 FP32 权重 model.onnx
        let model_path = dir.join("model.onnx");
        if !model_path.exists() {
            return Err(anyhow!("未在 {} 中找到 model.onnx", dir.display()));
        }

        #[cfg(feature = "sherpa-kokoro")]
        let tts = {
            let voices_path = dir.join("voices.bin");
            let tokens_path = dir.join("tokens.txt");
            let data_dir = dir.join("espeak-ng-data");
            for required in [&voices_path, &tokens_path, &data_dir] {
                if !required.exists() {
                    return Err(anyhow!("Kokoro 模型目录缺少必要资源: {}", required.display()));
                }
            }

            let dict_dir = dir.join("dict");
            let lexicon_parts: Vec<String> = ["lexicon-us-en.txt", "lexicon-zh.txt"]
                .iter()
                .map(|name| dir.join(name))
                .filter(|p| p.exists())
                .map(|p| p.to_string_lossy().into_owned())
                .collect();

            let rule_fsts: Vec<String> = collect_rule_fsts(&dir)
                .into_iter()
                .map(|p| p.to_string_lossy().into_owned())
                .collect();
            let num_threads = recommended_kokoro_threads();
            // 在创建 ONNX Runtime 线程池前先降低 nice，使全部工作线程继承 NI=+4
            lower_android_tts_thread_priority();

            let engine = SafeKokoroTts::new(
                &model_path.to_string_lossy(),
                &voices_path.to_string_lossy(),
                &tokens_path.to_string_lossy(),
                &data_dir.to_string_lossy(),
                if dict_dir.exists() {
                    dict_dir.to_str().unwrap_or("")
                } else {
                    ""
                },
                &lexicon_parts.join(","),
                &rule_fsts.join(","),
                num_threads,
                1.0,
            )?;
            parking_lot::Mutex::new(engine)
        };

        let _ = model_path;
        Ok(Self {
            model_dir: dir,
            sample_rate: 24_000,
            #[cfg(feature = "sherpa-kokoro")]
            tts,
        })
    }

    pub fn model_dir(&self) -> &Path {
        &self.model_dir
    }
}

impl TtsEngine for KokoroEngine {
    fn kind(&self) -> TtsEngineKind {
        TtsEngineKind::KokoroV11
    }

    fn sample_rate(&self) -> u32 {
        self.sample_rate
    }

    fn list_voices(&self) -> Vec<VoiceProfile> {
        curated_kokoro_v11_voices()
    }

    fn synthesize(&self, req: &SynthesisRequest) -> Result<SynthesizedAudio> {
        // 严格控制单次送入推理的长度 <= 80 字，超长文本自动分句并平滑拼接，防止移动端/iOS Jetsam 内存暴涨
        let cleaned = sanitize_for_kokoro(req.text.trim());
        if cleaned.is_empty() {
            let silence = vec![0.0f32; (self.sample_rate as usize) / 10]; // 100ms 静音跳过纯标点
            return Ok(SynthesizedAudio {
                sample_rate: self.sample_rate,
                wav_bytes: encode_wav_pcm16(&silence, self.sample_rate),
                duration_ms: 100,
            });
        }
        let chunks = split_long_text(&cleaned, MAX_TTS_SENTENCE_CHARS);

        #[cfg(feature = "sherpa-kokoro")]
        let samples: Vec<f32> = {
            lower_android_tts_thread_priority();
            let mut guard = self.tts.lock();
            let mut merged = Vec::new();
            let total_chunks = chunks.len();
            let outer_tail_ms = kokoro_outer_tail_ms(&cleaned);
            for (idx, (_, _, chunk_text)) in chunks.into_iter().enumerate() {
                let (mut chunk_samples, _sr) = guard
                    .create(&chunk_text, req.speaker_sid, req.speed)
                    .map_err(|e| anyhow!("sherpa-onnx 合成失败: {e}"))?;

                let head_ms = if idx == 0 { 35 } else { 25 };
                let tail_ms = if idx + 1 == total_chunks {
                    outer_tail_ms
                } else {
                    75
                };
                // 使用极低自适应门限（0.0012）保守裁剪多余静音并保留充足首尾气口，
                // 防止吞掉轻柔句尾字音；再逐片做有声段 RMS 响度均衡与 6ms 余弦淡入淡出。
                trim_edge_silence_conservative(
                    &mut chunk_samples,
                    self.sample_rate,
                    0.0012,
                    head_ms,
                    tail_ms,
                );
                process_kokoro_pcm(&mut chunk_samples, self.sample_rate, req.enable_denoise);
                merged.extend_from_slice(&chunk_samples);

                if idx + 1 < total_chunks {
                    let target_pause = pause_ms_after_chunk(&chunk_text);
                    // 内部分片已保留 75ms 尾缓冲 + 下片 25ms 首缓冲（合计 100ms）
                    let extra_ms = target_pause.saturating_sub(100);
                    if extra_ms > 0 {
                        let silence_len =
                            ((self.sample_rate as u64 * extra_ms as u64) / 1000) as usize;
                        merged.resize(merged.len() + silence_len, 0.0);
                    }
                }
            }
            merged
        };

        #[cfg(not(feature = "sherpa-kokoro"))]
        let samples: Vec<f32> = {
            // 未开启 sherpa-kokoro feature 时生成等长静音帧用于链路自测
            let total_chars: usize = chunks.iter().map(|(_, _, c)| c.chars().count()).sum();
            let est_secs = ((total_chars as f32) / (5.0 * req.speed.max(0.5))).clamp(0.4, 8.0);
            vec![0.0f32; (est_secs * self.sample_rate as f32) as usize]
        };

        let duration_ms = ((samples.len() as f64 / self.sample_rate as f64) * 1000.0).round() as u32;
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
    fn test_curated_kokoro_voices_ten_each_unique() {
        let voices = curated_kokoro_v11_voices();
        let zh_males = voices.iter().filter(|v| v.language == "zh" && v.gender == "male").count();
        let zh_females = voices.iter().filter(|v| v.language == "zh" && v.gender == "female").count();
        let en_females = voices.iter().filter(|v| v.language == "en" && v.gender == "female").count();
        assert_eq!(zh_males, 10);
        assert_eq!(zh_females, 10);
        assert_eq!(en_females, 3);
        let ids: std::collections::HashSet<_> = voices.iter().map(|v| &v.voice_id).collect();
        let sids: std::collections::HashSet<_> = voices.iter().map(|v| v.speaker_sid).collect();
        assert_eq!(ids.len(), voices.len());
        assert_eq!(sids.len(), voices.len());
    }

    #[test]
    fn test_pause_ms_after_chunk() {
        assert_eq!(super::super::dsp::pause_ms_after_chunk("雨停了。"), 140);
        assert_eq!(super::super::dsp::pause_ms_after_chunk("雨停了，"), 80);
        assert_eq!(super::super::dsp::pause_ms_after_chunk("雨停了"), 45);
        assert_eq!(super::super::dsp::kokoro_outer_tail_ms("雨停了。"), 180);
        assert_eq!(super::super::dsp::kokoro_outer_tail_ms("雨停了，"), 120);
        assert_eq!(super::super::dsp::kokoro_outer_tail_ms("雨停了"), 110);
    }

    #[test]
    fn test_recommended_kokoro_threads_bounds() {
        let t = recommended_kokoro_threads();
        assert!(t >= 2 && t <= 8, "threads={t}");
    }

    #[test]
    fn test_collect_rule_fsts_order() {
        let tmp = std::env::temp_dir().join("novel_reader_fst_order_test");
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();
        std::fs::write(tmp.join("phone-zh.fst"), b"").unwrap();
        std::fs::write(tmp.join("date-zh.fst"), b"").unwrap();
        std::fs::write(tmp.join("number-zh.fst"), b"").unwrap();
        let got: Vec<String> = collect_rule_fsts(&tmp)
            .into_iter()
            .map(|p| p.file_name().unwrap().to_string_lossy().into_owned())
            .collect();
        let _ = std::fs::remove_dir_all(&tmp);
        assert_eq!(got, vec!["date-zh.fst", "number-zh.fst", "phone-zh.fst"]);
    }
}