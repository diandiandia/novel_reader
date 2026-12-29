use std::sync::Arc;
use std::time::Instant;
use anyhow::{anyhow, Result};
use flutter_rust_bridge::frb;
use once_cell::sync::Lazy;
use parking_lot::RwLock;
use serde::{Deserialize, Serialize};
use crate::role_engine::{split_paragraph_roles, RoleSegment};
use crate::tts::engine::{SynthesisRequest, SynthesizedAudio, TtsEngine, TtsEngineKind, VoiceProfile};
use crate::tts::kokoro::{curated_kokoro_v11_voices, KokoroEngine};
use crate::tts::qwen3_custom::{
    cancel_active_synthesis, official_qwen3_custom_voices, Qwen3CustomVoiceEngine,
};

struct EngineRuntimeSlot {
    engine: Arc<dyn TtsEngine>,
    kind: TtsEngineKind,
    model_dir: String,
    accelerator: String,
}

static ACTIVE_ENGINE: Lazy<RwLock<Option<EngineRuntimeSlot>>> = Lazy::new(|| RwLock::new(None));

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EngineDiagnostics {
    pub is_loaded: bool,
    pub engine_kind: Option<TtsEngineKind>,
    pub model_dir: Option<String>,
    pub accelerator: String,
    pub sample_rate: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BenchmarkResult {
    pub audio_duration_ms: u32,
    pub synth_elapsed_ms: u32,
    pub rtf: f32,
    pub wav_size_bytes: u32,
}

/// 切换并加载本地 TTS 引擎：先释放旧权重以严控峰值内存，再加载新模型目录
#[frb]
pub fn switch_active_engine(kind: TtsEngineKind, model_dir: String) -> Result<bool> {
    cancel_active_synthesis();
    {
        *ACTIVE_ENGINE.write() = None;
    }
    let (engine, accelerator): (Arc<dyn TtsEngine>, String) = match kind {
        TtsEngineKind::KokoroV11 => (
            Arc::new(KokoroEngine::load(&model_dir)?),
            "sherpa-onnx CPU".to_string(),
        ),
        TtsEngineKind::Qwen3Tts06BCustom => {
            let e = Qwen3CustomVoiceEngine::load(&model_dir)?;
            let accel = e.accelerator().as_str().to_string();
            (Arc::new(e), accel)
        }
    };
    *ACTIVE_ENGINE.write() = Some(EngineRuntimeSlot {
        engine,
        kind,
        model_dir,
        accelerator,
    });
    Ok(true)
}

#[frb]
pub fn init_kokoro_engine(model_dir: String) -> Result<bool> {
    switch_active_engine(TtsEngineKind::KokoroV11, model_dir)
}

#[frb]
pub fn init_qwen3_custom_engine(model_dir: String) -> Result<bool> {
    switch_active_engine(TtsEngineKind::Qwen3Tts06BCustom, model_dir)
}

#[frb]
pub fn unload_tts_engine() {
    cancel_active_synthesis();
    *ACTIVE_ENGINE.write() = None;
}

#[frb]
pub fn get_engine_diagnostics() -> EngineDiagnostics {
    let guard = ACTIVE_ENGINE.read();
    match guard.as_ref() {
        Some(slot) => EngineDiagnostics {
            is_loaded: true,
            engine_kind: Some(slot.kind),
            model_dir: Some(slot.model_dir.clone()),
            accelerator: slot.accelerator.clone(),
            sample_rate: slot.engine.sample_rate(),
        },
        None => EngineDiagnostics {
            is_loaded: false,
            engine_kind: None,
            model_dir: None,
            accelerator: "未加载".to_string(),
            sample_rate: 24_000,
        },
    }
}

#[frb]
pub fn list_voices_for_engine(kind: TtsEngineKind) -> Vec<VoiceProfile> {
    match kind {
        TtsEngineKind::KokoroV11 => curated_kokoro_v11_voices(),
        TtsEngineKind::Qwen3Tts06BCustom => official_qwen3_custom_voices(),
    }
}

#[frb]
pub fn synthesize_sentence(
    text: String,
    voice_id: String,
    speaker_sid: i32,
    speed: f32,
    enable_denoise: bool,
) -> Result<SynthesizedAudio> {
    if text == "__NOVEL_READER_CANCEL__" {
        cancel_active_synthesis();
        return Ok(SynthesizedAudio {
            sample_rate: 24_000,
            wav_bytes: Vec::new(),
            duration_ms: 0,
        });
    }
    let guard = ACTIVE_ENGINE.read();
    let slot = guard
        .as_ref()
        .ok_or_else(|| anyhow!("TTS 引擎尚未加载，请先在模型中心下载对应模型"))?;
    slot.engine.synthesize(&SynthesisRequest {
        text,
        voice_id,
        speaker_sid,
        speed,
        enable_denoise,
    })
}

/// 单句实测基准：返回音频时长、合成耗时与 RTF（RTF < 1.0 表示快于实时播放）
#[frb]
pub fn benchmark_active_engine(
    sample_text: String,
    voice_id: String,
    speaker_sid: i32,
    enable_denoise: bool,
) -> Result<BenchmarkResult> {
    let started = Instant::now();
    let audio = synthesize_sentence(sample_text, voice_id, speaker_sid, 1.0, enable_denoise)?;
    let elapsed_ms = started.elapsed().as_millis().max(1) as u32;
    let rtf = if audio.duration_ms > 0 {
        elapsed_ms as f32 / audio.duration_ms as f32
    } else {
        0.0
    };
    Ok(BenchmarkResult {
        audio_duration_ms: audio.duration_ms,
        synth_elapsed_ms: elapsed_ms,
        rtf,
        wav_size_bytes: audio.wav_bytes.len() as u32,
    })
}

#[frb]
pub fn analyze_paragraph_roles(paragraphs: Vec<(u32, String)>) -> Vec<RoleSegment> {
    let mut fallback = "对话角色".to_string();
    let mut all = Vec::new();
    for (idx, text) in paragraphs {
        all.extend(split_paragraph_roles(idx, &text, &mut fallback));
    }
    all
}
