import 'dart:io';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'core/i18n/app_locale.dart';
import 'core/platform/audio_handler.dart';
import 'core/theme/reader_fonts.dart';
import 'core/theme/reader_theme.dart';
import 'features/bookshelf/bookshelf_page.dart';
import 'features/tts_player/rust_tts_bridge.dart';
import 'features/tts_player/tts_audio_cache.dart';
import 'features/tts_player/tts_controller.dart';
import 'src/rust/frb_generated.dart';

Future<void> _initRustBridge() async {
  try {
    ExternalLibrary? extLib;
    if (Platform.isMacOS) {
      // 沙盒化 macOS .app 从自身 Contents/Frameworks/ 加载动态库
      final frameworksDir = p.normalize(
        p.join(p.dirname(Platform.resolvedExecutable), '..', 'Frameworks'),
      );
      final bundledDylib = p.join(frameworksDir, 'libnovel_reader_core.dylib');
      if (File(bundledDylib).existsSync()) {
        extLib = ExternalLibrary.open(bundledDylib);
      }
    } else if (Platform.isWindows) {
      // Windows 打包产物从可执行文件同目录加载 Rust 动态库
      final exeDir = p.dirname(Platform.resolvedExecutable);
      final bundledDll = p.join(exeDir, 'novel_reader_core.dll');
      if (File(bundledDll).existsSync()) {
        extLib = ExternalLibrary.open(bundledDll);
      }
    } else if (Platform.isIOS) {
      // iOS 使用静态链接（libnovel_reader_core.a）进 Runner 主可执行文件
      extLib = ExternalLibrary.process(iKnowHowToUseIt: true);
    }
    await NovelReaderRust.init(externalLibrary: extLib);
    RustTtsBridge.registerBackend(GeneratedRustTtsBackend());
  } catch (e) {
    // 无原生库（如单元测试、未构建环境或未交叉编译的模拟器）时保持静默预览模式
    debugPrint('[RustBridge] init failed, falling back to preview mode: $e');
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Windows/Linux 端 just_audio 使用 media_kit（libmpv）后端；Android/iOS/macOS 保持原生后端
  JustAudioMediaKit.ensureInitialized();

  // Windows 与 macOS 桌面端初始化 SQLite FFI
  if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }

  await _initRustBridge();
  final audioHandler = await initReaderAudioService();

  runApp(
    ProviderScope(
      overrides: [
        readerAudioHandlerProvider.overrideWithValue(audioHandler),
      ],
      child: const NovelReaderApp(),
    ),
  );
}

class NovelReaderApp extends ConsumerStatefulWidget {
  const NovelReaderApp({super.key});

  @override
  ConsumerState<NovelReaderApp> createState() => _NovelReaderAppState();
}

class _NovelReaderAppState extends ConsumerState<NovelReaderApp>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 预加载用户已导入的自定义阅读字体并同步刷新排版度量
    ref.read(customFontProvider.notifier).ensureLoaded().then((_) {
      if (!mounted) return;
      final customState = ref.read(customFontProvider);
      final currentFontId = ref.read(readerSettingsProvider).fontId;
      if (currentFontId.startsWith('custom_') &&
          !customState.fonts.any((f) => f.id == currentFontId)) {
        ref.read(readerSettingsProvider.notifier).setFontId(ReaderFonts.systemFontId);
      } else if (customState.fonts.isNotEmpty) {
        ref.read(readerSettingsProvider.notifier).bumpFontRevision();
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didHaveMemoryPressure() {
    // 始终立即释放 12MB 音频 LRU 缓存以响应系统内存告警；
    // 若当前正在后台/前台持续朗读，绝不能卸载 Rust 引擎（否则下一句必报 AnyhowException 并中断听书）！
    TtsAudioLruCache.shared.clear();
    final isPlaying = ref.read(ttsControllerProvider).isPlaying;
    if (!isPlaying) {
      RustTtsBridge.unload();
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(readerSettingsProvider);
    final s = ref.watch(appStringsProvider);
    final palette = settings.theme.palette;

    return MaterialApp(
      title: s.appTitle,
      locale: s.isEn ? const Locale('en') : const Locale('zh', 'CN'),
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: palette.brightness,
        scaffoldBackgroundColor: palette.background,
        colorScheme: ColorScheme.fromSeed(
          seedColor: palette.accent,
          brightness: palette.brightness,
          surface: palette.surface,
        ),
        appBarTheme: AppBarTheme(
          backgroundColor: palette.background,
          foregroundColor: palette.primaryText,
          elevation: 0,
          scrolledUnderElevation: 0,
        ),
        bottomSheetTheme: BottomSheetThemeData(
          backgroundColor: palette.surface,
          modalBackgroundColor: palette.surface,
          surfaceTintColor: Colors.transparent,
        ),
        dialogTheme: DialogThemeData(
          backgroundColor: palette.surface,
          surfaceTintColor: Colors.transparent,
        ),
        popupMenuTheme: PopupMenuThemeData(
          color: palette.surface,
          surfaceTintColor: Colors.transparent,
        ),
        snackBarTheme: SnackBarThemeData(
          backgroundColor: palette.surface,
          contentTextStyle: TextStyle(
            color: palette.primaryText,
            fontSize: 13.5,
          ),
          actionTextColor: palette.accent,
          disabledActionTextColor: palette.secondaryText,
          elevation: 6,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: palette.divider),
          ),
        ),
      ),
      home: const BookshelfPage(),
    );
  }
}