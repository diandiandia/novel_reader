import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:novel_reader/core/platform/thermal_monitor.dart';
import 'package:novel_reader/features/tts_player/tts_audio_cache.dart';

void main() {
  test('TtsAudioLruCache evicts least-recently-used entries when over byte cap', () {
    final cache = TtsAudioLruCache(maxBytes: 10);
    cache.put('a', Uint8List.fromList([1, 2, 3, 4]));
    cache.put('b', Uint8List.fromList([5, 6, 7, 8]));
    expect(cache.totalBytes, 8);

    // 访问 'a' 刷新其热度，接下来插入 'c' 应优先淘汰 'b'
    expect(cache.get('a'), isNotNull);
    cache.put('c', Uint8List.fromList([9, 10, 11, 12]));
    expect(cache.get('a'), isNotNull);
    expect(cache.get('b'), isNull);
    expect(cache.get('c'), isNotNull);
    expect(cache.totalBytes, 8);

    cache.clear();
    expect(cache.length, 0);
    expect(cache.totalBytes, 0);
  });

  test('AppThermalState maps names and flags high thermal load properly', () {
    expect(AppThermalState.fromName('nominal').isHighThermalLoad, isFalse);
    expect(AppThermalState.fromName('fair').isHighThermalLoad, isFalse);
    expect(AppThermalState.fromName('serious').isHighThermalLoad, isTrue);
    expect(AppThermalState.fromName('critical').isHighThermalLoad, isTrue);
    expect(AppThermalState.fromName('unknown'), AppThermalState.nominal);
  });

  test('MemoryWavAudioSource serves full and partial byte ranges', () async {
    final source = MemoryWavAudioSource(Uint8List.fromList([10, 20, 30, 40, 50]));
    final full = await source.request();
    expect(full.sourceLength, 5);
    expect(full.contentLength, 5);
    expect(full.contentType, 'audio/wav');
    expect(await full.stream.first, [10, 20, 30, 40, 50]);

    final part = await source.request(1, 4);
    expect(part.offset, 1);
    expect(part.contentLength, 3);
    expect(await part.stream.first, [20, 30, 40]);
  });
}
