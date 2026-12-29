import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';
import '../../core/platform/audio_handler.dart';
import '../../core/platform/thermal_monitor.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../core/database/app_database.dart';
import '../../core/models/book_models.dart';
import '../model_manager/model_manager_service.dart';
import 'kokoro_voices.dart';
import 'pronunciation_dict.dart';
import 'qwen3_voices.dart';
import 'rust_tts_bridge.dart';
import 'tts_audio_cache.dart';

enum TtsEngineType { kokoroV11, qwen3CustomVoice }

extension TtsEngineTypeExt on TtsEngineType {
  String get engineKey =>
      this == TtsEngineType.qwen3CustomVoice ? 'qwen3_06b' : 'kokoro_v11';

  String get shortLabel =>
      this == TtsEngineType.qwen3CustomVoice ? 'Qwen3 0.6B' : 'Kokoro 1.1';

  String get displayName => this == TtsEngineType.qwen3CustomVoice
      ? 'Qwen3-TTS 0.6B CustomVoice'
      : 'Kokoro 1.1';
}

class SpeechSegment {
  final int chapterIdx;
  final int paragraphIdx;
  final int startChar;
  final int endChar;
  final String text;
  final String roleName;
  final bool isDialogue;

  const SpeechSegment({
    required this.chapterIdx,
    required this.paragraphIdx,
    required this.startChar,
    required this.endChar,
    required this.text,
    required this.roleName,
    required this.isDialogue,
  });
}

class TtsPlaybackState {
  final bool isPlaying;
  final bool isPaused;
  final TtsEngineType engine;
  final double speed;
  final bool enableDenoise;
  final SpeechSegment? currentSegment;
  final int? sleepTimerMinutes;
  final bool stopAfterCurrentChapter;
  final List<String> detectedRoles;
  final String? activeBookId;
  final String activeBookTitle;
  final bool isSwitchingEngine;
  final AppThermalState thermalState;
  final String? lastError;

  const TtsPlaybackState({
    this.isPlaying = false,
    this.isPaused = false,
    this.engine = TtsEngineType.kokoroV11,
    this.speed = 1.0,
    this.enableDenoise = true,
    this.currentSegment,
    this.sleepTimerMinutes,
    this.stopAfterCurrentChapter = false,
    this.detectedRoles = const [],
    this.activeBookId,
    this.activeBookTitle = '',
    this.isSwitchingEngine = false,
    this.thermalState = AppThermalState.nominal,
    this.lastError,
  });

  bool get isActive => isPlaying || isPaused;

  TtsPlaybackState copyWith({
    bool? isPlaying,
    bool? isPaused,
    TtsEngineType? engine,
    double? speed,
    bool? enableDenoise,
    SpeechSegment? currentSegment,
    bool clearSegment = false,
    int? sleepTimerMinutes,
    bool clearSleepTimer = false,
    bool? stopAfterCurrentChapter,
    List<String>? detectedRoles,
    String? activeBookId,
    String? activeBookTitle,
    bool clearActiveBook = false,
    bool? isSwitchingEngine,
    AppThermalState? thermalState,
    String? lastError,
    bool clearError = false,
  }) {
    return TtsPlaybackState(
      isPlaying: isPlaying ?? this.isPlaying,
      isPaused: isPaused ?? this.isPaused,
      engine: engine ?? this.engine,
      speed: speed ?? this.speed,
      enableDenoise: enableDenoise ?? this.enableDenoise,
      currentSegment: clearSegment ? null : (currentSegment ?? this.currentSegment),
      sleepTimerMinutes:
          clearSleepTimer ? null : (sleepTimerMinutes ?? this.sleepTimerMinutes),
      stopAfterCurrentChapter: stopAfterCurrentChapter ?? this.stopAfterCurrentChapter,
      detectedRoles: detectedRoles ?? this.detectedRoles,
      activeBookId: clearActiveBook ? null : (activeBookId ?? this.activeBookId),
      activeBookTitle:
          clearActiveBook ? '' : (activeBookTitle ?? this.activeBookTitle),
      isSwitchingEngine: isSwitchingEngine ?? this.isSwitchingEngine,
      thermalState: thermalState ?? this.thermalState,
      lastError: clearError ? null : (lastError ?? this.lastError),
    );
  }
}

class RuleBasedRoleSplitter {
  /// 单句最大送入 TTS 推理字符数（与 Rust MAX_TTS_SENTENCE_CHARS 和设计红线 §10 对齐）
  static const int maxSentenceChars = 80;

  static final _quoteRegex = RegExp(r'([“「][^”」]+[”」])');
  static final _speakerHintRegex = RegExp(
    r'([\u4e00-\u9fa5]{1,3})(?:微微一笑|慢条斯理地|轻声|低声|冷笑|笑道|说道|道|说|问|喊|叹了口气|提醒道)',
  );
  static const Set<String> _speakerStopwords = {
    '她', '他', '它', '我', '你', '您', '咱们', '我们', '你们', '他们', '她们',
    '两人', '二人', '众人', '有人', '无人', '大家', '旁人', '对方', '那人', '这人',
    '得', '地', '的', '了', '着', '过', '不', '没', '也', '又', '就', '才', '却',
    '都', '还', '只', '再', '更', '最', '很', '太', '真', '好', '是', '在', '有',
    '不由', '不由得', '只能', '只好', '连忙', '赶紧', '立刻', '马上', '顿时',
    '突然', '忽然', '缓缓', '慢慢', '轻轻', '沉声', '冷声', '低头', '抬头',
    '开口', '转身', '起身', '笑着', '叹气', '没有', '不能', '不会', '不要',
    '不知', '知道', '听到', '看到', '想到', '觉得', '继续', '接着', '随后',
    '然后', '于是', '所以', '但是', '不过', '虽然', '因为', '如果', '只是',
    '还是', '就是', '不是', '真是', '怎么', '什么', '哪能', '哪里', '一直',
  };

  static const _strongBreaks = '。！？；…!?;';
  static const _softBreaks = '，、,：:';

  /// 首句快速起播短切：仅对起播首段在首个从句标点处（约 6~24 字）拆成两段，
  /// 使 Kokoro 首次发声延迟（TTFA）从 ~2s+ 骤降至 ~350ms，且精确保留高亮字符偏移。
  static List<SpeechSegment> splitFirstForFastStart(
    SpeechSegment seg, {
    int minChars = 6,
    int maxChars = 24,
  }) {
    final text = seg.text;
    if (text.length <= maxChars) return [seg];
    final upper = maxChars < text.length ? maxChars : text.length;
    int? breakIdx;
    for (int i = minChars; i < upper; i++) {
      final ch = text[i];
      if (_strongBreaks.contains(ch) || _softBreaks.contains(ch)) {
        breakIdx = i + 1;
        break;
      }
    }
    if (breakIdx == null || breakIdx >= text.length) return [seg];
    final headText = text.substring(0, breakIdx).trimRight();
    if (headText.isEmpty) return [seg];
    int tailSkip = breakIdx;
    while (tailSkip < text.length && text[tailSkip].trim().isEmpty) {
      tailSkip++;
    }
    if (tailSkip >= text.length) return [seg];
    final headEnd = seg.startChar + headText.length;
    final tailStart = seg.startChar + tailSkip;
    final tailText = text.substring(tailSkip);
    return [
      SpeechSegment(
        chapterIdx: seg.chapterIdx,
        paragraphIdx: seg.paragraphIdx,
        startChar: seg.startChar,
        endChar: headEnd,
        text: headText,
        roleName: seg.roleName,
        isDialogue: seg.isDialogue,
      ),
      SpeechSegment(
        chapterIdx: seg.chapterIdx,
        paragraphIdx: seg.paragraphIdx,
        startChar: tailStart,
        endChar: seg.endChar,
        text: tailText,
        roleName: seg.roleName,
        isDialogue: seg.isDialogue,
      ),
    ];
  }

