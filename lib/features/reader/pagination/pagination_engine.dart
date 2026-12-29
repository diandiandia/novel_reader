import 'package:material_ui/material_ui.dart';
import '../../../core/models/book_models.dart';
import '../../../core/theme/reader_fonts.dart';
import '../../../core/theme/reader_theme.dart';

class PageParagraphSlice {
  final int paragraphIdx;
  final int startChar;
  final int endChar;
  final String text;
  final bool isHeading;
  final bool isFirstSliceOfParagraph;
  final String? imagePath;
  final double? imageHeight;

  const PageParagraphSlice({
    required this.paragraphIdx,
    required this.startChar,
    required this.endChar,
    required this.text,
    required this.isHeading,
    required this.isFirstSliceOfParagraph,
    this.imagePath,
    this.imageHeight,
  });

  bool get isImage => imagePath != null && imagePath!.isNotEmpty;
}

class RenderedPage {
  final int pageIndex;
  final List<PageParagraphSlice> slices;

  const RenderedPage({
    required this.pageIndex,
    required this.slices,
  });

  int get firstParagraphIdx => slices.isEmpty ? 0 : slices.first.paragraphIdx;
  int get firstCharOffset => slices.isEmpty ? 0 : slices.first.startChar;
}

/// 基于 Flutter TextPainter 的自绘精确分页引擎，支持文本段与 EPUB 内嵌插图块混合分页。
class PaginationEngine {
  /// 段落容器的内边距与左侧指示条宽度，须与 reader_page.dart 中段落渲染保持严格一致，
  /// 否则分页估算高度会与真实渲染高度脱节，导致 Column 底部溢出（RenderFlex overflowed）。
  static const double sliceHorizontalPadding = 4.0;
  static const double sliceVerticalPadding = 2.0;
  static const double sliceLeftBorderWidth = 3.0;
  static const double _heightSafetySlack = 2.0;

  static List<RenderedPage> paginate({
    required List<ParagraphNode> paragraphs,
    required Size columnSize,
    required ReaderSettings settings,
    required Color textColor,
    TextScaler textScaler = TextScaler.noScaling,
  }) {
    if (paragraphs.isEmpty || columnSize.width <= 40 || columnSize.height <= 40) {
      return const [];
    }

    final pages = <RenderedPage>[];
    var currentSlices = <PageParagraphSlice>[];
    double usedHeight = 0;
    // 段落容器带水平内边距 + 左侧 3px 高亮竖条，文本实际测量宽度需一并扣除
    final textWidth = (columnSize.width - sliceHorizontalPadding * 2 - sliceLeftBorderWidth)
        .clamp(40.0, double.infinity);
    // 段落容器带上下内边距，每个文本段额外占用 2 * 单侧垂直内边距
    final sliceVPad = sliceVerticalPadding * 2;
    final usableHeight = (columnSize.height - _heightSafetySlack).clamp(40.0, double.infinity);

    final fontSpec = ReaderFonts.resolve(settings.fontId);
    TextStyle styleFor(bool isHeading) {
      return TextStyle(
        fontFamily: fontSpec.family,
        fontFamilyFallback: fontSpec.fallback,
        fontSize: isHeading ? settings.fontSize * 1.35 : settings.fontSize,
        fontWeight: isHeading ? FontWeight.w600 : FontWeight.w400,
        height: isHeading ? 1.45 : settings.lineHeight,
        color: textColor,
      );
    }

    TextPainter buildPainter(String text, TextStyle style) {
      return TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        textScaler: textScaler,
      )..layout(maxWidth: textWidth);
    }

    void commitPage() {
      if (currentSlices.isEmpty) return;
      pages.add(RenderedPage(pageIndex: pages.length, slices: currentSlices));
      currentSlices = <PageParagraphSlice>[];
      usedHeight = 0;
    }

