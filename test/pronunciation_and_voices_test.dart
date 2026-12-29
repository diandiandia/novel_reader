import 'package:flutter_test/flutter_test.dart';
import 'package:novel_reader/core/database/app_database.dart';
import 'package:novel_reader/features/tts_player/kokoro_voices.dart';
import 'package:novel_reader/features/tts_player/pronunciation_dict.dart';

void main() {
  test('applyPronunciations uses longest-match without cascading', () {
    final rules = [
      const BookPronunciation(
        id: '1',
        bookId: 'b1',
        sourceText: '朝',
        replaceText: '潮',
        updatedAt: 1,
      ),
      const BookPronunciation(
        id: '2',
        bookId: 'b1',
        sourceText: '朝廷',
        replaceText: '潮停',
        updatedAt: 2,
      ),
      const BookPronunciation(
        id: '3',
        bookId: 'b1',
        sourceText: '林重',
        replaceText: '林虫',
        updatedAt: 3,
      ),
      const BookPronunciation(
        id: '4',
        bookId: 'b1',
        sourceText: '林虫',
        replaceText: '不应该命中',
        updatedAt: 4,
      ),
    ];

    expect(
      applyPronunciations('朝廷中林重朝前走去', rules),
      '潮停中林虫潮前走去',
    );
    expect(applyPronunciations('原文不变', const []), '原文不变');
  });

  test('kKokoroVoices exposes all 103 verified speakers with unique sids', () {
    expect(kKokoroVoices.length, 103);
    final sids = kKokoroVoices.map((v) => v.sid).toSet();
    expect(sids.length, 103);
    expect(sids.reduce((a, b) => a < b ? a : b), 0);
    expect(sids.reduce((a, b) => a > b ? a : b), 102);

    expect(findVoiceById('af_maple').sid, 0);
    expect(findVoiceById('zf_001').sid, 3);
    expect(findVoiceById('zm_009').sid, 58);
    expect(findVoiceById('zm_100').sid, 102);
    expect(kKokoroVoices.where((v) => v.recommended).length, 21);
    expect(kKokoroVoices.where((v) => v.englishRecommended).length, 10);
  });
}
