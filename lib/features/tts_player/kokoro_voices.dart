class KokoroVoiceOption {
  final String voiceId;
  final int sid;
  final String label;
  final String gender;
  final String language;
  final bool englishRecommended;

  const KokoroVoiceOption({
    required this.voiceId,
    required this.sid,
    required this.label,
    required this.gender,
    this.language = 'zh',
    this.englishRecommended = false,
  });
}

/// 与 rust/src/tts/kokoro.rs 严格对齐的 Kokoro multi-lang v1.1 精选音色池：
/// - 10 男 10 女标准普通话（其中实测英文表现最佳的 5 男 2 女标记 englishRecommended）
/// - 3 个模型原生英文女声（af_maple / af_sol / bf_vale；该模型不含原生英文男声）
/// 合计提供 5 男（双语）+ 5 女（3 原生英文 + 2 双语）英文推荐音色
const List<KokoroVoiceOption> kKokoroVoices = [
  // ── 10 个精选中文普通话男声（标 englishRecommended 的 5 个兼作英文男声推荐）──
  KokoroVoiceOption(voiceId: 'zm_009', sid: 58, label: '沉稳旁白男声 (zm_009)', gender: 'male', englishRecommended: true),
  KokoroVoiceOption(voiceId: 'zm_010', sid: 59, label: '清朗青年男声 (zm_010)', gender: 'male', englishRecommended: true),
  KokoroVoiceOption(voiceId: 'zm_011', sid: 60, label: '低沉磁性男声 (zm_011)', gender: 'male', englishRecommended: true),
  KokoroVoiceOption(voiceId: 'zm_012', sid: 61, label: '温暖叙事男声 (zm_012)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_013', sid: 62, label: '醇厚稳重男声 (zm_013)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_016', sid: 65, label: '温润少年男声 (zm_016)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_025', sid: 67, label: '温和叙事男声 (zm_025)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_041', sid: 75, label: '明亮阳光男声 (zm_041)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_045', sid: 76, label: '儒雅播音男声 (zm_045)', gender: 'male', englishRecommended: true),
  KokoroVoiceOption(voiceId: 'zm_097', sid: 100, label: '浑厚大叔男声 (zm_097)', gender: 'male', englishRecommended: true),
  // ── 10 个精选中文普通话女声（标 englishRecommended 的 2 个兼作双语英文女声）──
  KokoroVoiceOption(voiceId: 'zf_001', sid: 3, label: '温柔叙事女声 (zf_001)', gender: 'female', englishRecommended: true),
  KokoroVoiceOption(voiceId: 'zf_002', sid: 4, label: '温婉知性女声 (zf_002)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_008', sid: 10, label: '知性御姐女声 (zf_008)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_017', sid: 11, label: '清甜少女声 (zf_017)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_018', sid: 12, label: '轻柔细腻女声 (zf_018)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_021', sid: 14, label: '明快清亮女声 (zf_021)', gender: 'female', englishRecommended: true),
  KokoroVoiceOption(voiceId: 'zf_027', sid: 19, label: '柔和治愈女声 (zf_027)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_036', sid: 22, label: '沉静端庄女声 (zf_036)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_043', sid: 27, label: '灵动抒情女声 (zf_043)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_088', sid: 52, label: '干练播音女声 (zf_088)', gender: 'female'),
  // ── 3 个模型原生英文女声（v1.1 不含原生英文男声）──
  KokoroVoiceOption(voiceId: 'af_maple', sid: 0, label: '美式英文女声 · 清晰自然 (af_maple)', gender: 'female', language: 'en', englishRecommended: true),
  KokoroVoiceOption(voiceId: 'af_sol', sid: 1, label: '美式英文女声 · 温润舒缓 (af_sol)', gender: 'female', language: 'en', englishRecommended: true),
  KokoroVoiceOption(voiceId: 'bf_vale', sid: 2, label: '英式英文女声 · 优雅古典 (bf_vale)', gender: 'female', language: 'en', englishRecommended: true),
];

KokoroVoiceOption findVoiceById(String voiceId) {
  return kKokoroVoices.firstWhere(
    (v) => v.voiceId == voiceId,
    orElse: () => kKokoroVoices.first,
  );
}
