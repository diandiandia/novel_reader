import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../core/database/app_database.dart';
import 'model_manifest.dart';

enum ModelInstallStatus {
  notInstalled,
  downloading,
  extracting,
  installed,
  error
}

class ModelItemState {
  final ModelPackageSpec spec;
  final ModelInstallStatus status;
  final double progress; // 0.0 ~ 1.0
  final String? localDir;
  final String? errorMessage;

  const ModelItemState({
    required this.spec,
    this.status = ModelInstallStatus.notInstalled,
    this.progress = 0.0,
    this.localDir,
    this.errorMessage,
  });

  ModelItemState copyWith({
    ModelInstallStatus? status,
    double? progress,
    String? localDir,
    String? errorMessage,
    bool clearError = false,
  }) {
    return ModelItemState(
      spec: spec,
      status: status ?? this.status,
      progress: progress ?? this.progress,
      localDir: localDir ?? this.localDir,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    );
  }
}

final modelMirrorProvider =
    StateProvider<ModelDownloadMirror>((ref) => ModelDownloadMirror.cnMirror);

/// 每个引擎当前选中的已安装模型 ID（例如 kokoro_v11 -> kokoro-multi-lang-v1_1-fp32）
final activeModelIdsProvider = StateProvider<Map<String, String>>((ref) => const {});

class ModelManagerNotifier extends StateNotifier<Map<String, ModelItemState>> {
  final Ref _ref;
  Future<void>? _initFuture;

  ModelManagerNotifier(this._ref)
      : super({
          for (final spec
              in kModelManifest.where((m) => m.isSupportedOnCurrentPlatform))
            spec.id: ModelItemState(spec: spec),
        }) {
    _initFuture = refreshInstalled();
  }

  /// 确保本地已安装模型列表已完成初次异步加载（避免冷启动直接点「朗读」时误判为未下载）
  Future<void> ensureInitialized() {
    return _initFuture ??= refreshInstalled();
  }

  final Map<String, http.Client> _activeClients = {};
  final Set<String> _cancelledIds = {};
  static const int _maxFileRetries = 3;
  static const int _maxRedirects = 8;
  static String _prefKeyForEngine(String engineKind) => 'active_model_$engineKind';

