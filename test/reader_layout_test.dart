import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_reader/core/database/app_database.dart';
import 'package:novel_reader/core/parser/demo_novel.dart';
import 'package:novel_reader/features/reader/reader_page.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _TmpPath extends PathProviderPlatform with MockPlatformInterfaceMixin {
  final String dir;
  _TmpPath(this.dir);
  @override
  Future<String?> getApplicationDocumentsPath() async => dir;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({
      'reader_dual_column': true,
      'reader_font_size': 18.0,
      'reader_line_height': 1.8,
      'reader_para_spacing': 14.0,
      'reader_indent': true,
      'reader_theme': 2,
    });
    final tmp = Directory.systemTemp.createTempSync('reader_layout_test');
    PathProviderPlatform.instance = _TmpPath(tmp.path);
  });

  testWidgets('ReaderPage renders without RenderFlex overflow or ListTile errors across viewports', (tester) async {
    final errors = <String>[];
    final prev = FlutterError.onError;
    FlutterError.onError = (details) => errors.add(details.exceptionAsString());

    final sample = createSampleNovel();
    await tester.runAsync(() async {
      await AppDatabase.instance.insertBookWithChapters(sample.book, sample.chapters);
    });

    try {
      for (final size in const [
        Size(1080, 712),
        Size(1080, 740),
        Size(900, 640),
        Size(840, 600),
        Size(1200, 800),
        Size(951, 669), // iPhone Duo 展开横屏
        Size(669, 951), // iPhone Duo 展开竖屏
        Size(466, 678), // iPhone Duo 折叠外屏
        Size(460, 560),
        Size(390, 844),
      ]) {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        await tester.runAsync(() async {
          await tester.pumpWidget(
            ProviderScope(
              child: MaterialApp(
                theme: ThemeData(useMaterial3: true),
                home: ReaderPage(book: sample.book),
              ),
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 120));
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(errors, isEmpty, reason: 'Unexpected Flutter errors at $size: $errors');
      }
    } finally {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      FlutterError.onError = prev;
    }
  });
}
