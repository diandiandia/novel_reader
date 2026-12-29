import '../../core/database/app_database.dart';

/// 将本书自定义发音替换词典应用于待送入 TTS 的文本（不影响 UI 原文展示与高亮偏移）。
/// 按词条长度降序单次扫描/替换（避免短词抢先截断长词，或替换结果被后续短词二次改写）。
String applyPronunciations(
  String text,
  List<BookPronunciation> rules,
) {
  if (text.isEmpty || rules.isEmpty) return text;
  final valid = rules
      .where((r) => r.sourceText.isNotEmpty && r.replaceText.isNotEmpty)
      .toList();
  if (valid.isEmpty) return text;
  valid.sort((a, b) => b.sourceText.length.compareTo(a.sourceText.length));

  final buffer = StringBuffer();
  int i = 0;
  final n = text.length;
  while (i < n) {
    BookPronunciation? matched;
    for (final rule in valid) {
      if (text.startsWith(rule.sourceText, i)) {
        matched = rule;
        break;
      }
    }
    if (matched != null) {
      buffer.write(matched.replaceText);
      i += matched.sourceText.length;
    } else {
      buffer.writeCharCode(text.codeUnitAt(i));
      i++;
    }
  }
  return buffer.toString();
}
