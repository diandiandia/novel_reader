import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:fast_gbk/fast_gbk.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_reader/core/models/book_models.dart';
import 'package:novel_reader/core/parser/book_parser.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _TempPathProvider extends PathProviderPlatform with MockPlatformInterfaceMixin {
  final String root;
  _TempPathProvider(this.root);

  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('novel_reader_parser_test');
    PathProviderPlatform.instance = _TempPathProvider(tempDir.path);
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('BookParser parses UTF-8 TXT and reads chapters via byte offsets', () async {
    final txtFile = File(p.join(tempDir.path, 'sample_utf8.txt'));
    await txtFile.writeAsString(
      '第一章 雨夜\n细雨落在青石板上。\n“你好。”\n\n第二章 旧书局\n门楣上的铜铃轻响。\n',
      encoding: utf8,
    );

    final parsed = await BookParser.parseFile(txtFile.path);
    expect(parsed.book.format, BookFormat.txt);
    expect(parsed.chapters.length, 2);
    expect(parsed.chapters[0].title, '第一章 雨夜');
    expect(parsed.chapters[0].content, isNull); // 零拷贝：正文存缓存文件

    final ch0Text = await parsed.chapters[0].loadText(parsed.book);
    final ch1Text = await parsed.chapters[1].loadText(parsed.book);
    expect(ch0Text, contains('细雨落在青石板上。'));
    expect(ch1Text, contains('门楣上的铜铃轻响。'));

    final nodes = parsed.chapters[0].parseParagraphs(ch0Text);
    expect(nodes.first.isHeading, isTrue);
    expect(nodes.first.text, '第一章 雨夜');
    expect(nodes.length, 3);
  });

  test('BookParser auto-detects GBK encoded TXT without garbled text', () async {
    final txtFile = File(p.join(tempDir.path, 'sample_gbk.txt'));
    const raw = '第一章 归来\n山风吹过竹林，远处传来钟声。\n';
    await txtFile.writeAsBytes(gbk.encode(raw));

    final parsed = await BookParser.parseFile(txtFile.path);
    expect(parsed.chapters.length, 1);
    final text = await parsed.chapters.first.loadText(parsed.book);
    expect(text, contains('山风吹过竹林'));
  });

  test('BookParser parses minimal EPUB with metadata and image marker', () async {
    final archive = Archive();
    void addText(String name, String content) {
      final bytes = utf8.encode(content);
      archive.addFile(ArchiveFile(name, bytes.length, bytes));
    }

    addText(
      'META-INF/container.xml',
      '''<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>''',
    );
    addText(
      'OEBPS/content.opf',
      '''<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>测试电子书</dc:title>
    <dc:creator>测试作者</dc:creator>
  </metadata>
  <manifest>
    <item id="ch1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
    <item id="img1" href="images/cover.png" media-type="image/png"/>
  </manifest>
  <spine><itemref idref="ch1"/></spine>
</package>''',
    );
    addText(
      'OEBPS/text/ch1.xhtml',
      '''<html><head><title>楔子</title></head><body>
        <h1>楔子</h1>
        <p>第一段正文。</p>
        <img src="../images/cover.png"/>
      </body></html>''',
    );
    final fakePng = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    archive.addFile(ArchiveFile('OEBPS/images/cover.png', fakePng.length, fakePng));

    final epubPath = p.join(tempDir.path, 'book.epub');
    await File(epubPath).writeAsBytes(ZipEncoder().encode(archive)!);

    final parsed = await BookParser.parseFile(epubPath);
    expect(parsed.book.format, BookFormat.epub);
    expect(parsed.book.title, '测试电子书');
    expect(parsed.book.author, '测试作者');
    expect(parsed.chapters.length, 1);

    final nodes = parsed.chapters.first.parseParagraphs(parsed.chapters.first.content!);
    expect(nodes.any((n) => n.isImage), isTrue);
    expect(nodes.any((n) => n.text.contains('第一段正文')), isTrue);
  });

  test('BookParser splits chapterless large TXT into <=24KB chunks', () async {
    final txtFile = File(p.join(tempDir.path, 'no_heading.txt'));
    final bigContent = List.filled(400, '这是一段没有任何章节标题的长篇网络小说测试正文，用于验证自动分节机制。').join('\n');
    await txtFile.writeAsString(bigContent, encoding: utf8);

    final parsed = await BookParser.parseFile(txtFile.path);
    expect(parsed.chapters.length, greaterThan(1));
    expect(parsed.chapters.first.title, '第 1 节');
  });
}
