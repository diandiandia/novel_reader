import 'kokoro_voices.dart';

/// 与 rust/src/tts/qwen3_custom.rs 严格对齐的 Qwen3-TTS-12Hz-0.6B-CustomVoice 官方 9 音色
/// 注意：官方 config.json 中 Dylan 为北京话方言，Eric 为四川话方言；
/// 实测 Serena / Vivian 在 0.6B + non_streaming 下音色最稳定，默认旁白首选 Serena；Uncle_Fu 偏戏剧感、情绪起伏较大。
const List<KokoroVoiceOption> kQwen3CustomVoices = [
  KokoroVoiceOption(voiceId: 'Serena', sid: 3, label: '温柔女声 · Serena（普通话 · 最稳）', gender: 'female'),
  KokoroVoiceOption(voiceId: 'Vivian', sid: 4, label: '明快女声 · Vivian（普通话 · 稳定）', gender: 'female'),
  KokoroVoiceOption(voiceId: 'Uncle_Fu', sid: 0, label: '沉稳大叔 · Uncle_Fu（普通话 · 0.6B 易波动）', gender: 'male'),
  KokoroVoiceOption(voiceId: 'Dylan', sid: 1, label: '北京话男声 · Dylan（方言）', gender: 'male'),
  KokoroVoiceOption(voiceId: 'Eric', sid: 2, label: '四川话男声 · Eric（方言）', gender: 'male'),
  KokoroVoiceOption(voiceId: 'Ryan', sid: 5, label: '动感英文男声 · Ryan', gender: 'male'),
  KokoroVoiceOption(voiceId: 'Aiden', sid: 6, label: '自然英文男声 · Aiden', gender: 'male'),
  KokoroVoiceOption(voiceId: 'Ono_Anna', sid: 7, label: '日语女声 · Ono_Anna', gender: 'female'),
  KokoroVoiceOption(voiceId: 'Sohee', sid: 8, label: '韩语女声 · Sohee', gender: 'female'),
];

KokoroVoiceOption findQwen3VoiceById(String voiceId) {
  return kQwen3CustomVoices.firstWhere(
    (v) => v.voiceId == voiceId,
    orElse: () => kQwen3CustomVoices.first,
  );
}
