use once_cell::sync::Lazy;
use regex::Regex;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RoleSegment {
    pub paragraph_idx: u32,
    pub start_char: u32,
    pub end_char: u32,
    pub text: String,
    pub role_name: String,
    pub is_dialogue: bool,
}

static QUOTE_RE: Lazy<Regex> = Lazy::new(|| Regex::new(r"[“「][^”」]+[”」]").unwrap());
static SPEAKER_RE: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r"([\p{Han}]{1,3})(?:微微一笑|慢条斯理地|轻声|低声|冷笑|笑道|说道|道|说|问|喊|叹了口气|提醒道)")
        .unwrap()
});

pub const MAX_TTS_SENTENCE_CHARS: usize = 80;

/// 将过长文本按中文/英文句末标点切分为不超过 `max_chars` 字符的子句，
/// 返回 `(start_char, end_char, trimmed_text)`，保证移动端（尤其 iOS）TTS 峰值内存受控。
pub fn split_long_text(text: &str, max_chars: usize) -> Vec<(usize, usize, String)> {
    let total_chars = text.chars().count();
    if total_chars == 0 {
        return Vec::new();
    }
    if max_chars == 0 || total_chars <= max_chars {
        let trimmed = text.trim();
        if trimmed.is_empty() {
            return Vec::new();
        }
        let lead_ws = text.chars().take_while(|c| c.is_whitespace()).count();
        let trail_ws = text.chars().rev().take_while(|c| c.is_whitespace()).count();
        return vec![(lead_ws, total_chars.saturating_sub(trail_ws), trimmed.to_string())];
    }

    let chars: Vec<char> = text.chars().collect();
    let mut chunks = Vec::new();
    let mut start = 0usize;

    while start < chars.len() {
        while start < chars.len() && chars[start].is_whitespace() {
            start += 1;
        }
        if start >= chars.len() {
            break;
        }
        let remaining = chars.len() - start;
        if remaining <= max_chars {
            let mut end = chars.len();
            while end > start && chars[end - 1].is_whitespace() {
                end -= 1;
            }
            if end > start {
                chunks.push((start, end, chars[start..end].iter().collect()));
            }
            break;
        }

        let limit = start + max_chars;
        // 优先在句末标点断句，其次退到逗号/顿号，最后硬切在 max_chars
        let strong_break = (start..limit)
            .rev()
            .find(|&i| matches!(chars[i], '。' | '！' | '？' | '；' | '…' | '!' | '?' | ';'));
        let soft_break = (start..limit)
            .rev()
            .find(|&i| matches!(chars[i], '，' | '、' | ',' | '：' | ':'));

        let raw_end = if let Some(idx) = strong_break {
            idx + 1
        } else if let Some(idx) = soft_break {
            idx + 1
        } else {
            limit
        };
        let mut end = raw_end.max(start + 1);
        while end > start && chars[end - 1].is_whitespace() {
            end -= 1;
        }
        if end > start {
            chunks.push((start, end, chars[start..end].iter().collect()));
        }
        start = raw_end.max(start + 1);
    }

    chunks
}

/// 按中文引号切分旁白/对话，并结合上下文引导词推断说话角色；超长片段自动按 <= 80 字二次切分。
pub fn split_paragraph_roles(
    paragraph_idx: u32,
    text: &str,
    fallback_speaker: &mut String,
) -> Vec<RoleSegment> {
    let mut out = Vec::new();
    if let Some(caps) = SPEAKER_RE.captures(text) {
        let cand = &caps[1];
        if cand != "她" && cand != "他" && cand != "两人" {
            *fallback_speaker = cand.to_string();
        }
    }

    let push_slice = |out: &mut Vec<RoleSegment>,
                      base_char: usize,
                      slice: &str,
                      role_name: &str,
                      is_dialogue: bool| {
        for (rel_start, rel_end, chunk) in split_long_text(slice, MAX_TTS_SENTENCE_CHARS) {
            out.push(RoleSegment {
                paragraph_idx,
                start_char: (base_char + rel_start) as u32,
                end_char: (base_char + rel_end) as u32,
                text: chunk,
                role_name: role_name.to_string(),
                is_dialogue,
            });
        }
    };

    let mut byte_cursor = 0usize;
    for m in QUOTE_RE.find_iter(text) {
        if m.start() > byte_cursor {
            let narr = &text[byte_cursor..m.start()];
            if !narr.trim().is_empty() {
                let base_char = text[..byte_cursor].chars().count();
                push_slice(&mut out, base_char, narr, "旁白", false);
            }
        }
        let base_char = text[..m.start()].chars().count();
        push_slice(&mut out, base_char, m.as_str(), fallback_speaker, true);
        byte_cursor = m.end();
    }

    if byte_cursor < text.len() {
        let tail = &text[byte_cursor..];
        if !tail.trim().is_empty() {
            let base_char = text[..byte_cursor].chars().count();
            push_slice(&mut out, base_char, tail, "旁白", false);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_split_paragraph_roles_extracts_speaker() {
        let mut fallback = "对话角色".to_string();
        let segs = split_paragraph_roles(
            1,
            "老周慢条斯理地开口：“迟到了七分钟。”他合上了怀表。",
            &mut fallback,
        );
        assert_eq!(segs.len(), 3);
        assert_eq!(segs[0].role_name, "旁白");
        assert_eq!(segs[1].role_name, "老周");
        assert!(segs[1].is_dialogue);
        assert_eq!(segs[2].role_name, "旁白");
    }

    #[test]
    fn test_split_long_text_enforces_max_chars() {
        let long_para = "今天雨下得很大，我们沿着青石板街慢慢往前走。".repeat(6);
        let chunks = split_long_text(&long_para, MAX_TTS_SENTENCE_CHARS);
        assert!(chunks.len() >= 2);
        for (_, _, c) in &chunks {
            assert!(c.chars().count() <= MAX_TTS_SENTENCE_CHARS);
        }
        let rebuilt: String = chunks.iter().map(|(_, _, c)| c.as_str()).collect();
        assert_eq!(rebuilt, long_para);
    }

    #[test]
    fn test_split_long_dialogue_preserves_role_and_offsets() {
        let mut fallback = "对话角色".to_string();
        let dlg = "这是一句非常非常长的台词，需要被拆分成多个小句以便控制移动端推理内存峰值。".repeat(3);
        let text = format!("林墨轻声说：“{dlg}”");
        let segs = split_paragraph_roles(2, &text, &mut fallback);
        let chars: Vec<char> = text.chars().collect();
        assert!(segs.len() >= 3);
        for seg in &segs {
            assert!(seg.text.chars().count() <= MAX_TTS_SENTENCE_CHARS);
            let sliced: String = chars[seg.start_char as usize..seg.end_char as usize].iter().collect();
            assert_eq!(sliced, seg.text);
        }
        assert!(segs.iter().skip(1).all(|s| s.is_dialogue && s.role_name == "林墨"));
    }
}
