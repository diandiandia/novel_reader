import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:fast_gbk/fast_gbk.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';
import 'package:xml/xml.dart';
import '../models/book_models.dart';

class ParsedBookResult {
  final Book book;
  final List<ChapterRecord> chapters;

  const ParsedBookResult({required this.book, required this.chapters});
}

class BookParser {
  static const _uuid = Uuid();

  static final _chapterHeadingRegex = RegExp(
    r'^\s*(第[零一二三四五六七八九十百千万两\d]+[章回节卷集部篇].{0,40}|序章.{0,30}|楔子.{0,30}|番外.{0,30}|Chapter\s+\d+.{0,40})\s*$',
    caseSensitive: false,
  );

  static Future<ParsedBookResult> parseFile(String filePath) async {
    final ext = p.extension(filePath).toLowerCase();
    if (ext == '.epub') {
      return _parseEpub(filePath);
    }
    return _parseTxt(filePath);
  }

  /// TXT 导入：自动探测 UTF-8 / UTF-16LE / UTF-16BE / GBK / GB18030，
  /// 将规范化后的 UTF-8 写入应用缓存文件，SQLite 仅保存每章字节偏移（零拷贝按需读章）。
  static Future<ParsedBookResult> _parseTxt(String filePath) async {
    final rawBytes = await File(filePath).readAsBytes();
    final decoded = _decodeTextBytes(rawBytes)
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n');

    final bookId = _uuid.v4();
    final title = p.basenameWithoutExtension(filePath);

    final docsDir = await getApplicationDocumentsDirectory();
    final cacheDir = Directory(p.join(docsDir.path, 'books_cache'));
    if (!await cacheDir.exists()) {
      await cacheDir.create(recursive: true);
    }
    final normalizedPath = p.join(cacheDir.path, '$bookId.utf8.txt');

    final lines = decoded.split('\n');
    final outSink = File(normalizedPath).openWrite();
    final chapters = <ChapterRecord>[];

    String currentTitle = '序言';
    int currentStartByte = 0;
    int currentByteCursor = 0;
    bool hasFoundHeading = false;

    void flushChapter() {
      final byteLen = currentByteCursor - currentStartByte;
      if (byteLen <= 0) return;
      chapters.add(ChapterRecord(
        id: _uuid.v4(),
        bookId: bookId,
        chapterIdx: chapters.length,
        title: currentTitle,
        contentOffset: currentStartByte,
        contentLen: byteLen,
        content: null,
      ));
      currentStartByte = currentByteCursor;
    }

    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      if (_chapterHeadingRegex.hasMatch(trimmed)) {
        if (hasFoundHeading || currentByteCursor > currentStartByte) {
          flushChapter();
        }
        currentTitle = trimmed;
        hasFoundHeading = true;
      } else {
        final lineBytes = utf8.encode('$trimmed\n');
        outSink.add(lineBytes);
        currentByteCursor += lineBytes.length;
      }
    }
    flushChapter();
    await outSink.flush();
    await outSink.close();

    // 若全文没有任何章节标题且只有一大块，按约 15KB UTF-8 字节自动切分，避免单章过长
    if (chapters.length == 1 && chapters.first.contentLen > 24000) {
      final allBytes = await File(normalizedPath).readAsBytes();
      chapters.clear();
      const targetChunk = 15000;
      int start = 0;
      while (start < allBytes.length) {
        int end = (start + targetChunk).clamp(0, allBytes.length);
        // 向后对齐到换行符，保证不截断 UTF-8 字符或句子
        while (end < allBytes.length && allBytes[end] != 0x0A) {
          end++;
        }
        if (end < allBytes.length) end++;
        chapters.add(ChapterRecord(
          id: _uuid.v4(),
          bookId: bookId,
          chapterIdx: chapters.length,
          title: '第 ${chapters.length + 1} 节',
          contentOffset: start,
          contentLen: end - start,
          content: null,
        ));
        start = end;
      }
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    final book = Book(
      id: bookId,
      title: title,
      author: '本地 TXT',
      format: BookFormat.txt,
      filePath: normalizedPath,
      totalChapters: chapters.length,
      lastReadAt: now,
      updatedAt: now,
    );
    return ParsedBookResult(book: book, chapters: chapters);
  }

