import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../platform/screen_awake.dart';
import 'reader_fonts.dart';

enum ReaderThemeMode { day, sepia, sage, night }

enum PageTransitionStyle { none, fade, slide }

extension PageTransitionStyleExt on PageTransitionStyle {
  String get label {
    switch (this) {
      case PageTransitionStyle.none:
        return '无动画';
      case PageTransitionStyle.fade:
        return '柔光淡入';
      case PageTransitionStyle.slide:
        return '滑动翻页';
    }
  }
}

class ReaderPalette {
  final String label;
  final Brightness brightness;
  final Color background;
  final Color surface;
  final Color primaryText;
  final Color secondaryText;
  final Color divider;
  final Color accent;
  final Color ttsHighlight;

  const ReaderPalette({
    required this.label,
    required this.brightness,
    required this.background,
    required this.surface,
    required this.primaryText,
    required this.secondaryText,
    required this.divider,
    required this.accent,
    required this.ttsHighlight,
  });
}

extension ReaderThemeModeExt on ReaderThemeMode {
  ReaderPalette get palette {
    switch (this) {
      case ReaderThemeMode.day:
        return const ReaderPalette(
          label: '纯白',
          brightness: Brightness.light,
          background: Color(0xFFFFFFFF),
          surface: Color(0xFFF6F6F8),
          primaryText: Color(0xFF1C1C1E),
          secondaryText: Color(0xFF6E6E73),
          divider: Color(0xFFE5E5EA),
          accent: Color(0xFF2B6CB0),
          ttsHighlight: Color(0xFFE8F0FE),
        );
      case ReaderThemeMode.sepia:
        return const ReaderPalette(
          label: '暖宣纸',
          brightness: Brightness.light,
          background: Color(0xFFF5EFE6),
          surface: Color(0xFFEDE4D6),
          primaryText: Color(0xFF2C241B),
          secondaryText: Color(0xFF7A6F62),
          divider: Color(0xFFDCD0BE),
          accent: Color(0xFF8C5A2B),
          ttsHighlight: Color(0xFFEADCC8),
        );
      case ReaderThemeMode.sage:
        return const ReaderPalette(
          label: '雾灰绿',
          brightness: Brightness.light,
          background: Color(0xFFEBF1EC),
          surface: Color(0xFFE0E9E2),
          primaryText: Color(0xFF1F2922),
          secondaryText: Color(0xFF5C6B60),
          divider: Color(0xFFC9D6CC),
          accent: Color(0xFF2F6F4E),
          ttsHighlight: Color(0xFFD5E3D8),
        );
      case ReaderThemeMode.night:
        return const ReaderPalette(
          label: '深邃墨黑',
          brightness: Brightness.dark,
          background: Color(0xFF121214),
          surface: Color(0xFF1C1C20),
          primaryText: Color(0xFFD1D1D6),
          secondaryText: Color(0xFF8E8E93),
          divider: Color(0xFF2C2C30),
          accent: Color(0xFF6BA3E8),
          ttsHighlight: Color(0xFF273244),
        );
    }
  }
}

class ReaderSettings {
  final ReaderThemeMode theme;
  final ReaderThemeMode lastLightTheme;
  final double fontSize;
  final double lineHeight;
  final double paragraphSpacing;
  final bool firstLineIndent;
  final bool dualColumnOnWide;
  final PageTransitionStyle pageTransition;
  final ScreenKeepAwakeMode keepAwakeMode;
  final String fontId;
  final int fontRevision;

  const ReaderSettings({
    this.theme = ReaderThemeMode.sepia,
    this.lastLightTheme = ReaderThemeMode.sepia,
    this.fontSize = 18.0,
    this.lineHeight = 1.8,
    this.paragraphSpacing = 14.0,
    this.firstLineIndent = true,
    this.dualColumnOnWide = true,
    this.pageTransition = PageTransitionStyle.fade,
    this.keepAwakeMode = ScreenKeepAwakeMode.min5,
    this.fontId = ReaderFonts.systemFontId,
    this.fontRevision = 0,
  });

  ReaderSettings copyWith({
    ReaderThemeMode? theme,
    ReaderThemeMode? lastLightTheme,
    double? fontSize,
    double? lineHeight,
    double? paragraphSpacing,
    bool? firstLineIndent,
    bool? dualColumnOnWide,
    PageTransitionStyle? pageTransition,
    ScreenKeepAwakeMode? keepAwakeMode,
    String? fontId,
    int? fontRevision,
  }) {
    return ReaderSettings(
      theme: theme ?? this.theme,
      lastLightTheme: lastLightTheme ?? this.lastLightTheme,
      fontSize: fontSize ?? this.fontSize,
      lineHeight: lineHeight ?? this.lineHeight,
      paragraphSpacing: paragraphSpacing ?? this.paragraphSpacing,
      firstLineIndent: firstLineIndent ?? this.firstLineIndent,
      dualColumnOnWide: dualColumnOnWide ?? this.dualColumnOnWide,
      pageTransition: pageTransition ?? this.pageTransition,
      keepAwakeMode: keepAwakeMode ?? this.keepAwakeMode,
      fontId: fontId ?? this.fontId,
      fontRevision: fontRevision ?? this.fontRevision,
    );
  }
}

