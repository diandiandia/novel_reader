import 'dart:ui';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 应用界面语言模式
enum AppLanguageMode {
  zh,
  en,
  system,
}

extension AppLanguageModeExt on AppLanguageMode {
  String get prefValue {
    switch (this) {
      case AppLanguageMode.zh:
        return 'zh';
      case AppLanguageMode.en:
        return 'en';
      case AppLanguageMode.system:
        return 'system';
    }
  }

  static AppLanguageMode fromPref(String? raw) {
    switch (raw) {
      case 'en':
        return AppLanguageMode.en;
      case 'system':
        return AppLanguageMode.system;
      case 'zh':
      default:
        return AppLanguageMode.zh;
    }
  }

  bool get isEnglish {
    switch (this) {
      case AppLanguageMode.en:
        return true;
      case AppLanguageMode.zh:
        return false;
      case AppLanguageMode.system:
        return PlatformDispatcher.instance.locale.languageCode.toLowerCase() == 'en';
    }
  }

  String labelFor(AppStrings s) {
    switch (this) {
      case AppLanguageMode.zh:
        return '简体中文';
      case AppLanguageMode.en:
        return 'English';
      case AppLanguageMode.system:
        return s.t('跟随系统', 'System');
    }
  }
}

/// 轻量零依赖中英文文案封装：无外部 intl 依赖，支持运行时即时切换
class AppStrings {
  final bool isEn;

  const AppStrings({required this.isEn});

  static const AppStrings zh = AppStrings(isEn: false);
  static const AppStrings en = AppStrings(isEn: true);

  String t(String zhText, String enText) => isEn ? enText : zhText;

  String get appTitle => t('静阅 · Novel Reader', 'Novel Reader');
}

class AppLocaleNotifier extends StateNotifier<AppLanguageMode> {
  static const _prefKey = 'app_language_mode';

  AppLocaleNotifier() : super(AppLanguageMode.zh) {
    _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_prefKey);
      if (saved != null && mounted) {
        final next = AppLanguageModeExt.fromPref(saved);
        if (next != state) {
          state = next;
        }
      }
    } catch (_) {
      // 测试或无 prefs 环境下保持默认中文
    }
  }

  Future<void> setMode(AppLanguageMode mode) async {
    if (state == mode) return;
    state = mode;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefKey, mode.prefValue);
    } catch (_) {
      // 忽略持久化异常
    }
  }
}

final appLocaleProvider =
    StateNotifierProvider<AppLocaleNotifier, AppLanguageMode>(
  (ref) => AppLocaleNotifier(),
);

final appStringsProvider = Provider<AppStrings>((ref) {
  final mode = ref.watch(appLocaleProvider);
  return AppStrings(isEn: mode.isEnglish);
});

/// 弹出统一的界面语言选择菜单（书架与阅读器共用）
Future<void> showLanguagePickerDialog(
  BuildContext context,
  WidgetRef ref,
) async {
  final current = ref.read(appLocaleProvider);
  final s = ref.read(appStringsProvider);
  final chosen = await showDialog<AppLanguageMode>(
    context: context,
    builder: (dCtx) => SimpleDialog(
      title: Text(s.t('界面语言 / Language', 'Language')),
      children: [
        for (final mode in AppLanguageMode.values)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dCtx, mode),
            child: Row(
              children: [
                Icon(
                  mode == current
                      ? Icons.radio_button_checked_rounded
                      : Icons.radio_button_unchecked_rounded,
                  size: 20,
                  color: mode == current
                      ? Theme.of(dCtx).colorScheme.primary
                      : Theme.of(dCtx).colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: 12),
                Text(mode.labelFor(s)),
              ],
            ),
          ),
      ],
    ),
  );
  if (chosen != null) {
    await ref.read(appLocaleProvider.notifier).setMode(chosen);
  }
}