  static String _decodeTextBytes(Uint8List bytes) {
    if (bytes.length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) {
      return utf8.decode(bytes.sublist(3), allowMalformed: true);
    }
    if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
      final codeUnits = <int>[];
      for (int i = 2; i + 1 < bytes.length; i += 2) {
        codeUnits.add(bytes[i] | (bytes[i + 1] << 8));
      }
      return String.fromCharCodes(codeUnits);
    }
    if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
      final codeUnits = <int>[];
      for (int i = 2; i + 1 < bytes.length; i += 2) {
        codeUnits.add((bytes[i] << 8) | bytes[i + 1]);
      }
      return String.fromCharCodes(codeUnits);
    }
    try {
      return utf8.decode(bytes, allowMalformed: false);
    } catch (_) {
      try {
        return gbk.decode(bytes);
      } catch (_) {
        return utf8.decode(bytes, allowMalformed: true);
      }
    }
  }

  static Future<ParsedBookResult> _parseEpub(String filePath) async {
    final bytes = await File(filePath).readAsBytes();
    final archive = ZipDecoder().decodeBytes(bytes);
    final fileMap = <String, ArchiveFile>{};
    for (final file in archive) {
      if (file.isFile) {
        fileMap[p.posix.normalize(file.name)] = file;
      }
    }

    String opfPath = '';
    final containerFile = fileMap['META-INF/container.xml'];
    if (containerFile != null) {
      final containerXml = XmlDocument.parse(
        utf8.decode(containerFile.content as List<int>, allowMalformed: true),
      );
      final rootfile = containerXml.findAllElements('rootfile').firstOrNull;
      opfPath = p.posix.normalize(rootfile?.getAttribute('full-path') ?? '');
    }

    String title = p.basenameWithoutExtension(filePath);
    String author = '未知作者';
    final spineHrefs = <String>[];
    final opfDir = opfPath.contains('/') ? opfPath.substring(0, opfPath.lastIndexOf('/') + 1) : '';

    if (opfPath.isNotEmpty && fileMap.containsKey(opfPath)) {
      final opfDoc = XmlDocument.parse(
        utf8.decode(fileMap[opfPath]!.content as List<int>, allowMalformed: true),
      );
      final titleEl = opfDoc.findAllElements('dc:title').firstOrNull ??
          opfDoc.findAllElements('title').firstOrNull;
      if (titleEl != null && titleEl.innerText.trim().isNotEmpty) {
        title = titleEl.innerText.trim();
      }
      final authorEl = opfDoc.findAllElements('dc:creator').firstOrNull ??
          opfDoc.findAllElements('creator').firstOrNull;
      if (authorEl != null && authorEl.innerText.trim().isNotEmpty) {
        author = authorEl.innerText.trim();
      }

      final manifest = <String, String>{};
      for (final item in opfDoc.findAllElements('item')) {
        final id = item.getAttribute('id');
        final href = item.getAttribute('href');
        if (id != null && href != null) {
          manifest[id] = p.posix.normalize(Uri.decodeFull('$opfDir$href'));
        }
      }

      for (final itemref in opfDoc.findAllElements('itemref')) {
        final idref = itemref.getAttribute('idref');
        final href = idref != null ? manifest[idref] : null;
        if (href != null) {
          spineHrefs.add(href);
        }
      }
    }

    final bookId = _uuid.v4();
    final docsDir = await getApplicationDocumentsDirectory();
    final assetsDir = Directory(p.join(docsDir.path, 'book_assets', bookId));
    if (!await assetsDir.exists()) {
      await assetsDir.create(recursive: true);
    }

    // 预提取 EPUB 内嵌图片到本地资源目录
    final extractedImages = <String, String>{};
    for (final entry in fileMap.entries) {
      final ext = p.posix.extension(entry.key).toLowerCase();
      if (ext == '.jpg' || ext == '.jpeg' || ext == '.png' || ext == '.webp' || ext == '.gif') {
        final safeName = entry.key.replaceAll('/', '_');
        final outFile = File(p.join(assetsDir.path, safeName));
        await outFile.writeAsBytes(entry.value.content as List<int>);
        extractedImages[entry.key] = outFile.path;
      }
    }

    final chapters = <ChapterRecord>[];
    for (final href in spineHrefs) {
      final entry = fileMap[href];
      if (entry == null) continue;
      final chapterDir = href.contains('/') ? href.substring(0, href.lastIndexOf('/') + 1) : '';
      final html = utf8.decode(entry.content as List<int>, allowMalformed: true);
      final extracted = _extractHtmlContent(html, chapterDir, extractedImages);
      if (extracted.body.trim().isEmpty) continue;
      chapters.add(ChapterRecord(
        id: _uuid.v4(),
        bookId: bookId,
        chapterIdx: chapters.length,
        title: extracted.title.isNotEmpty ? extracted.title : '第 ${chapters.length + 1} 章',
        content: extracted.body,
      ));
    }

    if (chapters.isEmpty) {
      chapters.add(ChapterRecord(
        id: _uuid.v4(),
        bookId: bookId,
        chapterIdx: 0,
        title: title,
        content: '未能从该 EPUB 文件中提取到正文段落。',
      ));
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    final book = Book(
      id: bookId,
      title: title,
      author: author,
      format: BookFormat.epub,
      filePath: filePath,
      totalChapters: chapters.length,
      lastReadAt: now,
      updatedAt: now,
    );
    return ParsedBookResult(book: book, chapters: chapters);
  }

  static ({String title, String body}) _extractHtmlContent(
    String html,
    String chapterDir,
    Map<String, String> extractedImages,
  ) {
    String title = '';
    final blocks = <String>[];

    String? resolveImg(String? src) {
      if (src == null || src.trim().isEmpty) return null;
      final normalized = p.posix.normalize(Uri.decodeFull('$chapterDir${src.trim()}'));
      return extractedImages[normalized];
    }

    try {
      final doc = XmlDocument.parse(html);
      final h1 = doc.findAllElements('h1').firstOrNull ??
          doc.findAllElements('h2').firstOrNull ??
          doc.findAllElements('title').firstOrNull;
      title = h1?.innerText.trim() ?? '';

      final bodyEl = doc.findAllElements('body').firstOrNull ?? doc.rootElement;
      void walk(XmlNode node) {
        if (node is XmlElement) {
          final tag = node.name.local.toLowerCase();
          if (tag == 'img' || tag == 'image') {
            final src = node.getAttribute('src') ??
                node.getAttribute('href') ??
                node.getAttribute('xlink:href');
            final localPath = resolveImg(src);
            if (localPath != null) {
              blocks.add('${ChapterRecord.imageMarkerPrefix}$localPath${ChapterRecord.imageMarkerSuffix}');
            }
            return;
          }
          if (tag == 'p' || tag == 'blockquote' || tag == 'li') {
            // 先检查段落内是否嵌套了插图
            for (final img in node.findAllElements('img')) {
              final localPath = resolveImg(img.getAttribute('src'));
              if (localPath != null) {
                blocks.add('${ChapterRecord.imageMarkerPrefix}$localPath${ChapterRecord.imageMarkerSuffix}');
              }
            }
            final text = node.innerText.replaceAll(RegExp(r'\s+'), ' ').trim();
            if (text.isNotEmpty) {
              blocks.add(text);
            }
            return;
          }
          for (final child in node.children) {
            walk(child);
          }
        }
      }

      walk(bodyEl);
      if (blocks.isEmpty) {
        final fallback = bodyEl.innerText.trim();
        if (fallback.isNotEmpty) {
          blocks.addAll(
            fallback.split('\n').map((e) => e.trim()).where((e) => e.isNotEmpty),
          );
        }
      }
    } catch (_) {
      final stripped = html
          .replaceAll(RegExp(r'<script[\s\S]*?</script>', caseSensitive: false), '')
          .replaceAll(RegExp(r'<style[\s\S]*?</style>', caseSensitive: false), '')
          .replaceAll(RegExp(r'</(p|div|h1|h2|h3|br)\s*>', caseSensitive: false), '\n')
          .replaceAll(RegExp(r'<[^>]+>'), '')
          .replaceAll('&nbsp;', ' ')
          .replaceAll('&amp;', '&')
          .replaceAll('&lt;', '<')
          .replaceAll('&gt;', '>');
      blocks.addAll(
        stripped.split('\n').map((e) => e.trim()).where((e) => e.isNotEmpty),
      );
    }
    return (title: title, body: blocks.join('\n'));
  }
}
