import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:novel_reader/features/tts_player/kokoro_voices.dart';
import 'package:novel_reader/features/tts_player/qwen3_voices.dart';
import 'package:novel_reader/features/tts_player/rust_tts_bridge.dart';
import 'package:novel_reader/features/tts_player/tts_controller.dart';

class _FakeBackend implements NativeTtsBackend {
  String? lastEngine;
  String? lastDir;
  bool unloaded = false;
  int unloadCalls = 0;

  @override
  Future<bool> switchActiveEngine({required String engineKind, required String modelDir}) async {
    lastEngine = engineKind;
    lastDir = modelDir;
    unloaded = false;
    return true;
  }

  @override
  Future<void> unloadEngine() async {
    unloaded = true;
    unloadCalls++;
  }

  @override
  Future<Uint8List?> synthesizeSentence({
    required String text,
    required String voiceId,
    required int speakerSid,
    required double speed,
    required bool enableDenoise,
  }) async {
    return Uint8List.fromList([1, 2, 3, 4]);
  }
}

void main() {
  test('TtsEngineTypeExt maps keys and labels consistently', () {
    expect(TtsEngineType.kokoroV11.engineKey, 'kokoro_v11');
    expect(TtsEngineType.qwen3CustomVoice.engineKey, 'qwen3_06b');
    expect(TtsEngineType.kokoroV11.shortLabel, 'Kokoro 1.1');
    expect(TtsEngineType.qwen3CustomVoice.shortLabel, 'Qwen3 0.6B');
  });

  test('RustTtsBridge switches, synthesizes, and unloads cleanly', () async {
    final fake = _FakeBackend();
    RustTtsBridge.registerBackend(fake);
    expect(RustTtsBridge.isPreviewMode, isFalse);

    final ok = await RustTtsBridge.switchEngine(
      engineKind: 'kokoro_v11',
      modelDir: '/tmp/kokoro',
    );
    expect(ok, isTrue);
    expect(RustTtsBridge.isLoaded, isTrue);
    expect(RustTtsBridge.activeEngineKind, 'kokoro_v11');
    expect(fake.lastDir, '/tmp/kokoro');

    // 热切换引擎不额外调用 unloadEngine，直接交由 Rust 原子切换
    final switched = await RustTtsBridge.switchEngine(
      engineKind: 'qwen3_06b',
      modelDir: '/tmp/qwen3',
    );
    expect(switched, isTrue);
    expect(RustTtsBridge.activeEngineKind, 'qwen3_06b');
    expect(fake.unloadCalls, 0);

    final wav = await RustTtsBridge.synthesizeWav(
      text: '你好',
      voiceId: 'zm_009',
      speakerSid: 58,
      speed: 1.0,
    );
    expect(wav, isNotNull);
    expect(wav!.length, 4);

    await RustTtsBridge.unload();
    expect(fake.unloaded, isTrue);
    expect(RustTtsBridge.isLoaded, isFalse);
    expect(
      await RustTtsBridge.synthesizeWav(
        text: '你好',
        voiceId: 'zm_009',
        speakerSid: 58,
        speed: 1.0,
      ),
      isNull,
    );
  });

  test('kKokoroVoices provides 10 zh M/F, 3 native en F, and 5 en-recommended M/F', () {
    final zhMales = kKokoroVoices
        .where((v) => v.voiceId.startsWith('zm_') && v.gender == 'male')
        .toList();
    final zhFemales = kKokoroVoices
        .where((v) => v.voiceId.startsWith('zf_') && v.gender == 'female')
        .toList();
    final nativeEnFemales = kKokoroVoices
        .where((v) => v.language == 'en' && v.gender == 'female')
        .toList();
    final enRecMales = kKokoroVoices
        .where((v) => v.englishRecommended && v.gender == 'male')
        .toList();
    final enRecFemales = kKokoroVoices
        .where((v) => v.englishRecommended && v.gender == 'female')
        .toList();
    expect(zhMales.length, 45);
    expect(zhFemales.length, 55);
    expect(kKokoroVoices.where((v) => v.recommended && v.voiceId.startsWith('zm_')).length, 9);
    expect(kKokoroVoices.where((v) => v.recommended && v.voiceId.startsWith('zf_')).length, 9);
    expect(nativeEnFemales.length, 3);
    expect(enRecMales.length, 5);
    expect(enRecFemales.length, 5);
    expect(kKokoroVoices.map((v) => v.voiceId).toSet().length, kKokoroVoices.length);
    expect(kKokoroVoices.map((v) => v.sid).toSet().length, kKokoroVoices.length);
    // Qwen3 保持官方 9 音色不变
    expect(kQwen3CustomVoices.length, 9);
  });
}
