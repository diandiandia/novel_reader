import 'dart:typed_data';

import '../../src/rust/frb_generated.dart';
import '../../src/rust/tts/engine.dart';

/// Rust FFI 后端抽象：生成 `lib/src/rust/` 绑定后，通过 `RustTtsBridge.registerBackend(...)` 注入真实实现
abstract class NativeTtsBackend {
  Future<bool> switchActiveEngine({required String engineKind, required String modelDir});
  Future<void> unloadEngine();
  Future<Uint8List?> synthesizeSentence({
    required String text,
    required String voiceId,
    required int speakerSid,
    required double speed,
    required bool enableDenoise,
  });
}

class _PreviewNoopBackend implements NativeTtsBackend {
  @override
  Future<bool> switchActiveEngine({required String engineKind, required String modelDir}) async => true;

  @override
  Future<void> unloadEngine() async {}

  @override
  Future<Uint8List?> synthesizeSentence({
    required String text,
    required String voiceId,
    required int speakerSid,
    required double speed,
    required bool enableDenoise,
  }) async =>
      null;
}

/// 真实 Rust 后端：将 Flutter Rust Bridge 生成的 API 适配到 [NativeTtsBackend] 接口
class GeneratedRustTtsBackend implements NativeTtsBackend {
  // ignore: invalid_use_of_internal_member
  NovelReaderRustApi get _api => NovelReaderRust.instance.api;

  static TtsEngineKind _toEngineKind(String engineKind) {
    switch (engineKind) {
      case 'qwen3_06b':
        return TtsEngineKind.qwen3Tts06BCustom;
      case 'kokoro_v11':
      default:
        return TtsEngineKind.kokoroV11;
    }
  }

  @override
  Future<bool> switchActiveEngine({
    required String engineKind,
    required String modelDir,
  }) async {
    return _api.crateApiSwitchActiveEngine(
      kind: _toEngineKind(engineKind),
      modelDir: modelDir,
    );
  }

  @override
  Future<void> unloadEngine() async {
    await _api.crateApiUnloadTtsEngine();
  }

  @override
  Future<Uint8List?> synthesizeSentence({
    required String text,
    required String voiceId,
    required int speakerSid,
    required double speed,
    required bool enableDenoise,
  }) async {
    final audio = await _api.crateApiSynthesizeSentence(
      text: text,
      voiceId: voiceId,
      speakerSid: speakerSid,
      speed: speed,
      enableDenoise: enableDenoise,
    );
    return audio.wavBytes;
  }
}

class RustTtsBridge {
  static NativeTtsBackend _backend = _PreviewNoopBackend();
  static bool _initialized = false;
  static String? _loadedDir;
  static String? _activeEngineKind;

  static bool get isLoaded => _initialized;
  static bool get isPreviewMode => _backend is _PreviewNoopBackend;
  static String? get loadedDir => _loadedDir;
  static String? get activeEngineKind => _activeEngineKind;

  static void registerBackend(NativeTtsBackend backend) {
    _backend = backend;
  }

  static Future<bool> switchEngine({
    required String engineKind,
    required String modelDir,
  }) async {
    // 已加载相同引擎与模型目录时直接复用，避免每次重开朗读白等 ~1.3s 模型重载
    if (_initialized && _activeEngineKind == engineKind && _loadedDir == modelDir) {
      return true;
    }
    // Rust 侧 switch_active_engine 内部会先原子释放旧权重，不再重复发送 unload FFI 请求
    _initialized = false;
    _activeEngineKind = null;
    _loadedDir = null;
    final ok = await _backend.switchActiveEngine(engineKind: engineKind, modelDir: modelDir);
    if (ok) {
      _activeEngineKind = engineKind;
      _loadedDir = modelDir;
      _initialized = true;
    }
    return ok;
  }

  static Future<void> unload() async {
    // 先同步置空状态，阻止并发 synthesizeWav() 穿透到已被 Rust 清空的 ACTIVE_ENGINE 触发 AnyhowException
    _initialized = false;
    _loadedDir = null;
    _activeEngineKind = null;
    await _backend.unloadEngine();
  }

  static Future<void> cancelSynthesis() async {
    if (!_initialized || _backend is _PreviewNoopBackend) return;
    try {
      await _backend.synthesizeSentence(
        text: '__NOVEL_READER_CANCEL__',
        voiceId: '',
        speakerSid: 0,
        speed: 1.0,
        enableDenoise: false,
      );
    } catch (_) {
      // 忽略取消指令异常
    }
  }

  static Future<Uint8List?> synthesizeWav({
    required String text,
    required String voiceId,
    required int speakerSid,
    required double speed,
    bool enableDenoise = true,
  }) async {
    if (!_initialized) return null;
    return _backend.synthesizeSentence(
      text: text,
      voiceId: voiceId,
      speakerSid: speakerSid,
      speed: speed,
      enableDenoise: enableDenoise,
    );
  }
}