    for (final para in paragraphs) {
      // 处理 EPUB 插图块：固定合理最大高度并自动跨页避让
      if (para.isImage) {
        final boxHeight = (usableHeight * 0.45).clamp(160.0, 320.0);
        if (usedHeight + boxHeight > usableHeight && currentSlices.isNotEmpty) {
          commitPage();
        }
        currentSlices.add(PageParagraphSlice(
          paragraphIdx: para.paragraphIdx,
          startChar: 0,
          endChar: 0,
          text: '',
          isHeading: false,
          isFirstSliceOfParagraph: true,
          imagePath: para.imagePath,
          imageHeight: boxHeight,
        ));
        usedHeight += boxHeight + settings.paragraphSpacing;
        continue;
      }

      final style = styleFor(para.isHeading);
      final spacing = para.isHeading ? settings.paragraphSpacing * 1.4 : settings.paragraphSpacing;
      final prefix = (!para.isHeading && settings.firstLineIndent) ? '\u3000\u3000' : '';
      final fullText = '$prefix${para.text}';

      int cursor = 0;
      bool isFirstSlice = true;

      while (cursor < fullText.length) {
        final remainingHeight = usableHeight - usedHeight;
        final minLineHeight = textScaler.scale(style.fontSize ?? 18) * (style.height ?? 1.8);
        if (remainingHeight < minLineHeight + sliceVPad) {
          commitPage();
          continue;
        }

        final remainingText = fullText.substring(cursor);
        final painter = buildPainter(remainingText, style);

        if (painter.height + sliceVPad <= remainingHeight) {
          final startInRaw = _rawOffset(cursor, prefix.length);
          final endInRaw = para.text.length;
          currentSlices.add(PageParagraphSlice(
            paragraphIdx: para.paragraphIdx,
            startChar: startInRaw,
            endChar: endInRaw,
            text: remainingText,
            isHeading: para.isHeading,
            isFirstSliceOfParagraph: isFirstSlice,
          ));
          usedHeight += painter.height + sliceVPad + spacing;
          cursor = fullText.length;
          isFirstSlice = false;
        } else {
          final lineMetrics = painter.computeLineMetrics();
          int fitLines = 0;
          double accHeight = 0;
          final availableForLines = remainingHeight - sliceVPad;
          for (final lm in lineMetrics) {
            if (accHeight + lm.height <= availableForLines) {
              accHeight += lm.height;
              fitLines++;
            } else {
              break;
            }
          }

          if (fitLines == 0) {
            if (currentSlices.isNotEmpty) {
              commitPage();
              continue;
            }
            fitLines = 1;
          }

          final targetLine = lineMetrics[(fitLines - 1).clamp(0, lineMetrics.length - 1)];
          final pos = painter.getPositionForOffset(
            Offset(textWidth, targetLine.baseline),
          );
          int splitLen = pos.offset.clamp(1, remainingText.length);
          // 实测切片真实渲染高度，防止换行边界差异导致底部溢出 1~2 行
          while (splitLen > 1 &&
              buildPainter(remainingText.substring(0, splitLen), style).height + sliceVPad >
                  remainingHeight) {
            splitLen--;
          }
          final sliceText = remainingText.substring(0, splitLen);
          final startInRaw = _rawOffset(cursor, prefix.length);
          final endInRaw = _rawOffset(cursor + splitLen, prefix.length);

          currentSlices.add(PageParagraphSlice(
            paragraphIdx: para.paragraphIdx,
            startChar: startInRaw,
            endChar: endInRaw,
            text: sliceText,
            isHeading: para.isHeading,
            isFirstSliceOfParagraph: isFirstSlice,
          ));
          cursor += splitLen;
          isFirstSlice = false;
          commitPage();
        }
      }
    }

    commitPage();
    return pages;
  }

  static int _rawOffset(int displayOffset, int prefixLen) {
    return (displayOffset - prefixLen).clamp(0, 1 << 30);
  }
}