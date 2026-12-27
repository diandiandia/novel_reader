use std::f32::consts::PI;

/// Kokoro 音频后处理配置（抑制低频底噪、消除切片拼接爆音、峰值归一化）
#[derive(Debug, Clone, Copy)]
pub struct DspConfig {
    pub sample_rate: u32,
    pub highpass_cutoff_hz: f32,
    pub fade_ms: f32,
    pub noise_gate_threshold: f32,
    pub noise_gate_attenuation: f32,
    pub target_peak: f32,
}

impl Default for DspConfig {
    fn default() -> Self {
        Self {
            sample_rate: 24_000,
            highpass_cutoff_hz: 80.0,
            fade_ms: 15.0,
            noise_gate_threshold: 0.008, // 约 -42 dBFS
            noise_gate_attenuation: 0.15,
            target_peak: 0.92,
        }
    }
}

/// 对 24kHz 单声道 Float32 PCM 执行完整后处理管线
pub fn process_pcm(samples: &mut [f32], cfg: DspConfig) {
    if samples.is_empty() {
        return;
    }
    apply_highpass_filter(samples, cfg.sample_rate as f32, cfg.highpass_cutoff_hz);
    apply_soft_noise_gate(samples, cfg.noise_gate_threshold, cfg.noise_gate_attenuation);
    apply_peak_normalize(samples, cfg.target_peak);
    apply_cosine_fade(samples, cfg.sample_rate, cfg.fade_ms);
}

/// 一阶 RC 高通滤波器：滤除直流偏置与 80Hz 以下低频底噪
pub fn apply_highpass_filter(samples: &mut [f32], sample_rate: f32, cutoff_hz: f32) {
    if cutoff_hz <= 0.0 || samples.len() < 2 {
        return;
    }
    let rc = 1.0 / (2.0 * PI * cutoff_hz);
    let dt = 1.0 / sample_rate;
    let alpha = rc / (rc + dt);

    let mut prev_x = samples[0];
    let mut prev_y = 0.0f32;
    samples[0] = 0.0;

    for s in samples.iter_mut().skip(1) {
        let x = *s;
        let y = alpha * (prev_y + x - prev_x);
        *s = y;
        prev_x = x;
        prev_y = y;
    }
}

/// 温和静音噪声门：使用平滑包络衰减低电平底噪，避免硬切产生断续感
pub fn apply_soft_noise_gate(samples: &mut [f32], threshold: f32, floor_gain: f32) {
    let mut env = 0.0f32;
    let attack = 0.08f32;
    let release = 0.004f32;

    for s in samples.iter_mut() {
        let abs_val = s.abs();
        let coeff = if abs_val > env { attack } else { release };
        env = env + coeff * (abs_val - env);

        let gain = if env >= threshold {
            1.0
        } else {
            let ratio = (env / threshold).clamp(0.0, 1.0);
            floor_gain + (1.0 - floor_gain) * ratio * ratio
        };
        *s *= gain;
    }
}

/// 峰值归一化（仅在不过度放大纯静音时生效）
pub fn apply_peak_normalize(samples: &mut [f32], target_peak: f32) {
    let peak = samples.iter().fold(0.0f32, |acc, &x| acc.max(x.abs()));
    if peak > 0.02 && peak > target_peak {
        let scale = target_peak / peak;
        for s in samples.iter_mut() {
            *s *= scale;
        }
    }
}

/// 判断文本是否包含可发声字符（字母、数字、中日韩文字）
fn has_speakable_char(s: &str) -> bool {
    s.chars().any(|c| {
        c.is_alphanumeric()
            || (0x4E00..=0x9FFF).contains(&(c as u32))
            || (0x3040..=0x30FF).contains(&(c as u32))
            || (0xAC00..=0xD7AF).contains(&(c as u32))
    })
}

