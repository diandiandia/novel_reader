use std::env;
use std::fs;
use std::path::Path;
use std::time::Instant;

use novel_reader_core::api::{switch_active_engine, synthesize_sentence};
use novel_reader_core::tts::engine::TtsEngineKind;

fn main() {
    let args: Vec<String> = env::args().collect();
    let kokoro_dir = &args[1];
    let qwen_dir = &args[2];
    let out_dir = Path::new(&args[3]);
    fs::create_dir_all(out_dir).expect("create out_dir");

    let zh_text = "细雨落在青石板街上，远处的钟楼敲响了第九下。";
    let en_text = "Rain fell softly on the cobblestone street as the distant bell struck nine.";
    let ja_text = "小雨が石畳の道に降り注ぎ、遠くの鐘楼が九時を告げた。";
    let ko_text = "가랑비가 돌담길에 내리고 멀리서 종소리가 울려 퍼졌습니다.";

    // 1. Kokoro 1.1 FP32
    println!("=== Loading Kokoro from {kokoro_dir} ===");
    let t = Instant::now();
    switch_active_engine(TtsEngineKind::KokoroV11, kokoro_dir.to_string()).expect("load kokoro");
    println!("Kokoro loaded in {}ms", t.elapsed().as_millis());

    let kokoro_voices: &[(&str, i32, &str)] = &[
        ("zm_009", 58, zh_text),
        ("zm_010", 59, zh_text),
        ("zm_011", 60, zh_text),
        ("zm_012", 61, zh_text),
        ("zm_013", 62, zh_text),
        ("zm_016", 65, zh_text),
        ("zm_025", 67, zh_text),
        ("zm_041", 75, zh_text),
        ("zm_045", 76, zh_text),
        ("zm_097", 100, zh_text),
        ("zf_001", 3, zh_text),
        ("zf_002", 4, zh_text),
        ("zf_008", 10, zh_text),
        ("zf_017", 11, zh_text),
        ("zf_018", 12, zh_text),
        ("zf_021", 14, zh_text),
        ("zf_027", 19, zh_text),
        ("zf_036", 22, zh_text),
        ("zf_043", 27, zh_text),
        ("zf_088", 52, zh_text),
        ("af_maple", 0, en_text),
        ("af_sol", 1, en_text),
        ("bf_vale", 2, en_text),
    ];

    for (voice_id, sid, text) in kokoro_voices {
        let ts = Instant::now();
        let audio = synthesize_sentence(
            (*text).to_string(),
            (*voice_id).to_string(),
            *sid,
            1.0,
            true,
        )
        .unwrap_or_else(|e| panic!("kokoro synth {voice_id} failed: {e}"));
        let path = out_dir.join(format!("kokoro_v11_{voice_id}.wav"));
        fs::write(&path, &audio.wav_bytes).expect("write wav");
        println!(
            "  OK kokoro_v11_{voice_id}.wav ({} bytes, {}ms audio, {}ms synth)",
            audio.wav_bytes.len(),
            audio.duration_ms,
            ts.elapsed().as_millis()
        );
    }

    // 2. Qwen3-TTS 0.6B CustomVoice
    println!("=== Loading Qwen3 from {qwen_dir} ===");
    let t = Instant::now();
    switch_active_engine(TtsEngineKind::Qwen3Tts06BCustom, qwen_dir.to_string())
        .expect("load qwen3");
    println!("Qwen3 loaded in {}ms", t.elapsed().as_millis());

    let qwen_voices: &[(&str, i32, &str)] = &[
        ("Uncle_Fu", 0, zh_text),
        ("Dylan", 1, zh_text),
        ("Eric", 2, zh_text),
        ("Serena", 3, zh_text),
        ("Vivian", 4, zh_text),
        ("Ryan", 5, en_text),
        ("Aiden", 6, en_text),
        ("Ono_Anna", 7, ja_text),
        ("Sohee", 8, ko_text),
    ];

    for (voice_id, sid, text) in qwen_voices {
        let ts = Instant::now();
        let audio = synthesize_sentence(
            (*text).to_string(),
            (*voice_id).to_string(),
            *sid,
            1.0,
            true,
        )
        .unwrap_or_else(|e| panic!("qwen3 synth {voice_id} failed: {e}"));
        let path = out_dir.join(format!("qwen3_06b_{voice_id}.wav"));
        fs::write(&path, &audio.wav_bytes).expect("write wav");
        println!(
            "  OK qwen3_06b_{voice_id}.wav ({} bytes, {}ms audio, {}ms synth)",
            audio.wav_bytes.len(),
            audio.duration_ms,
            ts.elapsed().as_millis()
        );
    }

    println!("=== ALL 18 PREVIEWS GENERATED ===");
}
