import 'dart:convert';
import 'dart:io';

/// 支持的书籍格式。
enum BookFormat { txt, epub }

/// 标注类型：书签、高亮、笔记。
enum AnnotationType { bookmark, highlight, note }

/// 书籍元数据，与 SQLite `books` 表一一对应。
class Book {
  final String id;
  final String title;
  final String author;
  final BookFormat format;
  final String filePath;
  final int totalChapters;

  /// 最后阅读位置（三级坐标：章 / 段 / 字符偏移）。
  final int lastChapterIdx;
  final int lastParagraphIdx;
  final int lastCharOffset;

  final int lastReadAt;
  final int updatedAt;
  final bool isDeleted;

  const Book({
    required this.id,
    required this.title,
    required this.author,
    required this.format,
    required this.filePath,
    required this.totalChapters,
    this.lastChapterIdx = 0,
    this.lastParagraphIdx = 0,
    this.lastCharOffset = 0,
    required this.lastReadAt,
    required this.updatedAt,
    this.isDeleted = false,
  });

  /// 阅读进度，[0.0, 1.0]，用于书架排序与进度展示。
  ///
  /// 多章书籍按「已读章节 / 章节边界数」计算（第 2/5 章即 50%）；
  /// 单章书籍未读时为 0，读了一段后以饱和曲线逼近 1 但不等于 1，
  /// 避免未读单章书错误显示 100%。
  double get progress {
    if (totalChapters <= 0) return 0.0;
    if (totalChapters == 1) {
      if (lastParagraphIdx <= 0 && lastCharOffset <= 0) return 0.0;
      final n = lastParagraphIdx.toDouble() + 1;
      return (n / (n + 1)).clamp(0.0, 1.0);
    }
    return (lastChapterIdx / (totalChapters - 1)).clamp(0.0, 1.0);
  }

  Book copyWith({
    String? id,
    String? title,
    String? author,
    BookFormat? format,
    String? filePath,
    int? totalChapters,
    int? lastChapterIdx,
    int? lastParagraphIdx,
    int? lastCharOffset,
    int? lastReadAt,
    int? updatedAt,
    bool? isDeleted,
  }) {
    return Book(
      id: id ?? this.id,
      title: title ?? this.title,
      author: author ?? this.author,
      format: format ?? this.format,
      filePath: filePath ?? this.filePath,
      totalChapters: totalChapters ?? this.totalChapters,
      lastChapterIdx: lastChapterIdx ?? this.lastChapterIdx,
      lastParagraphIdx: lastParagraphIdx ?? this.lastParagraphIdx,
      lastCharOffset: lastCharOffset ?? this.lastCharOffset,
      lastReadAt: lastReadAt ?? this.lastReadAt,
      updatedAt: updatedAt ?? this.updatedAt,
      isDeleted: isDeleted ?? this.isDeleted,
    );
  }

  Map<String, Object?> toMap() => {
        'id': id,
        'title': title,
        'author': author,
        'format': format.name,
        'file_path': filePath,
        'total_chapters': totalChapters,
        'last_chapter_idx': lastChapterIdx,
        'last_paragraph_idx': lastParagraphIdx,
        'last_char_offset': lastCharOffset,
        'last_read_at': lastReadAt,
        'updated_at': updatedAt,
        'is_deleted': isDeleted ? 1 : 0,
      };

  factory Book.fromMap(Map<String, Object?> map) => Book(
        id: map['id'] as String,
        title: (map['title'] as String?) ?? '',
        author: (map['author'] as String?) ?? '',
        format: BookFormat.values.firstWhere(
          (f) => f.name == map['format'],
          orElse: () => BookFormat.txt,
        ),
        filePath: (map['file_path'] as String?) ?? '',
        totalChapters: (map['total_chapters'] as int?) ?? 0,
        lastChapterIdx: (map['last_chapter_idx'] as int?) ?? 0,
        lastParagraphIdx: (map['last_paragraph_idx'] as int?) ?? 0,
        lastCharOffset: (map['last_char_offset'] as int?) ?? 0,
        lastReadAt: (map['last_read_at'] as int?) ?? 0,
        updatedAt: (map['updated_at'] as int?) ?? 0,
        isDeleted: ((map['is_deleted'] as int?) ?? 0) == 1,
      );
}

/// 章节记录，与 SQLite `chapters` 表一一对应。
///
/// TXT 采用零拷贝字节偏移按需读章（[contentOffset] + [contentLen]），
/// EPUB 将清洗后的正文直接写入 [content]。
class ChapterRecord {
  final String id;
  final String bookId;
  final int chapterIdx;
  final String title;
  final int contentOffset;
  final int contentLen;
  final String? content;

  const ChapterRecord({
    required this.id,
    required this.bookId,
    required this.chapterIdx,
    required this.title,
    this.contentOffset = 0,
    this.contentLen = 0,
    this.content,
  });

  /// EPUB 插图块在正文中的占位标记，包裹本地图片路径。
  static const String imageMarkerPrefix = '\u0001IMG\u0001';
  static const String imageMarkerSuffix = '\u0001/IMG\u0001';