  /// 将超长文本按句末/逗号标点切分为 <= maxChars 的子句，保留精确字符区间偏移
  static List<({int start, int end, String text})> splitLongText(
    String text, {
    int maxChars = maxSentenceChars,
  }) {
    final total = text.length;
    if (total == 0) return const [];
    if (total <= maxChars) {
      final trimmed = text.trim();
      if (trimmed.isEmpty) return const [];
      int lead = 0;
      while (lead < total && text[lead].trim().isEmpty) {
        lead++;
      }
      int trail = total;
      while (trail > lead && text[trail - 1].trim().isEmpty) {
        trail--;
      }
      return [(start: lead, end: trail, text: text.substring(lead, trail))];
    }

    final chunks = <({int start, int end, String text})>[];
    int start = 0;
    while (start < total) {
      while (start < total && text[start].trim().isEmpty) {
        start++;
      }
      if (start >= total) break;
      if (total - start <= maxChars) {
        int end = total;
        while (end > start && text[end - 1].trim().isEmpty) {
          end--;
        }
        if (end > start) {
          chunks.add((start: start, end: end, text: text.substring(start, end)));
        }
        break;
      }

      final limit = start + maxChars;
      int? strongIdx;
      int? softIdx;
      for (int i = limit - 1; i >= start; i--) {
        final ch = text[i];
        if (strongIdx == null && _strongBreaks.contains(ch)) {
          strongIdx = i;
          break;
        }
        if (softIdx == null && _softBreaks.contains(ch)) {
          softIdx = i;
        }
      }

      final rawEnd = strongIdx != null
          ? strongIdx + 1
          : softIdx != null
              ? softIdx + 1
              : limit;
      int end = rawEnd <= start ? start + 1 : rawEnd;
      while (end > start && text[end - 1].trim().isEmpty) {
        end--;
      }
      if (end > start) {
        chunks.add((start: start, end: end, text: text.substring(start, end)));
      }
      start = rawEnd <= start ? start + 1 : rawEnd;
    }
    return chunks;
  }

  static void _appendSplit(
    List<SpeechSegment> out, {
    required int chapterIdx,
    required int paragraphIdx,
    required int baseOffset,
    required String slice,
    required String roleName,
    required bool isDialogue,
    int maxChars = maxSentenceChars,
  }) {
    for (final c in splitLongText(slice, maxChars: maxChars)) {
      out.add(SpeechSegment(
        chapterIdx: chapterIdx,
        paragraphIdx: paragraphIdx,
        startChar: baseOffset + c.start,
        endChar: baseOffset + c.end,
        text: c.text,
        roleName: roleName,
        isDialogue: isDialogue,
      ));
    }
  }

  static List<SpeechSegment> splitChapter(
    int chapterIdx,
    List<ParagraphNode> paragraphs, {
    Iterable<String> knownRoles = const [],
    bool splitDialogue = true,
    int maxChars = maxSentenceChars,
  }) {
    final segments = <SpeechSegment>[];
    String lastSpeaker = '对话角色';
    final sortedKnown = knownRoles
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty && e != '旁白')
        .toList()
      ..sort((a, b) => b.length.compareTo(a.length));

    for (final para in paragraphs) {
      if (para.isImage) continue;
      if (para.isHeading || !splitDialogue) {
        _appendSplit(
          segments,
          chapterIdx: chapterIdx,
          paragraphIdx: para.paragraphIdx,
          baseOffset: 0,
          slice: para.text,
          roleName: '旁白',
          isDialogue: false,
          maxChars: maxChars,
        );
        continue;
      }

      final text = para.text;
      // 仅在引号外叙述文本中识别说话人，避免「苏晚说：“林墨别碰。”」被台词里的人名误抢音色
      final narrativeOnly = text.replaceAll(_quoteRegex, ' ');
      String? matchedUserRole;
      for (final r in sortedKnown) {
        if (narrativeOnly.contains(r)) {
          matchedUserRole = r;
          break;
        }
      }
      if (matchedUserRole != null) {
        lastSpeaker = matchedUserRole;
      } else {
        final hintMatch = _speakerHintRegex.firstMatch(narrativeOnly);
        if (hintMatch != null) {
          final candidate = hintMatch.group(1)!;
          if (!_speakerStopwords.contains(candidate) &&
              candidate.length >= 2) {
            lastSpeaker = candidate;
          }
        }
      }

      int cursor = 0;
      for (final m in _quoteRegex.allMatches(text)) {
        if (m.start > cursor) {
          final narr = text.substring(cursor, m.start);
          if (narr.trim().isNotEmpty) {
            _appendSplit(
              segments,
              chapterIdx: chapterIdx,
              paragraphIdx: para.paragraphIdx,
              baseOffset: cursor,
              slice: narr,
              roleName: '旁白',
              isDialogue: false,
              maxChars: maxChars,
            );
          }
        }
        _appendSplit(
          segments,
          chapterIdx: chapterIdx,
          paragraphIdx: para.paragraphIdx,
          baseOffset: m.start,
          slice: text.substring(m.start, m.end),
          roleName: lastSpeaker,
          isDialogue: true,
          maxChars: maxChars,
        );
        cursor = m.end;
      }

      if (cursor < text.length) {
        final tail = text.substring(cursor);
        if (tail.trim().isNotEmpty) {
          _appendSplit(
            segments,
            chapterIdx: chapterIdx,
            paragraphIdx: para.paragraphIdx,
            baseOffset: cursor,
            slice: tail,
            roleName: '旁白',
            isDialogue: false,
            maxChars: maxChars,
          );
        }
      }
    }
    return segments;
  }

  /// 将同段落、同角色的连续短碎句合并至不超过 [maxMergedChars] 字，
  /// 降低移动端 Kokoro 频繁唤醒线程池、动态张量分配与 FST 正则化的开销，同时保持字符偏移精确有效。
  static List<SpeechSegment> mergeShortSegments(
    List<SpeechSegment> segments,
    List<ParagraphNode> paragraphs, {
    int minChars = 12,
    int maxMergedChars = 36,
  }) {
    if (segments.length <= 1) return segments;
    final paraTextByIdx = <int, String>{
      for (final p in paragraphs) p.paragraphIdx: p.text,
    };
    final out = <SpeechSegment>[segments.first];
    for (int i = 1; i < segments.length; i++) {
      final prev = out.last;
      final curr = segments[i];
      final sameSpan = prev.chapterIdx == curr.chapterIdx &&
          prev.paragraphIdx == curr.paragraphIdx &&
          prev.roleName == curr.roleName &&
          prev.isDialogue == curr.isDialogue &&
          curr.startChar >= prev.endChar &&
          curr.startChar - prev.endChar <= 2;
      final mergedLen = curr.endChar - prev.startChar;
      final shouldMerge = sameSpan &&
          (prev.text.length < minChars || curr.text.length < minChars) &&
          mergedLen <= maxMergedChars;
      if (shouldMerge) {
        final pText = paraTextByIdx[prev.paragraphIdx];
        final mergedText = (pText != null &&
                prev.startChar >= 0 &&
                curr.endChar <= pText.length)
            ? pText.substring(prev.startChar, curr.endChar)
            : '${prev.text}${curr.text}';
        out[out.length - 1] = SpeechSegment(
          chapterIdx: prev.chapterIdx,
          paragraphIdx: prev.paragraphIdx,
          startChar: prev.startChar,
          endChar: curr.endChar,
          text: mergedText,
          roleName: prev.roleName,
          isDialogue: prev.isDialogue,
        );
      } else {
        out.add(curr);
      }
    }
    return out;
  }
}

class _SegmentAudioTag {
  final int nonce;
  final int queueIdx;
  final int durationMs;

  const _SegmentAudioTag({
    required this.nonce,
    required this.queueIdx,
    required this.durationMs,
  });
}

/// M3 多角色朗读调度器：
/// - 自动加载已下载的 Kokoro multi-lang v1.1 模型目录
/// - 生产者-消费者预缓冲（按音频时长动态向前缓冲，Android Kokoro 目标 >= 18s）
/// - 移动端优先通过 ConcatenatingAudioSource + 内存 WAV 流无缝衔接播放，消除句间 ExoPlayer 重建停顿
class TtsController extends StateNotifier<TtsPlaybackState> {
  static const String _enginePrefKey = 'tts_active_engine';
  final Ref _ref;
  TtsController(this._ref) : super(const TtsPlaybackState()) {
    _loadSavedEngine();
    _initThermalMonitor();
  }

  StreamSubscription<AppThermalState>? _thermalSub;

  void _initThermalMonitor() {
    ThermalMonitor.queryStateIfSupported().then((s) {
      if (s == null || !mounted) return;
      if (s != state.thermalState) {
        state = state.copyWith(thermalState: s);
      }
      _thermalSub = ThermalMonitor.changes.listen((next) {
        if (mounted && next != state.thermalState) {
          state = state.copyWith(thermalState: next);
        }
      });
    });
  }