class ReaderSettingsNotifier extends StateNotifier<ReaderSettings> {
  ReaderSettingsNotifier() : super(const ReaderSettings()) {
    _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      final themeIdx = prefs.getInt('reader_theme') ?? ReaderThemeMode.sepia.index;
      final loadedTheme =
          ReaderThemeMode.values[themeIdx.clamp(0, ReaderThemeMode.values.length - 1)];
      final lastLightIdx =
          prefs.getInt('reader_last_light_theme') ?? ReaderThemeMode.sepia.index;
      var loadedLastLight = ReaderThemeMode
          .values[lastLightIdx.clamp(0, ReaderThemeMode.values.length - 1)];
      if (loadedLastLight == ReaderThemeMode.night) {
        loadedLastLight = ReaderThemeMode.sepia;
      }
      final transitionIdx =
          prefs.getInt('reader_page_transition') ?? PageTransitionStyle.fade.index;
      final loadedTransition = PageTransitionStyle
          .values[transitionIdx.clamp(0, PageTransitionStyle.values.length - 1)];
      final keepAwakeIdx =
          prefs.getInt('reader_keep_awake_mode') ?? ScreenKeepAwakeMode.min5.index;
      final loadedKeepAwake = ScreenKeepAwakeMode
          .values[keepAwakeIdx.clamp(0, ScreenKeepAwakeMode.values.length - 1)];

      state = ReaderSettings(
        theme: loadedTheme,
        lastLightTheme:
            loadedTheme != ReaderThemeMode.night ? loadedTheme : loadedLastLight,
        fontSize: prefs.getDouble('reader_font_size') ?? 18.0,
        lineHeight: prefs.getDouble('reader_line_height') ?? 1.8,
        paragraphSpacing: prefs.getDouble('reader_para_spacing') ?? 14.0,
        firstLineIndent: prefs.getBool('reader_indent') ?? true,
        dualColumnOnWide: prefs.getBool('reader_dual_column') ?? true,
        pageTransition: loadedTransition,
        keepAwakeMode: loadedKeepAwake,
        fontId: prefs.getString('reader_font_id') ?? ReaderFonts.systemFontId,
      );
    } catch (_) {
      // 无 SharedPreferences 插件的测试环境保持默认设置
    }
  }

  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('reader_theme', state.theme.index);
      await prefs.setInt('reader_last_light_theme', state.lastLightTheme.index);
      await prefs.setDouble('reader_font_size', state.fontSize);
      await prefs.setDouble('reader_line_height', state.lineHeight);
      await prefs.setDouble('reader_para_spacing', state.paragraphSpacing);
      await prefs.setBool('reader_indent', state.firstLineIndent);
      await prefs.setBool('reader_dual_column', state.dualColumnOnWide);
      await prefs.setInt('reader_page_transition', state.pageTransition.index);
      await prefs.setInt('reader_keep_awake_mode', state.keepAwakeMode.index);
      await prefs.setString('reader_font_id', state.fontId);
    } catch (_) {
      // 忽略无 prefs 插件环境的持久化异常
    }
  }

  void setTheme(ReaderThemeMode mode) {
    state = state.copyWith(
      theme: mode,
      lastLightTheme: mode != ReaderThemeMode.night ? mode : state.lastLightTheme,
    );
    _save();
  }

  void toggleNightMode() {
    if (state.theme == ReaderThemeMode.night) {
      setTheme(state.lastLightTheme);
    } else {
      setTheme(ReaderThemeMode.night);
    }
  }

  void setFontSize(double size) {
    state = state.copyWith(fontSize: size.clamp(14.0, 30.0));
    _save();
  }

  void setLineHeight(double height) {
    state = state.copyWith(lineHeight: height.clamp(1.4, 2.2));
    _save();
  }

  void setFirstLineIndent(bool indent) {
    state = state.copyWith(firstLineIndent: indent);
    _save();
  }

  void setDualColumnOnWide(bool enabled) {
    state = state.copyWith(dualColumnOnWide: enabled);
    _save();
  }

  void setPageTransition(PageTransitionStyle style) {
    state = state.copyWith(pageTransition: style);
    _save();
  }

  void setKeepAwakeMode(ScreenKeepAwakeMode mode) {
    state = state.copyWith(keepAwakeMode: mode);
    _save();
  }

  void setFontId(String fontId) {
    state = state.copyWith(fontId: fontId);
    _save();
  }

  void bumpFontRevision() {
    state = state.copyWith(fontRevision: state.fontRevision + 1);
  }
}

final readerSettingsProvider =
    StateNotifierProvider<ReaderSettingsNotifier, ReaderSettings>(
  (ref) => ReaderSettingsNotifier(),
);
