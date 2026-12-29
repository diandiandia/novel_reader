use std::f32::consts::PI;

impl Default for DspConfig {
    fn default() -> Self {
        Self {
            sample_rate: 24_000,
            highpass_cutoff_hz: 80.0,
            fade_ms: 12.0,
            // 仅压制极低底噪（约 -56 dBFS，最大衰减约 -5 dB），避免切掉轻声字/清辅音导致断字感
            noise_gate_threshold: 0.0015,
            noise_gate_attenuation: 0.55,
            target_peak: 0.92,
            rms_target: 0.085,
            max_gain: 3.0,
        }
    }
}

/// Kokoro 音频后处理配置（抑制低频底噪、响度一致性平衡、消除切片拼接爆音、峰值限幅）
#[derive(Debug, Clone, Copy)]
pub struct DspConfig {
    pub sample_rate: u32,
    pub highpass_cutoff_hz: f32,
    pub fade_ms: f32,
    pub noise_gate_threshold: f32,
    pub noise_gate_attenuation: f32,
    pub target_peak: f32,
    /// 目标有效语音 RMS（约 -21.4 dBFS），让短叹词与长叙述句响度保持平稳一致
    pub rms_target: f32,
    /// 最大正向增益倍数，防止极安静句子过度拉升底噪
    pub max_gain: f32,
}

/// 对 24kHz 单声道 Float32 PCM 执行完整后处理管线
pub fn process_pcm(samples: &mut [f32], cfg: DspConfig) {
    if samples.is_empty() {
        return;
    }
    apply_highpass_filter(samples, cfg.sample_rate as f32, cfg.highpass_cutoff_hz);
    apply_soft_noise_gate(samples, cfg.noise_gate_threshold, cfg.noise_gate_attenuation);
    apply_rms_normalize(samples, cfg.rms_target, cfg.max_gain, cfg.target_peak);
    apply_peak_normalize(samples, cfg.target_peak);
    apply_cosine_fade(samples, cfg.sample_rate, cfg.fade_ms);
}

/// 轻量有效响度归一化（近似 LUFS 平滑）+ 软拐点限幅：
/// 仅对非静音活跃样本计算 RMS，确保短感叹与长叙述听感响度一致且绝不削波。
pub fn apply_rms_normalize(
    samples: &mut [f32],
    target_rms: f32,
    max_gain: f32,
    ceiling: f32,
) {
    if samples.is_empty() || target_rms <= 0.0 {
        return;
    }
    const ACTIVE_THRESH: f32 = 0.005;
    let mut sum_sq = 0.0f64;
    let mut active_count = 0usize;
    for &s in samples.iter() {
        if s.abs() >= ACTIVE_THRESH {
            sum_sq += (s as f64) * (s as f64);
            active_count += 1;
        }
    }
    if active_count < 32 {
        return;
    }
    let active_rms = (sum_sq / active_count as f64).sqrt() as f32;
    if active_rms < 0.004 {
        return;
    }
    let gain = (target_rms / active_rms).clamp(0.15, max_gain);
    let knee = (ceiling * 0.90).max(0.5);
    let headroom = (ceiling - knee).max(0.05);
    for s in samples.iter_mut() {
        let boosted = *s * gain;
        let abs_v = boosted.abs();
        *s = if abs_v <= knee {
            boosted
        } else {
            let excess = (abs_v - knee) / headroom;
            let limited = knee + headroom * excess.tanh();
            limited.copysign(boosted)
        };
    }
}

