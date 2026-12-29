import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_reader/core/models/book_models.dart';
import 'package:novel_reader/core/theme/reader_fonts.dart';
import 'package:novel_reader/core/theme/reader_theme.dart';
import 'package:novel_reader/features/reader/pagination/pagination_engine.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  final String docsDir;
  _FakePathProvider(this.docsDir);

  @override
  Future<String?> getApplicationDocumentsPath() async => docsDir;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmpDir;

  setUp(() async {
    tmpDir = Directory.systemTemp.createTempSync('reader_fonts_test');
    PathProviderPlatform.instance = _FakePathProvider(tmpDir.path);
    SharedPreferences.setMockInitialValues({});
    // Stub flutter/system FontLoader channel so FontLoader.load() succeeds in headless tests
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'FontLoader.load') return null;
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    if (tmpDir.existsSync()) {
      tmpDir.deleteSync(recursive: true);
    }
  });

  test('ReaderFonts exposes expected builtin reading presets and resolves families', () {
    final ids = ReaderFonts.builtinFonts.map((f) => f.id).toList();
    expect(ids, containsAll(['system', 'song', 'kaiti', 'fangsong', 'yahei', 'georgia']));

    final sys = ReaderFonts.resolve('system');
    expect(sys.family, isNull);
    expect(sys.fallback, isNull);

    final song = ReaderFonts.resolve('song');
    expect(song.family, isNotNull);
    expect(song.fallback, isNotEmpty);

    final custom = ReaderFonts.resolve('custom_12345');
    expect(custom.family, 'custom_12345');
    expect(custom.fallback, isNotEmpty);
  });

  test('ReaderSettingsNotifier persists and restores fontId', () async {
    final notifier = ReaderSettingsNotifier();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    notifier.setFontId('kaiti');
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('reader_font_id'), 'kaiti');

    final restored = ReaderSettingsNotifier();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(restored.state.fontId, 'kaiti');
  });

  test('CustomFontNotifier imports valid font file, rejects invalid file, and deletes cleanly', () async {
    final notifier = CustomFontNotifier();
    await notifier.ensureLoaded();

    // Reject unsupported extension
    final badFile = File('${tmpDir.path}/notes.txt')..writeAsStringSync('not a font');
    final badRes = await notifier.importFontFile(badFile);
    expect(badRes, isNull);
    expect(notifier.state.error, isNotNull);

    // Import valid .ttf bytes (minimal header bytes)
    final ttfFile = File('${tmpDir.path}/LXGWWenKai-Regular.ttf')
      ..writeAsBytesSync(Uint8List.fromList([0x00, 0x01, 0x00, 0x00, 1, 2, 3, 4]));
    final imported = await notifier.importFontFile(ttfFile);
    expect(imported, isNotNull);
    expect(imported!.id, startsWith('custom_'));
    expect(imported.label, 'LXGWWenKai-Regular');
    expect(imported.isCustom, isTrue);
    expect(File(imported.filePath!).existsSync(), isTrue);
    expect(notifier.state.fonts.length, 1);

    // Delete imported font removes file & metadata
    await notifier.removeCustomFont(imported.id);
    expect(notifier.state.fonts, isEmpty);
    expect(File(imported.filePath!).existsSync(), isFalse);
  });

  test('PaginationEngine paginates cleanly with builtin and custom fontId', () {
    const paras = [
      ParagraphNode(paragraphIdx: 0, text: '第一章 细雨', isHeading: true),
      ParagraphNode(paragraphIdx: 1, text: '青石板街上的雨水顺着屋檐滴落，旧书局的灯还亮着。'),
    ];
    for (final fid in ['system', 'song', 'kaiti', 'custom_demo']) {
      final pages = PaginationEngine.paginate(
        paragraphs: paras,
        columnSize: const Size(360, 560),
        settings: ReaderSettings(fontId: fid),
        textColor: const Color(0xFF1C1C1E),
      );
      expect(pages, isNotEmpty);
    }
  });
}
