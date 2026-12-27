import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

enum AppThermalState {
  nominal,
  fair,
  serious,
  critical;

  static AppThermalState fromName(Object? raw) {
    switch (raw) {
      case 'fair':
        return AppThermalState.fair;
      case 'serious':
        return AppThermalState.serious;
      case 'critical':
        return AppThermalState.critical;
      case 'nominal':
      default:
        return AppThermalState.nominal;
    }
  }

  /// 达到 serious / critical 时收紧预取深度以降低持续发热与功耗
  bool get isHighThermalLoad =>
      this == AppThermalState.serious || this == AppThermalState.critical;
}

/// 监听 macOS / iOS `ProcessInfo.thermalState`（基于事件推送，零轮询唤醒）
class ThermalMonitor {
  static const EventChannel _eventChannel =
      EventChannel('com.novelreader/thermal_state');
  static const MethodChannel _queryChannel =
      MethodChannel('com.novelreader/thermal_state/query');

  static bool get _supported => Platform.isIOS || Platform.isMacOS;

  static Future<AppThermalState?> queryStateIfSupported() async {
    if (!_supported) return null;
    try {
      final raw = await _queryChannel.invokeMethod<String>('getThermalState');
      if (raw == null) return null;
      return AppThermalState.fromName(raw);
    } catch (_) {
      return null;
    }
  }

  static Future<AppThermalState> currentState() async =>
      await queryStateIfSupported() ?? AppThermalState.nominal;

  static Stream<AppThermalState> get changes {
    if (!_supported) return const Stream.empty();
    return _eventChannel
        .receiveBroadcastStream()
        .map(AppThermalState.fromName)
        .handleError((_) {});
  }
}
