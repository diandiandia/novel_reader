import 'package:flutter/services.dart';

/// 阅读页屏幕常亮策略（默认 5 分钟无操作后自动恢复系统熄屏，兼顾沉浸阅读与省电防烧屏）
enum ScreenKeepAwakeMode {
  system,
  min3,
  min5,
  min10,
  always,
}

extension ScreenKeepAwakeModeExt on ScreenKeepAwakeMode {
  String get label {
    switch (this) {
      case ScreenKeepAwakeMode.system:
        return '跟随系统';
      case ScreenKeepAwakeMode.min3:
        return '3 分钟';
      case ScreenKeepAwakeMode.min5:
        return '5 分钟';
      case ScreenKeepAwakeMode.min10:
        return '10 分钟';
      case ScreenKeepAwakeMode.always:
        return '常亮';
    }
  }

  /// 返回无操作超时释放时长；`system` 表示不接管，`always` 返回 `null` 表示阅读期间一直保持常亮。
  Duration? get idleTimeout {
    switch (this) {
      case ScreenKeepAwakeMode.system:
        return Duration.zero;
      case ScreenKeepAwakeMode.min3:
        return const Duration(minutes: 3);
      case ScreenKeepAwakeMode.min5:
        return const Duration(minutes: 5);
      case ScreenKeepAwakeMode.min10:
        return const Duration(minutes: 10);
      case ScreenKeepAwakeMode.always:
        return null;
    }
  }
}

/// 轻量跨平台屏幕常亮控制桥接（Android `FLAG_KEEP_SCREEN_ON` / iOS `isIdleTimerDisabled` / macOS `IOPMAssertion`）。
class ScreenAwakeController {
  static const MethodChannel _channel =
      MethodChannel('com.novelreader/screen_awake');
  static bool _current = false;

  static bool get isKeepingAwake => _current;

  static Future<void> setKeepScreenOn(bool enabled) async {
    if (_current == enabled) return;
    _current = enabled;
    try {
      await _channel.invokeMethod<void>(
        'setKeepScreenOn',
        <String, Object>{'enabled': enabled},
      );
    } on MissingPluginException {
      // 单元测试或未注册原生插件的平台静默忽略
    } catch (_) {
      // 避免原生异常影响阅读主流程
    }
  }
}