/// 专为 Kokoro v1.1 + sherpa-onnx 设计的文本清洗：
/// 规避 sherpa-onnx `KokoroMultiLangLexicon` 将特定符号交给 en-us `espeak-ng` 直接念出英文单词的缺陷：
/// - `！`/`!` 会被念成 "exclamation"（+1.15s）-> 转换为 `。`
/// - `：` 会因上游 `{":",","}` 先于 `{"：",":"}` 替换而残留 `:` 并被念成 "colon"（+0.55s）-> 非数字时间场景转换为 `，`
/// - 独立出现的 `/`, `\`, `@`, `#`, `$`, `%`, `&`, `*`, `+`, `=`, `→` 等符号会被念出英文名 -> 仅在数字语境保留，其余剥离
pub fn sanitize_for_kokoro(raw: &str) -> String {
    let base = sanitize_tts_text(raw);
    if base.is_empty() {
        return base;
    }

    let chars: Vec<char> = base.chars().collect();
    let mut out = String::with_capacity(base.len());
    let mut prev_punct: Option<char> = None;

    for (i, &ch) in chars.iter().enumerate() {
        let prev_digit = i > 0 && chars[i - 1].is_ascii_digit();
        let next_digit = i + 1 < chars.len() && chars[i + 1].is_ascii_digit();

        let mapped: Option<char> = match ch {
            // 避免 espeak-ng 朗读 "exclamation"
            '！' | '!' => Some('。'),
            // 保留 12:30 这类数字时间给 FST 正则化，其余冒号转逗号停顿（避免朗读 "colon"）
            '：' | ':' => {
                if prev_digit && next_digit {
                    Some(':')
                } else {
                    Some('，')
                }
            }
            // 保留 2026/05/01 这类日期斜杠给 FST，其余剥离（避免朗读 "slash"/"backslash"）
            '/' => {
                if prev_digit && next_digit {
                    Some('/')
                } else {
                    Some(' ')
                }
            }
            '\\' => Some(' '),
            // 仅在紧邻数字时保留货币/百分比/算术符号，否则剥离
            '$' | '%' | '+' | '=' => {
                if prev_digit || next_digit {
                    Some(ch)
                } else {
                    None
                }
            }
            // 直接剥离会被 espeak-ng 念成英文词的装饰/排版符号
            '@' | '&' | '^' | '`' | '|' | '<' | '>' | '→' | '←' | '↑' | '↓' | '•' | '※'
            | '★' | '☆' => None,
            other => Some(other),
        };

        let Some(c) = mapped else {
            continue;
        };

        // 防止替换后产生连续标点或无意义空格重复
        let is_punct = matches!(
            c,
            '，' | '。' | '？' | '；' | '、' | ',' | '.' | '?' | ';'
        );
        if is_punct {
            if prev_punct.is_some() {
                continue;
            }
            prev_punct = Some(c);
            out.push(c);
        } else if c == ' ' {
            if !out.ends_with(' ') && !out.is_empty() {
                out.push(' ');
            }
        } else {
            prev_punct = None;
            out.push(c);
        }
    }

    let trimmed = out
        .trim()
        .trim_start_matches(['，', '、', ',', '。', '.'])
        .trim()
        .to_string();
    if has_speakable_char(&trimmed) {
        trimmed
    } else {
        String::new()
    }
}

/// 清洗送入 TTS 推理的文本（不影响 UI 原文展示与高亮偏移）：
/// - 移除引号包裹与多余控制符，避免 Kokoro 报 Unknown token 或 Qwen3 幻觉出叹气/怪声
/// - 将省略号（…… / ...）、破折号（——）、波浪线（~）收敛为自然短停顿，抑制异常拉长音
/// - 合并连续重复标点（！！！ -> ！、？？？ -> ？），返回为空时跳过推理
pub fn sanitize_tts_text(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut prev_punct: Option<char> = None;
    let mut chars = raw.chars().peekable();

    while let Some(ch) = chars.next() {
        // 丢弃引号与装饰性括号，避免模型把符号当成语气怪声
        if matches!(
            ch,
            '“' | '”' | '「' | '」' | '『' | '』' | '"' | '‘' | '’' | '*' | '#' | '_'
        ) {
            continue;
        }
        // 省略号 / 破折号 / 波浪号统一收敛为单个逗号停顿
        if matches!(ch, '…' | '—' | '–' | '~' | '～') {
            while let Some(&next) = chars.peek() {
                if next == ch || matches!(next, '…' | '—' | '–' | '~' | '～') {
                    chars.next();
                } else {
                    break;
                }
            }
            if prev_punct.is_none() && !out.is_empty() {
                out.push('，');
                prev_punct = Some('，');
            }
            continue;
        }
        // 英文连续句点 "..." 收敛为逗号停顿
        if ch == '.' && chars.peek() == Some(&'.') {
            while chars.peek() == Some(&'.') {
                chars.next();
            }
            if prev_punct.is_none() && !out.is_empty() {
                out.push('，');
                prev_punct = Some('，');
            }
            continue;
        }
        // 合并连续相同或同类句末标点
        let is_punct = matches!(
            ch,
            '，' | '。' | '！' | '？' | '；' | '：' | '、' | ',' | '.' | '!' | '?' | ';' | ':'
        );
        if is_punct {
            if prev_punct.is_some() {
                continue;
            }
            // 统一将半角/全角问叹号保留标准形式
            let norm = match ch {
                '?' => '？',
                '!' => '！',
                _ => ch,
            };
            out.push(norm);
            prev_punct = Some(norm);
            continue;
        }
        prev_punct = None;
        out.push(ch);
    }

    let trimmed = out
        .trim()
        .trim_start_matches(['，', '、', ',', '：', ':'])
        .trim()
        .to_string();
    if has_speakable_char(&trimmed) {
        trimmed
    } else {
        String::new()
    }
}

/// 多子片拼接时根据句末标点插入自然气口停顿（毫秒），避免硬拼接显得仓促突兀
pub fn pause_ms_after_chunk(chunk_text: &str) -> u32 {
    match chunk_text.trim_end().chars().last() {
        Some('。' | '！' | '？' | '；' | '…' | '!' | '?' | ';') => 130,
        Some('，' | '、' | '：' | ',' | ':') => 75,
        _ => 50,
    }
}

