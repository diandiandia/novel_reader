import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../core/database/app_database.dart';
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
}) async {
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
  String voiceFilter = 'recommended'; // 'recommended' | 'all' | 'favorite' | 'female' | 'male' | 'en'
  String voiceSearch = '';
  final previewPlayer = AudioPlayer();
  File? lastPreviewFile;
  final supportsDesktopEngines =
      Platform.isMacOS || Platform.isWindows || Platform.isLinux;

  Future<String?> playPreviewAssetOrSynth(
    String roleName,
    KokoroVoiceOption voice,
  ) async {
    final assetPath =
        'assets/voice_previews/${currentEngine.engineKey}_${voice.voiceId}.m4a';
    try {
      await previewPlayer.stop();
      await previewPlayer.setAsset(assetPath, initialPosition: Duration.zero);
      final done = previewPlayer.playerStateStream.firstWhere(
        (ps) =>
            ps.processingState == ProcessingState.completed ||
            ps.processingState == ProcessingState.idle,
      );
      previewPlayer.play();
      await done;
      return null;
    } catch (_) {
      // 找不到预置试听资源时回退到本地 Rust 实时合成
    }

    if (RustTtsBridge.isPreviewMode) {
      return '当前处于静默预览模式（原生推理库未加载），暂无法试听。';
    }
    if (RustTtsBridge.activeEngineKind != currentEngine.engineKey ||
        !RustTtsBridge.isLoaded) {
      if (currentModelDir == null) {
        return '尚未下载 ${currentEngine.displayName} 模型，请先前往模型中心下载。';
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
      return '试听音频生成为空，请检查模型文件是否完整。';
    }

    await previewPlayer.stop();
    final preferMem =
        Platform.isIOS || Platform.isAndroid || (Platform.isMacOS && kDebugMode);
    bool loadedInMemory = false;
    if (preferMem) {
      try {
        await previewPlayer.setAudioSource(
          MemoryWavAudioSource(wavBytes, tag: 'preview_${voice.voiceId}'),
          initialPosition: Duration.zero,
        );
        loadedInMemory = true;
      } catch (_) {
        // 回退无 fsync 临时文件播放
      }
    }
    if (!loadedInMemory) {
      final tmpDir = await getTemporaryDirectory();
      final previewFile = File(
        p.join(tmpDir.path,
            'tts_voice_preview_${DateTime.now().microsecondsSinceEpoch}.wav'),
      );
      await previewFile.writeAsBytes(wavBytes, flush: false);
      if (lastPreviewFile != null && await lastPreviewFile!.exists()) {
        await lastPreviewFile!.delete();
      }
      lastPreviewFile = previewFile;
      await previewPlayer.setFilePath(previewFile.path,
          initialPosition: Duration.zero);
    }
    final done = previewPlayer.playerStateStream.firstWhere(
      (ps) =>
          ps.processingState == ProcessingState.completed ||
          ps.processingState == ProcessingState.idle,
    );
    previewPlayer.play();
    await done;
    return null;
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
      setPanelState(() => previewError = '试听失败：$e');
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
          title: const Text('清空自定义角色'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                customCount > 0
                    ? '将删除当前引擎下除「旁白」外的全部角色配置，确定继续吗？'
                    : '当前引擎仅剩「旁白」，将清空 $otherLabel 下残留的 $otherEngineCustomCount 个自定义角色。',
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
                  title: Text('同时清空 $otherLabel 下的 $otherEngineCustomCount 个角色'),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dCtx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: colorScheme.error,
                foregroundColor: colorScheme.onError,
              ),
              onPressed: () => Navigator.pop(dCtx, true),
              child: const Text('清空'),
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
                  tooltip: '返回角色列表',
                  icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 17),
                  onPressed: () =>
                      setPanelState(() => managingPronunciations = false),
                ),
                Expanded(
                  child: Text(
                    '本书自定义读音（${pronunciations.length}）',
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
                    tooltip: '关闭',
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
                    '仅在朗读时替换对应字词，不影响原文显示；也可在阅读页长按词语点「读音」添加',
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
                        title: const Text('新增读音修正'),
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
                  tooltip: '返回角色列表',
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
                    '为「$roleName」选择音色（共 ${voicePool.length} 位）',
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
                    tooltip: '关闭',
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
                  hintText: '搜索编号或名称（如 zf_042、zm_065、maple）',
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
                    if (voicePool.length > 12) ('recommended', '精选'),
                    ('all', '全部'),
                    ('favorite', '收藏 (${favoriteVoiceIds.length})'),
                    ('female', '女声'),
                    ('male', '男声'),
                    if (voicePool.any((v) => v.language == 'en')) ('en', '英文'),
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
                  '角色音色（${currentEngine.shortLabel}）',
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
                  tooltip: '关闭',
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
                      previewError =
                          '请先在「本地语音模型中心」下载 ${next.displayName} 模型后再切换。';
                    });
                    return;
                  }
                  await previewPlayer.stop();
                  final nextMap = await loadRoleMapFor(next);
                  final nextOtherCount =
                      await countOtherEngineCustomRoles(next);
                  final ok = await onSwitchEngine(next);
                  if (!ok) return;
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
          title: const Text('DSP 音质增强与响度平衡'),
          subtitle: const Text('80Hz 高通 + RMS 响度均衡 + 舒适底噪 + 12ms 淡入淡出'),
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
                label: const Text('添加角色'),
              ),
              const Spacer(),
              if (customCount > 0 || otherEngineCustomCount > 0)
                TextButton.icon(
                  style: TextButton.styleFrom(
                    foregroundColor: Theme.of(ctx).colorScheme.error,
                  ),
                  onPressed: () => clearCustomRoles(ctx, setPanelState),
                  icon: const Icon(Icons.delete_sweep_outlined, size: 17),
                  label: Text(customCount > 0 ? '清空角色' : '清空另一引擎'),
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
                    '另一引擎（${otherEngineLabelFor(currentEngine)}）下仍有 $otherEngineCustomCount 个自定义角色，切引擎时会独立生效',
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
                      ? '纯旁白模式 · 全书统一使用当前标准音色连续朗读'
                      : '多角色模式 · 已配置 $customCount 个角色，其余台词回退旁白音色',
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
                    previewError!.contains('模型中心'))
                  TextButton(
                    onPressed: () {
                      Navigator.pop(ctx);
                      onOpenModelManager();
                    },
                    child: const Text('去下载'),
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
                    final genderTag =
                        resolvedVoice.gender == 'female' ? '女声' : '男声';
                    final aliasText = mapping.aliases.isNotEmpty
                        ? ' · 别名：${mapping.aliases.join('、')}'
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
                      title: Text(roleName),
                      subtitle: Text(
                        '$genderTag · ${resolvedVoice.label}$aliasText',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: isPreviewing ? '停止试听' : '试听该音色',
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
                            tooltip: '更换音色',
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
                              tooltip: '删除角色',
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
                    '本章疑似提及词（${candidateRoles.length}）',
                    style: TextStyle(
                      fontSize: 13,
                      color: palette.secondaryText,
                    ),
                  ),
                  subtitle: Text(
                    '正则粗略提取，默认不自动加入；点击 + 可手动添加',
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
  final Future<String?> Function(String roleName, KokoroVoiceOption voice)
      onPreviewVoice;
  final Future<void> Function() onStopPreview;

  const _RoleEditorDialog({
    required this.pool,
    this.favoriteIds = const {},
    required this.accentColor,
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
        setState(() => _previewError = '试听失败：$e');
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

    return AlertDialog(
      title: Text(widget.existing == null ? '添加小说角色' : '编辑角色'),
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
                decoration: const InputDecoration(
                  labelText: '角色名称',
                  hintText: '例如：林墨、苏晴',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _aliasCtrl,
                decoration: const InputDecoration(
                  labelText: '别名（可选，逗号/顿号分隔）',
                  hintText: '例如：林哥、小墨',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 14),
              const Text('音色性别',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: 'male', label: Text('男声')),
                    ButtonSegment(value: 'female', label: Text('女声')),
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
                      decoration: const InputDecoration(
                        labelText: '绑定音色',
                        border: OutlineInputBorder(),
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
                    label: Text(_isPreviewing ? '停止' : '试听'),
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
          child: const Text('取消'),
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
          child: const Text('保存'),
        ),
      ],
    );
  }
}
