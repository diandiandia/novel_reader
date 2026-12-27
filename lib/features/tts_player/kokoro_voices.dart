class KokoroVoiceOption {
  final String voiceId;
  final int sid;
  final String label;
  final String gender;

  const KokoroVoiceOption({
    required this.voiceId,
    required this.sid,
    required this.label,
    required this.gender,
  });
}

/// 与 rust/src/tts/kokoro.rs 严格对齐的 Kokoro multi-lang v1.1 精选音色池
const List<KokoroVoiceOption> kKokoroVoices = [
  KokoroVoiceOption(voiceId: 'zm_009', sid: 58, label: '沉稳旁白男声 (zm_009)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_010', sid: 59, label: '清朗青年男声 (zm_010)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_016', sid: 65, label: '低沉大叔男声 (zm_016)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_025', sid: 67, label: '温和叙事男声 (zm_025)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zf_001', sid: 3, label: '温柔叙事女声 (zf_001)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_002', sid: 4, label: '清亮少女声 (zf_002)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_008', sid: 10, label: '知性御姐女声 (zf_008)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_018', sid: 12, label: '轻柔细腻女声 (zf_018)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'af_maple', sid: 0, label: 'English Female (af_maple)', gender: 'female'),
];

KokoroVoiceOption findVoiceById(String voiceId) {
  return kKokoroVoices.firstWhere(
    (v) => v.voiceId == voiceId,
    orElse: () => kKokoroVoices.first,
  );
}
