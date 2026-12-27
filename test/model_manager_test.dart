import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:novel_reader/features/model_manager/model_manager_service.dart';
import 'package:novel_reader/features/model_manager/model_manifest.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('novel_reader_model_test');
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('isValidInstalledDir accepts complete Kokoro directory and rejects incomplete', () {
    expect(ModelManagerNotifier.isValidInstalledDir('kokoro_v11', tempDir.path), isFalse);

    File(p.join(tempDir.path, 'model.onnx')).writeAsBytesSync([0]);
    File(p.join(tempDir.path, 'voices.bin')).writeAsBytesSync([0]);
    File(p.join(tempDir.path, 'tokens.txt')).writeAsBytesSync([0]);
    // 缺少 espeak-ng-data 仍应判定为不完整
    expect(ModelManagerNotifier.isValidInstalledDir('kokoro_v11', tempDir.path), isFalse);

    Directory(p.join(tempDir.path, 'espeak-ng-data')).createSync();
    expect(ModelManagerNotifier.isValidInstalledDir('kokoro_v11', tempDir.path), isTrue);
  });

  test('isValidInstalledDir validates Qwen3 required safetensors files', () {
    expect(ModelManagerNotifier.isValidInstalledDir('qwen3_06b', tempDir.path), isFalse);
    File(p.join(tempDir.path, 'config.json')).writeAsBytesSync([0]);
    File(p.join(tempDir.path, 'model.safetensors')).writeAsBytesSync([0]);
    expect(ModelManagerNotifier.isValidInstalledDir('qwen3_06b', tempDir.path), isFalse);

    Directory(p.join(tempDir.path, 'speech_tokenizer')).createSync();
    File(p.join(tempDir.path, 'speech_tokenizer', 'model.safetensors')).writeAsBytesSync([0]);
    File(p.join(tempDir.path, 'vocab.json')).writeAsBytesSync([0]);
    File(p.join(tempDir.path, 'merges.txt')).writeAsBytesSync([0]);
    expect(ModelManagerNotifier.isValidInstalledDir('qwen3_06b', tempDir.path), isTrue);
  });

  test('Qwen3 CN mirror uses ModelScope and official source uses HuggingFace', () {
    final qwen = kModelManifest.firstWhere((m) => m.id == 'qwen3-tts-0.6b-customvoice');
    expect(qwen.files.length, 11);
    for (final f in qwen.files) {
      expect(f.cnMirrorUrl, startsWith('https://modelscope.cn/models/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/master/'));
      expect(f.officialUrl, startsWith('https://huggingface.co/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/main/'));
    }
  });
}