/// 生成极低电平确定性舒适噪声（约 -65 dBFS 轻度低通，类似真实录音室空气底噪），
/// 替代句间纯数字零切断，让呼吸留白过渡更自然。
pub fn generate_comfort_noise(len: usize, amplitude: f32, seed: u64) -> Vec<f32> {
    if len == 0 || amplitude <= 0.0 {
        return vec![0.0; len];
    }
    let mut state = seed.max(0x9E37_79B9_7F4A_7C15);
    let mut lp = 0.0f32;
    let mut out = Vec::with_capacity(len);
    for _ in 0..len {
        // xorshift64*
        state ^= state >> 12;
        state ^= state << 25;
        state ^= state >> 27;
        let r = state.wrapping_mul(0x2545_F491_4F6C_DD1D);
        // 映射到 [-1, 1]
        let white = ((r >> 40) as f32 / ((1u32 << 24) as f32)) * 2.0 - 1.0;
        // 一阶低通柔化高频沙沙声，得到温和的空气底噪
        lp = lp * 0.85 + white * 0.15;
        out.push(lp * amplitude);
    }
    out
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

/// 平滑软拐点限幅器：超过 `knee` 的瞬态峰值平滑压缩至 `ceiling` 以内，避免硬削波失真
#[inline]
fn soft_limit_sample(x: f32, knee: f32, ceiling: f32) -> f32 {
    let ax = x.abs();
    if ax <= knee {
        return x;
    }
    let headroom = (ceiling - knee).max(1e-4);
    let excess = ax - knee;
    let limited = knee + headroom * (excess / (headroom + excess));
    x.signum() * limited.min(ceiling)
}

/// 基于有声段（Active Speech）RMS 的响度均衡归一化 + 软限幅：
/// 忽略静音前导/尾音与停顿区间，将不同句子拉齐到一致的听感响度，并在过强瞬态处平滑限幅
pub fn apply_rms_loudness_normalize(
    samples: &mut [f32],
    target_rms: f32,
    min_gain: f32,
    max_gain: f32,
    ceiling: f32,
) {
    if samples.is_empty() {
        return;
    }
    const ACTIVE_THRESHOLD: f32 = 0.006;
    let mut active_sum_sq = 0.0f64;
    let mut active_count = 0usize;
    let mut total_sum_sq = 0.0f64;

    for &s in samples.iter() {
        let v = s as f64;
        let sq = v * v;
        total_sum_sq += sq;
        if s.abs() >= ACTIVE_THRESHOLD {
            active_sum_sq += sq;
            active_count += 1;
        }
    }

    let min_active = (samples.len() / 50).max(64).min(samples.len());
    let active_rms = if active_count >= min_active {
        (active_sum_sq / active_count as f64).sqrt() as f32
    } else {
        (total_sum_sq / samples.len() as f64).sqrt() as f32
    };

    // 纯静音或极微弱底噪不放大，避免放大环境嘶声
    if active_rms < 0.004 {
        return;
    }

    let gain = (target_rms / active_rms).clamp(min_gain, max_gain);
    let knee = (ceiling * 0.88).min(ceiling - 0.04).max(0.5);
    for s in samples.iter_mut() {
        *s = soft_limit_sample(*s * gain, knee, ceiling);
    }
}

/// 针对 Kokoro v1.1 的后处理管线：
/// - 始终执行 65Hz 次声/直流高通滤波，清除声码器低频偏移
/// - 若启用降噪，仅使用极温和的 -56dBFS 门限（0.0015 / 0.55x），绝不误伤汉语轻声母（q/x/s/sh/h）造成字间卡顿
/// - 始终执行有声段 RMS 响度均衡 + 软限幅与短余弦淡入淡出（6ms），确保跨句音量一致且绝不吃掉句尾字音
pub fn process_kokoro_pcm(samples: &mut [f32], sample_rate: u32, enable_denoise: bool) {
    if samples.is_empty() {
        return;
    }
    apply_highpass_filter(samples, sample_rate as f32, 65.0);
    if enable_denoise {
        apply_soft_noise_gate(samples, 0.0015, 0.55);
    }
    apply_rms_loudness_normalize(samples, 0.145, 0.35, 3.5, 0.92);
    apply_cosine_fade(samples, sample_rate, 6.0);
}

/// 针对 Qwen3-TTS 的后处理管线：跳过强噪声门，保留句尾气声与轻辅音，
/// 同时执行有声段 RMS 响度均衡、软限幅与 6ms 轻柔边缘淡入淡出。
pub fn process_qwen3_pcm(samples: &mut [f32], sample_rate: u32, enable_denoise: bool) {
    if samples.is_empty() {
        return;
    }
    if enable_denoise {
        apply_highpass_filter(samples, sample_rate as f32, 60.0);
    }
    apply_rms_loudness_normalize(samples, 0.145, 0.4, 3.0, 0.92);
    apply_cosine_fade(samples, sample_rate, 6.0);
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

/// 判断字符是否为 CJK（中日韩）文字，用于避免在汉字与标点间插入触发 espeak-ng 的多余空格
fn is_cjk_char(c: char) -> bool {
    let code = c as u32;
    (0x4E00..=0x9FFF).contains(&code)
        || (0x3400..=0x4DBF).contains(&code)
        || (0x3040..=0x30FF).contains(&code)
        || (0xAC00..=0xD7AF).contains(&code)
}

/// 专为 Kokoro v1.1 + sherpa-onnx 设计的文本清洗：
/// 规避 sherpa-onnx `KokoroMultiLangLexicon` 将特定符号/空格交给 en-us `espeak-ng` 的缺陷：
/// - `！`/`!` 会被念成 "exclamation"（+1.15s）-> 转换为 `。`
/// - `：` 会因上游 `{":",","}` 先于 `{"：",":"}` 替换而残留 `:` 并被念成 "colon"（+0.55s）-> 非数字时间场景转换为 `，`
/// - 书名号/方括号/间隔号 `《》〈〉【】[]{}·` 会把整句拆成多段并触发英文 espeak OOV -> 剥离以保持中文连贯韵律
/// - 括号 `（）`/`()` 在句中转化为短逗号停顿，避免括注与正文粘连或触发 espeak
/// - 中文之间及标点旁的多余空格（含全角空格、换行、制表符）会触发 `expr_not_chinese` 拆分 token 批并打乱字间停顿 -> 仅保留英文/数字词间空格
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
            // 保留 2026/05/01 这类日期斜杠给 FST，其余仅在 ASCII 词间保留分隔空格
            '/' => {
                if prev_digit && next_digit {
                    Some('/')
                } else {
                    Some(' ')
                }
            }
            '\\' => Some(' '),
            // 全角空格/换行/制表符统一先归一化为空格候选，后续按上下文裁剪
            '\u{3000}' | '\u{00A0}' | '\t' | '\n' | '\r' => Some(' '),
            // 中文圆括号在句中转换为自然短停顿；若在句首则随后被前导标点裁剪
            '（' | '）' | '(' | ')' => Some('，'),
            // 书名号/方括号/中点直接剥离，防止打断 `expr_chinese` 连续切词
            '《' | '》' | '〈' | '〉' | '【' | '】' | '[' | ']' | '{' | '}' | '·' => None,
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
            // 去掉标点前可能残留的无意义 ASCII 空格
            while out.ends_with(' ') {
                out.pop();
            }
            prev_punct = Some(c);
            out.push(c);
        } else if c == ' ' {
            // 仅当左侧是 ASCII 字母数字（且不在标点后）时暂存空格，若右侧是 CJK 则下面写入时自动清除
            let prev_is_ascii_word = out
                .chars()
                .last()
                .is_some_and(|p| p.is_ascii_alphanumeric());
            if prev_is_ascii_word {
                out.push(' ');
            }
        } else {
            if out.ends_with(' ') && (is_cjk_char(c) || !c.is_ascii_alphanumeric()) {
                out.pop();
            }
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

/// 识别会触发 TTS 怪音/Unknown token 的 Emoji、控制字符、零宽字符与装饰排版符号
fn is_noise_symbol(c: char) -> bool {
    let code = c as u32;
    c.is_control()
        || (0x200B..=0x200F).contains(&code)
        || (0x202A..=0x202E).contains(&code)
        || (0x2060..=0x206F).contains(&code)
        || code == 0xFEFF
        || (0xFE00..=0xFE0F).contains(&code)
        || (0xE0100..=0xE01EF).contains(&code)
        || (0x2500..=0x259F).contains(&code)
        || (0x2600..=0x27BF).contains(&code)
        || (0x1F000..=0x1FAFF).contains(&code)
        || matches!(
            c,
            '@' | '&' | '^' | '`' | '|' | '<' | '>' | '→' | '←' | '↑' | '↓' | '•' | '※'
                | '★' | '☆' | '◆' | '◇' | '■' | '□' | '●' | '○'
        )
}

/// 专为 Qwen3-TTS 设计的深度文本清洗：
/// - 剥离 Emoji/零宽字符/装饰符号/书名号/中点，避免自回归模型产生叹气、咂嘴或电子怪音
/// - 清除中文之间及标点旁的多余空白，保持语义连贯
/// - 将句尾残留的逗号/冒号/顿号收口为句号 `。`，促使模型利落收音并及时触发 EOS
pub fn sanitize_for_qwen3(raw: &str) -> String {
    let base = sanitize_tts_text(raw);
    if base.is_empty() {
        return base;
    }

    let mut out = String::with_capacity(base.len());
    let mut prev_punct = false;
    for ch in base.chars() {
        if is_noise_symbol(ch)
            || matches!(ch, '《' | '》' | '〈' | '〉' | '【' | '】' | '[' | ']' | '{' | '}' | '·' | '/' | '\\')
        {
            continue;
        }
        let mapped = match ch {
            '（' | '）' | '(' | ')' | '：' | ':' => '，',
            '\u{3000}' | '\u{00A0}' | '\t' | '\n' | '\r' => ' ',
            other => other,
        };
        let is_punct = matches!(
            mapped,
            '，' | '。' | '！' | '？' | '；' | '：' | '、' | ',' | '.' | '!' | '?' | ';' | ':'
        );
        if is_punct {
            if prev_punct {
                continue;
            }
            while out.ends_with(' ') {
                out.pop();
            }
            out.push(mapped);
            prev_punct = true;
        } else if mapped == ' ' {
            if out
                .chars()
                .last()
                .is_some_and(|p| p.is_ascii_alphanumeric())
            {
                out.push(' ');
            }
        } else {
            if out.ends_with(' ') && (is_cjk_char(mapped) || !mapped.is_ascii_alphanumeric()) {
                out.pop();
            }
            prev_punct = false;
            out.push(mapped);
        }
    }

    let mut trimmed = out
        .trim()
        .trim_start_matches(['，', '、', ',', '。', '.', '：', ':'])
        .trim()
        .to_string();
    // 句尾若是逗号/顿号/冒号，自回归模型容易持续吐气或等下句产生怪音，收口为句号
    if matches!(trimmed.chars().last(), Some('，' | '、' | ',' | '：' | ':')) {
        trimmed.pop();
        trimmed.push('。');
    }
    if has_speakable_char(&trimmed) {
        trimmed
    } else {
        String::new()
    }
}

/// 清洗送入 TTS 推理的文本（不影响 UI 原文展示与高亮偏移）：
/// - 移除引号包裹与多余控制符/Emoji，避免 Kokoro 报 Unknown token 或 Qwen3 幻觉出叹气/怪声
/// - 将省略号（…… / ...）、破折号（——）、波浪线（~）收敛为自然短停顿，抑制异常拉长音
/// - 合并连续重复标点（！！！ -> ！、？？？ -> ？），返回为空时跳过推理
pub fn sanitize_tts_text(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut prev_punct: Option<char> = None;
    let mut chars = raw.chars().peekable();

    while let Some(ch) = chars.next() {
        // 丢弃引号与装饰性符号/Emoji，避免模型把符号当成语气怪声或 Unknown token
        if matches!(
            ch,
            '“' | '”' | '「' | '」' | '『' | '』' | '"' | '‘' | '’' | '*' | '#' | '_'
        ) || (ch != '\n' && ch != '\r' && ch != '\t' && is_noise_symbol(ch))
        {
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

/// 多子片拼接时根据句末标点插入自然呼吸停顿（毫秒），避免硬拼接显得仓促突兀
pub fn pause_ms_after_chunk(chunk_text: &str) -> u32 {
    match chunk_text.trim_end().chars().last() {
        Some('。' | '！' | '？' | '!' | '?') => 240,
        Some('；' | ';') => 190,
        Some('…') => 320,
        Some('，' | '、' | '：' | ',' | ':') => 120,
        _ => 70,
    }
}

/// 根据原始句尾标点估算额外呼吸留白（配合 `trim_edge_silence` 的 85ms 余音形成自然层次）
pub fn trailing_breath_ms(raw_text: &str) -> u32 {
    let trimmed = raw_text
        .trim_end()
        .trim_end_matches(['”', '’', '」', '』', '"', '\'']);
    if trimmed.ends_with("……") || trimmed.ends_with("...") || trimmed.ends_with('…') {
        return 300;
    }
    match trimmed.chars().last() {
        Some('。' | '！' | '？' | '!' | '?') => 180,
        Some('；' | ';') => 140,
        Some('，' | '、' | '：' | ',' | ':') => 75,
        _ => 40,
    }
}

/// 单句 PCM 回归评测指标（用于量化对比 DSP 与分句策略调整）
#[derive(Debug, Clone)]
pub struct AudioMetrics {
    pub duration_ms: u32,
    pub sample_count: usize,
    pub rms: f32,
    pub active_rms: f32,
    pub peak: f32,
    pub dc_offset: f32,
    pub clipped_samples: usize,
    pub leading_silence_ms: u32,
    pub trailing_silence_ms: u32,
    pub chars_per_sec: f32,
}

/// 计算 PCM 音频质量与语速指标
pub fn analyze_pcm(samples: &[f32], sample_rate: u32, text: &str) -> AudioMetrics {
    if samples.is_empty() || sample_rate == 0 {
        return AudioMetrics {
            duration_ms: 0,
            sample_count: 0,
            rms: 0.0,
            active_rms: 0.0,
            peak: 0.0,
            dc_offset: 0.0,
            clipped_samples: 0,
            leading_silence_ms: 0,
            trailing_silence_ms: 0,
            chars_per_sec: 0.0,
        };
    }
    let mut sum = 0.0f64;
    let mut sum_sq = 0.0f64;
    let mut active_sq = 0.0f64;
    let mut active_n = 0usize;
    let mut peak = 0.0f32;
    let mut clipped = 0usize;
    const SILENCE_THRESH: f32 = 0.004;
    const ACTIVE_THRESH: f32 = 0.005;

    for &s in samples {
        let a = s.abs();
        sum += s as f64;
        sum_sq += (s as f64) * (s as f64);
        if a >= ACTIVE_THRESH {
            active_sq += (s as f64) * (s as f64);
            active_n += 1;
        }
        if a > peak {
            peak = a;
        }
        if a >= 0.999 {
            clipped += 1;
        }
    }
    let n = samples.len();
    let dc = (sum / n as f64) as f32;
    let rms = (sum_sq / n as f64).sqrt() as f32;
    let active_rms = if active_n > 0 {
        (active_sq / active_n as f64).sqrt() as f32
    } else {
        0.0
    };
    let first = samples.iter().position(|s| s.abs() >= SILENCE_THRESH).unwrap_or(n);
    let last = samples.iter().rposition(|s| s.abs() >= SILENCE_THRESH);
    let lead_ms = ((first as u64 * 1000) / sample_rate as u64) as u32;
    let trail_ms = match last {
        Some(idx) => (((n - 1 - idx) as u64 * 1000) / sample_rate as u64) as u32,
        None => ((n as u64 * 1000) / sample_rate as u64) as u32,
    };
    let duration_ms = ((n as f64 / sample_rate as f64) * 1000.0).round() as u32;
    let speakable = text
        .chars()
        .filter(|c| c.is_alphanumeric() || (0x4E00..=0x9FFF).contains(&(*c as u32)))
        .count();
    let cps = if duration_ms > 0 {
        speakable as f32 / (duration_ms as f32 / 1000.0)
    } else {
        0.0
    };
    AudioMetrics {
        duration_ms,
        sample_count: n,
        rms,
        active_rms,
        peak,
        dc_offset: dc,
        clipped_samples: clipped,
        leading_silence_ms: lead_ms,
        trailing_silence_ms: trail_ms,
        chars_per_sec: cps,
    }
}

/// 自动化中文音频回归评测固定句集（覆盖易翻车标点、数字、短句、长对话与中英混排）
pub fn regression_sentences() -> Vec<(&'static str, &'static str)> {
    vec![
        ("short_exclaim", "“无需客套！”"),
        ("short_sigh", "他轻声道：“哎……算了。”"),
        ("colon_dialogue", "掌柜笑道：“客官，楼上请！”"),
        ("time_and_date", "现在是2026/12/29的12:30，速度100%。"),
        ("currency_symbols", "这套古籍标价$50，测试@符号→忽略。"),
        ("dash_pause", "雨停了——远处传来一声钟响。"),
        ("long_narrative", "青石板路被夜雨洗得发亮，巷口灯笼在微风中轻轻摇晃，映出屋檐下那道修长而沉默的身影。"),
        ("question_turn", "“你当真不肯随我回去吗？”她微微抬眸，声音轻得几乎听不见。"),
        ("polyphonic", "他重新整理好行囊，长长吐出一口气，朝朝阳升起的方向走去。"),
        ("mixed_zh_en", "她在笔记本上写下Project Alpha的最终计划，然后合上封面。"),
    ]
}

/// 温和裁剪句首/句尾过长死静音（保留 `keep_head_ms` 前气口与 `keep_tail_ms` 自然余音），
/// 消除短句因固定首尾空白占比过高而显慢（如 5~7 字掉至 ~3.9 字/秒）造成的语速落差。
pub fn trim_edge_silence(
    samples: &mut Vec<f32>,
    sample_rate: u32,
    threshold: f32,
    keep_head_ms: u32,
    keep_tail_ms: u32,
) {
    if samples.is_empty() {
        return;
    }
    let Some(first_active) = samples.iter().position(|s| s.abs() >= threshold) else {
        return;
    };
    let last_active = samples
        .iter()
        .rposition(|s| s.abs() >= threshold)
        .unwrap_or(first_active);
    let keep_head = ((sample_rate as u64 * keep_head_ms as u64) / 1000) as usize;
    let keep_tail = ((sample_rate as u64 * keep_tail_ms as u64) / 1000) as usize;
    let start = first_active.saturating_sub(keep_head);
    let end = (last_active + 1 + keep_tail).min(samples.len());
    if start < end && (start > 0 || end < samples.len()) {
        if end < samples.len() {
            samples.truncate(end);
        }
        if start > 0 {
            samples.drain(0..start);
        }
    }
}

/// 跨分段播放时（如 just_audio / media_kit 队列切段）句末保留的自然尾音长度（毫秒），
/// 预留充足缓冲以防止播放器提前触发 completed 或吞掉句尾轻音。
pub fn kokoro_outer_tail_ms(text: &str) -> u32 {
    match text.trim_end().chars().last() {
        Some('。' | '！' | '？' | '；' | '…' | '!' | '?' | ';') => 180,
        Some('，' | '、' | '：' | ',' | ':') => 120,
        _ => 110,
    }
}

/// 保守裁剪首尾多余静音（如 Kokoro 句首/句末自带的冗余空白），
/// 使用自适应低门限 `min(threshold, peak * 0.006)` 保护轻柔句尾不被误切，
/// 保留固定的自然呼吸缓冲 `[keep_head_ms, keep_tail_ms]`。
pub fn trim_edge_silence_conservative(
    samples: &mut Vec<f32>,
    sample_rate: u32,
    threshold: f32,
    keep_head_ms: u32,
    keep_tail_ms: u32,
) {
    if samples.is_empty() {
        return;
    }
    let peak = samples.iter().fold(0.0f32, |acc, &x| acc.max(x.abs()));
    if peak < 0.001 {
        return;
    }
    let eff_threshold = threshold.min(peak * 0.006).max(0.0005);
    let Some(first_active) = samples.iter().position(|s| s.abs() >= eff_threshold) else {
        return;
    };
    let Some(last_active) = samples.iter().rposition(|s| s.abs() >= eff_threshold) else {
        return;
    };
    let keep_head = ((sample_rate as u64 * keep_head_ms as u64) / 1000) as usize;
    let keep_tail = ((sample_rate as u64 * keep_tail_ms as u64) / 1000) as usize;
    let start = first_active.saturating_sub(keep_head);
    let end = (last_active + 1 + keep_tail).min(samples.len());
    if start >= end {
        return;
    }
    if end < samples.len() {
        samples.truncate(end);
    }
    if start > 0 {
        samples.drain(0..start);
    }
}

/// 裁剪尾部过长静音（例如 Qwen3 漏触发 EOS 后拖出的空白），保留 `keep_tail_ms` 自然余音。
/// 使用自适应低门限 `min(threshold, peak * 0.006)` 保护轻柔句尾辅音与轻声字不被误切。
pub fn trim_trailing_silence(
    samples: &mut Vec<f32>,
    sample_rate: u32,
    threshold: f32,
    keep_tail_ms: u32,
) {
    if samples.is_empty() {
        return;
    }
    let peak = samples.iter().fold(0.0f32, |acc, &x| acc.max(x.abs()));
    if peak < 0.001 {
        return;
    }
    let eff_threshold = threshold.min(peak * 0.006).max(0.0005);
    let Some(last_active) = samples.iter().rposition(|s| s.abs() >= eff_threshold) else {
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
    fn test_sanitize_for_qwen3() {
        assert_eq!(
            sanitize_for_qwen3("“哎……你别走！！！”❓"),
            "哎，你别走！"
        );
        assert_eq!(
            sanitize_for_qwen3("笑道：“被你们发现了……”"),
            "笑道，被你们发现了。"
        );
        assert_eq!(
            sanitize_for_qwen3("他翻开《山海经》（注释）看到林·墨\n🔥"),
            "他翻开山海经，注释，看到林墨"
        );
        assert_eq!(sanitize_for_qwen3("❓✨"), "");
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
            "下载，http，example.com a b"
        );
        assert_eq!(
            sanitize_for_kokoro("他看了一眼《道德经》（注释）与哈利·波特\n林 墨"),
            "他看了一眼道德经，注释，与哈利波特林墨"
        );
        assert_eq!(sanitize_for_kokoro("Hello world 你 好"), "Hello world你好");
        assert_eq!(sanitize_for_kokoro("“！”"), "");
    }

    #[test]
    fn test_trim_edge_silence() {
        let sr = 24_000u32;
        // 100ms head silence + 50ms signal + 200ms tail silence
        let mut buf = vec![0.0f32; 2400];
        buf.extend(vec![0.2f32; 1200]);
        buf.extend(vec![0.0f32; 4800]);
        trim_edge_silence(&mut buf, sr, 0.004, 30, 80);
        // Expected: 30ms (720) + 50ms (1200) + 80ms (1920) = 3840 samples (160ms)
        assert_eq!(buf.len(), 720 + 1200 + 1920);
    }

    #[test]
    fn test_rms_normalize_consistency_and_no_clipping() {
        let make_sine = |amp: f32| -> Vec<f32> {
            (0..2400)
                .map(|i| amp * (2.0 * PI * 440.0 * i as f32 / 24_000.0).sin())
                .collect()
        };
        let mut quiet = make_sine(0.05);
        let mut loud = make_sine(0.45);
        apply_rms_normalize(&mut quiet, 0.085, 3.0, 0.92);
        apply_rms_normalize(&mut loud, 0.085, 3.0, 0.92);
        let mq = analyze_pcm(&quiet, 24_000, "你好");
        let ml = analyze_pcm(&loud, 24_000, "你好");
        assert!((mq.active_rms - ml.active_rms).abs() < 0.015, "q={} l={}", mq.active_rms, ml.active_rms);
        assert_eq!(mq.clipped_samples, 0);
        assert_eq!(ml.clipped_samples, 0);
        assert!(mq.peak <= 0.921 && ml.peak <= 0.921);
    }

    #[test]
    fn test_comfort_noise_and_breathing_pauses() {
        let n1 = generate_comfort_noise(4800, 0.00055, 42);
        let n2 = generate_comfort_noise(4800, 0.00055, 42);
        assert_eq!(n1, n2);
        let m = analyze_pcm(&n1, 24_000, "");
        assert!(m.peak < 0.001, "peak={}", m.peak);
        assert!(m.dc_offset.abs() < 0.0002, "dc={}", m.dc_offset);

        assert!(trailing_breath_ms("他轻声道：“哎……”") > trailing_breath_ms("雨停了。"));
        assert!(trailing_breath_ms("雨停了。") > trailing_breath_ms("雨停了，"));
        assert!(trailing_breath_ms("雨停了，") > trailing_breath_ms("雨停了"));
    }

    #[test]
    fn test_regression_corpus_sanitization() {
        let corpus = regression_sentences();
        assert!(corpus.len() >= 10);
        for (name, text) in corpus {
            let cleaned = sanitize_for_kokoro(text);
            assert!(!cleaned.is_empty(), "corpus case {name} sanitized to empty");
            assert!(!cleaned.contains('！') && !cleaned.contains('!'), "corpus case {name} leaked exclamation");
            assert!(!cleaned.contains('@') && !cleaned.contains('→'), "corpus case {name} leaked symbol");
        }
    }

    #[test]
    fn test_rms_loudness_normalize_matches_quiet_and_loud_signals() {
        fn active_rms(samples: &[f32]) -> f32 {
            let active: Vec<f32> = samples.iter().copied().filter(|x| x.abs() >= 0.006).collect();
            let sum_sq: f64 = active.iter().map(|&x| (x as f64) * (x as f64)).sum();
            (sum_sq / active.len().max(1) as f64).sqrt() as f32
        }

        let sr = 24_000;
        let len = sr / 2;
        let mut quiet: Vec<f32> = (0..len)
            .map(|i| 0.06 * (2.0 * PI * 220.0 * i as f32 / sr as f32).sin())
            .collect();
        let mut loud: Vec<f32> = (0..len)
            .map(|i| 0.65 * (2.0 * PI * 220.0 * i as f32 / sr as f32).sin())
            .collect();
        // 加一段长尾静音，验证 RMS 计算不会被静音拖偏
        quiet.extend(std::iter::repeat(0.0).take(sr / 2));

        process_kokoro_pcm(&mut quiet, sr as u32, true);
        process_kokoro_pcm(&mut loud, sr as u32, false);

        let rms_q = active_rms(&quiet);
        let rms_l = active_rms(&loud);
        assert!((rms_q - rms_l).abs() < 0.025, "rms_q={rms_q}, rms_l={rms_l}");
        assert!(loud.iter().all(|s| s.abs() <= 0.92 + 1e-4));
    }

    #[test]
    fn test_trim_edge_silence_conservative() {
        let mut samples = vec![0.0f32; 4800]; // 200ms leading silence
        samples.extend(vec![0.3f32; 2400]); // 100ms speech
        samples.extend(vec![0.0f32; 6000]); // 250ms trailing silence
        trim_edge_silence_conservative(&mut samples, 24_000, 0.004, 20, 50);
        // 20ms head (480) + 100ms speech (2400) + 50ms tail (1200) = 4080 samples
        assert_eq!(samples.len(), 4080);
    }
}