  Map<String, Object?> toMap() => {
        'id': id,
        'book_id': bookId,
        'chapter_idx': chapterIdx,
        'title': title,
        'content_offset': contentOffset,
        'content_len': contentLen,
        'content': content,
      };

  factory ChapterRecord.fromMap(Map<String, Object?> map) => ChapterRecord(
        id: map['id'] as String,
        bookId: map['book_id'] as String,
        chapterIdx: (map['chapter_idx'] as int?) ?? 0,
        title: (map['title'] as String?) ?? '',
        contentOffset: (map['content_offset'] as int?) ?? 0,
        contentLen: (map['content_len'] as int?) ?? 0,
        content: map['content'] as String?,
      );

  /// 解析章节正文为段落列表。
  ///
  /// 下标 0 固定为章节标题（标题段），其后按行切分：插图标记行生成
  /// 图片段，其余非空行生成普通文本段。该约定与阅读器内全文搜索的
  /// 分段逻辑严格对齐。
  List<ParagraphNode> parseParagraphs(String text) {
    final nodes = <ParagraphNode>[
      ParagraphNode(paragraphIdx: 0, text: title, isHeading: true),
    ];
    int idx = 1;
    for (final rawLine in text.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      if (line.startsWith(imageMarkerPrefix) &&
          line.endsWith(imageMarkerSuffix)) {
        final imagePath = line.substring(
          imageMarkerPrefix.length,
          line.length - imageMarkerSuffix.length,
        );
        nodes.add(ParagraphNode(
          paragraphIdx: idx,
          text: '',
          imagePath: imagePath,
        ));
      } else {
        nodes.add(ParagraphNode(paragraphIdx: idx, text: line));
      }
      idx++;
    }
    return nodes;
  }

  /// 读取章节正文：EPUB 直接返回缓存内容，TXT 按字节偏移从文件读取。
  Future<String> loadText(Book book) async {
    if (content != null && content!.isNotEmpty) return content!;
    final filePath = book.filePath;
    if (filePath.isNotEmpty &&
        !filePath.startsWith('builtin://') &&
        contentLen > 0) {
      final file = File(filePath);
      if (file.existsSync()) {
        final raf = file.openSync(mode: FileMode.read);
        try {
          raf.setPositionSync(contentOffset);
          final bytes = raf.readSync(contentLen);
          return utf8.decode(bytes, allowMalformed: true);
        } finally {
          raf.closeSync();
        }
      }
    }
    return content ?? '';
  }
}

/// 章节内的最小视觉与交互单元：普通文本段或插图块。
class ParagraphNode {
  final int paragraphIdx;
  final String text;
  final bool isHeading;
  final String? imagePath;

  const ParagraphNode({
    required this.paragraphIdx,
    required this.text,
    this.isHeading = false,
    this.imagePath,
  });

  /// 是否插图块：由 [imagePath] 是否存在推导。
  bool get isImage => imagePath != null && imagePath!.isNotEmpty;
}

/// 统一承载书签、划线高亮与笔记，与 SQLite `annotations` 表一一对应。
class BookAnnotation {
  final String id;
  final String bookId;
  final int chapterIdx;
  final int paragraphIdx;
  final int startOffset;
  final int endOffset;
  final AnnotationType type;
  final int colorValue;
  final String quoteText;
  final String noteText;
  final int updatedAt;
  final bool isDeleted;

  const BookAnnotation({
    required this.id,
    required this.bookId,
    required this.chapterIdx,
    required this.paragraphIdx,
    required this.startOffset,
    required this.endOffset,
    required this.type,
    required this.colorValue,
    required this.quoteText,
    this.noteText = '',
    required this.updatedAt,
    this.isDeleted = false,
  });

  Map<String, Object?> toMap() => {
        'id': id,
        'book_id': bookId,
        'chapter_idx': chapterIdx,
        'paragraph_idx': paragraphIdx,
        'start_offset': startOffset,
        'end_offset': endOffset,
        'type': type.name,
        'color_value': colorValue,
        'quote_text': quoteText,
        'note_text': noteText,
        'updated_at': updatedAt,
        'is_deleted': isDeleted ? 1 : 0,
      };

  factory BookAnnotation.fromMap(Map<String, Object?> map) {
    final typeName = (map['type'] as String?) ?? '';
    return BookAnnotation(
      id: map['id'] as String,
      bookId: map['book_id'] as String,
      chapterIdx: (map['chapter_idx'] as int?) ?? 0,
      paragraphIdx: (map['paragraph_idx'] as int?) ?? 0,
      startOffset: (map['start_offset'] as int?) ?? 0,
      endOffset: (map['end_offset'] as int?) ?? 0,
      type: AnnotationType.values.firstWhere(
        (t) => t.name == typeName,
        orElse: () => AnnotationType.highlight,
      ),
      colorValue: (map['color_value'] as int?) ?? 0xFF2B6CB0,
      quoteText: (map['quote_text'] as String?) ?? '',
      noteText: (map['note_text'] as String?) ?? '',
      updatedAt: (map['updated_at'] as int?) ?? 0,
      isDeleted: ((map['is_deleted'] as int?) ?? 0) == 1,
    );
  }
}