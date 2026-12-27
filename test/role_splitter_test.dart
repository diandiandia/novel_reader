import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_reader/core/models/book_models.dart';
import 'package:novel_reader/features/tts_player/tts_audio_cache.dart';
import 'package:novel_reader/features/tts_player/tts_controller.dart';

void main() {
  test('RuleBasedRoleSplitter splits narrator and character dialogue cleanly', () {
    const paragraphs = [
      ParagraphNode(paragraphIdx: 0, text: '第一章 测试', isHeading: true),
      ParagraphNode(
        paragraphIdx: 1,
        text: '林墨微微一笑：“信里少了一页。”说完他收起了笔记。',
      ),
      ParagraphNode(
        paragraphIdx: 2,
        text: '',
        imagePath: '/tmp/sample.png',
      ),
    ];

    final segments = RuleBasedRoleSplitter.splitChapter(0, paragraphs);
    expect(segments.length, 4);
    expect(segments[0].roleName, '旁白');
    expect(segments[1].roleName, '旁白');
    expect(segments[2].roleName, '林墨');
    expect(segments[2].isDialogue, true);
    expect(segments[3].roleName, '旁白');
  });

  test('RuleBasedRoleSplitter splits long dialogue <= 80 chars with exact offsets', () {
    final longDialogue = List.filled(4, '这是一句很长很长的台词，需要按标点拆分成不超过八十字的小句以控制移动端峰值内存。').join();
    final paraText = '老周低声说：“$longDialogue”';
    final paragraphs = [
      ParagraphNode(paragraphIdx: 0, text: paraText),
    ];

    final segments = RuleBasedRoleSplitter.splitChapter(1, paragraphs);
    expect(segments.length, greaterThanOrEqualTo(3));
    for (final seg in segments) {
      expect(seg.text.length, lessThanOrEqualTo(RuleBasedRoleSplitter.maxSentenceChars));
      expect(paraText.substring(seg.startChar, seg.endChar), seg.text);
    }
    expect(segments.skip(1).every((s) => s.isDialogue && s.roleName == '老周'), isTrue);
  });

  test('RuleBasedRoleSplitter handles long punctuationless text without dropping chars', () {
    final text = List.filled(190, '字').join();
    final chunks = RuleBasedRoleSplitter.splitLongText(text);
    expect(chunks.length, 3);
    expect(chunks.every((c) => c.text.length <= 80), isTrue);
    expect(chunks.map((c) => c.text).join(), text);
  });

  test('splitFirstForFastStart splits opening sentence at first clause with exact offsets', () {
    const paraText = '前缀细雨落在青石板街上，远处的钟楼敲响了第九下，巷口的老茶馆还亮着一盏昏黄的灯。';
    const seg = SpeechSegment(
      chapterIdx: 0,
      paragraphIdx: 2,
      startChar: 2,
      endChar: paraText.length,
      text: '细雨落在青石板街上，远处的钟楼敲响了第九下，巷口的老茶馆还亮着一盏昏黄的灯。',
      roleName: '旁白',
      isDialogue: false,
    );
    final parts = RuleBasedRoleSplitter.splitFirstForFastStart(seg);
    expect(parts.length, 2);
    expect(parts[0].text, '细雨落在青石板街上，');
    expect(paraText.substring(parts[0].startChar, parts[0].endChar), parts[0].text);
    expect(paraText.substring(parts[1].startChar, parts[1].endChar), parts[1].text);
    expect(parts[0].roleName, '旁白');
    expect(parts[1].roleName, '旁白');

    // 短句保持不拆
    const shortSeg = SpeechSegment(
      chapterIdx: 0,
      paragraphIdx: 3,
      startChar: 0,
      endChar: 8,
      text: '雨停了，天亮了。',
      roleName: '旁白',
      isDialogue: false,
    );
    expect(RuleBasedRoleSplitter.splitFirstForFastStart(shortSeg).length, 1);
  });

  test('splitChapter ignores known role names mentioned inside quoted dialogue', () {
    const paragraphs = [
      ParagraphNode(paragraphIdx: 0, text: '苏晚轻声问：“林墨呢？”'),
    ];
    final segments = RuleBasedRoleSplitter.splitChapter(
      0,
      paragraphs,
      knownRoles: const ['林墨', '苏晚'],
    );
    expect(segments.length, 2);
    expect(segments[0].roleName, '旁白');
    expect(segments[1].roleName, '苏晚');
    expect(segments[1].isDialogue, isTrue);
  });

  test('splitChapter merges quoted dialogue into narrator chunks when splitDialogue is false', () {
    const paraText = '苏晚撑着油纸伞轻声说：“你还是来了。”她停在三步之外。';
    const paragraphs = [
      ParagraphNode(paragraphIdx: 0, text: paraText),
    ];
    final segments = RuleBasedRoleSplitter.splitChapter(
      0,
      paragraphs,
      knownRoles: const ['苏晚'],
      splitDialogue: false,
    );
    expect(segments.length, 1);
    expect(segments[0].roleName, '旁白');
    expect(segments[0].isDialogue, isFalse);
    expect(paraText.substring(segments[0].startChar, segments[0].endChar), paraText);
  });

  test('splitChapter respects custom maxChars for Android Kokoro chunking', () {
    const paraText = '他把那封泛黄的信纸重新折好，放进旧书局柜台最深处的抽屉里，外面雨声渐密，街角的路灯一盏接一盏地亮了起来。';
    const paragraphs = [
      ParagraphNode(paragraphIdx: 0, text: paraText),
    ];
    final segments = RuleBasedRoleSplitter.splitChapter(
      0,
      paragraphs,
      splitDialogue: false,
      maxChars: 42,
    );
    expect(segments.length, greaterThanOrEqualTo(2));
    for (final seg in segments) {
      expect(seg.text.length, lessThanOrEqualTo(42));
      expect(paraText.substring(seg.startChar, seg.endChar), seg.text);
    }
  });

  test('TtsAudioLruCache.estimateWavDurationMs parses RIFF header accurately', () {
    final dataLen = 48000 * 2; // 24kHz * 16bit mono = 48000 B/s -> 2000ms
    final bytes = Uint8List(44 + dataLen);
    final bd = ByteData.sublistView(bytes);
    // "RIFF"
    bd.setUint8(0, 0x52);
    bd.setUint8(1, 0x49);
    bd.setUint8(2, 0x46);
    bd.setUint8(3, 0x46);
    bd.setUint32(28, 48000, Endian.little);
    expect(TtsAudioLruCache.estimateWavDurationMs(bytes), 2000);
    expect(TtsAudioLruCache.estimateWavDurationMs(Uint8List(10)), 0);
  });

  test('mergeShortSegments merges tiny same-role fragments in same paragraph with exact offsets', () {
    const paraText = '他停住了。雨还在下。她微微抬头看着窗外的霓虹灯。';
    const paragraphs = [ParagraphNode(paragraphIdx: 0, text: paraText)];
    const raw = [
      SpeechSegment(
        chapterIdx: 0,
        paragraphIdx: 0,
        startChar: 0,
        endChar: 5,
        text: '他停住了。',
        roleName: '旁白',
        isDialogue: false,
      ),
      SpeechSegment(
        chapterIdx: 0,
        paragraphIdx: 0,
        startChar: 5,
        endChar: 10,
        text: '雨还在下。',
        roleName: '旁白',
        isDialogue: false,
      ),
      SpeechSegment(
        chapterIdx: 0,
        paragraphIdx: 0,
        startChar: 10,
        endChar: 24,
        text: '她微微抬头看着窗外的霓虹灯。',
        roleName: '旁白',
        isDialogue: false,
      ),
    ];
    final merged = RuleBasedRoleSplitter.mergeShortSegments(
      raw,
      paragraphs,
      minChars: 12,
      maxMergedChars: 36,
    );
    expect(merged.length, 1);
    expect(merged.first.startChar, 0);
    expect(merged.first.endChar, paraText.length);
    expect(merged.first.text, paraText);

    // 不同角色不合并
    const mixed = [
      SpeechSegment(
        chapterIdx: 0,
        paragraphIdx: 0,
        startChar: 0,
        endChar: 5,
        text: '他停住了。',
        roleName: '旁白',
        isDialogue: false,
      ),
      SpeechSegment(
        chapterIdx: 0,
        paragraphIdx: 0,
        startChar: 5,
        endChar: 10,
        text: '雨还在下。',
        roleName: '林墨',
        isDialogue: true,
      ),
    ];
    expect(RuleBasedRoleSplitter.mergeShortSegments(mixed, paragraphs).length, 2);
  });
}
