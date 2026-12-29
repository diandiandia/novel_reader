import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../core/database/app_database.dart';
import '../../core/i18n/app_locale.dart';
import '../../core/platform/interaction_mode.dart';
import '../../core/theme/reader_theme.dart';
import 'kokoro_voices.dart';
import 'qwen3_voices.dart';
import 'rust_tts_bridge.dart';
import 'tts_audio_cache.dart';
import 'tts_controller.dart';

/// 本书角色-音色映射与音频降噪配置面板：
/// - 仅展示「旁白」与用户亲自创建/保存的角色，不再把正则误抓词强行塞入列表
/// - 支持新增角色（自定义名称、别名、男/女声筛选与音色选择）、编辑、删除及一键清空
/// - 本章疑似识别到的候选词折叠在底部供用户按需点 `+` 添加
Future<void> showRoleVoiceSheet({
  required BuildContext context,
  required String bookId,
  required TtsEngineType activeEngine,
  required bool enableDenoise,
  required List<String> detectedRoles,
  required ReaderPalette palette,
  required VoidCallback onToggleDenoise,
  required VoidCallback onUpdated,
  VoidCallback? onPronunciationsUpdated,
  String? installedModelDir,
  String? kokoroModelDir,
  String? qwen3ModelDir,
  Future<bool> Function(TtsEngineType engine)? onSwitchEngine,
  VoidCallback? onOpenModelManager,
  AppStrings strings = AppStrings.zh,
}) async {
  final s = strings;
  const uuid = Uuid();
  const favPrefsKey = 'favorite_kokoro_voices';
  Set<String> favoriteVoiceIds = {};
  try {
    final prefs = await SharedPreferences.getInstance();
    favoriteVoiceIds = (prefs.getStringList(favPrefsKey) ?? const []).toSet();
  } catch (_) {
    // 测试环境或无 prefs 插件时跳过收藏读取
  }
  Future<void> saveFavorites() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(favPrefsKey, favoriteVoiceIds.toList());
    } catch (_) {}
  }

  TtsEngineType currentEngine = activeEngine;
  String? currentModelDir = installedModelDir ??
      (currentEngine == TtsEngineType.qwen3CustomVoice
          ? qwen3ModelDir
          : kokoroModelDir);

  List<KokoroVoiceOption> voicePoolFor(TtsEngineType e) =>
      e == TtsEngineType.qwen3CustomVoice ? kQwen3CustomVoices : kKokoroVoices;

  Future<Map<String, BookRoleMapping>> loadRoleMapFor(TtsEngineType e) async {
    final pool = voicePoolFor(e);
    final key = e.engineKey;
    final existing = await AppDatabase.instance.listBookRoles(bookId);
    final result = <String, BookRoleMapping>{
      for (final r in existing.where((item) => item.engineKind == key))
        r.roleName: r,
    };
    if (!result.containsKey('旁白')) {
      result['旁白'] = BookRoleMapping(
        id: uuid.v4(),
        bookId: bookId,
        roleName: '旁白',
        roleType: 'narrator',
        engineKind: key,
        voiceId: pool.first.voiceId,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      );
    }
    return result;
  }

  Future<int> countOtherEngineCustomRoles(TtsEngineType e) async {
    final otherKey = e == TtsEngineType.qwen3CustomVoice
        ? 'kokoro_v11'
        : 'qwen3_06b';
    final existing = await AppDatabase.instance.listBookRoles(bookId);
    return existing
        .where((item) =>
            item.engineKind == otherKey && item.roleType != 'narrator')
        .length;
  }

  String otherEngineLabelFor(TtsEngineType e) =>
      e == TtsEngineType.qwen3CustomVoice ? 'Kokoro 1.1' : 'Qwen3 0.6B';

  var map = await loadRoleMapFor(currentEngine);
  var otherEngineCustomCount = await countOtherEngineCustomRoles(currentEngine);
  var pronunciations = await AppDatabase.instance.listBookPronunciations(bookId);
  List<String> sortedRoleNames() {
    final names = map.keys.toList();
    names.sort((a, b) {
      if (a == '旁白') return -1;
      if (b == '旁白') return 1;
      return a.compareTo(b);
    });
    return names;
  }

  var allRoles = sortedRoleNames();
  bool localDenoise = enableDenoise;
  String? previewingKey;
  String? previewError;
  String? pickingRoleName;
  bool managingPronunciations = false;
  String voiceFilter = 'recommended'; // 'recommended' | 'all' | 'favorite' | 'female' | 'male' | 'en' | 'en_rec'
  String voiceSearch = '';
  final previewPlayer = AudioPlayer();
  File? lastPreviewFile;
  Set<String>? bundledPreviewAssets;
  final supportsDesktopEngines =
      Platform.isMacOS || Platform.isWindows || Platform.isLinux;

  Future<bool> hasBundledPreview(String assetPath) async {
    if (bundledPreviewAssets == null) {
      try {
        final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
        bundledPreviewAssets = manifest.listAssets().toSet();
      } catch (_) {
        bundledPreviewAssets = const <String>{};
      }
    }
    return bundledPreviewAssets!.contains(assetPath);
  }

  Future<String?> playPreviewAndWait(int? expectedDurMs) async {
    final completer = Completer<String?>();
    bool seenActive = false;
    Duration lastPos = Duration.zero;
    final durMs = expectedDurMs != null && expectedDurMs > 0
        ? expectedDurMs
        : (previewPlayer.duration?.inMilliseconds ?? 0);
    final minWallMs =
        durMs > 400 ? (durMs * 0.90).round().clamp(0, 60000) : 0;
    final minPosMs = durMs > 400 ? (durMs * 0.88).round() : 0;
    final playStartedAt = DateTime.now();
    Timer? drainTimer;
    Timer? safetyTimer;

    void finish(String? err) {
      drainTimer?.cancel();
      safetyTimer?.cancel();
      if (!completer.isCompleted) {
        completer.complete(err);
      }
    }

    final posSub = previewPlayer.positionStream.listen((pos) {
      if (pos > lastPos) lastPos = pos;
    });
    final errSub = previewPlayer.playbackEventStream.listen(
      (_) {},
      onError: (Object err) {
        finish(s.t(
          '试听播放失败：$err',
          'Preview playback failed: $err',
        ));
      },
    );
    final stateSub = previewPlayer.playerStateStream.listen((ps) {
      if (ps.processingState == ProcessingState.ready ||
          ps.processingState == ProcessingState.buffering ||
          ps.processingState == ProcessingState.loading) {
        seenActive = true;
      } else if (ps.processingState == ProcessingState.completed &&
          (seenActive || lastPos > Duration.zero)) {
        final elapsedMs =
            DateTime.now().difference(playStartedAt).inMilliseconds;
        final playedEnough = durMs <= 400 ||
            lastPos.inMilliseconds >= minPosMs ||
            elapsedMs >= minWallMs;
        if (playedEnough) {
          if (Platform.isWindows) {
            drainTimer ??= Timer(
              const Duration(milliseconds: 180),
              () => finish(null),
            );
          } else {
            finish(null);
          }
        }
      } else if (ps.processingState == ProcessingState.idle && seenActive) {
        finish(null);
      }
    });

    final timeoutMs = (durMs > 0 ? durMs + 3000 : 12000).clamp(3000, 30000);
    safetyTimer = Timer(Duration(milliseconds: timeoutMs), () => finish(null));

    unawaited(
      Future<void>(() async {
        try {
          await previewPlayer.play();
        } catch (e) {
          finish(s.t('试听播放失败：$e', 'Preview playback failed: $e'));
        }
      }),
    );

    try {
      return await completer.future;
    } finally {
      drainTimer?.cancel();
      safetyTimer.cancel();
      await posSub.cancel();
      await errSub.cancel();
      await stateSub.cancel();
    }
  }

  Future<String?> playPreviewAssetOrSynth(
    String roleName,
    KokoroVoiceOption voice,
  ) async {
    final baseAsset =
        'assets/voice_previews/${currentEngine.engineKey}_${voice.voiceId}';
    // 先查 AssetManifest（优先 .m4a，其次 .wav），避免对无预置资源的音色盲目调用 setAsset
    // 导致 Windows media_kit 触发异步 error -> idle 从而吞掉随后的实时合成试听
    String? matchedAsset;
    for (final candidate in ['$baseAsset.m4a', '$baseAsset.wav']) {
      if (await hasBundledPreview(candidate)) {
        matchedAsset = candidate;
        break;
      }
    }
    if (matchedAsset != null) {
      try {
        await previewPlayer.stop();
        final dur = await previewPlayer.setAsset(
          matchedAsset,
          initialPosition: Duration.zero,
        );
        return await playPreviewAndWait(dur?.inMilliseconds);
      } catch (_) {
        // 预置资源加载异常时回退本地 Rust 实时合成
      }
    }

    if (RustTtsBridge.isPreviewMode) {
      return s.t(
        '当前处于静默预览模式（原生推理库未加载），暂无法试听。',
        'Native TTS library is not loaded; preview is unavailable.',
      );
    }
    if (RustTtsBridge.activeEngineKind != currentEngine.engineKey ||
        !RustTtsBridge.isLoaded) {
      if (currentModelDir == null) {
        return s.t(
          '尚未下载 ${currentEngine.displayName} 模型，请先前往模型中心下载。',
          '${currentEngine.displayName} is not downloaded yet. Please download it in Local Speech Models.',
        );
      }
      await RustTtsBridge.switchEngine(
        engineKind: currentEngine.engineKey,
        modelDir: currentModelDir!,
      );
    }

    final cleanName = roleName.trim().isEmpty ? '角色' : roleName.trim();
    final sampleText = cleanName == '旁白'
        ? '细雨落在青石板街上，远处的钟楼敲响了第九下。'
        : '你好，我是$cleanName，这是当前的试听音色。';
    final cacheKey = TtsAudioLruCache.buildKey(
      engineKey: currentEngine.engineKey,
      voiceId: voice.voiceId,
      speed: 1.0,
      enableDenoise: localDenoise,
      text: sampleText,
    );
    var wavBytes = TtsAudioLruCache.shared.get(cacheKey);
    if (wavBytes == null) {
      wavBytes = await RustTtsBridge.synthesizeWav(
        text: sampleText,
        voiceId: voice.voiceId,
        speakerSid: voice.sid,
        speed: 1.0,
        enableDenoise: localDenoise,
      );
      if (wavBytes != null && wavBytes.isNotEmpty) {
        TtsAudioLruCache.shared.put(cacheKey, wavBytes);
      }
    }
    if (wavBytes == null || wavBytes.isEmpty) {
      return s.t(
        '试听音频生成为空，请检查模型文件是否完整。',
        'Preview audio was empty. Check that model files are complete.',
      );
    }

    await previewPlayer.stop();
    final wavDurMs = TtsAudioLruCache.estimateWavDurationMs(wavBytes);
    final preferMem =
        Platform.isIOS || Platform.isAndroid || (Platform.isMacOS && kDebugMode);
    bool loadedInMemory = false;
    Duration? loadedDur;
    if (preferMem) {
      try {
        loadedDur = await previewPlayer.setAudioSource(
          MemoryWavAudioSource(wavBytes, tag: 'preview_${voice.voiceId}'),
          initialPosition: Duration.zero,
        );
        loadedInMemory = true;
      } catch (_) {
        // 回退临时文件播放
      }
    }
    if (!loadedInMemory) {
      final tmpDir = await getTemporaryDirectory();
      final previewFile = File(
        p.join(tmpDir.path,
            'tts_voice_preview_${DateTime.now().microsecondsSinceEpoch}.wav'),
      );
      await previewFile.writeAsBytes(wavBytes, flush: Platform.isWindows);
      if (lastPreviewFile != null && await lastPreviewFile!.exists()) {
        try {
          await lastPreviewFile!.delete();
        } catch (_) {}
      }
      lastPreviewFile = previewFile;
      loadedDur = await previewPlayer.setFilePath(
        previewFile.path,
        initialPosition: Duration.zero,
      );
    }
    final expectedDurMs = (loadedDur != null && loadedDur.inMilliseconds > wavDurMs)
        ? loadedDur.inMilliseconds
        : wavDurMs;
    return await playPreviewAndWait(expectedDurMs);
  }

  Future<void> previewVoice(
    String key,
    String roleName,
    KokoroVoiceOption voice,
    void Function(void Function()) setPanelState,
  ) async {
    if (previewingKey == key) {
      await previewPlayer.stop();
      setPanelState(() => previewingKey = null);
      return;
    }

    setPanelState(() {
      previewingKey = key;
      previewError = null;
    });

    try {
      final err = await playPreviewAssetOrSynth(roleName, voice);
      if (err != null && previewingKey == key) {
        setPanelState(() => previewError = err);
      }
    } catch (e) {
      setPanelState(() => previewError = s.t('试听失败：$e', 'Preview failed: $e'));
    } finally {
      if (previewingKey == key) {
        setPanelState(() => previewingKey = null);
      }
    }
  }

  Future<void> openRoleEditorDialog(
    BuildContext ctx,
    void Function(void Function()) setPanelState, {
    BookRoleMapping? existing,
    String? initialName,
  }) async {
    final pool = voicePoolFor(currentEngine);
    final result = await showDialog<
        ({String name, List<String> aliases, String voiceId})>(
      context: ctx,
      builder: (_) => _RoleEditorDialog(
        pool: pool,
        favoriteIds: favoriteVoiceIds,
        existing: existing,
        initialName: initialName,
        accentColor: palette.accent,
        s: s,
        onStopPreview: () async {
          await previewPlayer.stop();
          if (previewingKey != null) {
            previewingKey = null;
          }
        },
        onPreviewVoice: (roleName, voice) =>
            playPreviewAssetOrSynth(roleName, voice),
      ),
    );
    await previewPlayer.stop();
    if (result == null) return;
    final oldName = existing?.roleName;
    if (oldName != null && oldName != result.name) {
      await AppDatabase.instance.deleteBookRole(existing!.id);
      map.remove(oldName);
    }
    final isNarrator = existing?.roleType == 'narrator' || result.name == '旁白';
    final saved = BookRoleMapping(
      id: existing?.id ?? uuid.v4(),
      bookId: bookId,
      roleName: isNarrator ? '旁白' : result.name,
      aliases: isNarrator ? const [] : result.aliases,
      roleType: isNarrator ? 'narrator' : 'character',
      engineKind: currentEngine.engineKey,
      voiceId: result.voiceId,
      speed: existing?.speed ?? 1.0,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
    await AppDatabase.instance.upsertBookRole(saved);
    setPanelState(() {
      map[saved.roleName] = saved;
      allRoles = sortedRoleNames();
    });
    onUpdated();
  }

  Future<void> deleteRole(
    String roleName,
    void Function(void Function()) setPanelState,
  ) async {
    final mapping = map[roleName];
    if (mapping == null || mapping.roleType == 'narrator') return;
    await AppDatabase.instance.deleteBookRole(mapping.id);
    setPanelState(() {
      map.remove(roleName);
      allRoles = sortedRoleNames();
    });
    onUpdated();
  }

  Future<void> clearCustomRoles(
    BuildContext ctx,
    void Function(void Function()) setPanelState,
  ) async {
    final colorScheme = Theme.of(ctx).colorScheme;
    final customCount =
        map.values.where((r) => r.roleType != 'narrator').length;
    final otherLabel = otherEngineLabelFor(currentEngine);
    final hasOther = otherEngineCustomCount > 0;
    bool clearOther = hasOther;
    final confirmed = await showDialog<bool>(
      context: ctx,
      builder: (dCtx) => StatefulBuilder(
        builder: (dCtx, setDialogState) => AlertDialog(
          title: Text(s.t('清空自定义角色', 'Clear Custom Characters')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                customCount > 0
                    ? s.t(
                        '将删除当前引擎下除「旁白」外的全部角色配置，确定继续吗？',
                        'Remove all custom characters except Narrator for this engine?',
                      )
                    : s.t(
                        '当前引擎仅剩「旁白」，将清空 $otherLabel 下残留的 $otherEngineCustomCount 个自定义角色。',
                        'Clear $otherEngineCustomCount leftover custom characters under $otherLabel?',
                      ),
              ),
              if (hasOther && customCount > 0) ...[
                const SizedBox(height: 8),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  dense: true,
                  value: clearOther,
                  onChanged: (val) =>
                      setDialogState(() => clearOther = val ?? false),
                  title: Text(
                    s.t(
                      '同时清空 $otherLabel 下的 $otherEngineCustomCount 个角色',
                      'Also clear $otherEngineCustomCount characters under $otherLabel',
                    ),
                  ),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dCtx, false),
              child: Text(s.t('取消', 'Cancel')),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: colorScheme.error,
                foregroundColor: colorScheme.onError,
              ),
              onPressed: () => Navigator.pop(dCtx, true),
              child: Text(s.t('清空', 'Clear')),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true) return;
    if (hasOther && clearOther) {
      await AppDatabase.instance.clearAllCustomBookRoles(bookId);
    } else {
      await AppDatabase.instance
          .clearCustomBookRoles(bookId, currentEngine.engineKey);
    }
    final nextOtherCount = await countOtherEngineCustomRoles(currentEngine);
    setPanelState(() {
      map.removeWhere((_, v) => v.roleType != 'narrator');
      allRoles = sortedRoleNames();
      otherEngineCustomCount = nextOtherCount;
    });
    onUpdated();
  }

  Widget buildPanelBody(
    BuildContext ctx,
    void Function(void Function()) setPanelState, {
    ScrollController? scrollCtrl,
    bool showCloseButton = false,
  }) {
    final voicePool = voicePoolFor(currentEngine);
    final customCount =
        map.values.where((r) => r.roleType != 'narrator').length;
    final candidateRoles = detectedRoles
        .where((name) =>
            name != '旁白' && name != '对话角色' && !map.containsKey(name))
        .toList();

    if (managingPronunciations) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 2, 12, 6),
            child: Row(
              children: [
                IconButton(
                  tooltip: s.t('返回角色列表', 'Back to Characters'),
                  icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 17),
                  onPressed: () =>
                      setPanelState(() => managingPronunciations = false),
                ),
                Expanded(
                  child: Text(
                    s.t(
                      '本书自定义读音（${pronunciations.length}）',
                      'Custom Pronunciations (${pronunciations.length})',
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(ctx)
                        .textTheme
                        .titleMedium
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                if (showCloseButton)
                  IconButton(
                    tooltip: s.t('关闭', 'Close'),
                    icon: const Icon(Icons.close_rounded, size: 18),
                    onPressed: () => Navigator.pop(ctx),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    s.t(
                      '仅在朗读时替换对应字词，不影响原文显示；也可在阅读页长按词语点「读音」添加',
                      'Replaces text only during TTS playback without changing displayed text.',
                    ),
                    style: TextStyle(fontSize: 11.5, color: palette.secondaryText),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.tonalIcon(
                  onPressed: () async {
                    final srcCtrl = TextEditingController();
                    final repCtrl = TextEditingController();
                    final saved = await showDialog<({String src, String rep})>(
                      context: ctx,
                      builder: (dCtx) => AlertDialog(
                        title: Text(s.t('新增读音修正', 'Add Pronunciation Rule')),
                        content: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            TextField(
                              controller: srcCtrl,
                              autofocus: true,
                              decoration: const InputDecoration(
                                labelText: '原词（如：重山、林朝）',
                                border: OutlineInputBorder(),
                                isDense: true,
                              ),
                            ),
                            const SizedBox(height: 12),
                            TextField(
                              controller: repCtrl,
                              decoration: const InputDecoration(
                                labelText: '替换为同音词（如：虫山、林潮）',
                                border: OutlineInputBorder(),
                                isDense: true,
                              ),
                            ),
                          ],
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(dCtx),
                            child: const Text('取消'),
                          ),
                          FilledButton(
                            onPressed: () {
                              final s = srcCtrl.text.trim();
                              final r = repCtrl.text.trim();
                              if (s.isEmpty || r.isEmpty) return;
                              Navigator.pop(dCtx, (src: s, rep: r));
                            },
                            child: const Text('保存'),
                          ),
                        ],
                      ),
                    );
                    srcCtrl.dispose();
                    repCtrl.dispose();
                    if (saved == null) return;
                    final rule = BookPronunciation(
                      id: uuid.v4(),
                      bookId: bookId,
                      sourceText: saved.src,
                      replaceText: saved.rep,
                      updatedAt: DateTime.now().millisecondsSinceEpoch,
                    );
                    await AppDatabase.instance.upsertBookPronunciation(rule);
                    final next =
                        await AppDatabase.instance.listBookPronunciations(bookId);
                    setPanelState(() => pronunciations = next);
                    onPronunciationsUpdated?.call();
                  },
                  icon: const Icon(Icons.add_rounded, size: 17),
                  label: const Text('添加'),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: pronunciations.isEmpty
                ? Center(
                    child: Text(
                      '暂无自定义读音规则',
                      style: TextStyle(color: palette.secondaryText),
                    ),
                  )
                : ListView.separated(
                    controller: scrollCtrl,
                    itemCount: pronunciations.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, i) {
                      final rule = pronunciations[i];
                      return ListTile(
                        leading: Icon(Icons.record_voice_over_rounded,
                            size: 19, color: palette.accent),
                        title: Text('${rule.sourceText}  →  ${rule.replaceText}'),
                        trailing: IconButton(
                          tooltip: '删除',
                          icon: Icon(
                            Icons.delete_outline_rounded,
                            size: 19,
                            color: Theme.of(ctx).colorScheme.error,
                          ),
                          onPressed: () async {
                            await AppDatabase.instance
                                .deleteBookPronunciation(rule.id);
                            final next = await AppDatabase.instance
                                .listBookPronunciations(bookId);
                            setPanelState(() => pronunciations = next);
                            onPronunciationsUpdated?.call();
                          },
                        ),
                      );
                    },
                  ),
          ),
        ],
      );
    }

    if (pickingRoleName != null) {
      final roleName = pickingRoleName!;
      final mapping = map[roleName]!;
      final hasEnglishFilter = voicePool.any((v) => v.englishRecommended);
      final query = voiceSearch.trim().toLowerCase();
      final filteredVoices = voicePool.where((v) {
        if (query.isNotEmpty) {
          final hit = v.voiceId.toLowerCase().contains(query) ||
              v.label.toLowerCase().contains(query);
          if (!hit) return false;
        }
        return switch (voiceFilter) {
          'recommended' =>
            voicePool.length <= 12 || v.recommended || v.voiceId == mapping.voiceId,
          'favorite' => favoriteVoiceIds.contains(v.voiceId),
          'female' => v.gender == 'female',
          'male' => v.gender == 'male',
          'en' => v.language == 'en',
          'en_rec' => v.englishRecommended,
          _ => true,
        };
      }).toList();

      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 2, 12, 6),
            child: Row(
              children: [
                IconButton(
                  tooltip: s.t('返回角色列表', 'Back to Characters'),
                  icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 17),
                  onPressed: () => setPanelState(() {
                    pickingRoleName = null;
                    voiceFilter =
                        voicePool.length > 12 ? 'recommended' : 'all';
                    voiceSearch = '';
                  }),
                ),
                Expanded(
                  child: Text(
                    s.t(
                      '为「$roleName」选择音色（共 ${voicePool.length} 位）',
                      'Choose Voice for "$roleName" (${voicePool.length})',
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(ctx)
                        .textTheme
                        .titleMedium
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                if (showCloseButton)
                  IconButton(
                    tooltip: s.t('关闭', 'Close'),
                    icon: const Icon(Icons.close_rounded, size: 18),
                    onPressed: () => Navigator.pop(ctx),
                  ),
              ],
            ),
          ),
          if (voicePool.length > 12)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: TextField(
                decoration: InputDecoration(
                  hintText: s.t(
                    '搜索编号或名称（如 zf_042、zm_065、maple）',
                    'Search ID or name (e.g. zf_042, zm_065, maple)',
                  ),
                  prefixIcon: const Icon(Icons.search_rounded, size: 18),
                  isDense: true,
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                onChanged: (val) => setPanelState(() {
                  voiceSearch = val;
                  if (val.trim().isNotEmpty && voiceFilter == 'recommended') {
                    voiceFilter = 'all';
                  }
                }),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final entry in [
                    if (voicePool.length > 12) ('recommended', s.t('精选', 'Featured')),
                    ('all', s.t('全部', 'All')),
                    ('favorite', s.t('收藏 (${favoriteVoiceIds.length})', 'Fav (${favoriteVoiceIds.length})')),
                    ('female', s.t('女声', 'Female')),
                    ('male', s.t('男声', 'Male')),
                    if (hasEnglishFilter) ('en_rec', s.t('英文推荐', 'English')),
                    if (voicePool.any((v) => v.language == 'en')) ('en', s.t('原生英文', 'Native EN')),
                  ]) ...[
                    ChoiceChip(
                      label: Text(entry.$2),
                      selected: voiceFilter == entry.$1,
                      onSelected: (_) =>
                          setPanelState(() => voiceFilter = entry.$1),
                    ),
                    const SizedBox(width: 8),
                  ],
                ],
              ),
            ),
          ),
          if (previewError != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                previewError!,
                style: const TextStyle(fontSize: 12, color: Colors.redAccent),
              ),
            ),
          const Divider(height: 1),
          Expanded(
            child: filteredVoices.isEmpty
                ? Center(
                    child: Text(
                      voiceFilter == 'favorite'
                          ? '暂无收藏音色，点击星标即可收藏'
                          : '未找到匹配音色',
                      style: TextStyle(color: palette.secondaryText),
                    ),
                  )
                : ListView.separated(
                    controller: scrollCtrl,
                    itemCount: filteredVoices.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, i) {
                      final v = filteredVoices[i];
                      final selected = v.voiceId == mapping.voiceId;
                      final isFav = favoriteVoiceIds.contains(v.voiceId);
                      final previewKey = 'pick:$roleName:${v.voiceId}';
                      final isPreviewing = previewingKey == previewKey;
                      return ListTile(
                        selected: selected,
                        leading: Icon(
                          selected
                              ? Icons.check_circle_rounded
                              : (v.gender == 'female'
                                  ? Icons.record_voice_over_rounded
                                  : Icons.graphic_eq_rounded),
                          size: 20,
                          color:
                              selected ? palette.accent : palette.secondaryText,
                        ),
                        title: Text(v.label,
                            style: const TextStyle(fontSize: 14)),
                        subtitle: Text(
                          '${v.gender == 'female' ? '女声' : '男声'} · SID ${v.sid}${v.recommended ? ' · 精选' : ''}',
                          style: TextStyle(
                              fontSize: 11, color: palette.secondaryText),
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: isFav ? '取消收藏' : '收藏音色',
                              visualDensity: VisualDensity.compact,
                              icon: Icon(
                                isFav
                                    ? Icons.star_rounded
                                    : Icons.star_border_rounded,
                                size: 20,
                                color: isFav
                                    ? Colors.amber.shade600
                                    : palette.secondaryText,
                              ),
                              onPressed: () async {
                                setPanelState(() {
                                  if (isFav) {
                                    favoriteVoiceIds.remove(v.voiceId);
                                  } else {
                                    favoriteVoiceIds.add(v.voiceId);
                                  }
                                });
                                await saveFavorites();
                              },
                            ),
                            IconButton(
                              tooltip: isPreviewing ? '停止试听' : '试听',
                              visualDensity: VisualDensity.compact,
                              icon: isPreviewing
                                  ? const SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(
                                          strokeWidth: 2),
                                    )
                                  : Icon(Icons.play_circle_outline_rounded,
                                      color: palette.accent),
                              onPressed: () => previewVoice(
                                  previewKey, roleName, v, setPanelState),
                            ),
                          ],
                        ),
                        onTap: () async {
                          final updated = BookRoleMapping(
                            id: mapping.id,
                            bookId: bookId,
                            roleName: roleName,
                            aliases: mapping.aliases,
                            roleType: mapping.roleType,
                            engineKind: currentEngine.engineKey,
                            voiceId: v.voiceId,
                            speed: mapping.speed,
                            updatedAt: DateTime.now().millisecondsSinceEpoch,
                          );
                          await AppDatabase.instance.upsertBookRole(updated);
                          setPanelState(() {
                            map[roleName] = updated;
                            pickingRoleName = null;
                            voiceFilter =
                                voicePool.length > 12 ? 'recommended' : 'all';
                            voiceSearch = '';
                          });
                          onUpdated();
                        },
                      );
                    },
                  ),
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(20, showCloseButton ? 8 : 0, 12, 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  s.t(
                    '角色音色（${currentEngine.shortLabel}）',
                    'Voices (${currentEngine.shortLabel})',
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(ctx)
                      .textTheme
                      .titleMedium
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              if (showCloseButton)
                IconButton(
                  tooltip: s.t('关闭', 'Close'),
                  icon: const Icon(Icons.close_rounded, size: 18),
                  onPressed: () => Navigator.pop(ctx),
                ),
            ],
          ),
        ),
        if (supportsDesktopEngines && onSwitchEngine != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: SizedBox(
              width: double.infinity,
              child: SegmentedButton<TtsEngineType>(
                segments: const [
                  ButtonSegment(
                    value: TtsEngineType.kokoroV11,
                    label: Text('Kokoro 1.1'),
                  ),
                  ButtonSegment(
                    value: TtsEngineType.qwen3CustomVoice,
                    label: Text('Qwen3 0.6B'),
                  ),
                ],
                selected: {currentEngine},
                onSelectionChanged: (selection) async {
                  final next = selection.first;
                  if (next == currentEngine) return;
                  final targetDir = next == TtsEngineType.qwen3CustomVoice
                      ? qwen3ModelDir
                      : kokoroModelDir;
                  if (targetDir == null) {
                    setPanelState(() {
                      previewError = s.t(
                        '请先在「本地语音模型中心」下载 ${next.displayName} 模型后再切换。',
                        'Download ${next.displayName} in Local Speech Models first.',
                      );
                    });
                    return;
                  }
                  await previewPlayer.stop();
                  final nextMap = await loadRoleMapFor(next);
                  final nextOtherCount =
                      await countOtherEngineCustomRoles(next);
                  final ok = await onSwitchEngine(next);
                  if (!ok || !ctx.mounted) return;
                  setPanelState(() {
                    currentEngine = next;
                    currentModelDir = targetDir;
                    map = nextMap;
                    allRoles = sortedRoleNames();
                    otherEngineCustomCount = nextOtherCount;
                    previewError = null;
                    previewingKey = null;
                  });
                },
              ),
            ),
          ),
        SwitchListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 20),
          title: Text(s.t('DSP 音质增强与响度平衡', 'DSP Enhancement & Loudness')),
          subtitle: Text(
            s.t(
              '80Hz 高通 + 有声段 RMS 均衡 + 舒适底噪 + 软限幅',
              '80Hz HPF + active RMS loudness + comfort noise + limiter',
            ),
          ),
          value: localDenoise,
          onChanged: (val) {
            setPanelState(() => localDenoise = val);
            onToggleDenoise();
          },
        ),
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 20),
          dense: true,
          leading: Icon(Icons.spellcheck_rounded, size: 19, color: palette.accent),
          title: Text('本书自定义读音（${pronunciations.length}）'),
          subtitle: const Text('修正人名、地名与多音字读法'),
          trailing: const Icon(Icons.chevron_right_rounded, size: 20),
          onTap: () => setPanelState(() => managingPronunciations = true),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 16, 10),
          child: Row(
            children: [
              FilledButton.tonalIcon(
                onPressed: () => openRoleEditorDialog(ctx, setPanelState),
                icon: const Icon(Icons.person_add_alt_1_rounded, size: 17),
                label: Text(s.t('添加角色', 'Add Character')),
              ),
              const Spacer(),
              if (customCount > 0 || otherEngineCustomCount > 0)
                TextButton.icon(
                  style: TextButton.styleFrom(
                    foregroundColor: Theme.of(ctx).colorScheme.error,
                  ),
                  onPressed: () => clearCustomRoles(ctx, setPanelState),
                  icon: const Icon(Icons.delete_sweep_outlined, size: 17),
                  label: Text(
                    customCount > 0
                        ? s.t('清空角色', 'Clear All')
                        : s.t('清空另一引擎', 'Clear Other Engine'),
                  ),
                ),
            ],
          ),
        ),
        if (otherEngineCustomCount > 0)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: Row(
              children: [
                Icon(
                  Icons.info_outline_rounded,
                  size: 14,
                  color: palette.secondaryText,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    s.t(
                      '另一引擎（${otherEngineLabelFor(currentEngine)}）下仍有 $otherEngineCustomCount 个自定义角色，切引擎时会独立生效',
                      '$otherEngineCustomCount custom characters exist under ${otherEngineLabelFor(currentEngine)} and apply separately',
                    ),
                    style: TextStyle(
                      fontSize: 11.5,
                      color: palette.secondaryText,
                    ),
                  ),
                ),
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
          child: Row(
            children: [
              Icon(
                customCount == 0
                    ? Icons.menu_book_rounded
                    : Icons.groups_rounded,
                size: 14,
                color: palette.accent,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  customCount == 0
                      ? s.t(
                          '纯旁白模式 · 全书统一使用当前标准音色连续朗读',
                          'Narrator-only mode · consistent voice across the whole book',
                        )
                      : s.t(
                          '多角色模式 · 已配置 $customCount 个角色，其余台词回退旁白音色',
                          'Multi-role mode · $customCount characters configured, fallback to Narrator',
                        ),
                  style: TextStyle(
                    fontSize: 11.5,
                    color: palette.secondaryText,
                  ),
                ),
              ),
            ],
          ),
        ),
        if (previewError != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    previewError!,
                    style:
                        const TextStyle(fontSize: 12, color: Colors.redAccent),
                  ),
                ),
                if (onOpenModelManager != null &&
                    (previewError!.contains('模型中心') ||
                        previewError!.contains('Local Speech Models')))
                  TextButton(
                    onPressed: () {
                      Navigator.pop(ctx);
                      onOpenModelManager();
                    },
                    child: Text(s.t('去下载', 'Download')),
                  ),
              ],
            ),
          ),
        const Divider(height: 1),
        Expanded(
          child: ListView(
            controller: scrollCtrl,
            children: [
              for (int idx = 0; idx < allRoles.length; idx++) ...[
                if (idx > 0) const Divider(height: 1),
                Builder(
                  builder: (_) {
                    final roleName = allRoles[idx];
                    final mapping = map[roleName]!;
                    final isNarrator = mapping.roleType == 'narrator';
                    final resolvedVoice = voicePool.firstWhere(
                      (v) => v.voiceId == mapping.voiceId,
                      orElse: () => voicePool.first,
                    );
                    final genderTag = resolvedVoice.gender == 'female'
                        ? s.t('女声', 'Female')
                        : s.t('男声', 'Male');
                    final aliasText = mapping.aliases.isNotEmpty
                        ? s.t(
                            ' · 别名：${mapping.aliases.join('、')}',
                            ' · Aliases: ${mapping.aliases.join(', ')}',
                          )
                        : '';
                    final previewKey = 'role:$roleName';
                    final isPreviewing = previewingKey == previewKey;
                    return ListTile(
                      onTap: isNarrator
                          ? null
                          : () => openRoleEditorDialog(
                                ctx,
                                setPanelState,
                                existing: mapping,
                              ),
                      leading: CircleAvatar(
                        backgroundColor:
                            palette.accent.withValues(alpha: 0.15),
                        child: Text(
                          roleName.characters.first,
                          style: TextStyle(
                            color: palette.accent,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      title: Text(
                        isNarrator ? s.t('旁白', 'Narrator') : roleName,
                      ),
                      subtitle: Text(
                        '$genderTag · ${resolvedVoice.label}$aliasText',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: isPreviewing
                                ? s.t('停止试听', 'Stop Preview')
                                : s.t('试听该音色', 'Preview Voice'),
                            visualDensity: VisualDensity.compact,
                            icon: isPreviewing
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2),
                                  )
                                : Icon(Icons.play_circle_outline_rounded,
                                    color: palette.accent),
                            onPressed: () => previewVoice(previewKey,
                                roleName, resolvedVoice, setPanelState),
                          ),
                          IconButton(
                            tooltip: s.t('更换音色', 'Change Voice'),
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.swap_horiz_rounded,
                                size: 20),
                            onPressed: () => setPanelState(() {
                              pickingRoleName = roleName;
                              voiceFilter =
                                  voicePool.length > 12 ? 'recommended' : 'all';
                              voiceSearch = '';
                              previewError = null;
                            }),
                          ),
                          if (!isNarrator)
                            IconButton(
                              tooltip: s.t('删除角色', 'Delete Character'),
                              visualDensity: VisualDensity.compact,
                              icon: Icon(
                                Icons.delete_outline_rounded,
                                size: 19,
                                color: Theme.of(ctx).colorScheme.error,
                              ),
                              onPressed: () =>
                                  deleteRole(roleName, setPanelState),
                            ),
                        ],
                      ),
                    );
                  },
                ),
              ],
              if (candidateRoles.isNotEmpty) ...[
                const Divider(height: 1),
                ExpansionTile(
                  title: Text(
                    s.t(
                      '本章疑似提及词（${candidateRoles.length}）',
                      'Detected Names (${candidateRoles.length})',
                    ),
                    style: TextStyle(
                      fontSize: 13,
                      color: palette.secondaryText,
                    ),
                  ),
                  subtitle: Text(
                    s.t(
                      '正则粗略提取，默认不自动加入；点击 + 可手动添加',
                      'Extracted automatically; tap + to add as a character',
                    ),
                    style: TextStyle(
                      fontSize: 11,
                      color: palette.secondaryText,
                    ),
                  ),
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final cand in candidateRoles)
                              ActionChip(
                                avatar:
                                    const Icon(Icons.add_rounded, size: 16),
                                label: Text(cand),
                                onPressed: () => openRoleEditorDialog(
                                  ctx,
                                  setPanelState,
                                  initialName: cand,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 16),
            ],
          ),
        ),
      ],
    );
  }

  if (!context.mounted) {
    await previewPlayer.dispose();
    return;
  }

  final isWide = UiBreakpoints.isExpanded(MediaQuery.sizeOf(context).width);
  try {
    if (isWide) {
      await showGeneralDialog<void>(
        context: context,
        barrierDismissible: true,
        barrierLabel: '关闭角色音色面板',
        barrierColor: Colors.black.withValues(alpha: 0.18),
        transitionDuration: const Duration(milliseconds: 240),
        pageBuilder: (ctx, _, __) => Align(
          alignment: Alignment.centerRight,
          child: ClipRect(
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
              child: Material(
                color: palette.surface.withValues(alpha: 0.96),
                elevation: 12,
                child: Container(
                  width: 410,
                  height: double.infinity,
                  decoration: BoxDecoration(
                    border: Border(left: BorderSide(color: palette.divider)),
                  ),
                  child: SafeArea(
                    left: false,
                    child: StatefulBuilder(
                      builder: (ctx, setPanelState) => buildPanelBody(
                        ctx,
                        setPanelState,
                        showCloseButton: true,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        transitionBuilder: (ctx, anim, _, child) => SlideTransition(
          position: Tween<Offset>(
            begin: const Offset(1, 0),
            end: Offset.zero,
          ).animate(CurvedAnimation(parent: anim, curve: Curves.easeOutCubic)),
          child: child,
        ),
      );
    } else {
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        constraints: const BoxConstraints(maxWidth: 620),
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setPanelState) => DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.72,
            maxChildSize: 0.92,
            builder: (_, scrollCtrl) => buildPanelBody(
              ctx,
              setPanelState,
              scrollCtrl: scrollCtrl,
            ),
          ),
        ),
      );
    }
  } finally {
    await previewPlayer.dispose();
    if (lastPreviewFile != null && await lastPreviewFile!.exists()) {
      await lastPreviewFile!.delete();
    }
  }
}

class _RoleEditorDialog extends StatefulWidget {
  final List<KokoroVoiceOption> pool;
  final Set<String> favoriteIds;
  final BookRoleMapping? existing;
  final String? initialName;
  final Color accentColor;
  final AppStrings s;
  final Future<String?> Function(String roleName, KokoroVoiceOption voice)
      onPreviewVoice;
  final Future<void> Function() onStopPreview;

  const _RoleEditorDialog({
    required this.pool,
    this.favoriteIds = const {},
    required this.accentColor,
    required this.s,
    required this.onPreviewVoice,
    required this.onStopPreview,
    this.existing,
    this.initialName,
  });

  @override
  State<_RoleEditorDialog> createState() => _RoleEditorDialogState();
}

class _RoleEditorDialogState extends State<_RoleEditorDialog> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _aliasCtrl;
  late String _gender; // 'male' | 'female'
  late String _voiceId;
  bool _showAllVoices = false;
  bool _isPreviewing = false;
  String? _previewError;
  int _previewNonce = 0;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(
      text: widget.existing?.roleName ?? widget.initialName ?? '',
    );
    _aliasCtrl = TextEditingController(
      text: (widget.existing?.aliases ?? const []).join('、'),
    );
    final initialVoice = widget.existing != null
        ? widget.pool.firstWhere(
            (v) => v.voiceId == widget.existing!.voiceId,
            orElse: () => widget.pool.first,
          )
        : widget.pool.first;
    _gender = initialVoice.gender;
    _voiceId = initialVoice.voiceId;
  }

  @override
  void dispose() {
    _previewNonce++;
    widget.onStopPreview();
    _nameCtrl.dispose();
    _aliasCtrl.dispose();
    super.dispose();
  }

  Future<void> _togglePreview(KokoroVoiceOption voice) async {
    if (_isPreviewing) {
      _previewNonce++;
      await widget.onStopPreview();
      if (mounted) setState(() => _isPreviewing = false);
      return;
    }
    final nonce = ++_previewNonce;
    setState(() {
      _isPreviewing = true;
      _previewError = null;
    });
    try {
      final err = await widget.onPreviewVoice(_nameCtrl.text, voice);
      if (nonce == _previewNonce && mounted && err != null) {
        setState(() => _previewError = err);
      }
    } catch (e) {
      if (nonce == _previewNonce && mounted) {
        setState(() => _previewError = widget.s.t('试听失败：$e', 'Preview failed: $e'));
      }
    } finally {
      if (nonce == _previewNonce && mounted) {
        setState(() => _isPreviewing = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final allGenderVoices =
        widget.pool.where((v) => v.gender == _gender).toList();
    final genderVoices = (!_showAllVoices && widget.pool.length > 12)
        ? allGenderVoices
            .where((v) =>
                v.recommended ||
                widget.favoriteIds.contains(v.voiceId) ||
                v.voiceId == _voiceId)
            .toList()
        : allGenderVoices;
    if (!genderVoices.any((v) => v.voiceId == _voiceId) &&
        genderVoices.isNotEmpty) {
      _voiceId = genderVoices.first.voiceId;
    }
    final selectedVoice = genderVoices.firstWhere(
      (v) => v.voiceId == _voiceId,
      orElse: () => widget.pool.first,
    );

    final s = widget.s;
    return AlertDialog(
      title: Text(
        widget.existing == null
            ? s.t('添加小说角色', 'Add Character')
            : s.t('编辑角色', 'Edit Character'),
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: _nameCtrl,
                autofocus: widget.existing == null && widget.initialName == null,
                decoration: InputDecoration(
                  labelText: s.t('角色名称', 'Name'),
                  hintText: s.t('例如：林墨、苏晴', 'e.g. Alice, Bob'),
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _aliasCtrl,
                decoration: InputDecoration(
                  labelText: s.t('别名（可选，逗号/顿号分隔）', 'Aliases (optional, comma-separated)'),
                  hintText: s.t('例如：林哥、小墨', 'e.g. Al, Bobby'),
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 14),
              Text(s.t('音色性别', 'Voice Gender'),
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: SegmentedButton<String>(
                  segments: [
                    ButtonSegment(value: 'male', label: Text(s.t('男声', 'Male'))),
                    ButtonSegment(value: 'female', label: Text(s.t('女声', 'Female'))),
                  ],
                  selected: {_gender},
                  onSelectionChanged: (sel) {
                    _previewNonce++;
                    widget.onStopPreview();
                    setState(() {
                      _gender = sel.first;
                      _isPreviewing = false;
                      _previewError = null;
                      final nextList = widget.pool
                          .where((v) => v.gender == _gender)
                          .toList();
                      if (nextList.isNotEmpty) {
                        _voiceId = nextList.first.voiceId;
                      }
                    });
                  },
                ),
              ),
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      key: ValueKey('voice-$_gender'),
                      initialValue: _voiceId,
                      isExpanded: true,
                      decoration: InputDecoration(
                        labelText: s.t('绑定音色', 'Voice'),
                        border: const OutlineInputBorder(),
                        isDense: true,
                      ),
                      items: [
                        for (final v in genderVoices)
                          DropdownMenuItem<String>(
                            value: v.voiceId,
                            child: Text(v.label, overflow: TextOverflow.ellipsis),
                          ),
                      ],
                      onChanged: (val) {
                        if (val == null) return;
                        _previewNonce++;
                        widget.onStopPreview();
                        setState(() {
                          _voiceId = val;
                          _isPreviewing = false;
                          _previewError = null;
                        });
                      },
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.tonalIcon(
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 10),
                      minimumSize: const Size(0, 42),
                    ),
                    onPressed: () => _togglePreview(selectedVoice),
                    icon: _isPreviewing
                        ? SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: widget.accentColor,
                            ),
                          )
                        : Icon(
                            Icons.play_arrow_rounded,
                            size: 18,
                            color: widget.accentColor,
                          ),
                    label: Text(
                      _isPreviewing
                          ? s.t('停止', 'Stop')
                          : s.t('试听', 'Preview'),
                    ),
                  ),
                ],
              ),
              if (widget.pool.length > 12)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 4, vertical: 4),
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: () =>
                        setState(() => _showAllVoices = !_showAllVoices),
                    icon: Icon(
                      _showAllVoices
                          ? Icons.unfold_less_rounded
                          : Icons.unfold_more_rounded,
                      size: 16,
                    ),
                    label: Text(
                      _showAllVoices
                          ? '仅显示精选与收藏'
                          : '展开全部音色（${allGenderVoices.length}）',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ),
              if (_previewError != null) ...[
                const SizedBox(height: 8),
                Text(
                  _previewError!,
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.error,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(s.t('取消', 'Cancel')),
        ),
        FilledButton(
          onPressed: () {
            final name = _nameCtrl.text.trim();
            if (name.isEmpty) return;
            final aliases = _aliasCtrl.text
                .split(RegExp(r'[,，、;；\s]+'))
                .map((e) => e.trim())
                .where((e) => e.isNotEmpty && e != name)
                .toSet()
                .toList();
            Navigator.pop(
              context,
              (name: name, aliases: aliases, voiceId: _voiceId),
            );
          },
          child: Text(s.t('保存', 'Save')),
        ),
      ],
    );
  }
}
