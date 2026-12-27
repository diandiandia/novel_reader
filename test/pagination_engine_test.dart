import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_reader/core/models/book_models.dart';
import 'package:novel_reader/core/theme/reader_theme.dart';
import 'package:novel_reader/features/reader/pagination/pagination_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('PaginationEngine splits long paragraphs and respects image blocks', () {
    final longText = List.filled(40, '这是一段用于测试自绘分页引擎精确切分与换页能力的中文小说正文。').join();
    final paragraphs = [
      const ParagraphNode(paragraphIdx: 0, text: '第一章 标题', isHeading: true),
      ParagraphNode(paragraphIdx: 1, text: longText),
      const ParagraphNode(paragraphIdx: 2, text: '', imagePath: '/tmp/illus.png'),
    ];

    final pages = PaginationEngine.paginate(
      paragraphs: paragraphs,
      columnSize: const Size(340, 560),
      settings: const ReaderSettings(fontSize: 18, lineHeight: 1.8),
      textColor: Colors.black,
    );

    expect(pages.length, greaterThan(1));
    expect(pages.any((p) => p.slices.any((s) => s.isImage)), true);

    // 校验跨页切分的原始字符偏移连续且无丢失
    final para1Slices = pages
        .expand((p) => p.slices)
        .where((s) => s.paragraphIdx == 1)
        .toList();
    expect(para1Slices.first.startChar, 0);
    expect(para1Slices.last.endChar, longText.length);
    for (int i = 1; i < para1Slices.length; i++) {
      expect(para1Slices[i].startChar, para1Slices[i - 1].endChar);
    }
  });

  test('PaginationEngine returns empty list for empty input or tiny viewport', () {
    expect(
      PaginationEngine.paginate(
        paragraphs: const [],
        columnSize: const Size(340, 560),
        settings: const ReaderSettings(),
        textColor: Colors.black,
      ),
      isEmpty,
    );
    expect(
      PaginationEngine.paginate(
        paragraphs: const [ParagraphNode(paragraphIdx: 0, text: '正文')],
        columnSize: const Size(20, 20),
        settings: const ReaderSettings(),
        textColor: Colors.black,
      ),
      isEmpty,
    );
  });

  test('PaginationEngine accounts for left border width and never exceeds column height', () {
    final paras = List.generate(
      12,
      (i) => ParagraphNode(
        paragraphIdx: i,
        text: '第$i段：细雨落在青石板街上，远处的钟楼敲响了第九下。林墨合上手中泛黄的旧笔记，抬头望向雨幕深处那盏昏黄的煤油灯。',
      ),
    );
    for (final colSize in const [Size(310, 480), Size(472, 672), Size(560, 620)]) {
      for (final fontSize in const [16.0, 18.0, 22.0]) {
        final settings = ReaderSettings(fontSize: fontSize, lineHeight: 1.8);
        final pages = PaginationEngine.paginate(
          paragraphs: paras,
          columnSize: colSize,
          settings: settings,
          textColor: Colors.black,
        );
        final renderTextWidth = colSize.width -
            PaginationEngine.sliceHorizontalPadding * 2 -
            PaginationEngine.sliceLeftBorderWidth;
        for (final page in pages) {
          double total = 0;
          for (final slice in page.slices) {
            final style = TextStyle(
              fontSize: slice.isHeading ? settings.fontSize * 1.35 : settings.fontSize,
              fontWeight: slice.isHeading ? FontWeight.w600 : FontWeight.w400,
              height: slice.isHeading ? 1.45 : settings.lineHeight,
            );
            final tp = TextPainter(
              text: TextSpan(text: slice.text, style: style),
              textDirection: TextDirection.ltr,
            )..layout(maxWidth: renderTextWidth);
            total += tp.height + PaginationEngine.sliceVerticalPadding * 2;
            tp.dispose();
            // 仅非最后一段的段间距会导致撑出高度；此处按渲染公式验证含段间距也尽量不溢出
            total += slice.isHeading
                ? settings.paragraphSpacing * 1.4
                : settings.paragraphSpacing;
          }
          // 扣除最后一段之后不会触发底边溢出的部分或直接校验严格 <= colSize.height
          final last = page.slices.last;
          final lastSpacing = last.isHeading
              ? settings.paragraphSpacing * 1.4
              : settings.paragraphSpacing;
          expect(total - lastSpacing, lessThanOrEqualTo(colSize.height));
        }
      }
    }
  });
}
