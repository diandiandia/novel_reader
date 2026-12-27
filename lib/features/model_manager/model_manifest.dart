import 'dart:io';

enum ModelDownloadMirror { official, cnMirror }

class ModelFileSpec {
  final String fileName;
  final String officialUrl;
  final String cnMirrorUrl;
  final String? sha256;

  const ModelFileSpec({
    required this.fileName,
    required this.officialUrl,
    required this.cnMirrorUrl,
    this.sha256,
  });

  String urlFor(ModelDownloadMirror mirror) =>
      mirror == ModelDownloadMirror.cnMirror ? cnMirrorUrl : officialUrl;
}

class ModelPackageSpec {
  final String id;
  final String displayName;
  final String description;
  final String engineKind; // 'kokoro_v11' | 'qwen3_06b'
  final String version;
  final int approxSizeMb;
  final bool desktopOnly;
  final bool recommended;
  final bool available; // false = 开发中，暂不开放下载
  final List<ModelFileSpec> files;

  const ModelPackageSpec({
    required this.id,
    required this.displayName,
    required this.description,
    required this.engineKind,
    required this.version,
    required this.approxSizeMb,
    this.desktopOnly = false,
    this.recommended = false,
    this.available = true,
    required this.files,
  });

  bool get isSupportedOnCurrentPlatform {
    if (!desktopOnly) return true;
    return Platform.isWindows || Platform.isMacOS || Platform.isLinux;
  }
}

const List<ModelPackageSpec> kModelManifest = [
  ModelPackageSpec(
    id: 'kokoro-multi-lang-v1_1-fp32',
    displayName: 'Kokoro Multi-Lang v1.1（FP32）',
    description: '支持中英文 103 位男女说话人，全精度权重，底噪更低，Apple Silicon 实测快于实时 4 倍以上。',
    engineKind: 'kokoro_v11',
    version: '1.1-fp32',
    approxSizeMb: 348,
    recommended: true,
    files: [
      ModelFileSpec(
        fileName: 'kokoro-multi-lang-v1_1.tar.bz2',
        officialUrl:
            'https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/kokoro-multi-lang-v1_1.tar.bz2',
        cnMirrorUrl:
            'https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/kokoro-multi-lang-v1_1.tar.bz2',
      ),
    ],
  ),
  ModelPackageSpec(
    id: 'qwen3-tts-0.6b-customvoice',
    displayName: 'Qwen3-TTS 0.6B CustomVoice（桌面端高表现力）',
    description:
        '官方 9 种精品多语种音色（Vivian / Serena / Uncle_Fu / Dylan / Eric 等），桌面端纯 Rust Candle 推理（Apple Silicon 自动启用 Metal GPU 加速）。',
    engineKind: 'qwen3_06b',
    version: '0.6B-12Hz-Safetensors',
    approxSizeMb: 2494,
    desktopOnly: true,
    recommended: true,
    available: true,
    files: [
      ModelFileSpec(
        fileName: 'config.json',
        officialUrl:
            'https://huggingface.co/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/main/config.json',
        cnMirrorUrl:
            'https://modelscope.cn/models/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/master/config.json',
      ),
      ModelFileSpec(
        fileName: 'generation_config.json',
        officialUrl:
            'https://huggingface.co/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/main/generation_config.json',
        cnMirrorUrl:
            'https://modelscope.cn/models/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/master/generation_config.json',
      ),
      ModelFileSpec(
        fileName: 'preprocessor_config.json',
        officialUrl:
            'https://huggingface.co/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/main/preprocessor_config.json',
        cnMirrorUrl:
            'https://modelscope.cn/models/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/master/preprocessor_config.json',
      ),
      ModelFileSpec(
        fileName: 'tokenizer_config.json',
        officialUrl:
            'https://huggingface.co/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/main/tokenizer_config.json',
        cnMirrorUrl:
            'https://modelscope.cn/models/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/master/tokenizer_config.json',
      ),
      ModelFileSpec(
        fileName: 'vocab.json',
        officialUrl:
            'https://huggingface.co/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/main/vocab.json',
        cnMirrorUrl:
            'https://modelscope.cn/models/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/master/vocab.json',
      ),
      ModelFileSpec(
        fileName: 'merges.txt',
        officialUrl:
            'https://huggingface.co/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/main/merges.txt',
        cnMirrorUrl:
            'https://modelscope.cn/models/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/master/merges.txt',
      ),
      ModelFileSpec(
        fileName: 'model.safetensors',
        officialUrl:
            'https://huggingface.co/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/main/model.safetensors',
        cnMirrorUrl:
            'https://modelscope.cn/models/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/master/model.safetensors',
      ),
      ModelFileSpec(
        fileName: 'speech_tokenizer/config.json',
        officialUrl:
            'https://huggingface.co/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/main/speech_tokenizer/config.json',
        cnMirrorUrl:
            'https://modelscope.cn/models/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/master/speech_tokenizer/config.json',
      ),
      ModelFileSpec(
        fileName: 'speech_tokenizer/configuration.json',
        officialUrl:
            'https://huggingface.co/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/main/speech_tokenizer/configuration.json',
        cnMirrorUrl:
            'https://modelscope.cn/models/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/master/speech_tokenizer/configuration.json',
      ),
      ModelFileSpec(
        fileName: 'speech_tokenizer/preprocessor_config.json',
        officialUrl:
            'https://huggingface.co/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/main/speech_tokenizer/preprocessor_config.json',
        cnMirrorUrl:
            'https://modelscope.cn/models/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/master/speech_tokenizer/preprocessor_config.json',
      ),
      ModelFileSpec(
        fileName: 'speech_tokenizer/model.safetensors',
        officialUrl:
            'https://huggingface.co/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/main/speech_tokenizer/model.safetensors',
        cnMirrorUrl:
            'https://modelscope.cn/models/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice/resolve/master/speech_tokenizer/model.safetensors',
      ),
    ],
  ),
];