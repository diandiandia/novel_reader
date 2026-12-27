// just_audio 0.9.x 将 StreamAudioSource/StreamAudioResponse 标注为 experimental，此处用于零落盘内存 WAV 播放
// ignore_for_file: experimental_member_use
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

/// 轻量内存 LRU WAV 缓存（默认上限 12 MB）：
/// - 试听同一音色 / 回到上一句直接命中内存，零重复推理、零 CPU/GPU 唤醒
/// - 收到系统内存压力告警时调用 `clear()` 立即释放
class TtsAudioLruCache {
  final int maxBytes;
  final LinkedHashMap<String, Uint8List> _entries = LinkedHashMap();
  int _totalBytes = 0;

  TtsAudioLruCache({this.maxBytes = 12 * 1024 * 1024});

  static final TtsAudioLruCache shared = TtsAudioLruCache();

  int get totalBytes => _totalBytes;
  int get length => _entries.length;

  static String buildKey({
    required String engineKey,
    required String voiceId,
    required double speed,
    required bool enableDenoise,
    required String text,
  }) {
    return '$engineKey|$voiceId|${speed.toStringAsFixed(2)}|${enableDenoise ? 1 : 0}|$text';
  }

  /// 从 24kHz/16-bit/mono 标准 WAV 字节头解析精确音频时长（毫秒）；头部异常时回退按 48B/ms 估算
  static int estimateWavDurationMs(Uint8List bytes) {
    if (bytes.length < 44) return 0;
    final bd = ByteData.sublistView(bytes, 0, 44);
    final isRiff = bd.getUint8(0) == 0x52 && // R
        bd.getUint8(1) == 0x49 && // I
        bd.getUint8(2) == 0x46 && // F
        bd.getUint8(3) == 0x46; // F
    if (isRiff) {
      final byteRate = bd.getUint32(28, Endian.little);
      final dataSize = bytes.length - 44;
      if (byteRate > 0) {
        return ((dataSize * 1000) / byteRate).round();
      }
    }
    return ((bytes.length - 44) / 48).round().clamp(0, 600000);
  }

  Uint8List? get(String key) {
    final value = _entries.remove(key);
    if (value == null) return null;
    // 移到链表尾部表示最近使用
    _entries[key] = value;
    return value;
  }

  void put(String key, Uint8List bytes) {
    if (bytes.isEmpty || bytes.length > maxBytes) return;
    final previous = _entries.remove(key);
    if (previous != null) {
      _totalBytes -= previous.length;
    }
    _entries[key] = bytes;
    _totalBytes += bytes.length;
    while (_totalBytes > maxBytes && _entries.isNotEmpty) {
      final oldestKey = _entries.keys.first;
      final removed = _entries.remove(oldestKey);
      if (removed != null) {
        _totalBytes -= removed.length;
      }
    }
  }

  void clear() {
    _entries.clear();
    _totalBytes = 0;
  }
}

/// 内存 WAV 音频源：配合 `just_audio` 直接流式喂给 AVPlayer，
/// 避免每句写盘/删临时 WAV 引发的磁盘 IO 与音频管线抖动。
class MemoryWavAudioSource extends StreamAudioSource {
  final Uint8List bytes;

  MemoryWavAudioSource(this.bytes, {super.tag});

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    final len = bytes.length;
    final safeStart = (start ?? 0).clamp(0, len);
    final safeEnd = (end ?? len).clamp(safeStart, len);
    return StreamAudioResponse(
      sourceLength: len,
      contentLength: safeEnd - safeStart,
      offset: safeStart,
      stream: Stream.value(bytes.sublist(safeStart, safeEnd)),
      contentType: 'audio/wav',
    );
  }
}