  /// macOS Release 沙盒默认不申请 `network.server` 权限，避免 just_audio 代理 server 报权限错；
  /// iOS / Android / macOS Debug 直接走零落盘内存 WAV 流，其余情形回退无 fsync 临时文件。
  bool get _preferMemoryAudioSource =>
      Platform.isIOS || Platform.isAndroid || (Platform.isMacOS && kDebugMode);

  /// 移动端 Kokoro 单句上限控制在 55 字；Windows Qwen3 收窄至 48 字，
  /// 既避免超长句拖慢预取等待，又防止 40~48 字常规复句被拆出孤立短尾诱发笑声/叹气。
  int get _activeMaxSentenceChars {
    if ((Platform.isAndroid || Platform.isIOS) && state.engine == TtsEngineType.kokoroV11) {
      return 55;
    }
    if (Platform.isWindows && state.engine == TtsEngineType.qwen3CustomVoice) {
      return 48;
    }
    return RuleBasedRoleSplitter.maxSentenceChars;
  }

  /// 合并过短碎句：
  /// - Kokoro 全平台（< 18 字合并至 55 字），为时长预测器提供完整语境并减少切段
  /// - Windows Qwen3（< 20 字合并至 48 字），减少孤立短句触发副语言笑声/喘息，保持韵律连贯
  List<SpeechSegment> _normalizeQueueForEngine(
    List<SpeechSegment> segments,
    List<ParagraphNode> paragraphs,
  ) {
    if (state.engine == TtsEngineType.kokoroV11) {
      return RuleBasedRoleSplitter.mergeShortSegments(
        segments,
        paragraphs,
        minChars: 18,
        maxMergedChars: 55,
      );
    }
    if (Platform.isWindows && state.engine == TtsEngineType.qwen3CustomVoice) {
      return RuleBasedRoleSplitter.mergeShortSegments(
        segments,
        paragraphs,
        minChars: 20,
        maxMergedChars: 48,
      );
    }
    return segments;
  }

  /// 高低水位迟滞预缓冲预算：
  /// 攒满高水位后停止推理让大核深睡；高热时保持较宽水位（8s/20s）避免频繁唤醒，
  /// 并在补货句间插入短暂冷却。
  ({int lowMs, int highMs, int maxSegments}) get _prefetchBudget {
    if (state.thermalState.isHighThermalLoad) {
      return (lowMs: 8000, highMs: 20000, maxSegments: 6);
    }
    if ((Platform.isAndroid || Platform.isIOS) && state.engine == TtsEngineType.kokoroV11) {
      return (lowMs: 10000, highMs: 24000, maxSegments: 8);
    }
    return (lowMs: 6000, highMs: 12000, maxSegments: 2);
  }

