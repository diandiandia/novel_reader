class KokoroVoiceOption {
  final String voiceId;
  final int sid;
  final String label;
  final String gender;
  final String language;
  final bool recommended;
  final bool englishRecommended;

  const KokoroVoiceOption({
    required this.voiceId,
    required this.sid,
    required this.label,
    required this.gender,
    this.language = 'zh',
    this.recommended = false,
    this.englishRecommended = false,
  });
}

/// 与 rust/src/tts/kokoro.rs 及 HuggingFace hexgrad/Kokoro-82M-v1.1-zh/voices 严格对齐的全部 103 位音色：
/// - 经人工听审精选 9 男 9 女标准普通话 + 3 个原生英文女声标记 `recommended: true`（另含 zm_025 / zf_018 经典音色）
/// - 实测英文表现最佳的 5 男 2 女及 3 原生英文女声标记 `englishRecommended: true`
/// - 其余 80 位中文音色全部解锁供探索与星标收藏
const List<KokoroVoiceOption> kKokoroVoices = [
  // ── 精选中文普通话男声（标 englishRecommended 的 5 个兼作英文男声推荐）──
  KokoroVoiceOption(voiceId: 'zm_009', sid: 58, label: '沉稳旁白男声 (zm_009)', gender: 'male', recommended: true, englishRecommended: true),
  KokoroVoiceOption(voiceId: 'zm_010', sid: 59, label: '清朗青年男声 (zm_010)', gender: 'male', recommended: true, englishRecommended: true),
  KokoroVoiceOption(voiceId: 'zm_011', sid: 60, label: '低沉磁性男声 (zm_011)', gender: 'male', recommended: true, englishRecommended: true),
  KokoroVoiceOption(voiceId: 'zm_012', sid: 61, label: '温暖叙事男声 (zm_012)', gender: 'male', recommended: true),
  KokoroVoiceOption(voiceId: 'zm_013', sid: 62, label: '醇厚稳重男声 (zm_013)', gender: 'male', recommended: true),
  KokoroVoiceOption(voiceId: 'zm_016', sid: 65, label: '温润少年男声 (zm_016)', gender: 'male', recommended: true),
  KokoroVoiceOption(voiceId: 'zm_025', sid: 67, label: '温和叙事男声 (zm_025)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_041', sid: 75, label: '明亮阳光男声 (zm_041)', gender: 'male', recommended: true),
  KokoroVoiceOption(voiceId: 'zm_045', sid: 76, label: '儒雅播音男声 (zm_045)', gender: 'male', recommended: true, englishRecommended: true),
  KokoroVoiceOption(voiceId: 'zm_097', sid: 100, label: '浑厚大叔男声 (zm_097)', gender: 'male', recommended: true, englishRecommended: true),
  // ── 精选中文普通话女声（标 englishRecommended 的 2 个兼作双语英文女声）──
  KokoroVoiceOption(voiceId: 'zf_001', sid: 3, label: '温柔叙事女声 (zf_001)', gender: 'female', recommended: true, englishRecommended: true),
  KokoroVoiceOption(voiceId: 'zf_002', sid: 4, label: '温婉知性女声 (zf_002)', gender: 'female', recommended: true),
  KokoroVoiceOption(voiceId: 'zf_008', sid: 10, label: '知性御姐女声 (zf_008)', gender: 'female', recommended: true),
  KokoroVoiceOption(voiceId: 'zf_017', sid: 11, label: '清甜少女声 (zf_017)', gender: 'female', recommended: true),
  KokoroVoiceOption(voiceId: 'zf_018', sid: 12, label: '轻柔细腻女声 (zf_018)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_021', sid: 14, label: '明快清亮女声 (zf_021)', gender: 'female', recommended: true, englishRecommended: true),
  KokoroVoiceOption(voiceId: 'zf_027', sid: 19, label: '柔和治愈女声 (zf_027)', gender: 'female', recommended: true),
  KokoroVoiceOption(voiceId: 'zf_036', sid: 22, label: '沉静端庄女声 (zf_036)', gender: 'female', recommended: true),
  KokoroVoiceOption(voiceId: 'zf_043', sid: 27, label: '灵动抒情女声 (zf_043)', gender: 'female', recommended: true),
  KokoroVoiceOption(voiceId: 'zf_088', sid: 52, label: '干练播音女声 (zf_088)', gender: 'female', recommended: true),
  // ── 3 个模型原生英文女声（v1.1 不含原生英文男声）──
  KokoroVoiceOption(voiceId: 'af_maple', sid: 0, label: '美式英文女声 · 清晰自然 (af_maple)', gender: 'female', language: 'en', recommended: true, englishRecommended: true),
  KokoroVoiceOption(voiceId: 'af_sol', sid: 1, label: '美式英文女声 · 温润舒缓 (af_sol)', gender: 'female', language: 'en', recommended: true, englishRecommended: true),
  KokoroVoiceOption(voiceId: 'bf_vale', sid: 2, label: '英式英文女声 · 优雅古典 (bf_vale)', gender: 'female', language: 'en', recommended: true, englishRecommended: true),

  // ── 其余中文女声 zf_* (45) ──
  KokoroVoiceOption(voiceId: 'zf_003', sid: 5, label: '中文女声 (zf_003)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_004', sid: 6, label: '中文女声 (zf_004)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_005', sid: 7, label: '中文女声 (zf_005)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_006', sid: 8, label: '中文女声 (zf_006)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_007', sid: 9, label: '中文女声 (zf_007)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_019', sid: 13, label: '中文女声 (zf_019)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_022', sid: 15, label: '中文女声 (zf_022)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_023', sid: 16, label: '中文女声 (zf_023)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_024', sid: 17, label: '中文女声 (zf_024)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_026', sid: 18, label: '中文女声 (zf_026)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_028', sid: 20, label: '中文女声 (zf_028)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_032', sid: 21, label: '中文女声 (zf_032)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_038', sid: 23, label: '中文女声 (zf_038)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_039', sid: 24, label: '中文女声 (zf_039)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_040', sid: 25, label: '中文女声 (zf_040)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_042', sid: 26, label: '中文女声 (zf_042)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_044', sid: 28, label: '中文女声 (zf_044)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_046', sid: 29, label: '中文女声 (zf_046)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_047', sid: 30, label: '中文女声 (zf_047)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_048', sid: 31, label: '中文女声 (zf_048)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_049', sid: 32, label: '中文女声 (zf_049)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_051', sid: 33, label: '中文女声 (zf_051)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_059', sid: 34, label: '中文女声 (zf_059)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_060', sid: 35, label: '中文女声 (zf_060)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_067', sid: 36, label: '中文女声 (zf_067)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_070', sid: 37, label: '中文女声 (zf_070)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_071', sid: 38, label: '中文女声 (zf_071)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_072', sid: 39, label: '中文女声 (zf_072)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_073', sid: 40, label: '中文女声 (zf_073)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_074', sid: 41, label: '中文女声 (zf_074)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_075', sid: 42, label: '中文女声 (zf_075)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_076', sid: 43, label: '中文女声 (zf_076)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_077', sid: 44, label: '中文女声 (zf_077)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_078', sid: 45, label: '中文女声 (zf_078)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_079', sid: 46, label: '中文女声 (zf_079)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_083', sid: 47, label: '中文女声 (zf_083)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_084', sid: 48, label: '中文女声 (zf_084)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_085', sid: 49, label: '中文女声 (zf_085)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_086', sid: 50, label: '中文女声 (zf_086)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_087', sid: 51, label: '中文女声 (zf_087)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_090', sid: 53, label: '中文女声 (zf_090)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_092', sid: 54, label: '中文女声 (zf_092)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_093', sid: 55, label: '中文女声 (zf_093)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_094', sid: 56, label: '中文女声 (zf_094)', gender: 'female'),
  KokoroVoiceOption(voiceId: 'zf_099', sid: 57, label: '中文女声 (zf_099)', gender: 'female'),

  // ── 其余中文男声 zm_* (35) ──
  KokoroVoiceOption(voiceId: 'zm_014', sid: 63, label: '中文男声 (zm_014)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_015', sid: 64, label: '中文男声 (zm_015)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_020', sid: 66, label: '中文男声 (zm_020)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_029', sid: 68, label: '中文男声 (zm_029)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_030', sid: 69, label: '中文男声 (zm_030)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_031', sid: 70, label: '中文男声 (zm_031)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_033', sid: 71, label: '中文男声 (zm_033)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_034', sid: 72, label: '中文男声 (zm_034)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_035', sid: 73, label: '中文男声 (zm_035)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_037', sid: 74, label: '中文男声 (zm_037)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_050', sid: 77, label: '中文男声 (zm_050)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_052', sid: 78, label: '中文男声 (zm_052)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_053', sid: 79, label: '中文男声 (zm_053)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_054', sid: 80, label: '中文男声 (zm_054)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_055', sid: 81, label: '中文男声 (zm_055)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_056', sid: 82, label: '中文男声 (zm_056)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_057', sid: 83, label: '中文男声 (zm_057)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_058', sid: 84, label: '中文男声 (zm_058)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_061', sid: 85, label: '中文男声 (zm_061)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_062', sid: 86, label: '中文男声 (zm_062)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_063', sid: 87, label: '中文男声 (zm_063)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_064', sid: 88, label: '中文男声 (zm_064)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_065', sid: 89, label: '中文男声 (zm_065)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_066', sid: 90, label: '中文男声 (zm_066)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_068', sid: 91, label: '中文男声 (zm_068)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_069', sid: 92, label: '中文男声 (zm_069)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_080', sid: 93, label: '中文男声 (zm_080)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_081', sid: 94, label: '中文男声 (zm_081)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_082', sid: 95, label: '中文男声 (zm_082)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_089', sid: 96, label: '中文男声 (zm_089)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_091', sid: 97, label: '中文男声 (zm_091)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_095', sid: 98, label: '中文男声 (zm_095)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_096', sid: 99, label: '中文男声 (zm_096)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_098', sid: 101, label: '中文男声 (zm_098)', gender: 'male'),
  KokoroVoiceOption(voiceId: 'zm_100', sid: 102, label: '中文男声 (zm_100)', gender: 'male'),
];

KokoroVoiceOption findVoiceById(String voiceId) {
  return kKokoroVoices.firstWhere(
    (v) => v.voiceId == voiceId,
    orElse: () => kKokoroVoices.first,
  );
}
