use std::env;
use std::time::Instant;
use novel_reader_core::api::{switch_active_engine, synthesize_sentence};
use novel_reader_core::tts::engine::TtsEngineKind;

fn main() {
    let args: Vec<String> = env::args().collect();
    let model_dir = &args[1];
    let out_wav = &args[2];
    let mode = args.get(3).map(String::as_str).unwrap_or("kokoro");

    let t_load = Instant::now();
    let (kind, voice_id, sid) = if mode == "qwen3" {
        (TtsEngineKind::Qwen3Tts06BCustom, "Uncle_Fu", 0)
    } else {
        (TtsEngineKind::KokoroV11, "zm_009", 58)
    };
    switch_active_engine(kind, model_dir.to_string()).expect("load engine");
    let load_ms = t_load.elapsed().as_millis();

    let t_synth = Instant::now();
    let audio = synthesize_sentence(
        "2026年12月26日，第12章雨夜旧书局。你好，这是一段本地多角色朗读测试。".to_string(),
        voice_id.to_string(),
        sid,
        1.0,
        true,
    )
    .expect("synthesize");
    let synth_ms = t_synth.elapsed().as_millis();
    let rtf = if audio.duration_ms > 0 {
        synth_ms as f64 / audio.duration_ms as f64
    } else {
        0.0
    };

    std::fs::write(out_wav, &audio.wav_bytes).expect("write wav");
    println!(
        "OK load_ms={} synth_ms={} duration_ms={} rtf={:.3} sample_rate={} wav_bytes={}",
        load_ms,
        synth_ms,
        audio.duration_ms,
        rtf,
        audio.sample_rate,
        audio.wav_bytes.len()
    );
}