  Future<void> _loadSavedEngine() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_enginePrefKey);
      if (saved == null || !mounted) return;
      final restored = saved == 'qwen3_06b'
          ? TtsEngineType.qwen3CustomVoice
          : TtsEngineType.kokoroV11;
      if (restored != state.engine) {
        final modelMgr = _ref.read(modelManagerProvider.notifier);
        await modelMgr.ensureInitialized();
        if (!mounted) return;
        final dir = modelMgr.getInstalledDirForEngine(restored.engineKey);
        if (dir != null || restored == TtsEngineType.kokoroV11) {
          state = state.copyWith(engine: restored);
        }
      }
    } catch (_) {
      // 测试环境或无 prefs 插件时保持默认引擎
    }
  }

  ReaderAudioHandler get _audioHandler => _ref.read(readerAudioHandlerProvider);
  AudioPlayer get _player => _audioHandler.player;
  String _currentBookTitle = '';
  String _currentChapterTitle = '';
  int _lastChapterIdx = 0;
  List<ParagraphNode> _lastParagraphs = const [];
  Future<void> Function()? _onChapterCompleted;
  List<SpeechSegment> _queue = const [];
  Map<String, BookRoleMapping> _roleMap = {};
  List<BookPronunciation> _pronunciations = const [];
  final Map<int, Future<Uint8List?>> _prefetchCache = {};
  final Set<String> _tempWavPaths = {};

  int _queueIndex = 0;
  int _sessionNonce = 0;
  int _prefetchVersion = 0;
  int? _loadedSegIndex;
  int? _loadedNonce;
  ConcatenatingAudioSource? _playlist;
  int? _activePlaylistNonce;
  int _lastEnqueuedQueueIdx = -1;
  final Map<int, int> _enqueuedDurationsMs = {};
  bool _isFillingGapless = false;
  bool _bufferBurstActive = true;
  bool _pausedByInterruption = false;
  DateTime? _pausedAt;
  bool _sleepFadingOut = false;
  Timer? _fadeTimer;
  Timer? _sleepFadeStartTimer;
  final List<String> _iosPerfRing = [];
  bool _iosPerfFlushInFlight = false;
  StreamSubscription<SequenceState?>? _seqStateSub;
  StreamSubscription<PlayerState>? _completionSub;
  Completer<void>? _completionCompleter;
  Timer? _fallbackTimer;
  Timer? _sleepTimer;
  Timer? _idleUnloadTimer;

  Future<void> _resetGaplessPlaylist() async {
    final seqSub = _seqStateSub;
    _seqStateSub = null;
    await seqSub?.cancel();
    _playlist = null;
    _activePlaylistNonce = null;
    _lastEnqueuedQueueIdx = -1;
    _enqueuedDurationsMs.clear();
    _bufferBurstActive = true;
  }

  Future<void> _cancelPendingCompletion() async {
    final sub = _completionSub;
    _completionSub = null;
    await sub?.cancel();
    final comp = _completionCompleter;
    _completionCompleter = null;
    if (comp != null && !comp.isCompleted) {
      comp.complete();
    }
  }

  Future<void> startFromParagraph({
    required String bookId,
    String bookTitle = '',
    String chapterTitle = '',
    required int chapterIdx,
    required List<ParagraphNode> paragraphs,
    required int startParagraphIdx,
    int startCharOffset = 0,
    Future<void> Function()? onChapterCompleted,
  }) async {
    final nonce = ++_sessionNonce;
    unawaited(RustTtsBridge.cancelSynthesis());
    _onChapterCompleted = onChapterCompleted;
    _currentBookTitle = bookTitle;
    _currentChapterTitle = chapterTitle;
    _idleUnloadTimer?.cancel();
    _fallbackTimer?.cancel();
    await _cancelPendingCompletion();
    await _resetGaplessPlaylist();
    _loadedSegIndex = null;
    _loadedNonce = null;
    _prefetchCache.clear();

    await _audioHandler.configureAudioSession();
    _audioHandler.onTogglePlayPause = togglePlayPause;
    _audioHandler.onSkipNext = skipNext;
    _audioHandler.onSkipPrev = skipPrevious;
    _audioHandler.onInterruptPause = _pauseFromInterruption;
    _audioHandler.onInterruptResume = _resumeFromInterruption;
    _pausedByInterruption = false;
    _pausedAt = null;
    _cancelFade();
    _sleepFadingOut = false;
    unawaited(_player.setVolume(1.0));
    await _player.stop();
    if (nonce != _sessionNonce) return;

    final engineKey = state.engine.engineKey;
    final modelMgr = _ref.read(modelManagerProvider.notifier);
    await modelMgr.ensureInitialized();
    if (nonce != _sessionNonce) return;
    final modelDir = modelMgr.getInstalledDirForEngine(engineKey);
    if (modelDir != null) {
      try {
        await RustTtsBridge.switchEngine(engineKind: engineKey, modelDir: modelDir);
      } catch (e) {
        if (nonce != _sessionNonce) return;
        state = state.copyWith(lastError: '加载语音模型失败：$e');
      }
    }
    if (nonce != _sessionNonce) return;

    final savedRoles = await AppDatabase.instance.listBookRoles(bookId);
    final savedPronunciations =
        await AppDatabase.instance.listBookPronunciations(bookId);
    if (nonce != _sessionNonce) return;
    _roleMap = {
      for (final r in savedRoles.where((e) => e.engineKind == engineKey)) r.roleName: r,
    };
    _pronunciations = savedPronunciations;

    _lastChapterIdx = chapterIdx;
    _lastParagraphs = paragraphs;
    final hasCustomRoles = _hasCustomRoles;
    final knownNames = <String>{
      for (final r in _roleMap.values) ...[r.roleName, ...r.aliases],
    };
    final builtQueue = _normalizeQueueForEngine(
      RuleBasedRoleSplitter.splitChapter(
        chapterIdx,
        paragraphs,
        knownRoles: knownNames,
        splitDialogue: hasCustomRoles,
        maxChars: _activeMaxSentenceChars,
      ),
      paragraphs,
    );
    _queue = builtQueue;
    if (_queue.isEmpty) return;

    final roles = hasCustomRoles
        ? _queue.map((s) => s.roleName).toSet().toList()
        : const <String>['旁白'];
    // 使用 <= endChar 且优先精确命中包含 startCharOffset 的句子，避免选中句末标点时跳过当前句
    _queueIndex = _queue.indexWhere((s) {
      if (s.paragraphIdx == startParagraphIdx &&
          startCharOffset >= s.startChar &&
          startCharOffset < s.endChar) {
        return true;
      }
      if (s.paragraphIdx == startParagraphIdx &&
          startCharOffset == s.endChar &&
          s.text.isNotEmpty) {
        return true;
      }
      return s.paragraphIdx > startParagraphIdx;
    });
    if (_queueIndex < 0) {
      _queueIndex =
          _queue.indexWhere((s) => s.paragraphIdx >= startParagraphIdx);
    }
    if (_queueIndex < 0) _queueIndex = 0;

    // 起播首句快速短切仅对 Kokoro 启用：Qwen3 在 10~24 字孤立短从句上易触发笑声/叹气并在首个逗号提前跳句
    if (state.engine == TtsEngineType.kokoroV11) {
      final fastStart = RuleBasedRoleSplitter.splitFirstForFastStart(
        _queue[_queueIndex],
        minChars: 14,
        maxChars: 32,
      );
      if (fastStart.length > 1) {
        _queue = [
          ..._queue.sublist(0, _queueIndex),
          ...fastStart,
          ..._queue.sublist(_queueIndex + 1),
        ];
      }
    }

    state = state.copyWith(
      isPlaying: true,
      isPaused: false,
      currentSegment: _queue[_queueIndex],
      detectedRoles: roles,
      activeBookId: bookId,
      activeBookTitle: bookTitle,
      clearError: true,
    );
    _playCurrent(nonce);
  }

  Future<void> reloadPronunciations(String bookId) async {
    if (!mounted) return;
    if (state.activeBookId != null && state.activeBookId != bookId) return;
    final rules = await AppDatabase.instance.listBookPronunciations(bookId);
    if (!mounted) return;
    if (state.activeBookId != null && state.activeBookId != bookId) return;
    _pronunciations = rules;
    _prefetchVersion++;
    _prefetchCache.clear();
    if (state.isPaused && state.activeBookId == bookId) {
      _loadedSegIndex = null;
      _loadedNonce = null;
      await _resetGaplessPlaylist();
    }
  }

  Future<void> reloadRoles(String bookId) async {
    if (!mounted) return;
    if (state.activeBookId != null && state.activeBookId != bookId) return;
    final engineKey = state.engine.engineKey;
    final prevHadCustom = _hasCustomRoles;
    final savedRoles = await AppDatabase.instance.listBookRoles(bookId);
    if (!mounted) return;
    if (state.activeBookId != null && state.activeBookId != bookId) return;
    _roleMap = {
      for (final r in savedRoles.where((e) => e.engineKind == engineKey)) r.roleName: r,
    };
    final nextHasCustom = _hasCustomRoles;
    _prefetchVersion++;
    _prefetchCache.clear();
    // 暂停期间改完角色音色后，必须先递增 _sessionNonce 再取消旧 completer 并重置加载态，
    // 否则续播时启动的新 _playCurrent 会唤醒挂起的旧 _playCurrent（同 nonce！）触发误推进提前跳句。
    if (state.isPaused && state.activeBookId == bookId) {
      _sessionNonce++;
      unawaited(RustTtsBridge.cancelSynthesis());
      _fallbackTimer?.cancel();
      await _cancelPendingCompletion();
      _loadedSegIndex = null;
      _loadedNonce = null;
      await _resetGaplessPlaylist();
    }

    // 当「单旁白模式 ↔ 多角色模式」切换且正在当前书朗读时，原地重建队列并保持阅读位置
    if (state.isActive &&
        state.activeBookId == bookId &&
        _lastParagraphs.isNotEmpty &&
        prevHadCustom != nextHasCustom) {
      final anchor = state.currentSegment;
      final knownNames = <String>{
        for (final r in _roleMap.values) ...[r.roleName, ...r.aliases],
      };
      final rebuilt = _normalizeQueueForEngine(
        RuleBasedRoleSplitter.splitChapter(
          _lastChapterIdx,
          _lastParagraphs,
          knownRoles: knownNames,
          splitDialogue: nextHasCustom,
          maxChars: _activeMaxSentenceChars,
        ),
        _lastParagraphs,
      );
      if (rebuilt.isNotEmpty) {
        _queue = rebuilt;
        if (anchor != null) {
          final nextIdx = _queue.indexWhere((s) =>
              (s.paragraphIdx == anchor.paragraphIdx &&
                  anchor.startChar >= s.startChar &&
                  anchor.startChar < s.endChar) ||
              s.paragraphIdx > anchor.paragraphIdx);
          _queueIndex = nextIdx >= 0 ? nextIdx : 0;
        } else {
          _queueIndex = 0;
        }
        state = state.copyWith(
          currentSegment: _queue[_queueIndex],
          detectedRoles: nextHasCustom
              ? _queue.map((s) => s.roleName).toSet().toList()
              : const ['旁白'],
        );
      }
    }
  }

  bool get _hasCustomRoles => _roleMap.values.any(
        (r) => r.roleType != 'narrator' && r.roleName != '旁白',
      );

  KokoroVoiceOption _resolveVoice(SpeechSegment seg) {
    final pool = state.engine == TtsEngineType.qwen3CustomVoice
        ? kQwen3CustomVoices
        : kKokoroVoices;
    final isQwen = state.engine == TtsEngineType.qwen3CustomVoice;
    KokoroVoiceOption pick(String voiceId) =>
        isQwen ? findQwen3VoiceById(voiceId) : findVoiceById(voiceId);

    // 纯旁白模式（未配置任何自定义角色）：从头到尾严格锁定唯一旁白标准音色
    if (!_hasCustomRoles) {
      final narrator = _roleMap['旁白'];
      return narrator != null ? pick(narrator.voiceId) : pool.first;
    }

    BookRoleMapping? mapping = _roleMap[seg.roleName];
    mapping ??= _roleMap.values
        .where((r) => r.aliases.contains(seg.roleName))
        .firstOrNull;
    if (mapping != null) {
      return pick(mapping.voiceId);
    }
    // 已配置角色但当前说话人未匹配时，统一回退「旁白」标准音色，不再随机乱换声音
    final fallbackRole = _roleMap['旁白'];
    return fallbackRole != null ? pick(fallbackRole.voiceId) : pool.first;
  }

  /// 确保当前引擎权重处于已加载态：防止暂停期因系统内存回收卸载后，续播时合成失败或无声。
  Future<bool> _ensureEngineLoaded() async {
    if (RustTtsBridge.isLoaded || RustTtsBridge.isPreviewMode) return true;
    final engineKey = state.engine.engineKey;
    final modelMgr = _ref.read(modelManagerProvider.notifier);
    await modelMgr.ensureInitialized();
    final modelDir = modelMgr.getInstalledDirForEngine(engineKey);
    if (modelDir == null) return false;
    return RustTtsBridge.switchEngine(
      engineKind: engineKey,
      modelDir: modelDir,
    );
  }

  /// 串行预取单个目标句：优先命中 12 MB LRU 内存缓存，严格保持最多 1 个在途 Rust 请求。
  Future<Uint8List?> _ensureSegmentAudio(int idx) {
    final existing = _prefetchCache[idx];
    if (existing != null) return existing;
    final seg = _queue[idx];
    final voice = _resolveVoice(seg);
    // Kokoro 与 Qwen3 均固定以 1.0x 甜点语速合成，由播放端 AVPlayer / ExoPlayer 保音高变速：
    // 音调/字距更稳，且切换倍速零重合成、直接命中 LRU 缓存。
    const double synthSpeed = 1.0;
    final spokenText = applyPronunciations(seg.text, _pronunciations);
    final cacheKey = TtsAudioLruCache.buildKey(
      engineKey: state.engine.engineKey,
      voiceId: voice.voiceId,
      speed: synthSpeed,
      enableDenoise: state.enableDenoise,
      text: spokenText,
    );
    final cached = TtsAudioLruCache.shared.get(cacheKey);
    if (cached != null) {
      final hit = Future<Uint8List?>.value(cached);
      _prefetchCache[idx] = hit;
      return hit;
    }
    final fut = () async {
      final ready = await _ensureEngineLoaded();
      if (!ready) return null;
      final sw = Stopwatch()..start();
      final bytes = await RustTtsBridge.synthesizeWav(
        text: spokenText,
        voiceId: voice.voiceId,
        speakerSid: voice.sid,
        speed: synthSpeed,
        enableDenoise: state.enableDenoise,
      );
      sw.stop();
      if (bytes != null && bytes.isNotEmpty) {
        TtsAudioLruCache.shared.put(cacheKey, bytes);
        if (Platform.isAndroid || Platform.isIOS || kDebugMode) {
          final durMs = TtsAudioLruCache.estimateWavDurationMs(bytes);
          final rtf = durMs > 0 ? sw.elapsedMilliseconds / durMs : 0.0;
          final line =
              '[TTS] seg=#$idx chars=${seg.text.length} dur=${durMs}ms '
              'synth=${sw.elapsedMilliseconds}ms rtf=${rtf.toStringAsFixed(3)} '
              'thermal=${state.thermalState.name}';
          debugPrint(line);
          if (Platform.isIOS) {
            _recordIosPerfLine(line);
          }
        }
      }
      return bytes;
    }();
    _prefetchCache[idx] = fut;
    return fut;
  }

  /// 串行向前缓冲（常规 2 句，Windows Qwen3 缓冲 3 句，设备高热负载时降为 1 句）
  void _prefetchNextIfIdle(
    int nextIdx,
    int nonce, {
    int? remaining,
    int? version,
  }) {
    final v = version ?? _prefetchVersion;
    final defaultAhead =
        Platform.isWindows && state.engine == TtsEngineType.qwen3CustomVoice
            ? 4
            : 2;
    final left =
        remaining ?? (state.thermalState.isHighThermalLoad ? 1 : defaultAhead);
    if (left <= 0 || v != _prefetchVersion) return;
    if (nonce != _sessionNonce || !state.isPlaying || state.isSwitchingEngine) {
      return;
    }
    if (nextIdx >= _queue.length) return;
    final fut = _ensureSegmentAudio(nextIdx);
    fut.then((_) {
      _prefetchNextIfIdle(nextIdx + 1, nonce, remaining: left - 1, version: v);
    }, onError: (_) {});
  }

  /// 持续按时长目标将后续 WAV 串行追加进实时播放中的 ConcatenatingAudioSource，
  /// 保证 ExoPlayer / AVPlayer 句间零重建、零停顿无缝衔接。
  Future<void> _fillGaplessBuffer(int nonce) async {
    if (_isFillingGapless) return;
    _isFillingGapless = true;
    try {
      while (mounted &&
          nonce == _sessionNonce &&
          state.isPlaying &&
          !state.isSwitchingEngine &&
          _activePlaylistNonce == nonce &&
          _playlist != null) {
        final v = _prefetchVersion;
        final nextIdx = _lastEnqueuedQueueIdx + 1;
        if (nextIdx >= _queue.length) break;

        final budget = _prefetchBudget;
        int aheadCount = 0;
        int aheadDurationMs = 0;
        for (final entry in _enqueuedDurationsMs.entries) {
          if (entry.key > _queueIndex) {
            aheadCount++;
            aheadDurationMs += entry.value;
          }
        }
        // 高低水位迟滞控制：未进入补货态且缓冲高于低水位时直接休眠，避免频繁唤醒 CPU
        if (!_bufferBurstActive) {
          if (aheadCount >= 1 && aheadDurationMs > budget.lowMs) {
            break;
          }
          _bufferBurstActive = true;
        }
        if (aheadCount >= budget.maxSegments ||
            (aheadCount >= 1 && aheadDurationMs >= budget.highMs)) {
          _bufferBurstActive = false;
          break;
        }
        // 高热且缓冲余量仍充足时主动微休眠，让 SoC 降频散热而非背靠背冲刺
        if (state.thermalState.isHighThermalLoad && aheadDurationMs >= 8000) {
          await Future<void>.delayed(const Duration(milliseconds: 350));
          if (!mounted ||
              nonce != _sessionNonce ||
              !state.isPlaying ||
              state.isSwitchingEngine ||
              _activePlaylistNonce != nonce ||
              _playlist == null) {
            break;
          }
        }

        Uint8List? bytes;
        try {
          bytes = await _ensureSegmentAudio(nextIdx);
        } catch (e) {
          if (nonce == _sessionNonce && state.isPlaying) {
            debugPrint('[TTS] prefetch seg=#$nextIdx failed: $e');
          }
          break;
        }
        if (!mounted ||
            nonce != _sessionNonce ||
            !state.isPlaying ||
            state.isSwitchingEngine ||
            _activePlaylistNonce != nonce ||
            _playlist == null ||
            v != _prefetchVersion) {
          break;
        }
        if (bytes == null || bytes.isEmpty) break;

        final durMs = TtsAudioLruCache.estimateWavDurationMs(bytes);
        final tag = _SegmentAudioTag(
          nonce: nonce,
          queueIdx: nextIdx,
          durationMs: durMs,
        );
        try {
          await _prunePlayedPlaylistPrefix(nonce);
          if (!mounted ||
              nonce != _sessionNonce ||
              !state.isPlaying ||
              _activePlaylistNonce != nonce ||
              _playlist == null) {
            break;
          }
          await _playlist!.add(MemoryWavAudioSource(bytes, tag: tag));
          _lastEnqueuedQueueIdx = nextIdx;
          _enqueuedDurationsMs[nextIdx] = durMs;
        } catch (e) {
          debugPrint('[TTS] playlist.add seg=#$nextIdx failed: $e');
          break;
        }
      }
    } finally {
      _isFillingGapless = false;
    }
  }

  Future<void> _prunePlayedPlaylistPrefix(int nonce) async {
    final playlist = _playlist;
    if (playlist == null || _activePlaylistNonce != nonce) return;
    final currentIdx = _player.currentIndex ?? 0;
    if (currentIdx < 12) return;
    final removeCount = 8;
    try {
      await playlist.removeRange(0, removeCount);
    } catch (_) {
      // 忽略边界竞态
    }
  }

  Future<void> _playCurrentGapless(int nonce, int startIdx, Uint8List firstWav) async {
    await _cancelPendingCompletion();
    await _resetGaplessPlaylist();
    await _player.stop();
    if (nonce != _sessionNonce || !state.isPlaying) return;

    final firstDurMs = TtsAudioLruCache.estimateWavDurationMs(firstWav);
    final playlist = ConcatenatingAudioSource(
      useLazyPreparation: false,
      children: [
        MemoryWavAudioSource(
          firstWav,
          tag: _SegmentAudioTag(
            nonce: nonce,
            queueIdx: startIdx,
            durationMs: firstDurMs,
          ),
        ),
      ],
    );
    _playlist = playlist;
    _activePlaylistNonce = nonce;
    _lastEnqueuedQueueIdx = startIdx;
    _enqueuedDurationsMs
      ..clear()
      ..[startIdx] = firstDurMs;

    Duration? duration;
    duration = await _player.setAudioSource(
      playlist,
      initialIndex: 0,
      initialPosition: Duration.zero,
    );
    if (nonce != _sessionNonce || !state.isPlaying) return;
    await _player.setSpeed(state.speed);
    if (nonce != _sessionNonce || !state.isPlaying) return;
    _loadedSegIndex = startIdx;
    _loadedNonce = nonce;

    final startSeg = _queue[startIdx];
    state = state.copyWith(currentSegment: startSeg);
    _audioHandler.updateNowPlaying(
      bookTitle: _currentBookTitle,
      chapterTitle: _currentChapterTitle,
      roleName: startSeg.roleName,
      playing: true,
      duration: duration,
    );

    _seqStateSub = _player.sequenceStateStream.listen((seqState) {
      if (nonce != _sessionNonce ||
          !state.isPlaying ||
          state.isSwitchingEngine ||
          _activePlaylistNonce != nonce) {
        return;
      }
      final tag = seqState?.currentSource?.tag;
      if (tag is! _SegmentAudioTag || tag.nonce != nonce) return;
      if (tag.queueIdx != _queueIndex && tag.queueIdx < _queue.length) {
        _queueIndex = tag.queueIdx;
        _loadedSegIndex = tag.queueIdx;
        _loadedNonce = nonce;
        _prefetchCache.removeWhere((k, _) => k < _queueIndex);
        _enqueuedDurationsMs.removeWhere((k, _) => k < _queueIndex);
        final seg = _queue[_queueIndex];
        state = state.copyWith(currentSegment: seg);
        _audioHandler.updateNowPlaying(
          bookTitle: _currentBookTitle,
          chapterTitle: _currentChapterTitle,
          roleName: seg.roleName,
          playing: true,
          duration: Duration(milliseconds: tag.durationMs),
        );
        unawaited(_fillGaplessBuffer(nonce));
      }
    });

    final completer = Completer<void>();
    _completionCompleter = completer;
    bool seenActive = false;
    _completionSub = _player.playerStateStream.listen((ps) {
      if (ps.processingState == ProcessingState.ready ||
          ps.processingState == ProcessingState.buffering ||
          ps.processingState == ProcessingState.loading) {
        seenActive = true;
      } else if (ps.processingState == ProcessingState.completed &&
          (seenActive || _player.position > Duration.zero)) {
        if (!completer.isCompleted) completer.complete();
      }
    });

    unawaited(_player.play());
    unawaited(_fillGaplessBuffer(nonce));
    await completer.future;
    await _cancelPendingCompletion();
    await _resetGaplessPlaylist();

    if (nonce != _sessionNonce ||
        !state.isPlaying ||
        state.isSwitchingEngine) {
      return;
    }
    // 若队列末尾尚有未合成完的句子（如高速倍速或降频导致的短暂饥饿），无缝续接下一句
    _advance(nonce);
  }

  Future<void> _playCurrent(int nonce) async {
    if (nonce != _sessionNonce || !state.isPlaying || _queueIndex >= _queue.length) return;

    final seg = _queue[_queueIndex];
    Uint8List? wavBytes;
    try {
      wavBytes = await _ensureSegmentAudio(_queueIndex);
    } catch (e) {
      if (nonce != _sessionNonce || !state.isPlaying) return;
      if (!e.toString().contains('Synthesis cancelled')) {
        state = state.copyWith(lastError: '语音合成失败：$e');
      }
    }
    if (nonce != _sessionNonce || !state.isPlaying) return;

    if (wavBytes != null && wavBytes.isNotEmpty) {
      try {
        final playingIdx = _queueIndex;
        if (_preferMemoryAudioSource) {
          try {
            await _playCurrentGapless(nonce, playingIdx, wavBytes);
            return;
          } catch (e) {
            debugPrint('[TTS] gapless fallback to temp file: $e');
            await _resetGaplessPlaylist();
            if (nonce != _sessionNonce || !state.isPlaying) return;
          }
        }
        String? wavPath;

        // 非内存流模式（如 macOS Release）：必须先 stop 再加载新源，避免 just_audio 提前跳句
        await _cancelPendingCompletion();
        await _player.stop();
        if (nonce != _sessionNonce || !state.isPlaying) return;

        final tmpDir = await getTemporaryDirectory();
        wavPath = p.join(tmpDir.path, 'tts_seg_${nonce}_$playingIdx.wav');
        await File(wavPath).writeAsBytes(wavBytes, flush: Platform.isWindows);
        _tempWavPaths.add(wavPath);
        if (nonce != _sessionNonce || !state.isPlaying) return;
        final duration = await _player.setFilePath(
          wavPath,
          initialPosition: Duration.zero,
        );
        if (nonce != _sessionNonce || !state.isPlaying) return;
        await _player.setSpeed(state.speed);
        if (nonce != _sessionNonce || !state.isPlaying) return;
        _loadedSegIndex = playingIdx;
        _loadedNonce = nonce;

        final effectiveSpeed =
            state.engine == TtsEngineType.qwen3CustomVoice ? state.speed : 1.0;
        final isQwenWin =
            Platform.isWindows && state.engine == TtsEngineType.qwen3CustomVoice;
        final wavDurMs = TtsAudioLruCache.estimateWavDurationMs(wavBytes);
        final mediaDurMs =
            (duration != null && duration.inMilliseconds > wavDurMs)
                ? duration.inMilliseconds
                : wavDurMs;
        final expectedWallMs =
            (mediaDurMs / effectiveSpeed.clamp(0.5, 3.0)).round().clamp(0, 60000);
        // 严格防提前跳句与吞尾字：
        // 1. 墙钟计时锚定到真实起播（首个 position > 0 或 playing 活跃态），消除 Windows libmpv
        //    在 Qwen3 高 CPU 占用下打开 WASAPI 音频设备时的 200~600ms 启动偏差；
        // 2. 进度达到 >= 96%（或无进度 tick 时墙钟 >= 100% 预计时长）才采信 completed；
        // 3. 若 libmpv 提前报 completed，用剩余预计时长 + 450ms safetyTimer 兜底；
        // 4. Windows 下保留 380ms（Qwen3）/ 220ms（Kokoro）排空缓冲后再 stop() 销毁 mpv 实例。
        final minPosMs = (mediaDurMs * 0.96).round();
        final drainMs = isQwenWin ? 380 : 220;
        DateTime? playbackStartedAt;
        final invokedPlayAt = DateTime.now();
        bool playCalled = false;
        Duration lastPos = Duration.zero;
        Timer? drainTimer;
        Timer? safetyTimer;
        Timer? prefetchDelayTimer;
        final posSub = _player.positionStream.listen((p) {
          // 忽略 play() 尚未调用前残留的上一句 positionSubject 历史值
          if (!playCalled) return;
          final sinceCallMs =
              DateTime.now().difference(invokedPlayAt).inMilliseconds;
          if (p > Duration.zero && p.inMilliseconds <= sinceCallMs * 3 + 600) {
            playbackStartedAt ??= DateTime.now();
            if (p > lastPos) lastPos = p;
          }
        });

        final completer = Completer<void>();
        _completionCompleter = completer;
        bool seenActive = false;
        bool earlyCompleted = false;
        void finishSegment() {
          drainTimer?.cancel();
          safetyTimer?.cancel();
          if (!completer.isCompleted) {
            completer.complete();
          }
        }

        _completionSub = _player.playerStateStream.listen((ps) {
          if (ps.processingState == ProcessingState.ready ||
              ps.processingState == ProcessingState.buffering ||
              ps.processingState == ProcessingState.loading) {
            seenActive = true;
            if (playCalled &&
                ps.playing &&
                ps.processingState == ProcessingState.ready) {
              playbackStartedAt ??= DateTime.now();
            }
          } else if (ps.processingState == ProcessingState.completed &&
              (seenActive || lastPos > Duration.zero)) {
            final startAnchor = playbackStartedAt;
            final elapsedMs = startAnchor != null
                ? DateTime.now().difference(startAnchor).inMilliseconds
                : 0;
            final posFinished = lastPos.inMilliseconds >= minPosMs;
            final wallGuardOk =
                startAnchor != null && elapsedMs >= (expectedWallMs * 0.90).round();
            final wallFinished =
                startAnchor != null && elapsedMs >= expectedWallMs;
            final playedEnough = mediaDurMs <= 400 ||
                (lastPos > Duration.zero
                    ? (wallGuardOk && (posFinished || elapsedMs >= expectedWallMs + 150))
                    : wallFinished);
            if (playedEnough) {
              if (Platform.isWindows) {
                drainTimer ??= Timer(
                  Duration(milliseconds: drainMs),
                  finishSegment,
                );
              } else {
                finishSegment();
              }
            } else {
              earlyCompleted = true;
              final remainMs = (expectedWallMs - elapsedMs).clamp(120, 30000);
              safetyTimer ??= Timer(
                Duration(milliseconds: remainMs + 450),
                finishSegment,
              );
            }
          }
        });

        // 与实际起播严格同步更新当前高亮句与系统播控标题，避免 Qwen 合成等待期间提前跳到下一句
        state = state.copyWith(currentSegment: seg);
        _audioHandler.updateNowPlaying(
          bookTitle: _currentBookTitle,
          chapterTitle: _currentChapterTitle,
          roleName: seg.roleName,
          playing: true,
          duration: duration,
        );
        playCalled = true;
        unawaited(_player.play());
        // Windows Qwen3 延迟 300ms 再启动下一句预取，让 libmpv/WASAPI 无争抢完成起播开流
        if (isQwenWin) {
          prefetchDelayTimer = Timer(const Duration(milliseconds: 300), () {
            if (nonce == _sessionNonce && state.isPlaying && !completer.isCompleted) {
              _prefetchNextIfIdle(_queueIndex + 1, nonce);
            }
          });
        } else {
          _prefetchNextIfIdle(_queueIndex + 1, nonce);
        }
        try {
          await completer.future;
        } finally {
          prefetchDelayTimer?.cancel();
          drainTimer?.cancel();
          safetyTimer?.cancel();
          await posSub.cancel();
          if (kDebugMode && isQwenWin) {
            final elapsed = playbackStartedAt != null
                ? DateTime.now().difference(playbackStartedAt!).inMilliseconds
                : 0;
            debugPrint(
              '[TTS-END] seg=#$playingIdx wav=${wavDurMs}ms dur=${mediaDurMs}ms '
              'lastPos=${lastPos.inMilliseconds}ms elapsed=${elapsed}ms early=$earlyCompleted',
            );
          }
        }
        await _cancelPendingCompletion();
        _deleteTempFile(wavPath);

        if (nonce != _sessionNonce ||
            !state.isPlaying ||
            state.isSwitchingEngine) {
          return;
        }
        _advance(nonce);
      } catch (e) {
        if (nonce != _sessionNonce || !state.isPlaying) return;
        state = state.copyWith(lastError: '音频播放失败：$e');
        final ms = ((seg.text.length / 5.0) * 1000 / state.speed).clamp(1200, 9000).round();
        _fallbackTimer?.cancel();
        _fallbackTimer = Timer(Duration(milliseconds: ms), () => _advance(nonce));
      }
    } else {
      // 未编译 FRB 动态库时的平滑无声时序预览，确保 UI 与多角色高亮完整可测
      state = state.copyWith(currentSegment: seg);
      final ms = ((seg.text.length / 5.0) * 1000 / state.speed).clamp(1200, 9000).round();
      _fallbackTimer?.cancel();
      _fallbackTimer = Timer(Duration(milliseconds: ms), () => _advance(nonce));
    }
  }

  void _advance(int nonce) {
    if (nonce != _sessionNonce || !state.isPlaying) return;
    _prefetchCache.removeWhere((k, _) => k <= _queueIndex);
    if (_queueIndex + 1 < _queue.length) {
      _queueIndex++;
      // 不在此处提前更新 currentSegment：待下一句合成并真正开始播放时再同步切换高亮，
      // 彻底消除 Qwen3 合成等待期「显示已读下一句、声音仍是上一句」的错位。
      _playCurrent(nonce);
    } else if (!state.stopAfterCurrentChapter && _onChapterCompleted != null) {
      _onChapterCompleted!.call();
    } else {
      stop();
    }
  }

  void _pauseFromInterruption() {
    if (!state.isPlaying) return;
    _pausedByInterruption = true;
    togglePlayPause(fromInterruption: true);
  }

  void _resumeFromInterruption() {
    if (!_pausedByInterruption || !state.isPaused) return;
    _pausedByInterruption = false;
    togglePlayPause(fromInterruption: true);
  }

  void _recordIosPerfLine(String line) {
    final ts = DateTime.now().toIso8601String();
    _iosPerfRing.add('$ts $line');
    if (_iosPerfRing.length > 200) {
      _iosPerfRing.removeRange(0, _iosPerfRing.length - 200);
    }
    if (_iosPerfFlushInFlight) return;
    _iosPerfFlushInFlight = true;
    final snapshot = _iosPerfRing.join('\n');
    unawaited(() async {
      try {
        final docs = await getApplicationDocumentsDirectory();
        final file = File(p.join(docs.path, 'tts_perf.log'));
        await file.writeAsString('$snapshot\n', flush: false);
      } catch (_) {
        // 忽略诊断日志写入异常
      } finally {
        _iosPerfFlushInFlight = false;
      }
    }());
  }

  void clearError() {
    if (state.lastError != null) {
      state = state.copyWith(clearError: true);
    }
  }

  void _cancelFade() {
    _fadeTimer?.cancel();
    _fadeTimer = null;
  }

  /// 平滑音量渐变（用于恢复播放 300ms 渐入与睡眠定时最后 30s 渐弱）
  void _rampVolume({
    required double from,
    required double to,
    required Duration duration,
    int steps = 6,
  }) {
    _cancelFade();
    final safeSteps = steps.clamp(1, 60);
    final stepMs = (duration.inMilliseconds / safeSteps).round().clamp(16, 2000);
    int tick = 0;
    unawaited(_player.setVolume(from.clamp(0.0, 1.0)));
    _fadeTimer = Timer.periodic(Duration(milliseconds: stepMs), (timer) {
      tick++;
      final progress = (tick / safeSteps).clamp(0.0, 1.0);
      final vol = from + (to - from) * progress;
      unawaited(_player.setVolume(vol.clamp(0.0, 1.0)));
      if (tick >= safeSteps || !mounted) {
        timer.cancel();
        if (_fadeTimer == timer) _fadeTimer = null;
      }
    });
  }

  void togglePlayPause({bool fromInterruption = false}) {
    if (!state.isActive) return;
    final resumingFromInterruption = fromInterruption && _pausedByInterruption;
    if (!fromInterruption) {
      _pausedByInterruption = false;
    }
    final seg = state.currentSegment;
    if (state.isPlaying) {
      _fallbackTimer?.cancel();
      _cancelFade();
      _pausedAt = DateTime.now();
      _player.pause();
      state = state.copyWith(isPlaying: false, isPaused: true);
      if (seg != null) {
        _audioHandler.updateNowPlaying(
          bookTitle: _currentBookTitle,
          chapterTitle: _currentChapterTitle,
          roleName: seg.roleName,
          playing: false,
        );
      }
    } else {
      final pausedFor = _pausedAt != null
          ? DateTime.now().difference(_pausedAt!)
          : Duration.zero;
      _pausedAt = null;
      // 智能听觉回溯：暂停超过 10 分钟或从系统来电/闹钟中断恢复时，回退至句首并 300ms 渐入
      final shouldSmartRewind =
          resumingFromInterruption || pausedFor >= const Duration(minutes: 10);

      state = state.copyWith(isPlaying: true, isPaused: false);
      if (seg != null) {
        _audioHandler.updateNowPlaying(
          bookTitle: _currentBookTitle,
          chapterTitle: _currentChapterTitle,
          roleName: seg.roleName,
          playing: true,
          duration: _player.duration,
        );
      }
      // 同一句暂停后直接从当前位置续播（满足智能回溯条件时回到句首渐入）
      if (_loadedSegIndex == _queueIndex &&
          _loadedNonce == _sessionNonce &&
          _player.processingState != ProcessingState.idle &&
          _player.processingState != ProcessingState.completed) {
        if (shouldSmartRewind) {
          final curIdx = _player.currentIndex;
          unawaited(
            curIdx != null
                ? _player.seek(Duration.zero, index: curIdx)
                : _player.seek(Duration.zero),
          );
          if (!_sleepFadingOut) {
            _rampVolume(
              from: 0.0,
              to: 1.0,
              duration: const Duration(milliseconds: 300),
              steps: 6,
            );
          }
        }
        unawaited(_player.play());
        if (_playlist != null && _activePlaylistNonce == _sessionNonce) {
          unawaited(_fillGaplessBuffer(_sessionNonce));
        }
      } else {
        if (shouldSmartRewind && !_sleepFadingOut) {
          _rampVolume(
            from: 0.0,
            to: 1.0,
            duration: const Duration(milliseconds: 300),
            steps: 6,
          );
        }
        // 先递增 _sessionNonce 再取消旧 completer，杜绝旧 _playCurrent 与新 _playCurrent 同 nonce 竞争跳句
        final resumeNonce = ++_sessionNonce;
        _fallbackTimer?.cancel();
        unawaited(_cancelPendingCompletion());
        _playCurrent(resumeNonce);
      }
    }
  }

  void skipNext() {
    if (_queueIndex + 1 < _queue.length) {
      // 必须先递增 _sessionNonce 再取消 completer，避免旧 _playCurrent 被唤醒后误推进
      _sessionNonce++;
      unawaited(RustTtsBridge.cancelSynthesis());
      _fallbackTimer?.cancel();
      _cancelPendingCompletion();
      unawaited(_resetGaplessPlaylist());
      _loadedSegIndex = null;
      _player.stop();
      _queueIndex++;
      _prefetchCache.removeWhere((k, _) => k < _queueIndex);
      state = state.copyWith(currentSegment: _queue[_queueIndex]);
      if (state.isPlaying) _playCurrent(_sessionNonce);
    }
  }

  void skipPrevious() {
    if (_queueIndex > 0) {
      _sessionNonce++;
      unawaited(RustTtsBridge.cancelSynthesis());
      _fallbackTimer?.cancel();
      _cancelPendingCompletion();
      unawaited(_resetGaplessPlaylist());
      _loadedSegIndex = null;
      _player.stop();
      _queueIndex--;
      state = state.copyWith(currentSegment: _queue[_queueIndex]);
      if (state.isPlaying) _playCurrent(_sessionNonce);
    }
  }

  void setSpeed(double speed) {
    final clamped = speed.clamp(0.7, 2.0);
    state = state.copyWith(speed: clamped);
    // Kokoro 与 Qwen3 统一由播放端保音高变速，无需清空预取队列或重合成
    unawaited(_player.setSpeed(clamped));
  }

  Future<bool> setEngine(TtsEngineType engine, {String? bookId}) async {
    if (state.isSwitchingEngine) return false;
    final engineKey = engine.engineKey;
    final modelMgr = _ref.read(modelManagerProvider.notifier);
    await modelMgr.ensureInitialized();
    final modelDir = modelMgr.getInstalledDirForEngine(engineKey);
    if (modelDir == null && !RustTtsBridge.isPreviewMode) {
      state = state.copyWith(
        lastError: '尚未下载 ${engine.displayName} 模型，请先前往模型中心下载',
      );
      return false;
    }

    final wasPlaying = state.isPlaying;
    final wasActive = state.isActive;
    final previousEngine = state.engine;
    final targetBookId = bookId ?? state.activeBookId;

    // 必须同步递增 _sessionNonce，阻止 _cancelPendingCompletion() 唤醒旧 _playCurrent 误推进并重新拉起旧引擎预取
    final switchNonce = ++_sessionNonce;
    unawaited(RustTtsBridge.cancelSynthesis());
    state = state.copyWith(isSwitchingEngine: true, clearError: true);
    _fallbackTimer?.cancel();
    _prefetchCache.clear();

    bool switched = false;
    try {
      if (wasActive) {
        await _cancelPendingCompletion();
        await _resetGaplessPlaylist();
        _loadedSegIndex = null;
        _loadedNonce = null;
        try {
          await _player.stop().timeout(const Duration(seconds: 2));
        } catch (_) {
          // 忽略播放器停止超时/异常，避免卡死切换态导致播放按钮永远旋转
        }
      }

      if (modelDir != null) {
        try {
          final ok = await RustTtsBridge.switchEngine(
            engineKind: engineKey,
            modelDir: modelDir,
          );
          if (!ok) {
            state = state.copyWith(
              engine: previousEngine,
              lastError: '切换至 ${engine.shortLabel} 失败：引擎返回未就绪',
            );
            return false;
          }
        } catch (e) {
          // 加载失败时回滚至原引擎状态，避免界面显示与实际引擎不一致
          state = state.copyWith(
            engine: previousEngine,
            lastError: '切换至 ${engine.shortLabel} 失败：$e',
          );
          return false;
        }
      }

      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_enginePrefKey, engineKey);
      } catch (_) {
        // 忽略持久化异常
      }

      state = state.copyWith(engine: engine);
      if (targetBookId != null) {
        await reloadRoles(targetBookId);
      } else {
        _roleMap = {};
      }
      switched = true;
      return true;
    } finally {
      if (mounted) {
        state = state.copyWith(isSwitchingEngine: false);
      }
      // 朗读中热切换成功：立刻用新引擎从当前句继续播报
      if (mounted &&
          switched &&
          switchNonce == _sessionNonce &&
          wasPlaying &&
          _queue.isNotEmpty &&
          _queueIndex < _queue.length) {
        _playCurrent(_sessionNonce);
      }
    }
  }

  void toggleDenoise() {
    state = state.copyWith(enableDenoise: !state.enableDenoise);
    _prefetchVersion++;
    _prefetchCache.clear();
    if (_playlist != null && state.isPlaying) {
      _sessionNonce++;
      _fallbackTimer?.cancel();
      _cancelPendingCompletion();
      unawaited(_resetGaplessPlaylist());
      _loadedSegIndex = null;
      _player.stop();
      _playCurrent(_sessionNonce);
    }
  }

  void setStopAfterCurrentChapter(bool enabled) {
    _cancelSleepTimersAndRestoreVolume();
    state = state.copyWith(stopAfterCurrentChapter: enabled, clearSleepTimer: true);
  }

  void _cancelSleepTimersAndRestoreVolume() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepFadeStartTimer?.cancel();
    _sleepFadeStartTimer = null;
    if (_sleepFadingOut) {
      _sleepFadingOut = false;
      _cancelFade();
      unawaited(_player.setVolume(1.0));
    }
  }

  void setSleepTimer(int? minutes) {
    _cancelSleepTimersAndRestoreVolume();
    if (minutes == null) {
      state = state.copyWith(clearSleepTimer: true);
      return;
    }
    final totalDuration = Duration(minutes: minutes);
    const fadeWindow = Duration(seconds: 30);
    state = state.copyWith(sleepTimerMinutes: minutes);
    if (totalDuration > fadeWindow) {
      _sleepFadeStartTimer = Timer(totalDuration - fadeWindow, () {
        if (!mounted || !state.isActive) return;
        _sleepFadingOut = true;
        _rampVolume(from: 1.0, to: 0.0, duration: fadeWindow, steps: 30);
      });
    } else {
      _sleepFadingOut = true;
      _rampVolume(from: 1.0, to: 0.0, duration: totalDuration, steps: 15);
    }
    _sleepTimer = Timer(totalDuration, stop);
  }

  void stopIfBook(String bookId) {
    if (!mounted) return;
    if (state.isActive && state.activeBookId == bookId) {
      stop();
    }
  }

  void stop() {
    // 先递增 _sessionNonce，阻止取消 completion 后旧 _playCurrent 误触发下一句
    _sessionNonce++;
    unawaited(RustTtsBridge.cancelSynthesis());
    _fallbackTimer?.cancel();
    _cancelSleepTimersAndRestoreVolume();
    _cancelFade();
    _pausedAt = null;
    unawaited(_player.setVolume(1.0));
    _cancelPendingCompletion();
    unawaited(_resetGaplessPlaylist());
    _loadedSegIndex = null;
    _loadedNonce = null;
    _pausedByInterruption = false;
    _audioHandler.stop();
    _prefetchCache.clear();
    state = state.copyWith(
      isPlaying: false,
      isPaused: false,
      clearSegment: true,
      clearSleepTimer: true,
      clearActiveBook: true,
      stopAfterCurrentChapter: false,
    );
    _cleanupTempWavFiles();
    // 停止听书后按引擎体量定时释放 Rust 模型权重，降低后台内存占用与发热：
    // Qwen3（~2.49GB，重载仅 ~450ms）闲置 60s 释放；Kokoro（~348MB）闲置 120s 释放
    _idleUnloadTimer?.cancel();
    final idleDelay = state.engine == TtsEngineType.qwen3CustomVoice
        ? const Duration(seconds: 60)
        : const Duration(seconds: 120);
    _idleUnloadTimer = Timer(idleDelay, () {
      RustTtsBridge.unload();
    });
  }

  Future<void> _deleteTempFile(String path) async {
    _tempWavPaths.remove(path);
    try {
      final f = File(path);
      if (await f.exists()) {
        await f.delete();
      }
    } catch (_) {
      // 忽略临时文件清理异常
    }
  }

  Future<void> _cleanupTempWavFiles() async {
    final paths = _tempWavPaths.toList();
    _tempWavPaths.clear();
    for (final path in paths) {
      try {
        final f = File(path);
        if (await f.exists()) {
          await f.delete();
        }
      } catch (_) {
        // 测试或无临时目录环境忽略清理异常
      }
    }
  }

  @override
  void dispose() {
    _thermalSub?.cancel();
    _fallbackTimer?.cancel();
    _sleepTimer?.cancel();
    _sleepFadeStartTimer?.cancel();
    _cancelFade();
    _cancelPendingCompletion();
    _seqStateSub?.cancel();
    _idleUnloadTimer?.cancel();
    _cleanupTempWavFiles();
    super.dispose();
  }
}

final ttsControllerProvider =
    StateNotifierProvider<TtsController, TtsPlaybackState>(
  (ref) => TtsController(ref),
);