  /// 显式跟随 301/302/303/307/308 重定向并保留 Range 头，避免大文件跨 CDN 跳转丢失断点
  Future<http.StreamedResponse> _sendWithRedirects(
    http.Client client,
    Uri initialUrl, {
    int existingBytes = 0,
  }) async {
    var currentUrl = initialUrl;
    for (int hop = 0; hop < _maxRedirects; hop++) {
      final request = http.Request('GET', currentUrl)
        ..followRedirects = false
        ..headers['User-Agent'] = 'novel-reader-app/1.0';
      if (existingBytes > 0) {
        request.headers['Range'] = 'bytes=$existingBytes-';
      }
      final response = await client.send(request);
      final code = response.statusCode;
      if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) {
        final location = response.headers['location'];
        if (location == null || location.isEmpty) {
          throw HttpException('HTTP $code 重定向缺少 Location 头');
        }
        await response.stream.drain<void>();
        currentUrl = currentUrl.resolve(location);
        continue;
      }
      return response;
    }
    throw const HttpException('重定向次数过多，请切换镜像源后重试');
  }

  static bool isValidInstalledDir(String engineKind, String dirPath) {
    final dir = Directory(dirPath);
    if (!dir.existsSync()) return false;
    if (engineKind == 'kokoro_v11') {
      final hasModel = File(p.join(dirPath, 'model.onnx')).existsSync();
      final hasVoices = File(p.join(dirPath, 'voices.bin')).existsSync();
      final hasTokens = File(p.join(dirPath, 'tokens.txt')).existsSync();
      final hasEspeak = Directory(p.join(dirPath, 'espeak-ng-data')).existsSync();
      return hasModel && hasVoices && hasTokens && hasEspeak;
    }
    final hasTokenizer = File(p.join(dirPath, 'tokenizer.json')).existsSync() ||
        (File(p.join(dirPath, 'vocab.json')).existsSync() &&
            File(p.join(dirPath, 'merges.txt')).existsSync());
    return File(p.join(dirPath, 'config.json')).existsSync() &&
        File(p.join(dirPath, 'model.safetensors')).existsSync() &&
        File(p.join(dirPath, 'speech_tokenizer', 'model.safetensors')).existsSync() &&
        hasTokenizer;
  }

  Future<void> refreshInstalled() async {
    final rows = await AppDatabase.instance.listInstalledModels();
    final updated = Map<String, ModelItemState>.from(state);
    for (final row in rows) {
      final id = row['model_id'] as String;
      final dir = row['local_dir'] as String;
      final engineKind = row['engine_kind'] as String? ?? 'kokoro_v11';
      if (updated.containsKey(id) && isValidInstalledDir(engineKind, dir)) {
        updated[id] = updated[id]!.copyWith(
          status: ModelInstallStatus.installed,
          progress: 1.0,
          localDir: dir,
        );
      }
    }

    // 兜底扫描 Documents/models/<modelId>：即使数据库记录缺失，也能识别磁盘上已完整下载的模型
    try {
      final docsDir = await getApplicationDocumentsDirectory();
      for (final entry in updated.entries.toList()) {
        if (entry.value.status == ModelInstallStatus.installed) continue;
        final spec = entry.value.spec;
        final diskDir = p.join(docsDir.path, 'models', spec.id);
        if (isValidInstalledDir(spec.engineKind, diskDir)) {
          updated[entry.key] = entry.value.copyWith(
            status: ModelInstallStatus.installed,
            progress: 1.0,
            localDir: diskDir,
          );
          await AppDatabase.instance.upsertModelPackage(
            modelId: spec.id,
            version: spec.version,
            engineKind: spec.engineKind,
            localDir: diskDir,
            sizeBytes: spec.approxSizeMb * 1024 * 1024,
            status: 'installed',
          );
        }
      }
    } catch (_) {
      // 单元测试或无文档目录环境忽略兜底扫描
    }
    if (!mounted) return;
    state = updated;

    // 恢复用户上次为各引擎选中的模型版本
    final prefs = await SharedPreferences.getInstance();
    final selected = <String, String>{};
    for (final item in updated.values) {
      final engineKind = item.spec.engineKind;
      if (selected.containsKey(engineKind)) continue;
      final savedId = prefs.getString(_prefKeyForEngine(engineKind));
      if (savedId != null &&
          updated[savedId]?.status == ModelInstallStatus.installed) {
        selected[engineKind] = savedId;
      }
    }
    if (!mounted) return;
    _ref.read(activeModelIdsProvider.notifier).state = selected;
  }

  Future<void> setActiveModel(String modelId) async {
    final item = state[modelId];
    if (item == null || item.status != ModelInstallStatus.installed) return;
    final engineKind = item.spec.engineKind;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefKeyForEngine(engineKind), modelId);
    _ref.read(activeModelIdsProvider.notifier).state = {
      ..._ref.read(activeModelIdsProvider),
      engineKind: modelId,
    };
  }

  String? getActiveModelIdForEngine(String engineKind) {
    final preferredId = _ref.read(activeModelIdsProvider)[engineKind];
    if (preferredId != null) {
      final preferred = state[preferredId];
      if (preferred != null &&
          preferred.status == ModelInstallStatus.installed &&
          preferred.localDir != null) {
        return preferredId;
      }
    }
    for (final item in state.values) {
      if (item.spec.engineKind == engineKind &&
          item.status == ModelInstallStatus.installed &&
          item.localDir != null) {
        return item.spec.id;
      }
    }
    return null;
  }

  String? getInstalledDirForEngine(String engineKind) {
    final activeId = getActiveModelIdForEngine(engineKind);
    return activeId != null ? state[activeId]?.localDir : null;
  }

  String? getInstalledKokoroDir() => getInstalledDirForEngine('kokoro_v11');

  /// 支持 HTTP Range 断点续传下载、可选 SHA-256 校验与 tar.bz2 自动解压
  Future<void> downloadModel(String modelId) async {
    final current = state[modelId];
    if (current == null ||
        current.status == ModelInstallStatus.downloading ||
        !current.spec.available) {
      return;
    }

    _update(
        modelId,
        current.copyWith(
            status: ModelInstallStatus.downloading,
            progress: 0.0,
            clearError: true));

    final docsDir = await getApplicationDocumentsDirectory();
    final targetDir = Directory(p.join(docsDir.path, 'models', modelId));
    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }
    if (Platform.isIOS) {
      try {
        await const MethodChannel('com.novelreader/storage').invokeMethod<bool>(
          'excludeFromBackup',
          {'path': p.join(docsDir.path, 'models')},
        );
      } catch (_) {
        // 测试或无原生通道环境静默忽略
      }
    }

    final client = http.Client();
    _cancelledIds.remove(modelId);
    _activeClients[modelId] = client;

    try {
      int totalInstalledBytes = 0;
      for (int i = 0; i < current.spec.files.length; i++) {
        if (_cancelledIds.contains(modelId)) return;
        final fSpec = current.spec.files[i];
        final partFile = File(p.join(targetDir.path, '${fSpec.fileName}.part'));
        final finalFile = File(p.join(targetDir.path, fSpec.fileName));
        if (!await partFile.parent.exists()) {
          await partFile.parent.create(recursive: true);
        }
        // 支持断点续传与跳过已完整下载的小配置文件
        if (await finalFile.exists() &&
            await finalFile.length() > 0 &&
            !fSpec.fileName.endsWith('.tar.bz2')) {
          totalInstalledBytes += await finalFile.length();
          _update(
            modelId,
            state[modelId]!.copyWith(
              progress: ((i + 1) / current.spec.files.length).clamp(0.0, 1.0),
            ),
          );
          continue;
        }

        final mirror = _ref.read(modelMirrorProvider);
        final url = Uri.parse(fSpec.urlFor(mirror));
        Object? lastError;
        bool fileDone = false;

        for (int attempt = 1; attempt <= _maxFileRetries; attempt++) {
          if (_cancelledIds.contains(modelId)) return;
          try {
            final existingBytes =
                await partFile.exists() ? await partFile.length() : 0;
            var response = await _sendWithRedirects(
              client,
              url,
              existingBytes: existingBytes,
            );
            // 若本地 .part 偏移超出远端文件长度（HTTP 416），自动丢弃残片并重新下载
            if (response.statusCode == 416 && existingBytes > 0) {
              await response.stream.drain<void>();
              if (await partFile.exists()) {
                await partFile.delete();
              }
              response = await _sendWithRedirects(client, url);
            }
            if (response.statusCode != 200 && response.statusCode != 206) {
              final statusCode = response.statusCode;
              await response.stream.drain<void>();
              throw HttpException('HTTP $statusCode: 无法下载 ${fSpec.fileName}');
            }

            final isResumed = response.statusCode == 206;
            final contentLength = response.contentLength ?? 0;
            final totalBytes =
                isResumed ? existingBytes + contentLength : contentLength;
            int received = isResumed ? existingBytes : 0;

            final sink = partFile.openWrite(
                mode: isResumed ? FileMode.append : FileMode.write);
            try {
              await for (final chunk in response.stream) {
                if (_cancelledIds.contains(modelId)) return;
                sink.add(chunk);
                received += chunk.length;
                if (totalBytes > 0) {
                  final fileProgress = (received / totalBytes).clamp(0.0, 1.0);
                  final overall =
                      (i + fileProgress) / current.spec.files.length;
                  _update(modelId, state[modelId]!.copyWith(progress: overall));
                }
              }
            } finally {
              await sink.flush();
              await sink.close();
            }

            if (totalBytes > 0 && received < totalBytes) {
              throw HttpException(
                '连接提前断开（${fSpec.fileName}: $received/$totalBytes 字节）',
              );
            }
            fileDone = true;
            break;
          } on SocketException catch (e) {
            lastError = e;
          } on HandshakeException catch (e) {
            lastError = e;
          } on HttpException catch (e) {
            lastError = e;
          } on http.ClientException catch (e) {
            lastError = e;
          } on TimeoutException catch (e) {
            lastError = e;
          }

          if (_cancelledIds.contains(modelId)) return;
          if (attempt < _maxFileRetries) {
            await Future<void>.delayed(Duration(seconds: attempt));
          }
        }

        if (!fileDone) {
          throw lastError ?? HttpException('无法下载 ${fSpec.fileName}');
        }

        if (fSpec.sha256 != null && fSpec.sha256!.isNotEmpty) {
          final digest = await sha256.bind(partFile.openRead()).first;
          if (digest.toString().toLowerCase() != fSpec.sha256!.toLowerCase()) {
            await partFile.delete();
            throw const FormatException('SHA-256 校验失败，已清理损坏文件');
          }
        }

        await partFile.rename(finalFile.path);
        totalInstalledBytes += await finalFile.length();

        if (finalFile.path.endsWith('.tar.bz2')) {
          _update(modelId,
              state[modelId]!.copyWith(status: ModelInstallStatus.extracting));
          final archivePath = finalFile.path;
          final destPath = targetDir.path;
          // 解压约 348MB 权重包耗时较长，移至独立 Isolate 避免阻塞 UI 主线程
          await Isolate.run(() => _extractTarBz2(archivePath, destPath));
          await finalFile.delete();
        }
      }

      await AppDatabase.instance.upsertModelPackage(
        modelId: modelId,
        version: current.spec.version,
        engineKind: current.spec.engineKind,
        localDir: targetDir.path,
        sizeBytes: totalInstalledBytes,
        status: 'installed',
      );

      _update(
        modelId,
        state[modelId]!.copyWith(
          status: ModelInstallStatus.installed,
          progress: 1.0,
          localDir: targetDir.path,
        ),
      );
    } catch (e) {
      if (_cancelledIds.contains(modelId)) return;
      _update(
        modelId,
        state[modelId]!.copyWith(
          status: ModelInstallStatus.error,
          errorMessage: e.toString(),
        ),
      );
    } finally {
      _cancelledIds.remove(modelId);
      client.close();
      if (identical(_activeClients[modelId], client)) {
        _activeClients.remove(modelId);
      }
    }
  }

  void cancelDownload(String modelId) {
    _cancelledIds.add(modelId);
    _activeClients[modelId]?.close();
    _activeClients.remove(modelId);
    final cur = state[modelId];
    if (cur != null) {
      _update(
        modelId,
        cur.copyWith(
          status: ModelInstallStatus.notInstalled,
          clearError: true,
        ),
      );
    }
  }

  Future<void> deleteModel(String modelId) async {
    final cur = state[modelId];
    if (cur == null) return;
    final docsDir = await getApplicationDocumentsDirectory();
    final defaultDir = Directory(p.join(docsDir.path, 'models', modelId));
    final dirToDelete = cur.localDir != null ? Directory(cur.localDir!) : defaultDir;
    if (await dirToDelete.exists()) {
      await dirToDelete.delete(recursive: true);
    }
    await AppDatabase.instance.deleteModelPackage(modelId);
    _update(
      modelId,
      ModelItemState(spec: cur.spec, status: ModelInstallStatus.notInstalled),
    );
  }

  void _update(String id, ModelItemState next) {
    state = {...state, id: next};
  }
}

