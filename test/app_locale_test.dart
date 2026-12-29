import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:novel_reader/core/i18n/app_locale.dart';
import 'package:novel_reader/main.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  @override
  Future<String?> getApplicationDocumentsPath() async {
    return Directory.systemTemp.createTempSync('novel_reader_i18n_test').path;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    PathProviderPlatform.instance = _FakePathProvider();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('AppLocaleNotifier persists mode and updates AppStrings', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    expect(container.read(appLocaleProvider), AppLanguageMode.zh);
    expect(container.read(appStringsProvider).t('书架', 'Library'), '书架');

    await container.read(appLocaleProvider.notifier).setMode(AppLanguageMode.en);
    expect(container.read(appLocaleProvider), AppLanguageMode.en);
    expect(container.read(appStringsProvider).t('书架', 'Library'), 'Library');

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('app_language_mode'), 'en');
  });

  testWidgets('Settings page switches language and exposes global controls',
      (WidgetTester tester) async {
    await tester.runAsync(() async {
      await tester.pumpWidget(const ProviderScope(child: NovelReaderApp()));
      await tester.pump(const Duration(milliseconds: 500));
    });

    expect(find.text('书架'), findsOneWidget);
    expect(find.byIcon(Icons.translate_rounded), findsNothing);
    expect(find.byIcon(Icons.downloading_rounded), findsNothing);

    await tester.tap(find.byIcon(Icons.settings_outlined));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(find.text('系统设置'), findsOneWidget);
    expect(find.text('导入字体'), findsOneWidget);

    await tester.tap(find.text('English'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(find.text('Settings'), findsOneWidget);
    expect(find.text('Import Font'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('Local Speech Models'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Local Speech Models'), findsOneWidget);

    await tester.pageBack();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(find.text('Library'), findsOneWidget);
    expect(find.text('书架'), findsNothing);
  });
}
