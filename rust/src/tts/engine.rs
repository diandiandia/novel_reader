use anyhow::Result;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum TtsEngineKind {
    KokoroV11,
    Qwen3Tts06BCustom,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VoiceProfile {
    pub voice_id: String,
    pub speaker_sid: i32,
    pub display_name: String,
    pub gender: String, // "male" | "female"
    pub language: String,
    pub recommended: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SynthesisRequest {
    pub text: String,
    pub voice_id: String,
    pub speaker_sid: i32,
    pub speed: f32,
    pub enable_denoise: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SynthesizedAudio {
    pub sample_rate: u32,
    pub wav_bytes: Vec<u8>,
    pub duration_ms: u32,
}

pub trait TtsEngine: Send + Sync {
    fn kind(&self) -> TtsEngineKind;
    fn sample_rate(&self) -> u32;
    fn list_voices(&self) -> Vec<VoiceProfile>;
    fn synthesize(&self, req: &SynthesisRequest) -> Result<SynthesizedAudio>;
}