void _extractTarBz2(String archivePath, String targetDirPath) {
  final bz2Bytes = File(archivePath).readAsBytesSync();
  final tarBytes = BZip2Decoder().decodeBytes(bz2Bytes);
  final archive = TarDecoder().decodeBytes(tarBytes);

  // sherpa-onnx 发布包均带单一顶层目录，剥离后让模型文件直接落在 localDir，
  // 否则 Rust 引擎在 localDir 下找不到 model.onnx / voices.bin 等文件
  String topDir = '';
  for (final entry in archive) {
    if (entry.isFile) {
      final slash = entry.name.indexOf('/');
      if (slash > 0) {
        topDir = entry.name.substring(0, slash);
      }
      break;
    }
  }

  for (final entry in archive) {
    var relName = entry.name;
    if (topDir.isNotEmpty && relName.startsWith('$topDir/')) {
      relName = relName.substring(topDir.length + 1);
    }
    if (relName.isEmpty) {
      continue;
    }
    // 防止压缩包路径穿越攻击
    final normalized = p.posix.normalize(relName);
    if (normalized.startsWith('..') || p.isAbsolute(normalized)) {
      continue;
    }
    final outPath = p.join(targetDirPath, normalized);
    if (entry.isFile) {
      final outFile = File(outPath);
      outFile.parent.createSync(recursive: true);
      outFile.writeAsBytesSync(entry.content as List<int>);
    }
  }
}

final modelManagerProvider =
    StateNotifierProvider<ModelManagerNotifier, Map<String, ModelItemState>>(
  (ref) => ModelManagerNotifier(ref),
);