/// 裁剪尾部过长静音（例如 Qwen3 漏触发 EOS 后拖出的空白），保留 `keep_tail_ms` 自然余音
pub fn trim_trailing_silence(
    samples: &mut Vec<f32>,
    sample_rate: u32,
    threshold: f32,
    keep_tail_ms: u32,
) {
    if samples.is_empty() {
        return;
    }
    let Some(last_active) = samples.iter().rposition(|s| s.abs() >= threshold) else {
        return;
    };
    let keep = ((sample_rate as u64 * keep_tail_ms as u64) / 1000) as usize;
    let min_trim = ((sample_rate as u64 * 250) / 1000) as usize;
    let target_len = (last_active + 1 + keep).min(samples.len());
    if samples.len().saturating_sub(target_len) >= min_trim {
        samples.truncate(target_len);
    }
}

/// 片段首尾余弦淡入淡出，消除句间拼接咔哒爆音
pub fn apply_cosine_fade(samples: &mut [f32], sample_rate: u32, fade_ms: f32) {
    let fade_samples = ((sample_rate as f32 * fade_ms) / 1000.0).round() as usize;
    let n = samples.len();
    let len = fade_samples.min(n / 2);
    if len == 0 {
        return;
    }
    for i in 0..len {
        let t = i as f32 / len as f32;
        let gain = 0.5 * (1.0 - (PI * t).cos());
        samples[i] *= gain;
        samples[n - 1 - i] *= gain;
    }
}

/// 将 [-1.0, 1.0] Float32 PCM 编码为标准 16-bit 单声道 WAV 字节流
pub fn encode_wav_pcm16(samples: &[f32], sample_rate: u32) -> Vec<u8> {
    let data_len = (samples.len() * 2) as u32;
    let file_len = 36 + data_len;
    let mut out = Vec::with_capacity(44 + data_len as usize);

    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&file_len.to_le_bytes());
    out.extend_from_slice(b"WAVE");
    out.extend_from_slice(b"fmt ");
    out.extend_from_slice(&16u32.to_le_bytes()); // PCM chunk size
    out.extend_from_slice(&1u16.to_le_bytes());  // PCM format
    out.extend_from_slice(&1u16.to_le_bytes());  // Mono
    out.extend_from_slice(&sample_rate.to_le_bytes());
    out.extend_from_slice(&(sample_rate * 2).to_le_bytes()); // Byte rate
    out.extend_from_slice(&2u16.to_le_bytes());  // Block align
    out.extend_from_slice(&16u16.to_le_bytes()); // Bits per sample
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data_len.to_le_bytes());

    for &s in samples {
        let clamped = s.clamp(-1.0, 1.0);
        let pcm16 = (clamped * i16::MAX as f32) as i16;
        out.extend_from_slice(&pcm16.to_le_bytes());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_dsp_and_wav_encoding() {
        let mut buf = vec![0.5f32; 2400]; // 100ms DC + signal
        process_pcm(&mut buf, DspConfig::default());
        assert!(buf[0].abs() < 1e-4);
        assert!(buf[buf.len() - 1].abs() < 1e-4);
        let wav = encode_wav_pcm16(&buf, 24_000);
        assert_eq!(&wav[0..4], b"RIFF");
        assert_eq!(wav.len(), 44 + buf.len() * 2);
    }

    #[test]
    fn test_sanitize_tts_text() {
        assert_eq!(
            sanitize_tts_text("“哎……你别走！！！”"),
            "哎，你别走！"
        );
        assert_eq!(
            sanitize_tts_text("他停了一下——然后转身。"),
            "他停了一下，然后转身。"
        );
        assert_eq!(sanitize_tts_text("“……”"), "");
        assert_eq!(sanitize_tts_text("Wait... what???"), "Wait， what？");
    }

    #[test]
    fn test_sanitize_for_kokoro() {
        assert_eq!(sanitize_for_kokoro("“无需客套！”"), "无需客套。");
        assert_eq!(sanitize_for_kokoro("“披着吧!”"), "披着吧。");
        assert_eq!(
            sanitize_for_kokoro("笑道：“被你们发现了……”"),
            "笑道，被你们发现了，"
        );
        assert_eq!(sanitize_for_kokoro("现在是12:30。"), "现在是12:30。");
        assert_eq!(sanitize_for_kokoro("今天是2026/05/01。"), "今天是2026/05/01。");
        assert_eq!(sanitize_for_kokoro("速度100%，价格$50。"), "速度100%，价格$50。");
        assert_eq!(sanitize_for_kokoro("你好@世界→测试=完成"), "你好世界测试完成");
        assert_eq!(
            sanitize_for_kokoro("下载：http://example.com/a\\b"),
            "下载，http， example.com a b"
        );
        assert_eq!(sanitize_for_kokoro("“！”"), "");
    }
}
