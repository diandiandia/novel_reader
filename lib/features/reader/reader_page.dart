import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui';
import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';
import '../../core/database/app_database.dart';
import '../../core/i18n/app_locale.dart';
import '../../core/models/book_models.dart';
import '../../core/platform/interaction_mode.dart';
import '../../core/platform/screen_awake.dart';
import '../../core/platform/system_dictionary.dart';
import '../../core/theme/reader_fonts.dart';
import '../../core/theme/reader_theme.dart';
import '../model_manager/model_manager_page.dart';
import '../model_manager/model_manager_service.dart';
import '../settings/settings_page.dart';
import '../tts_player/role_voice_sheet.dart';
import '../tts_player/tts_controller.dart';
import 'pagination/pagination_engine.dart';

class ReaderPage extends ConsumerStatefulWidget {
  final Book book;

  const ReaderPage({super.key, required this.book});

  @override
  ConsumerState<ReaderPage> createState() => _ReaderPageState();
}

enum _SearchScope { chapter, book }

class _SearchMatch {
  final int pageIndex;
  final int paragraphIdx;
  final int startOffset;
  final int endOffset;

  const _SearchMatch({
    required this.pageIndex,
    required this.paragraphIdx,
    required this.startOffset,
    required this.endOffset,
  });
}

class _BookSearchResult {
  final int chapterIdx;
  final String chapterTitle;
  final int paragraphIdx;
  final String snippet;
  final int matchStartInSnippet;
  final int matchLength;

  const _BookSearchResult({
    required this.chapterIdx,
    required this.chapterTitle,
    required this.paragraphIdx,
    required this.snippet,
    required this.matchStartInSnippet,
    required this.matchLength,
  });
}

class _ReaderPageState extends ConsumerState<ReaderPage>
    with WidgetsBindingObserver {
  static const _uuid = Uuid();
  final FocusNode _keyboardFocus = FocusNode();
  final GlobalKey _readerAreaKey = GlobalKey();
  final GlobalKey _bottomBarKey = GlobalKey();
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  late final TtsController _ttsNotifier;

  List<Map<String, Object?>> _toc = [];
  ChapterRecord? _chapter;
  List<ParagraphNode> _paragraphs = [];
  List<BookAnnotation> _annotations = [];
  List<RenderedPage> _pages = [];

  int _chapterIdx = 0;
  int _pageIndex = 0;
  int _pendingTargetParagraphIdx = 0;
  bool _pendingOpenAtLastPage = false;
  bool _hasPendingJump = false;

  bool _showChrome = false;
  bool _showTocSidebar = false;
  int _tocOpenToken = 0;
  bool _showSearchBar = false;
  bool _ttsCapsuleExpanded = false;
  bool _pointerOverChrome = false;
  bool _pointerOverTtsCapsule = false;
  bool _isDraggingOrb = false;
  bool _ttsOrbOnRight = true;
  double _ttsOrbBottomOffset = 88.0;
  double _ttsOrbDragDx = 0.0;
  double _measuredBottomBarHeight = 120.0;
  int? _chapterSliderPreviewIdx;
  bool _isDualColumn = false;
  double _centerGapWidth = 57.0;
  bool _followTtsPage = true;
  int _lastTurnDirection = 1; // 1 = forward, -1 = backward

  // 当前弹出的划词/长按悬浮菜单对应的高亮选区（关闭菜单后自动清除）
  _SearchMatch? _activeSelectionHighlight;

  // 滚轮/触控板防抖状态
  double _wheelAccum = 0.0;
  DateTime _lastWheelTurnAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const Duration _wheelCooldown = Duration(milliseconds: 280);
  static const double _wheelThreshold = 34.0;

  // 搜索状态（支持本章 / 全书跨章）
  _SearchScope _searchScope = _SearchScope.chapter;
  String _searchQuery = '';
  List<_SearchMatch> _searchMatches = const [];
  int _activeSearchMatchIdx = 0;
  bool _isSearchingBook = false;
  bool _recomputeChapterSearchAfterJump = false;
  int _bookSearchNonce = 0;
  Timer? _searchDebounceTimer;
  List<_BookSearchResult> _bookSearchResults = const [];
  int _bookSearchTotal = 0;

  // 沉浸式状态栏信息（时间与电量）
  final Battery _battery = Battery();
  Timer? _clockTimer;
  String _clockText = '';
  int? _batteryLevel;

  // 边缘手势保护
  double? _horizontalDragStartX;

  Timer? _chromeAutoHideTimer;
  Timer? _ttsAutoCollapseTimer;
  Timer? _keepAwakeIdleTimer;
  bool _appInForeground = true;

  Size? _lastColumnSize;
  ReaderSettings? _lastSettings;
  TextScaler? _lastTextScaler;

  static const Duration _chromeAutoHideDuration = Duration(seconds: 4);
  static const Duration _ttsAutoCollapseDuration = Duration(milliseconds: 4500);
  static const double _tocSidebarWidth = 312.0;

  double get _macTitlebarClearance => Platform.isMacOS ? 26.0 : 0.0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ttsNotifier = ref.read(ttsControllerProvider.notifier);
    _chapterIdx = widget.book.lastChapterIdx;
    _initDeviceStatus();
    _initBookData();
    _refreshKeepAwake();
    // 每次点开书籍默认进入纯净阅读模式：停止任何残留朗读
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final tts = ref.read(ttsControllerProvider);
      if (tts.isActive) {
        _ttsNotifier.stop();
      }
      _restoreKeyboardFocus();
    });
  }

  void _initDeviceStatus() {
    _updateClock();
    _clockTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) {
        _updateClock();
        _fetchBatteryLevel();
      }
    });
    _fetchBatteryLevel();
  }

  void _updateClock() {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final next = '$hh:$mm';
    if (next != _clockText) {
      if (mounted) {
        setState(() => _clockText = next);
      } else {
        _clockText = next;
      }
    }
  }

  Future<void> _fetchBatteryLevel() async {
    try {
      final level = await _battery.batteryLevel;
      if (mounted && level >= 0 && level <= 100 && level != _batteryLevel) {
        setState(() => _batteryLevel = level);
      }
    } catch (_) {
      // 桌面无电池设备或单元测试环境静默忽略
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _appInForeground = true;
      _refreshKeepAwake();
      // 后台息屏朗读期间跳过了 UI 跟页，回到前台时一次性对齐到当前播放句所在页
      final tts = ref.read(ttsControllerProvider);
      final seg = tts.currentSegment;
      if (_followTtsPage &&
          tts.isActive &&
          seg != null &&
          seg.chapterIdx == _chapterIdx &&
          _pages.isNotEmpty) {
        final targetPage = _pages.indexWhere(
          (p) => p.slices.any((s) => s.paragraphIdx == seg.paragraphIdx),
        );
        if (targetPage >= 0) {
          final aligned = _isDualColumn ? (targetPage ~/ 2) * 2 : targetPage;
          if (aligned != _pageIndex && mounted) {
            setState(() {
              _lastTurnDirection = aligned > _pageIndex ? 1 : -1;
              _pageIndex = aligned;
            });
          }
        }
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _appInForeground = false;
      _keepAwakeIdleTimer?.cancel();
      ScreenAwakeController.setKeepScreenOn(false);
    }
  }

  /// 按当前常亮策略续期或释放屏幕常亮：
  /// 默认 5 分钟无操作后释放，恢复系统自动熄屏以兼顾阅读体验与省电。
  void _refreshKeepAwake({ScreenKeepAwakeMode? mode}) {
    _keepAwakeIdleTimer?.cancel();
    if (!_appInForeground || !mounted) {
      ScreenAwakeController.setKeepScreenOn(false);
      return;
    }
    final activeMode = mode ?? ref.read(readerSettingsProvider).keepAwakeMode;
    final timeout = activeMode.idleTimeout;
    if (timeout == Duration.zero) {
      ScreenAwakeController.setKeepScreenOn(false);
      return;
    }
    ScreenAwakeController.setKeepScreenOn(true);
    if (timeout != null) {
      _keepAwakeIdleTimer = Timer(timeout, () {
        ScreenAwakeController.setKeepScreenOn(false);
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _keepAwakeIdleTimer?.cancel();
    ScreenAwakeController.setKeepScreenOn(false);
    _chromeAutoHideTimer?.cancel();
    _ttsAutoCollapseTimer?.cancel();
    _clockTimer?.cancel();
    _searchDebounceTimer?.cancel();
    _bookSearchNonce++;
    _searchController.dispose();
    _searchFocusNode.dispose();
    _keyboardFocus.dispose();
    // 退出当前书籍立即停止本书朗读（锁屏/切后台不触发 dispose，仍保持后台播放）
    final bookId = widget.book.id;
    Future.microtask(() => _ttsNotifier.stopIfBook(bookId));
    super.dispose();
  }

  void _restoreKeyboardFocus() {
    if (!mounted || _showSearchBar) return;
    if (!_keyboardFocus.hasFocus) {
      _keyboardFocus.requestFocus();
    }
  }

  void _measureBottomBarHeight() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final box =
          _bottomBarKey.currentContext?.findRenderObject() as RenderBox?;
      if (box != null && box.hasSize) {
        final h = box.size.height;
        if ((h - _measuredBottomBarHeight).abs() > 2.0) {
          setState(() => _measuredBottomBarHeight = h);
        }
      }
    });
  }

  void _setChromeVisible(bool visible) {
    if (_showChrome == visible) {
      if (visible) _scheduleChromeAutoHide();
      return;
    }
    setState(() => _showChrome = visible);
    if (visible) {
      _measureBottomBarHeight();
      _scheduleChromeAutoHide();
    } else {
      _chromeAutoHideTimer?.cancel();
    }
  }

  void _scheduleChromeAutoHide() {
    _chromeAutoHideTimer?.cancel();
    if (_pointerOverChrome) return;
    _chromeAutoHideTimer = Timer(_chromeAutoHideDuration, () {
      if (!mounted || !_showChrome || _pointerOverChrome) return;
      setState(() => _showChrome = false);
    });
  }

  void _expandTtsCapsule() {
    if (!_ttsCapsuleExpanded) {
      setState(() => _ttsCapsuleExpanded = true);
    }
    _scheduleTtsAutoCollapse();
  }

  void _collapseTtsCapsule() {
    _ttsAutoCollapseTimer?.cancel();
    if (_ttsCapsuleExpanded) {
      setState(() => _ttsCapsuleExpanded = false);
    }
  }

  void _scheduleTtsAutoCollapse() {
    _ttsAutoCollapseTimer?.cancel();
    if (_pointerOverTtsCapsule) return;
    _ttsAutoCollapseTimer = Timer(_ttsAutoCollapseDuration, () {
      if (!mounted || !_ttsCapsuleExpanded || _pointerOverTtsCapsule) return;
      setState(() => _ttsCapsuleExpanded = false);
    });
  }

  Future<void> _initBookData() async {
    _toc = await AppDatabase.instance.listChapterToc(widget.book.id);
    _annotations = await AppDatabase.instance.listAnnotations(widget.book.id);
    await _loadChapter(_chapterIdx,
        targetParagraphIdx: widget.book.lastParagraphIdx);
  }

  Future<void> _loadChapter(
    int chapterIdx, {
    int targetParagraphIdx = 0,
    bool openAtLastPage = false,
  }) async {
    final ch =
        await AppDatabase.instance.getChapter(widget.book.id, chapterIdx);
    if (ch == null || !mounted) return;
    final resolvedText = await ch.loadText(widget.book);
    if (!mounted) return;

    setState(() {
      _chapterIdx = chapterIdx;
      _chapter = ch;
      _paragraphs = ch.parseParagraphs(resolvedText);
      _pages = [];
      _lastColumnSize = null;
      _pageIndex = 0;
      _pendingTargetParagraphIdx = targetParagraphIdx;
      _pendingOpenAtLastPage = openAtLastPage;
      _hasPendingJump = true;
      if (_searchQuery.isNotEmpty) {
        _searchMatches = const [];
        _activeSearchMatchIdx = 0;
      }
    });
    // 进度将在分页完成且目标页解析完毕后统一写入，避免翻回上一章先闪第 1 页
  }

  int _resolveJumpPageIndex(List<RenderedPage> pages) {
    if (pages.isEmpty) return 0;
    if (_pendingOpenAtLastPage) {
      return _isDualColumn
          ? ((pages.length - 1) ~/ 2) * 2
          : pages.length - 1;
    }
    final found = pages.indexWhere(
      (p) => p.slices.any((s) => s.paragraphIdx >= _pendingTargetParagraphIdx),
    );
    if (found >= 0) {
      return _isDualColumn ? (found ~/ 2) * 2 : found;
    }
    return 0;
  }

  void _persistProgress() {
    if (_pages.isEmpty) return;
    final safeIdx = _pageIndex.clamp(0, _pages.length - 1);
    final page = _pages[safeIdx];
    AppDatabase.instance.updateBookProgress(
      widget.book.id,
      _chapterIdx,
      page.firstParagraphIdx,
      page.firstCharOffset,
    );
  }

  int get _pageStep => _isDualColumn ? 2 : 1;

  void _nextPage() {
    _refreshKeepAwake();
    if (_showChrome) _setChromeVisible(false);
    final tts = ref.read(ttsControllerProvider);
    if (tts.isActive && tts.activeBookId == widget.book.id && _followTtsPage) {
      setState(() => _followTtsPage = false);
    }
    if (_pageIndex + _pageStep < _pages.length) {
      setState(() {
        _lastTurnDirection = 1;
        _pageIndex += _pageStep;
      });
      _persistProgress();
    } else if (_chapterIdx + 1 < widget.book.totalChapters) {
      _lastTurnDirection = 1;
      _loadChapter(_chapterIdx + 1);
    }
  }

  void _prevPage() {
    _refreshKeepAwake();
    if (_showChrome) _setChromeVisible(false);
    final tts = ref.read(ttsControllerProvider);
    if (tts.isActive && tts.activeBookId == widget.book.id && _followTtsPage) {
      setState(() => _followTtsPage = false);
    }
    if (_pageIndex - _pageStep >= 0) {
      setState(() {
        _lastTurnDirection = -1;
        _pageIndex -= _pageStep;
      });
      _persistProgress();
    } else if (_chapterIdx > 0) {
      _lastTurnDirection = -1;
      _loadChapter(_chapterIdx - 1, openAtLastPage: true);
    }
  }

  void _handlePointerScroll(PointerScrollEvent event) {
    if (_showTocSidebar || _showSearchBar) return;
    final dy = event.scrollDelta.dy;
    final dx = event.scrollDelta.dx;
    final dominant = dx.abs() > dy.abs() * 1.25 ? dx : dy;
    if (dominant.abs() < 1.0) return;

    final now = DateTime.now();
    if (now.difference(_lastWheelTurnAt) < _wheelCooldown) {
      return;
    }
    // 反向滚动时重置累计值，防止卡顿
    if ((_wheelAccum > 0 && dominant < 0) || (_wheelAccum < 0 && dominant > 0)) {
      _wheelAccum = 0;
    }
    _wheelAccum += dominant;
    if (_wheelAccum >= _wheelThreshold) {
      _wheelAccum = 0;
      _lastWheelTurnAt = now;
      _nextPage();
    } else if (_wheelAccum <= -_wheelThreshold) {
      _wheelAccum = 0;
      _lastWheelTurnAt = now;
      _prevPage();
    }
  }

  void _toggleBookmark() async {
    if (_pages.isEmpty) return;
    final page = _pages[_pageIndex.clamp(0, _pages.length - 1)];
    final firstTextSlice = page.slices.where((s) => !s.isImage).firstOrNull;
    final quote = firstTextSlice?.text ?? (_chapter?.title ?? '');
    final existing = _annotations.where(
      (a) =>
          a.type == AnnotationType.bookmark &&
          a.chapterIdx == _chapterIdx &&
          a.paragraphIdx == page.firstParagraphIdx,
    );

    if (existing.isNotEmpty) {
      await AppDatabase.instance.deleteAnnotation(existing.first.id);
    } else {
      await AppDatabase.instance.upsertAnnotation(BookAnnotation(
        id: _uuid.v4(),
        bookId: widget.book.id,
        chapterIdx: _chapterIdx,
        paragraphIdx: page.firstParagraphIdx,
        startOffset: page.firstCharOffset,
        endOffset: page.firstCharOffset,
        type: AnnotationType.bookmark,
        colorValue: 0xFF2B6CB0,
        quoteText: quote.length > 48 ? '${quote.substring(0, 48)}…' : quote,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      ));
    }
    _annotations = await AppDatabase.instance.listAnnotations(widget.book.id);
    if (mounted) setState(() {});
  }

  bool get _isCurrentPageBookmarked {
    if (_pages.isEmpty) return false;
    final page = _pages[_pageIndex.clamp(0, _pages.length - 1)];
    return _annotations.any(
      (a) =>
          a.type == AnnotationType.bookmark &&
          a.chapterIdx == _chapterIdx &&
          a.paragraphIdx == page.firstParagraphIdx,
    );
  }

  Future<void> _startTtsAtParagraph(int paragraphIdx,
      {int startCharOffset = 0}) async {
    final modelMgr = ref.read(modelManagerProvider.notifier);
    await modelMgr.ensureInitialized();
    if (!mounted) return;
    final tts = ref.read(ttsControllerProvider);
    final engineKey = tts.engine.engineKey;
    final installedDir = modelMgr.getInstalledDirForEngine(engineKey);
    if (installedDir == null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('尚未下载本地语音模型，当前以无声高亮预览运行'),
          action: SnackBarAction(
            label: '去下载',
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const ModelManagerPage()),
            ),
          ),
        ),
      );
    }
    _followTtsPage = true;
    _expandTtsCapsule();
    ref.read(ttsControllerProvider.notifier).startFromParagraph(
          bookId: widget.book.id,
          bookTitle: widget.book.title,
          chapterTitle: _chapter?.title ?? '',
          chapterIdx: _chapterIdx,
          paragraphs: _paragraphs,
          startParagraphIdx: paragraphIdx,
          startCharOffset: startCharOffset,
          onChapterCompleted: () async {
            if (_chapterIdx + 1 < widget.book.totalChapters && mounted) {
              await _loadChapter(_chapterIdx + 1, targetParagraphIdx: 0);
              if (mounted) _startTtsAtParagraph(0);
            } else {
              ref.read(ttsControllerProvider.notifier).stop();
            }
          },
        );
  }

  void _openImageLightbox(String imagePath) {
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog.fullscreen(
        backgroundColor: Colors.black87,
        child: SafeArea(
          child: Stack(
            children: [
              Center(
                child: InteractiveViewer(
                  minScale: 0.8,
                  maxScale: 4.0,
                  child: Image.file(File(imagePath)),
                ),
              ),
              Positioned(
                top: 16,
                right: 16,
                child: IconButton.filledTonal(
                  icon: const Icon(Icons.close_rounded),
                  onPressed: () => Navigator.pop(ctx),
                ),
              ),
            ],
          ),
        ),
      ),
    ).whenComplete(_restoreKeyboardFocus);
  }

  void _showParagraphActions(PageParagraphSlice slice, {Offset? anchor}) {
    if (slice.isImage) return;
    _showAnnotationUi(
      paragraphIdx: slice.paragraphIdx,
      startOffset: slice.startChar,
      endOffset: slice.endChar,
      quoteText: slice.text.trim(),
      anchor: anchor,
      selectionRect: anchor != null
          ? Rect.fromCenter(center: anchor, width: 12, height: 22)
          : null,
    );
  }

  Future<void> _showAnnotationUi({
    required int paragraphIdx,
    required int startOffset,
    required int endOffset,
    required String quoteText,
    Offset? anchor,
    Rect? selectionRect,
  }) async {
    final screenSize = MediaQuery.sizeOf(context);
    final safePadding = MediaQuery.paddingOf(context);
    final palette = ref.read(readerSettingsProvider).theme.palette;
    final resolvedRect = selectionRect ??
        Rect.fromCenter(
          center: anchor ??
              Offset(screenSize.width / 2, screenSize.height * 0.45),
          width: 16,
          height: 24,
        );

    setState(() {
      _activeSelectionHighlight = _SearchMatch(
        pageIndex: _pageIndex,
        paragraphIdx: paragraphIdx,
        startOffset: startOffset,
        endOffset: endOffset,
      );
    });

    final minTop = safePadding.top + _macTitlebarClearance + 8.0;
    final menuSpaceAbove = resolvedRect.top - minTop;
    final showBelow = menuSpaceAbove < 62.0;

    final canFixPronunciation = quoteText.trim().isNotEmpty &&
        quoteText.trim().length <= 16 &&
        !quoteText.contains('\n');

    String? chosenAction;
    await showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: '关闭划词悬浮菜单',
      barrierColor: Colors.transparent,
      transitionDuration: const Duration(milliseconds: 140),
      pageBuilder: (ctx, _, __) {
        final curSize = MediaQuery.sizeOf(ctx);
        final curPad = MediaQuery.paddingOf(ctx);
        return CustomSingleChildLayout(
          delegate: _SelectionMenuLayoutDelegate(
            targetRect: resolvedRect,
            safeArea: EdgeInsets.only(
              left: curPad.left + 12.0,
              top: curPad.top + _macTitlebarClearance + 8.0,
              right: curPad.right + 12.0,
              bottom: curPad.bottom + 12.0,
            ),
            showBelow: showBelow,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: (curSize.width - curPad.horizontal - 24.0)
                  .clamp(180.0, 480.0),
            ),
            child: _FloatingSelectionMenu(
              palette: palette,
              arrowPointsUp: showBelow,
              arrowTargetGlobalX: resolvedRect.center.dx,
              onPlayFromHere: () {
                chosenAction = 'play';
                Navigator.pop(ctx);
              },
              onLookup: () {
                chosenAction = 'lookup';
                Navigator.pop(ctx);
              },
              onFixPronunciation: canFixPronunciation
                  ? () {
                      chosenAction = 'pronunciation';
                      Navigator.pop(ctx);
                    }
                  : null,
              onCopy: () {
                chosenAction = 'copy';
                Navigator.pop(ctx);
              },
              onNote: () {
                chosenAction = 'note';
                Navigator.pop(ctx);
              },
            ),
          ),
        );
      },
      transitionBuilder: (_, anim, __, child) => FadeTransition(
        opacity: anim,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.92, end: 1.0).animate(
            CurvedAnimation(parent: anim, curve: Curves.easeOutCubic),
          ),
          child: child,
        ),
      ),
    );

    if (!mounted) return;
    setState(() => _activeSelectionHighlight = null);

    switch (chosenAction) {
      case 'play':
        _startTtsAtParagraph(paragraphIdx, startCharOffset: startOffset);
        break;
      case 'lookup':
        await SystemDictionary.lookupSmart(context, quoteText);
        break;
      case 'pronunciation':
        _keyboardFocus.unfocus();
        await Future<void>.delayed(const Duration(milliseconds: 120));
        if (!mounted) return;
        await _openPronunciationDialog(quoteText.trim());
        break;
      case 'copy':
        await Clipboard.setData(ClipboardData(text: quoteText));
        if (mounted) {
          ScaffoldMessenger.of(context)
            ..hideCurrentSnackBar()
            ..showSnackBar(
              const SnackBar(
                content: Text('已复制到剪贴板'),
                behavior: SnackBarBehavior.floating,
                duration: Duration(milliseconds: 1100),
              ),
            );
        }
        break;
      case 'note':
        // 先让上一层划词悬浮菜单路由退场并释放外层阅读焦点，避免与笔记弹窗争夺 iOS FirstResponder
        _keyboardFocus.unfocus();
        await Future<void>.delayed(const Duration(milliseconds: 160));
        if (!mounted) return;
        await _openNoteAndHighlightSheet(
          paragraphIdx: paragraphIdx,
          startOffset: startOffset,
          endOffset: endOffset,
          quoteText: quoteText,
        );
        break;
    }
    _restoreKeyboardFocus();
  }

  Future<void> _openPronunciationDialog(String sourceText) async {
    final existingList =
        await AppDatabase.instance.listBookPronunciations(widget.book.id);
    if (!mounted) return;
    final existing = existingList
        .where((r) => r.sourceText == sourceText)
        .firstOrNull;
    final repCtrl = TextEditingController(text: existing?.replaceText ?? '');
    final result = await showDialog<String>(
      context: context,
      builder: (dCtx) => AlertDialog(
        title: const Text('修正本书读音'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '原词：「$sourceText」',
              style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            Text(
              '仅在朗读时替换，不影响原文显示',
              style: TextStyle(
                fontSize: 12,
                color: ref.read(readerSettingsProvider).theme.palette.secondaryText,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: repCtrl,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: '替换为同音词（如：潮、虫山）',
                border: OutlineInputBorder(),
                isDense: true,
              ),
              onSubmitted: (val) {
                final t = val.trim();
                if (t.isNotEmpty) Navigator.pop(dCtx, t);
              },
            ),
          ],
        ),
        actions: [
          if (existing != null)
            TextButton(
              style: TextButton.styleFrom(
                foregroundColor: Theme.of(dCtx).colorScheme.error,
              ),
              onPressed: () async {
                await AppDatabase.instance.deleteBookPronunciation(existing.id);
                await ref
                    .read(ttsControllerProvider.notifier)
                    .reloadPronunciations(widget.book.id);
                if (dCtx.mounted) Navigator.pop(dCtx);
                if (mounted) {
                  ScaffoldMessenger.of(context)
                    ..hideCurrentSnackBar()
                    ..showSnackBar(
                      const SnackBar(
                        content: Text('已删除该读音修正'),
                        behavior: SnackBarBehavior.floating,
                        duration: Duration(milliseconds: 1200),
                      ),
                    );
                }
              },
              child: const Text('删除'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(dCtx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              final t = repCtrl.text.trim();
              if (t.isEmpty) return;
              Navigator.pop(dCtx, t);
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
    repCtrl.dispose();
    if (result == null || result.isEmpty) return;
    final rule = BookPronunciation(
      id: existing?.id ?? const Uuid().v4(),
      bookId: widget.book.id,
      sourceText: sourceText,
      replaceText: result,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
    await AppDatabase.instance.upsertBookPronunciation(rule);
    await ref
        .read(ttsControllerProvider.notifier)
        .reloadPronunciations(widget.book.id);
    if (mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text('已保存读音修正：$sourceText → $result'),
            behavior: SnackBarBehavior.floating,
            duration: const Duration(milliseconds: 1500),
          ),
        );
    }
  }

  Future<void> _openNoteAndHighlightSheet({
    required int paragraphIdx,
    required int startOffset,
    required int endOffset,
    required String quoteText,
  }) async {
    final palette = ref.read(readerSettingsProvider).theme.palette;
    final isWide = UiBreakpoints.isExpanded(MediaQuery.sizeOf(context).width);

    Widget buildEditor(BuildContext ctx, {required bool inDialog}) {
      return _AnnotationEditorContent(
        quoteText: quoteText,
        palette: palette,
        showCloseButton: inDialog,
        onClose: () => Navigator.pop(ctx),
        onHighlight: (colorVal) async {
          await _saveAnnotation(
            paragraphIdx: paragraphIdx,
            startOffset: startOffset,
            endOffset: endOffset,
            type: AnnotationType.highlight,
            colorValue: colorVal,
            quoteText: quoteText,
          );
          if (ctx.mounted) Navigator.pop(ctx);
        },
        onSaveNote: (note, colorVal) async {
          await _saveAnnotation(
            paragraphIdx: paragraphIdx,
            startOffset: startOffset,
            endOffset: endOffset,
            type: AnnotationType.note,
            colorValue: colorVal,
            quoteText: quoteText,
            noteText: note,
          );
          if (ctx.mounted) Navigator.pop(ctx);
        },
      );
    }

    if (isWide) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => Dialog(
          backgroundColor: palette.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: BorderSide(color: palette.divider),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: SingleChildScrollView(
              child: buildEditor(ctx, inDialog: true),
            ),
          ),
        ),
      );
      return;
    }

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      enableDrag: true,
      showDragHandle: true,
      backgroundColor: palette.surface,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            child: buildEditor(ctx, inDialog: false),
          ),
        ),
      ),
    );
  }

  Future<void> _saveAnnotation({
    required int paragraphIdx,
    required int startOffset,
    required int endOffset,
    required AnnotationType type,
    required int colorValue,
    required String quoteText,
    String noteText = '',
  }) async {
    await AppDatabase.instance.upsertAnnotation(BookAnnotation(
      id: _uuid.v4(),
      bookId: widget.book.id,
      chapterIdx: _chapterIdx,
      paragraphIdx: paragraphIdx,
      startOffset: startOffset,
      endOffset: endOffset,
      type: type,
      colorValue: colorValue,
      quoteText: quoteText,
      noteText: noteText,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    ));
    _annotations = await AppDatabase.instance.listAnnotations(widget.book.id);
    if (mounted) setState(() {});
  }

  int _prefixLenFor(PageParagraphSlice slice, ReaderSettings settings) {
    return (!slice.isHeading &&
            settings.firstLineIndent &&
            slice.isFirstSliceOfParagraph)
        ? 2
        : 0;
  }

  List<_SliceHighlight> _highlightsForSlice(
    PageParagraphSlice slice,
    ReaderSettings settings,
  ) {
    final prefixLen = _prefixLenFor(slice, settings);
    final result = <_SliceHighlight>[];
    for (final a in _annotations) {
      if (a.type == AnnotationType.bookmark) continue;
      if (a.chapterIdx != _chapterIdx || a.paragraphIdx != slice.paragraphIdx) {
        continue;
      }
      final start = (a.startOffset - slice.startChar + prefixLen)
          .clamp(0, slice.text.length);
      final end = (a.endOffset - slice.startChar + prefixLen)
          .clamp(0, slice.text.length);
      if (end <= start) continue;
      result.add(_SliceHighlight(
        start: start,
        end: end,
        color: Color(a.colorValue),
        isNote: a.type == AnnotationType.note,
      ));
    }

    final activeSel = _activeSelectionHighlight;
    if (activeSel != null && activeSel.paragraphIdx == slice.paragraphIdx) {
      final start = (activeSel.startOffset - slice.startChar + prefixLen)
          .clamp(0, slice.text.length);
      final end = (activeSel.endOffset - slice.startChar + prefixLen)
          .clamp(0, slice.text.length);
      if (end > start) {
        result.add(_SliceHighlight(
          start: start,
          end: end,
          color: ref
              .read(readerSettingsProvider)
              .theme
              .palette
              .accent
              .withValues(alpha: 0.28),
        ));
      }
    }

    if (_searchQuery.isNotEmpty) {
      for (int i = 0; i < _searchMatches.length; i++) {
        final m = _searchMatches[i];
        if (m.paragraphIdx != slice.paragraphIdx) continue;
        final start = (m.startOffset - slice.startChar + prefixLen)
            .clamp(0, slice.text.length);
        final end = (m.endOffset - slice.startChar + prefixLen)
            .clamp(0, slice.text.length);
        if (end <= start) continue;
        final isActive = i == _activeSearchMatchIdx;
        result.add(_SliceHighlight(
          start: start,
          end: end,
          color: isActive
              ? const Color(0xCCFFAB00)
              : const Color(0x55FFD54F),
        ));
      }
    }
    return result;
  }

  /// 朗读时精确到「当前句」的高亮区间：把语音段的原始字符偏移映射到本分片显示坐标。
  _SliceHighlight? _ttsSpanHighlight(
    PageParagraphSlice slice,
    ReaderSettings settings,
    SpeechSegment? seg,
    Color accent,
  ) {
    if (seg == null ||
        seg.chapterIdx != _chapterIdx ||
        seg.paragraphIdx != slice.paragraphIdx) {
      return null;
    }
    final prefixLen = _prefixLenFor(slice, settings);
    final start = (seg.startChar - slice.startChar + prefixLen)
        .clamp(0, slice.text.length);
    final end = (seg.endChar - slice.startChar + prefixLen)
        .clamp(0, slice.text.length);
    if (end <= start) return null;
    return _SliceHighlight(
      start: start,
      end: end,
      color: accent.withValues(alpha: 0.16),
    );
  }

  void _openTocAndNotesDrawer() {
    _chromeAutoHideTimer?.cancel();
    final isWide = UiBreakpoints.isExpanded(MediaQuery.sizeOf(context).width);
    if (isWide) {
      setState(() {
        _showChrome = false;
        _showTocSidebar = !_showTocSidebar;
        if (_showTocSidebar) {
          _tocOpenToken++;
        }
      });
      return;
    }
    setState(() => _showChrome = false);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) => DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.72,
          maxChildSize: 0.92,
          builder: (_, controller) => _buildTocNotesContent(
            scrollController: controller,
            onDismiss: () => Navigator.pop(ctx),
            onAnnotationsChanged: () {
              if (sheetCtx.mounted) setSheetState(() {});
            },
          ),
        ),
      ),
    ).whenComplete(_restoreKeyboardFocus);
  }

  Widget _buildTocNotesContent({
    ScrollController? scrollController,
    required VoidCallback onDismiss,
    VoidCallback? onAnnotationsChanged,
  }) {
    final s = ref.watch(appStringsProvider);
    return DefaultTabController(
      length: 3,
      child: Column(
        children: [
          TabBar(
            tabs: [
              Tab(text: s.t('目录', 'Chapters')),
              Tab(text: s.t('书签', 'Bookmarks')),
              Tab(text: s.t('划线与笔记', 'Highlights')),
            ],
          ),
          Expanded(
            child: TabBarView(
              children: [
                _TocChapterList(
                  toc: _toc,
                  currentChapterIdx: _chapterIdx,
                  openToken: _tocOpenToken,
                  externalController: scrollController,
                  onSelectChapter: (idx) {
                    onDismiss();
                    _followTtsPage = false;
                    _loadChapter(idx);
                  },
                ),
                _buildAnnotationList(
                  _annotations
                      .where((a) => a.type == AnnotationType.bookmark)
                      .toList(),
                  onDismiss,
                  onChanged: onAnnotationsChanged,
                ),
                _buildAnnotationList(
                  _annotations
                      .where((a) => a.type != AnnotationType.bookmark)
                      .toList(),
                  onDismiss,
                  onChanged: onAnnotationsChanged,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTocSidebar(ReaderPalette palette, bool visible) {
    return AnimatedPositioned(
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
      top: 0,
      bottom: 0,
      left: visible ? 0 : -(_tocSidebarWidth + 16),
      width: _tocSidebarWidth,
      child: ClipRect(
        child: _maybeBlur(
          enabled: visible,
          sigma: 10,
          child: Container(
            decoration: BoxDecoration(
              color: palette.surface.withValues(alpha: 0.94),
              border: Border(right: BorderSide(color: palette.divider)),
              boxShadow: visible
                  ? [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.12),
                        blurRadius: 20,
                        offset: const Offset(4, 0),
                      ),
                    ]
                  : null,
            ),
            child: SafeArea(
              right: false,
              child: Material(
                type: MaterialType.transparency,
                child: Column(
                  children: [
                    Padding(
                      padding: EdgeInsets.fromLTRB(
                          16, 10 + _macTitlebarClearance, 8, 2),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              widget.book.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 14,
                                color: palette.primaryText,
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: ref.watch(appStringsProvider).t('关闭目录', 'Close Chapters'),
                            icon: const Icon(Icons.close_rounded, size: 18),
                            onPressed: () =>
                                setState(() => _showTocSidebar = false),
                          ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: _buildTocNotesContent(
                        onDismiss: () => setState(() => _showTocSidebar = false),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildAnnotationList(
    List<BookAnnotation> items,
    VoidCallback onDismiss, {
    VoidCallback? onChanged,
  }) {
    if (items.isEmpty) {
      return const Center(child: Text('暂无记录'));
    }
    return ListView.separated(
      itemCount: items.length,
      separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (_, i) {
        final ann = items[i];
        return ListTile(
          title:
              Text(ann.quoteText, maxLines: 2, overflow: TextOverflow.ellipsis),
          subtitle: ann.noteText.isNotEmpty ? Text('笔记：${ann.noteText}') : null,
          trailing: IconButton(
            icon: const Icon(Icons.delete_outline, size: 18),
            onPressed: () async {
              await AppDatabase.instance.deleteAnnotation(ann.id);
              _annotations =
                  await AppDatabase.instance.listAnnotations(widget.book.id);
              if (mounted) setState(() {});
              // 窄屏 bottom sheet 处于独立路由层，需主动触发 sheet 局部重绘才能立刻消失
              onChanged?.call();
            },
          ),
          onTap: () {
            onDismiss();
            _followTtsPage = false;
            _loadChapter(ann.chapterIdx, targetParagraphIdx: ann.paragraphIdx);
          },
        );
      },
    );
  }

  Widget _buildTypographyContent({bool showCloseButton = false, VoidCallback? onClose}) {
    return Consumer(
      builder: (panelCtx, ref, __) {
        final settings = ref.watch(readerSettingsProvider);
        final notifier = ref.read(readerSettingsProvider.notifier);
        final s = ref.watch(appStringsProvider);
        final customFontState = ref.watch(customFontProvider);
        final palette = settings.theme.palette;
        final allFonts = [
          ...ReaderFonts.builtinFonts,
          ...customFontState.fonts,
        ];
        String themeLabel(ReaderThemeMode mode) {
          switch (mode) {
            case ReaderThemeMode.day:
              return s.t('纯白', 'Day');
            case ReaderThemeMode.sepia:
              return s.t('暖宣纸', 'Sepia');
            case ReaderThemeMode.sage:
              return s.t('雾灰绿', 'Sage');
            case ReaderThemeMode.night:
              return s.t('深邃墨黑', 'Night');
          }
        }
        String transitionLabel(PageTransitionStyle st) {
          switch (st) {
            case PageTransitionStyle.none:
              return s.t('无动画', 'None');
            case PageTransitionStyle.fade:
              return s.t('柔光淡入', 'Fade');
            case PageTransitionStyle.slide:
              return s.t('滑动翻页', 'Slide');
          }
        }
        String keepAwakeLabel(ScreenKeepAwakeMode m) {
          switch (m) {
            case ScreenKeepAwakeMode.system:
              return s.t('跟随系统', 'System');
            case ScreenKeepAwakeMode.min3:
              return s.t('3 分钟', '3 min');
            case ScreenKeepAwakeMode.min5:
              return s.t('5 分钟', '5 min');
            case ScreenKeepAwakeMode.min10:
              return s.t('10 分钟', '10 min');
            case ScreenKeepAwakeMode.always:
              return s.t('常亮', 'Always');
          }
        }
        return SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            20,
            showCloseButton ? 8 : 4,
            20,
            28,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (showCloseButton) ...[
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        s.t('排版与主题', 'Layout & Theme'),
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w600),
                      ),
                    ),
                    IconButton(
                      tooltip: s.t('关闭', 'Close'),
                      icon: const Icon(Icons.close_rounded, size: 18),
                      onPressed: onClose,
                    ),
                  ],
                ),
                const SizedBox(height: 8),
              ],
              Text(s.t('护眼主题', 'Theme'),
                  style: const TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 10),
              Row(
                children: ReaderThemeMode.values.map((mode) {
                  final p = mode.palette;
                  final selected = settings.theme == mode;
                  return Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(10),
                        onTap: () => notifier.setTheme(mode),
                        child: Container(
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          decoration: BoxDecoration(
                            color: p.background,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: selected ? p.accent : p.divider,
                              width: selected ? 2 : 1,
                            ),
                          ),
                          alignment: Alignment.center,
                          child: Text(
                            themeLabel(mode),
                            style: TextStyle(
                                fontSize: 12, color: p.primaryText),
                          ),
                        ),
                      ),
                    ),
                  );
                }).toList(),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Text(s.t('阅读字体', 'Font'),
                      style: const TextStyle(fontWeight: FontWeight.w600)),
                  const Spacer(),
                  TextButton(
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 2),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () {
                      Navigator.of(panelCtx).pop();
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) =>
                              const SettingsPage(scrollToFonts: true),
                        ),
                      );
                    },
                    child: Text(
                      s.t('管理', 'Manage'),
                      style: TextStyle(
                        fontSize: 12.5,
                        color: palette.accent,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final font in allFonts)
                    _buildFontOptionChip(
                      font: font,
                      selected: settings.fontId == font.id,
                      palette: palette,
                      onTap: () => notifier.setFontId(font.id),
                    ),
                ],
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Text(s.t('字号', 'Size')),
                  Expanded(
                    child: Slider(
                      value: settings.fontSize,
                      min: 14,
                      max: 30,
                      divisions: 16,
                      label: settings.fontSize.round().toString(),
                      onChanged: notifier.setFontSize,
                    ),
                  ),
                  SizedBox(
                    width: 28,
                    child: Text(
                      '${settings.fontSize.round()}',
                      textAlign: TextAlign.end,
                    ),
                  ),
                ],
              ),
              Row(
                children: [
                  Text(s.t('行距', 'Line')),
                  Expanded(
                    child: Slider(
                      value: settings.lineHeight,
                      min: 1.4,
                      max: 2.2,
                      divisions: 8,
                      label: settings.lineHeight.toStringAsFixed(1),
                      onChanged: notifier.setLineHeight,
                    ),
                  ),
                  SizedBox(
                    width: 28,
                    child: Text(
                      settings.lineHeight.toStringAsFixed(1),
                      textAlign: TextAlign.end,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text(s.t('翻页动画', 'Page Transition'),
                  style: const TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: SegmentedButton<PageTransitionStyle>(
                  segments: [
                    for (final st in PageTransitionStyle.values)
                      ButtonSegment(value: st, label: Text(transitionLabel(st))),
                  ],
                  selected: {settings.pageTransition},
                  onSelectionChanged: (sel) =>
                      notifier.setPageTransition(sel.first),
                ),
              ),
              const SizedBox(height: 10),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(s.t('段首两字缩进', 'First-line Indent')),
                value: settings.firstLineIndent,
                onChanged: notifier.setFirstLineIndent,
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(s.t('宽屏双栏分页', 'Dual Columns on Wide Screens')),
                value: settings.dualColumnOnWide,
                onChanged: notifier.setDualColumnOnWide,
              ),
              const SizedBox(height: 10),
              Text(s.t('阅读常亮', 'Keep Screen Awake'),
                  style: const TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 4),
              Text(
                s.t('无翻页/操作超时后自动恢复系统熄屏', 'Restores system sleep after inactivity'),
                style: TextStyle(
                  fontSize: 12,
                  color: settings.theme.palette.secondaryText,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final m in ScreenKeepAwakeMode.values)
                    ChoiceChip(
                      label: Text(keepAwakeLabel(m)),
                      selected: settings.keepAwakeMode == m,
                      onSelected: (_) {
                        notifier.setKeepAwakeMode(m);
                        _refreshKeepAwake(mode: m);
                      },
                    ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildFontOptionChip({
    required ReaderFontOption font,
    required bool selected,
    required ReaderPalette palette,
    required VoidCallback onTap,
  }) {
    return Material(
      color: selected
          ? palette.accent.withValues(alpha: 0.14)
          : palette.background,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: selected ? palette.accent : palette.divider,
              width: selected ? 1.5 : 1,
            ),
          ),
          child: Text(
            font.label,
            style: TextStyle(
              fontFamily: font.primaryFamily,
              fontFamilyFallback: font.fallbackFamilies.isEmpty
                  ? null
                  : font.fallbackFamilies,
              fontSize: 13,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              color: selected ? palette.accent : palette.primaryText,
            ),
          ),
        ),
      ),
    );
  }

  void _openTypographySheet() {
    final isWide = UiBreakpoints.isExpanded(MediaQuery.sizeOf(context).width);
    if (isWide) {
      showGeneralDialog<void>(
        context: context,
        barrierDismissible: true,
        barrierLabel: '关闭排版设置',
        barrierColor: Colors.black.withValues(alpha: 0.16),
        transitionDuration: const Duration(milliseconds: 220),
        pageBuilder: (ctx, _, __) => Align(
          alignment: Alignment.centerRight,
          child: ClipRect(
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
              // 动态监听主题变化，切换纯白/暖宣纸/雾灰绿/墨黑时面板背景与边框实时跟随
              child: Consumer(
                builder: (_, panelRef, __) {
                  final palette =
                      panelRef.watch(readerSettingsProvider).theme.palette;
                  return Material(
                    color: palette.surface.withValues(alpha: 0.96),
                    elevation: 12,
                    child: Container(
                      width: 360,
                      height: double.infinity,
                      decoration: BoxDecoration(
                        border:
                            Border(left: BorderSide(color: palette.divider)),
                      ),
                      child: SafeArea(
                        left: false,
                        child: _buildTypographyContent(
                          showCloseButton: true,
                          onClose: () => Navigator.pop(ctx),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
        transitionBuilder: (_, anim, __, child) => SlideTransition(
          position: Tween<Offset>(
            begin: const Offset(1, 0),
            end: Offset.zero,
          ).animate(CurvedAnimation(parent: anim, curve: Curves.easeOutCubic)),
          child: child,
        ),
      ).whenComplete(_restoreKeyboardFocus);
      return;
    }

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (_) => Consumer(
        builder: (_, panelRef, __) {
          final palette =
              panelRef.watch(readerSettingsProvider).theme.palette;
          return ColoredBox(
            color: palette.surface,
            child: SafeArea(
              top: false,
              child: _buildTypographyContent(),
            ),
          );
        },
      ),
    ).whenComplete(_restoreKeyboardFocus);
  }

  void _openInChapterSearch() {
    _setChromeVisible(false);
    setState(() => _showSearchBar = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocusNode.requestFocus();
    });
  }

  void _closeSearchBar() {
    _searchDebounceTimer?.cancel();
    _bookSearchNonce++;
    setState(() {
      _showSearchBar = false;
      _searchQuery = '';
      _searchMatches = const [];
      _bookSearchResults = const [];
      _bookSearchTotal = 0;
      _isSearchingBook = false;
      _activeSearchMatchIdx = 0;
    });
    _searchController.clear();
    _restoreKeyboardFocus();
  }

  void _setSearchScope(_SearchScope scope) {
    if (_searchScope == scope) return;
    _searchDebounceTimer?.cancel();
    setState(() => _searchScope = scope);
    if (_searchController.text.trim().isNotEmpty) {
      if (scope == _SearchScope.chapter) {
        _bookSearchNonce++;
        _isSearchingBook = false;
        _updateSearchMatches(_searchController.text);
      } else {
        _runBookSearch(_searchController.text);
      }
    }
  }

  void _onSearchTextChanged(String rawQuery) {
    _searchDebounceTimer?.cancel();
    // 跳过中文拼音等输入法组合态，避免每敲一个字母就触发全书扫描
    final composing = _searchController.value.composing;
    if (composing.isValid && !composing.isCollapsed) return;

    final q = rawQuery.trim();
    if (q.isEmpty) {
      _updateSearchMatches('');
      return;
    }
    final delay = _searchScope == _SearchScope.book
        ? const Duration(milliseconds: 280)
        : const Duration(milliseconds: 140);
    _searchDebounceTimer = Timer(delay, () {
      if (!mounted) return;
      _updateSearchMatches(q);
    });
  }

  List<_SearchMatch> _computeMatchesForPages(String q) {
    final matches = <_SearchMatch>[];
    final settings = ref.read(readerSettingsProvider);
    for (int pIdx = 0; pIdx < _pages.length; pIdx++) {
      final page = _pages[pIdx];
      for (final slice in page.slices) {
        if (slice.isImage) continue;
        final prefixLen = _prefixLenFor(slice, settings);
        int cursor = 0;
        while (true) {
          final found = slice.text.indexOf(q, cursor);
          if (found < 0) break;
          final rawStart = (slice.startChar + found - prefixLen)
              .clamp(slice.startChar, slice.endChar);
          final rawEnd = (rawStart + q.length).clamp(rawStart, slice.endChar);
          if (rawEnd > rawStart) {
            matches.add(_SearchMatch(
              pageIndex: pIdx,
              paragraphIdx: slice.paragraphIdx,
              startOffset: rawStart,
              endOffset: rawEnd,
            ));
          }
          cursor = found + q.length;
        }
      }
    }
    return matches;
  }

  void _updateSearchMatches(String rawQuery, {bool jumpToFirst = true}) {
    final q = rawQuery.trim();
    if (q.isEmpty) {
      _bookSearchNonce++;
      setState(() {
        _searchQuery = '';
        _searchMatches = const [];
        _bookSearchResults = const [];
        _bookSearchTotal = 0;
        _isSearchingBook = false;
        _activeSearchMatchIdx = 0;
      });
      return;
    }
    if (_searchScope == _SearchScope.book) {
      _runBookSearch(q);
      return;
    }
    final matches = _computeMatchesForPages(q);
    setState(() {
      _searchQuery = q;
      _searchMatches = matches;
      _activeSearchMatchIdx = 0;
      if (jumpToFirst && matches.isNotEmpty) {
        final target = matches.first.pageIndex;
        _pageIndex = _isDualColumn ? (target ~/ 2) * 2 : target;
      }
    });
  }

  Future<void> _runBookSearch(String rawQuery) async {
    _searchDebounceTimer?.cancel();
    final q = rawQuery.trim();
    if (q.isEmpty) return;
    final nonce = ++_bookSearchNonce;
    setState(() {
      _searchQuery = q;
      _isSearchingBook = true;
      _bookSearchResults = const [];
    });
    const maxResults = 500;
    try {
      final chapters =
          await AppDatabase.instance.listChaptersForSearch(widget.book.id);
      if (nonce != _bookSearchNonce || !mounted) return;
      final filePath = widget.book.filePath;
      final payloads = [
        for (final ch in chapters)
          (
            chapterIdx: ch.chapterIdx,
            title: ch.title,
            content: ch.content,
            offset: ch.contentOffset,
            len: ch.contentLen,
          ),
      ];
      // 在独立 Isolate 中单次打开文件句柄并先做粗筛（text.contains(q)），避免阻塞 UI 线程与朗读调度
      final hits = await Isolate.run(() {
        final out = <({
          int chapterIdx,
          String chapterTitle,
          int paragraphIdx,
          String snippet,
          int matchStartInSnippet,
          int matchLength,
        })>[];
        int totalMatches = 0;
        RandomAccessFile? raf;
        final canReadFile =
            filePath.isNotEmpty && !filePath.startsWith('builtin://');
        if (canReadFile) {
          final file = File(filePath);
          if (file.existsSync()) {
            raf = file.openSync(mode: FileMode.read);
          }
        }
        try {
          for (final ch in payloads) {
            String text;
            if (ch.content != null && ch.content!.isNotEmpty) {
              text = ch.content!;
            } else if (raf != null && ch.len > 0) {
              raf.setPositionSync(ch.offset);
              final bytes = raf.readSync(ch.len);
              text = utf8.decode(bytes, allowMalformed: true);
            } else {
              text = '';
            }
            // 快速跳过完全不含关键词的章节，省去拆行与对象分配
            final titleHit = ch.title.indexOf(q);
            final bodyContains = text.contains(q);
            if (titleHit < 0 && !bodyContains) continue;

            if (titleHit >= 0) {
              totalMatches++;
              if (out.length < maxResults) {
                final winStart = (titleHit - 16).clamp(0, ch.title.length);
                final winEnd =
                    (titleHit + q.length + 28).clamp(0, ch.title.length);
                final prefix = winStart > 0 ? '…' : '';
                final suffix = winEnd < ch.title.length ? '…' : '';
                out.add((
                  chapterIdx: ch.chapterIdx,
                  chapterTitle: ch.title,
                  paragraphIdx: 0,
                  snippet:
                      '$prefix${ch.title.substring(winStart, winEnd)}$suffix',
                  matchStartInSnippet: prefix.length + (titleHit - winStart),
                  matchLength: q.length,
                ));
              }
            }
            if (!bodyContains) continue;

            int paraIdx = 1; // 0 固定为章节标题，与 ChapterRecord.parseParagraphs 严格对齐
            int lineStart = 0;
            final textLen = text.length;
            while (lineStart <= textLen) {
              int nl = text.indexOf('\n', lineStart);
              if (nl < 0) nl = textLen;
              final line = text.substring(lineStart, nl).trim();
              lineStart = nl + 1;
              if (line.isEmpty) continue;
              final isImg =
                  line.startsWith(ChapterRecord.imageMarkerPrefix) &&
                      line.endsWith(ChapterRecord.imageMarkerSuffix);
              if (!isImg) {
                int idx = line.indexOf(q);
                while (idx >= 0) {
                  totalMatches++;
                  if (out.length < maxResults) {
                    final winStart = (idx - 16).clamp(0, line.length);
                    final winEnd = (idx + q.length + 28).clamp(0, line.length);
                    final prefix = winStart > 0 ? '…' : '';
                    final suffix = winEnd < line.length ? '…' : '';
                    out.add((
                      chapterIdx: ch.chapterIdx,
                      chapterTitle: ch.title,
                      paragraphIdx: paraIdx,
                      snippet:
                          '$prefix${line.substring(winStart, winEnd)}$suffix',
                      matchStartInSnippet: prefix.length + (idx - winStart),
                      matchLength: q.length,
                    ));
                  }
                  idx = line.indexOf(q, idx + q.length);
                }
              }
              paraIdx++;
              if (nl >= textLen) break;
            }
          }
        } finally {
          raf?.closeSync();
        }
        return (results: out, total: totalMatches);
      });
      if (nonce != _bookSearchNonce || !mounted) return;
      final results = [
        for (final h in hits.results)
          _BookSearchResult(
            chapterIdx: h.chapterIdx,
            chapterTitle: h.chapterTitle,
            paragraphIdx: h.paragraphIdx,
            snippet: h.snippet,
            matchStartInSnippet: h.matchStartInSnippet,
            matchLength: h.matchLength,
          ),
      ];
      setState(() {
        _bookSearchTotal = hits.total;
        _bookSearchResults = results;
        _isSearchingBook = false;
      });
    } catch (e, st) {
      if (nonce != _bookSearchNonce || !mounted) return;
      debugPrint('[bookSearch] 全书搜索失败: $e\n$st');
      setState(() => _isSearchingBook = false);
    }
  }

  Future<void> _jumpToBookSearchResult(_BookSearchResult item) async {
    _followTtsPage = false;
    if (item.chapterIdx == _chapterIdx && _pages.isNotEmpty) {
      final matches = _computeMatchesForPages(_searchQuery);
      final targetIdx = matches.indexWhere(
        (m) => m.paragraphIdx == item.paragraphIdx,
      );
      final targetPage = targetIdx >= 0
          ? matches[targetIdx].pageIndex
          : _pages.indexWhere(
              (p) => p.slices.any((s) => s.paragraphIdx == item.paragraphIdx),
            );
      setState(() {
        _searchMatches = matches;
        _activeSearchMatchIdx = targetIdx >= 0 ? targetIdx : 0;
        if (targetPage >= 0) {
          _pageIndex = _isDualColumn ? (targetPage ~/ 2) * 2 : targetPage;
        }
      });
      return;
    }
    _recomputeChapterSearchAfterJump = true;
    await _loadChapter(item.chapterIdx, targetParagraphIdx: item.paragraphIdx);
  }

  void _stepSearchMatch(int delta) {
    if (_searchMatches.isEmpty) return;
    final next = (_activeSearchMatchIdx + delta + _searchMatches.length) %
        _searchMatches.length;
    final targetPage = _searchMatches[next].pageIndex;
    setState(() {
      _activeSearchMatchIdx = next;
      _pageIndex = _isDualColumn ? (targetPage ~/ 2) * 2 : targetPage;
    });
  }

  void _handleEscape() {
    if (_showSearchBar) {
      _closeSearchBar();
      return;
    }
    if (_ttsCapsuleExpanded) {
      _collapseTtsCapsule();
      return;
    }
    if (_showTocSidebar) {
      setState(() => _showTocSidebar = false);
      return;
    }
    if (_showChrome) {
      _setChromeVisible(false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(readerSettingsProvider);
    final palette = settings.theme.palette;
    final tts = ref.watch(ttsControllerProvider);

    // 听书推进到下一页时自动平滑跟页，保持当前朗读句在视野内；出错时弹出清晰提示
    ref.listen<TtsPlaybackState>(ttsControllerProvider, (prev, next) {
      if (next.lastError != null && next.lastError != prev?.lastError && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(next.lastError!)),
        );
        ref.read(ttsControllerProvider.notifier).clearError();
      }
      // 后台/息屏期间暂停跟页动画与常亮续期，仅保留音频播放与锁屏信息更新，降低功耗
      if (!_appInForeground) return;
      final seg = next.currentSegment;
      if (!_followTtsPage ||
          !next.isPlaying ||
          seg == null ||
          seg.chapterIdx != _chapterIdx ||
          _pages.isEmpty) {
        return;
      }
      final prevPara = prev?.currentSegment?.paragraphIdx;
      if (prevPara == seg.paragraphIdx) return;
      final targetPage = _pages.indexWhere(
        (p) => p.slices.any((s) => s.paragraphIdx == seg.paragraphIdx),
      );
      if (targetPage >= 0) {
        final aligned = _isDualColumn ? (targetPage ~/ 2) * 2 : targetPage;
        if (aligned != _pageIndex) {
          _refreshKeepAwake();
          setState(() {
            _lastTurnDirection = aligned > _pageIndex ? 1 : -1;
            _pageIndex = aligned;
          });
        }
      }
    });

    final ttsActiveForBook =
        tts.isActive && tts.activeBookId == widget.book.id;
    final orbBottomSafe = MediaQuery.paddingOf(context).bottom;
    final capsuleBottom = _showChrome
        ? _measuredBottomBarHeight + 14.0
        : (orbBottomSafe + 20.0);
    final pillBottom = _showChrome
        ? (_measuredBottomBarHeight +
            (ttsActiveForBook && _ttsCapsuleExpanded ? 78.0 : 18.0))
        : (_ttsCapsuleExpanded && ttsActiveForBook
            ? orbBottomSafe + 84.0
            : _ttsOrbBottomOffset + 58.0);

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, control: true):
            _openInChapterSearch,
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true):
            _openInChapterSearch,
        const SingleActivator(LogicalKeyboardKey.comma, meta: true):
            _openTypographySheet,
        const SingleActivator(LogicalKeyboardKey.comma, control: true):
            _openTypographySheet,
        const SingleActivator(LogicalKeyboardKey.bracketLeft, meta: true): () =>
            Navigator.of(context).maybePop(),
        const SingleActivator(LogicalKeyboardKey.bracketLeft, control: true):
            () => Navigator.of(context).maybePop(),
        const SingleActivator(LogicalKeyboardKey.keyT, meta: true):
            _openTocAndNotesDrawer,
        const SingleActivator(LogicalKeyboardKey.keyT, control: true):
            _openTocAndNotesDrawer,
        const SingleActivator(LogicalKeyboardKey.escape): _handleEscape,
      },
      child: Focus(
        focusNode: _keyboardFocus,
        autofocus: true,
        onKeyEvent: (_, event) {
          // 正在搜索框或任意文本框（如笔记弹窗）输入时，放行空格、方向键与翻页键给输入框/中文输入法
          if (_searchFocusNode.hasFocus ||
              FocusManager.instance.primaryFocus != _keyboardFocus) {
            return KeyEventResult.ignored;
          }
          if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
            return KeyEventResult.ignored;
          }
          final key = event.logicalKey;
          if (key == LogicalKeyboardKey.arrowRight ||
              key == LogicalKeyboardKey.pageDown) {
            _nextPage();
            return KeyEventResult.handled;
          }
          if (key == LogicalKeyboardKey.arrowLeft ||
              key == LogicalKeyboardKey.pageUp) {
            _prevPage();
            return KeyEventResult.handled;
          }
          if (key == LogicalKeyboardKey.space && event is KeyDownEvent) {
            if (tts.isActive) {
              ref.read(ttsControllerProvider.notifier).togglePlayPause();
            } else {
              _nextPage();
            }
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: Scaffold(
          backgroundColor: palette.background,
          body: MouseRegion(
            onHover: (event) {
              InputModeTracker.record(event.kind);
              if (!isPrecisionPointer(event.kind)) return;
              if (_showTocSidebar || _isDraggingOrb || _showSearchBar) return;
              final height = MediaQuery.sizeOf(context).height;
              final nearEdge = event.localPosition.dy < (52 + _macTitlebarClearance) ||
                  event.localPosition.dy > height - 60;
              if (nearEdge && !_showChrome) {
                _setChromeVisible(true);
              }
            },
            child: Listener(
              onPointerDown: (e) {
                InputModeTracker.record(e.kind);
                _refreshKeepAwake();
              },
              onPointerSignal: (event) {
                if (event is PointerScrollEvent) {
                  InputModeTracker.record(event.kind);
                  _handlePointerScroll(event);
                }
              },
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onHorizontalDragStart: (details) {
                  _horizontalDragStartX = details.localPosition.dx;
                },
                onHorizontalDragEnd: (details) {
                  final startX = _horizontalDragStartX;
                  _horizontalDragStartX = null;
                  final box = _readerAreaKey.currentContext?.findRenderObject()
                      as RenderBox?;
                  final width = box?.size.width ?? MediaQuery.sizeOf(context).width;
                  // 保留左/右系统边缘返回手势区域（iOS 右滑返回 / Android 预测性返回）
                  if (startX != null &&
                      (startX < UiBreakpoints.systemEdgeGestureInset ||
                          startX > width - UiBreakpoints.systemEdgeGestureInset)) {
                    return;
                  }
                  final v = details.primaryVelocity ?? 0;
                  if (v < -220) _nextPage();
                  if (v > 220) _prevPage();
                },
                onTapUp: (details) {
                  if (_showTocSidebar) {
                    setState(() => _showTocSidebar = false);
                    return;
                  }
                  if (_showSearchBar) return;
                  final box = _readerAreaKey.currentContext?.findRenderObject()
                      as RenderBox?;
                  final width = box?.size.width ?? MediaQuery.sizeOf(context).width;
                  final dx = box != null
                      ? box.globalToLocal(details.globalPosition).dx
                      : details.localPosition.dx;
                  // 系统侧滑返回保护带不响应翻页
                  if (dx < UiBreakpoints.systemEdgeGestureInset ||
                      dx > width - UiBreakpoints.systemEdgeGestureInset) {
                    return;
                  }
                  if (dx < width * 0.3) {
                    _prevPage();
                  } else if (dx > width * 0.7) {
                    _nextPage();
                  } else {
                    _setChromeVisible(!_showChrome);
                  }
                },
                child: Stack(
                  key: _readerAreaKey,
                  children: [
                    SafeArea(
                      child: Padding(
                        padding: EdgeInsets.only(top: _macTitlebarClearance),
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            final media = MediaQuery.of(context);
                            final verticalFold =
                                FoldableLayout.findVerticalFold(
                              media.displayFeatures,
                              media.size,
                            );
                            final canSpread =
                                FoldableLayout.supportsDualColumnSpread(
                              width: constraints.maxWidth,
                              height: constraints.maxHeight,
                              verticalFold: verticalFold,
                            );
                            _isDualColumn =
                                canSpread && settings.dualColumnOnWide;
                            final textScaler = media.textScaler;
                            const topHeader = 34.0;
                            const bottomFooter = 34.0;
                            final availHeight = (constraints.maxHeight -
                                    topHeader -
                                    bottomFooter)
                                .clamp(120.0, 2000.0);

                            final double colWidth;
                            if (_isDualColumn) {
                              final metrics =
                                  FoldableLayout.computeSpreadMetrics(
                                availableWidth: constraints.maxWidth,
                                safeLeft: media.padding.left,
                                verticalFold: verticalFold,
                              );
                              colWidth = metrics.uniformColumnWidth;
                              _centerGapWidth = metrics.centerGapWidth;
                            } else {
                              colWidth = (constraints.maxWidth - 48)
                                  .clamp(240.0, 720.0);
                            }
                            final columnSize = Size(colWidth, availHeight);

                            if (_paragraphs.isNotEmpty &&
                                (_lastColumnSize != columnSize ||
                                    _lastSettings != settings ||
                                    _lastTextScaler != textScaler)) {
                              _lastColumnSize = columnSize;
                              _lastSettings = settings;
                              _lastTextScaler = textScaler;
                              _pages = PaginationEngine.paginate(
                                paragraphs: _paragraphs,
                                columnSize: columnSize,
                                settings: settings,
                                textColor: palette.primaryText,
                                textScaler: textScaler,
                              );
                              if (_hasPendingJump) {
                                _pageIndex = _resolveJumpPageIndex(_pages);
                                _hasPendingJump = false;
                                if (_recomputeChapterSearchAfterJump &&
                                    _searchQuery.isNotEmpty) {
                                  _recomputeChapterSearchAfterJump = false;
                                  final matches =
                                      _computeMatchesForPages(_searchQuery);
                                  final targetIdx = matches.indexWhere(
                                    (m) =>
                                        m.paragraphIdx ==
                                        _pendingTargetParagraphIdx,
                                  );
                                  _searchMatches = matches;
                                  _activeSearchMatchIdx =
                                      targetIdx >= 0 ? targetIdx : 0;
                                }
                                WidgetsBinding.instance.addPostFrameCallback((_) {
                                  if (mounted) _persistProgress();
                                });
                              } else if (_pageIndex >= _pages.length &&
                                  _pages.isNotEmpty) {
                                _pageIndex = _isDualColumn
                                    ? ((_pages.length - 1) ~/ 2) * 2
                                    : _pages.length - 1;
                              }
                            }

                            return Column(
                              children: [
                                _buildTopStatusLine(palette),
                                Expanded(
                                  child: Center(
                                    child: _pages.isEmpty
                                        ? const CircularProgressIndicator()
                                        : RepaintBoundary(
                                            child: _buildAnimatedSpread(
                                              palette,
                                              settings,
                                              tts,
                                              columnSize,
                                            ),
                                          ),
                                  ),
                                ),
                                _buildBottomStatusLine(palette),
                              ],
                            );
                          },
                        ),
                      ),
                    ),
                    if (_showTocSidebar)
                      Positioned.fill(
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => setState(() => _showTocSidebar = false),
                          child: ColoredBox(
                            color: Colors.black.withValues(alpha: 0.16),
                          ),
                        ),
                      ),
                    _buildTocSidebar(palette, _showTocSidebar),
                    AnimatedPositioned(
                      duration: const Duration(milliseconds: 220),
                      curve: Curves.easeOutCubic,
                      top: _showChrome ? 0 : -(88 + _macTitlebarClearance),
                      left: 0,
                      right: 0,
                      child: IgnorePointer(
                        ignoring: !_showChrome,
                        child: AnimatedOpacity(
                          duration: const Duration(milliseconds: 180),
                          opacity: _showChrome ? 1.0 : 0.0,
                          child: MouseRegion(
                            onEnter: (_) {
                              _pointerOverChrome = true;
                              _chromeAutoHideTimer?.cancel();
                            },
                            onExit: (_) {
                              _pointerOverChrome = false;
                              if (_showChrome) _scheduleChromeAutoHide();
                            },
                            child: _buildTopBar(palette),
                          ),
                        ),
                      ),
                    ),
                    if (_showSearchBar)
                      Positioned(
                        top: 8 + _macTitlebarClearance,
                        left: 16,
                        right: 16,
                        child: SafeArea(
                          bottom: false,
                          child: _buildFloatingSearchBar(palette),
                        ),
                      ),
                    AnimatedPositioned(
                      duration: const Duration(milliseconds: 220),
                      curve: Curves.easeOutCubic,
                      bottom: _showChrome ? 0 : -(_measuredBottomBarHeight + 48),
                      left: 0,
                      right: 0,
                      child: IgnorePointer(
                        ignoring: !_showChrome,
                        child: AnimatedOpacity(
                          duration: const Duration(milliseconds: 180),
                          opacity: _showChrome ? 1.0 : 0.0,
                          child: MouseRegion(
                            onEnter: (_) {
                              _pointerOverChrome = true;
                              _chromeAutoHideTimer?.cancel();
                            },
                            onExit: (_) {
                              _pointerOverChrome = false;
                              if (_showChrome) _scheduleChromeAutoHide();
                            },
                            child: _buildBottomBar(palette),
                          ),
                        ),
                      ),
                    ),
                    AnimatedPositioned(
                      duration: const Duration(milliseconds: 240),
                      curve: Curves.easeOutCubic,
                      left: 0,
                      right: 0,
                      bottom: capsuleBottom,
                      child: SafeArea(
                        top: false,
                        bottom: false,
                        child: IgnorePointer(
                          ignoring: !(ttsActiveForBook && _ttsCapsuleExpanded),
                          child: AnimatedSwitcher(
                            duration: const Duration(milliseconds: 240),
                            switchInCurve: Curves.easeOutCubic,
                            switchOutCurve: Curves.easeInCubic,
                            transitionBuilder: (child, anim) => FadeTransition(
                              opacity: anim,
                              child: ScaleTransition(
                                scale: Tween<double>(begin: 0.9, end: 1.0)
                                    .animate(anim),
                                child: child,
                              ),
                            ),
                            child: (ttsActiveForBook && _ttsCapsuleExpanded)
                                ? MouseRegion(
                                    key: const ValueKey('tts-capsule'),
                                    onEnter: (_) {
                                      _pointerOverTtsCapsule = true;
                                      _ttsAutoCollapseTimer?.cancel();
                                    },
                                    onExit: (_) {
                                      _pointerOverTtsCapsule = false;
                                      _scheduleTtsAutoCollapse();
                                    },
                                    child: _buildTtsCapsule(palette, tts),
                                  )
                                : const SizedBox.shrink(
                                    key: ValueKey('tts-capsule-empty'),
                                  ),
                          ),
                        ),
                      ),
                    ),
                    _buildTtsEdgeOrb(
                      palette,
                      tts,
                      visible: ttsActiveForBook && !_ttsCapsuleExpanded,
                    ),
                    if (_shouldShowReturnToTtsPill(tts))
                      AnimatedPositioned(
                        duration: const Duration(milliseconds: 240),
                        curve: Curves.easeOutCubic,
                        right: 20 + MediaQuery.paddingOf(context).right,
                        bottom: pillBottom,
                        child: _buildReturnToTtsPill(palette, tts),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFloatingSearchBar(ReaderPalette palette) {
    final isBookScope = _searchScope == _SearchScope.book;
    final total =
        isBookScope ? _bookSearchTotal : _searchMatches.length;
    final label = _searchQuery.isEmpty
        ? ''
        : (isBookScope
            ? (_isSearchingBook ? '搜索中…' : (total == 0 ? '无结果' : '$total 处'))
            : (total == 0 ? '无结果' : '${_activeSearchMatchIdx + 1}/$total'));
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 500),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Material(
              color: palette.surface.withValues(alpha: 0.96),
              elevation: 8,
              borderRadius: BorderRadius.circular(24),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: palette.divider),
                ),
                child: Row(
                  children: [
                    Icon(Icons.search_rounded,
                        size: 18, color: palette.secondaryText),
                    const SizedBox(width: 6),
                    InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: () => _setSearchScope(
                        isBookScope ? _SearchScope.chapter : _SearchScope.book,
                      ),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: palette.accent.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          isBookScope ? '全书' : '本章',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: palette.accent,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: _searchController,
                        focusNode: _searchFocusNode,
                        decoration: InputDecoration(
                          hintText:
                              isBookScope ? '搜索全书关键词…' : '搜索本章关键词…',
                          border: InputBorder.none,
                          isDense: true,
                        ),
                        textInputAction: TextInputAction.search,
                        onChanged: _onSearchTextChanged,
                        onSubmitted: (v) {
                          _searchDebounceTimer?.cancel();
                          if (isBookScope) {
                            _runBookSearch(v);
                          } else if (v.trim() != _searchQuery) {
                            _updateSearchMatches(v);
                          } else {
                            _stepSearchMatch(1);
                          }
                        },
                      ),
                    ),
                    if (label.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        child: Text(
                          label,
                          style: TextStyle(
                            fontSize: 12,
                            color: (!_isSearchingBook && total == 0)
                                ? Theme.of(context).colorScheme.error
                                : palette.secondaryText,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    if (!isBookScope) ...[
                      IconButton(
                        tooltip: '上一处',
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.keyboard_arrow_up_rounded,
                            size: 20),
                        onPressed:
                            total > 0 ? () => _stepSearchMatch(-1) : null,
                      ),
                      IconButton(
                        tooltip: '下一处',
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.keyboard_arrow_down_rounded,
                            size: 20),
                        onPressed: total > 0 ? () => _stepSearchMatch(1) : null,
                      ),
                    ],
                    IconButton(
                      tooltip: '关闭搜索 (Esc)',
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.close_rounded, size: 18),
                      onPressed: _closeSearchBar,
                    ),
                  ],
                ),
              ),
            ),
            if (isBookScope &&
                _searchQuery.isNotEmpty &&
                (_isSearchingBook || _bookSearchResults.isNotEmpty))
              Container(
                margin: const EdgeInsets.only(top: 8),
                constraints: const BoxConstraints(maxHeight: 280),
                decoration: BoxDecoration(
                  color: palette.surface.withValues(alpha: 0.97),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: palette.divider),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.14),
                      blurRadius: 16,
                      offset: const Offset(0, 6),
                    ),
                  ],
                ),
                clipBehavior: Clip.antiAlias,
                child: Material(
                  type: MaterialType.transparency,
                  child: _isSearchingBook
                      ? const Padding(
                          padding: EdgeInsets.all(20),
                          child: Center(
                            child: SizedBox(
                              width: 22,
                              height: 22,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          ),
                        )
                      : ListView.separated(
                          shrinkWrap: true,
                          itemCount: _bookSearchResults.length,
                          separatorBuilder: (_, __) =>
                              const Divider(height: 1),
                          itemBuilder: (_, i) {
                            final r = _bookSearchResults[i];
                            final s = r.matchStartInSnippet
                                .clamp(0, r.snippet.length);
                            final e = (s + r.matchLength)
                                .clamp(s, r.snippet.length);
                            return ListTile(
                              dense: true,
                              title: Text(
                                r.chapterTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: palette.accent,
                                ),
                              ),
                              subtitle: RichText(
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                text: TextSpan(
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: palette.secondaryText,
                                  ),
                                  children: [
                                    TextSpan(text: r.snippet.substring(0, s)),
                                    TextSpan(
                                      text: r.snippet.substring(s, e),
                                      style: TextStyle(
                                        color: palette.primaryText,
                                        fontWeight: FontWeight.w600,
                                        backgroundColor:
                                            const Color(0x66FFD54F),
                                      ),
                                    ),
                                    TextSpan(text: r.snippet.substring(e)),
                                  ],
                                ),
                              ),
                              onTap: () => _jumpToBookSearchResult(r),
                            );
                          },
                        ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildAnimatedSpread(
    ReaderPalette palette,
    ReaderSettings settings,
    TtsPlaybackState tts,
    Size columnSize,
  ) {
    final spread = KeyedSubtree(
      key: ValueKey('spread-$_chapterIdx-$_pageIndex-$_isDualColumn'),
      child: _buildPageSpread(palette, settings, tts, columnSize.width),
    );
    // 窗口尺寸或栏数变化时重置 Switcher，避免旧视口大小的退场页残留造成 RenderFlex 溢出
    final switcherKey = ValueKey(
      'switcher-${columnSize.width.round()}x${columnSize.height.round()}-$_isDualColumn',
    );
    switch (settings.pageTransition) {
      case PageTransitionStyle.none:
        return spread;
      case PageTransitionStyle.fade:
        return AnimatedSwitcher(
          key: switcherKey,
          duration: const Duration(milliseconds: 180),
          switchInCurve: Curves.easeOut,
          switchOutCurve: Curves.easeIn,
          child: spread,
        );
      case PageTransitionStyle.slide:
        return ClipRect(
          child: AnimatedSwitcher(
            key: switcherKey,
            duration: const Duration(milliseconds: 220),
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeInCubic,
            transitionBuilder: (child, anim) {
              final isIncoming = child.key == spread.key;
              final beginX = isIncoming
                  ? (_lastTurnDirection > 0 ? 0.08 : -0.08)
                  : (_lastTurnDirection > 0 ? -0.06 : 0.06);
              return FadeTransition(
                opacity: anim,
                child: SlideTransition(
                  position: Tween<Offset>(
                    begin: Offset(beginX, 0),
                    end: Offset.zero,
                  ).animate(anim),
                  child: child,
                ),
              );
            },
            child: spread,
          ),
        );
    }
  }

  Widget _buildTopStatusLine(ReaderPalette palette) {
    return SizedBox(
      height: 34,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Row(
          children: [
            Expanded(
              child: Text(
                _chapter?.title ?? widget.book.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: palette.secondaryText),
              ),
            ),
            if (_isCurrentPageBookmarked)
              Icon(Icons.bookmark_rounded, size: 15, color: palette.accent),
          ],
        ),
      ),
    );
  }

  IconData _batteryIconFor(int level) {
    if (level >= 90) return Icons.battery_full_rounded;
    if (level >= 70) return Icons.battery_6_bar_rounded;
    if (level >= 50) return Icons.battery_4_bar_rounded;
    if (level >= 30) return Icons.battery_3_bar_rounded;
    if (level >= 15) return Icons.battery_2_bar_rounded;
    return Icons.battery_alert_rounded;
  }

  Widget _buildBottomStatusLine(ReaderPalette palette) {
    final total = _pages.isEmpty ? 1 : _pages.length;
    final left = (_pageIndex + 1).clamp(1, total);
    final right = (_pageIndex + 2).clamp(1, total);
    final pageLabel = (_isDualColumn && right > left)
        ? '$left–$right / $total 页'
        : '$left / $total 页';
    final level = _batteryLevel;
    final statusStyle = TextStyle(
      fontSize: 11,
      color: palette.secondaryText,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return SizedBox(
      height: 34,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Row(
          children: [
            Flexible(
              child: Text(
                '第 ${_chapterIdx + 1} / ${widget.book.totalChapters} 章',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: statusStyle,
              ),
            ),
            const Spacer(),
            if (_clockText.isNotEmpty) ...[
              Text(_clockText, style: statusStyle),
              const SizedBox(width: 8),
            ],
            if (level != null) ...[
              Icon(
                _batteryIconFor(level),
                size: 13,
                color: level <= 15
                    ? Theme.of(context).colorScheme.error
                    : palette.secondaryText,
              ),
              const SizedBox(width: 2),
              Text('$level%', style: statusStyle),
              const SizedBox(width: 10),
            ],
            Text(pageLabel, style: statusStyle),
          ],
        ),
      ),
    );
  }

  Widget _buildPageSpread(
    ReaderPalette palette,
    ReaderSettings settings,
    TtsPlaybackState tts,
    double colWidth,
  ) {
    final leftIdx = _pageIndex.clamp(0, _pages.length - 1);
    final leftPage = _pages[leftIdx];

    if (!_isDualColumn) {
      return SizedBox(
        width: colWidth,
        child: _buildSingleColumn(leftPage, palette, settings, tts),
      );
    }

    final rightIdx = leftIdx + 1;
    final rightPage = rightIdx < _pages.length ? _pages[rightIdx] : null;
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: colWidth,
          child: _buildSingleColumn(leftPage, palette, settings, tts),
        ),
        SizedBox(
          width: _centerGapWidth,
          child: Center(
            child: Container(
              width: 1,
              margin: const EdgeInsets.symmetric(vertical: 8),
              color: palette.divider.withValues(alpha: 0.6),
            ),
          ),
        ),
        SizedBox(
          width: colWidth,
          child: rightPage != null
              ? _buildSingleColumn(rightPage, palette, settings, tts)
              : const SizedBox.shrink(),
        ),
      ],
    );
  }

  Widget _buildSingleColumn(
    RenderedPage page,
    ReaderPalette palette,
    ReaderSettings settings,
    TtsPlaybackState tts,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: page.slices.asMap().entries.map((entry) {
        final slice = entry.value;
        final isLastSlice = entry.key == page.slices.length - 1;
        if (slice.isImage) {
          final imgFile = File(slice.imagePath!);
          return GestureDetector(
            onTap: () => _openImageLightbox(slice.imagePath!),
            child: Container(
              width: double.infinity,
              height: slice.imageHeight ?? 220,
              margin: isLastSlice
                  ? EdgeInsets.zero
                  : EdgeInsets.only(bottom: settings.paragraphSpacing),
              decoration: BoxDecoration(
                color: palette.surface,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: palette.divider),
              ),
              clipBehavior: Clip.antiAlias,
              child: imgFile.existsSync()
                  ? Image.file(imgFile, fit: BoxFit.contain)
                  : Center(
                      child: Icon(Icons.broken_image_outlined,
                          color: palette.secondaryText),
                    ),
            ),
          );
        }

        final isTtsActive = tts.currentSegment != null &&
            tts.currentSegment!.chapterIdx == _chapterIdx &&
            tts.currentSegment!.paragraphIdx == slice.paragraphIdx;

        final ttsSpan = _ttsSpanHighlight(
            slice, settings, tts.currentSegment, palette.accent);

        final paragraphBox = AnimatedContainer(
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOutCubic,
          width: double.infinity,
          margin: isLastSlice
              ? EdgeInsets.zero
              : EdgeInsets.only(
                  bottom: slice.isHeading
                      ? settings.paragraphSpacing * 1.4
                      : settings.paragraphSpacing,
                ),
          padding: const EdgeInsets.symmetric(
            horizontal: PaginationEngine.sliceHorizontalPadding,
            vertical: PaginationEngine.sliceVerticalPadding,
          ),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(6),
            gradient: LinearGradient(
              begin: Alignment.centerLeft,
              end: Alignment.centerRight,
              stops: const [0.0, 0.5, 1.0],
              colors: isTtsActive
                  ? [
                      palette.ttsHighlight,
                      palette.ttsHighlight.withValues(alpha: 0.45),
                      palette.ttsHighlight.withValues(alpha: 0.0),
                    ]
                  : const [
                      Colors.transparent,
                      Colors.transparent,
                      Colors.transparent,
                    ],
            ),
            border: Border(
              left: BorderSide(
                color: isTtsActive
                    ? palette.accent.withValues(alpha: 0.9)
                    : Colors.transparent,
                width: PaginationEngine.sliceLeftBorderWidth,
              ),
            ),
          ),
          child: _SelectableTextSlice(
            key: ValueKey(
              'slice_${slice.paragraphIdx}_${slice.startChar}_${settings.fontId}_${settings.fontRevision}',
            ),
            text: slice.text,
            style: (() {
              final fontSpec = ReaderFonts.resolve(settings.fontId);
              return TextStyle(
                fontFamily: fontSpec.family,
                fontFamilyFallback: fontSpec.fallback,
                fontSize: slice.isHeading
                    ? settings.fontSize * 1.35
                    : settings.fontSize,
                fontWeight:
                    slice.isHeading ? FontWeight.w600 : FontWeight.w400,
                height: slice.isHeading ? 1.45 : settings.lineHeight,
                color: palette.primaryText,
              );
            })(),
            highlights: [
              ..._highlightsForSlice(slice, settings),
              if (ttsSpan != null) ttsSpan,
            ],
            selectionColor: palette.accent.withValues(alpha: 0.32),
            prefixLen: _prefixLenFor(slice, settings),
            rawStartChar: slice.startChar,
            rawEndChar: slice.endChar,
            onSelectionComplete:
                (rawStart, rawEnd, quote, globalAnchor, globalRect) =>
                    _showAnnotationUi(
              paragraphIdx: slice.paragraphIdx,
              startOffset: rawStart,
              endOffset: rawEnd,
              quoteText: quote,
              anchor: globalAnchor,
              selectionRect: globalRect,
            ),
            onLongPressWithoutDrag:
                (rawStart, rawEnd, quote, globalAnchor, globalRect) =>
                    _showAnnotationUi(
              paragraphIdx: slice.paragraphIdx,
              startOffset: rawStart,
              endOffset: rawEnd,
              quoteText: quote,
              anchor: globalAnchor,
              selectionRect: globalRect,
            ),
          ),
        );

        return GestureDetector(
          onSecondaryTapDown: (d) =>
              _showParagraphActions(slice, anchor: d.globalPosition),
          // 去掉句前悬停播放图标，保持正文纯净；可通过右键或长按菜单选择「从此处朗读」
          child: paragraphBox,
        );
      }).toList(),
    );
  }

  Widget _maybeBlur({
    required bool enabled,
    required double sigma,
    required Widget child,
  }) {
    if (!enabled) return child;
    return BackdropFilter(
      filter: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
      child: child,
    );
  }

  Widget _buildTopBar(ReaderPalette palette) {
    return ClipRect(
      child: _maybeBlur(
        enabled: _showChrome,
        sigma: 10,
        child: Container(
          decoration: BoxDecoration(
            color: palette.surface.withValues(alpha: 0.92),
            border: Border(
              bottom: BorderSide(
                color: palette.divider.withValues(alpha: 0.75),
                width: 0.6,
              ),
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.05),
                blurRadius: 10,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: SafeArea(
            bottom: false,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                Platform.isMacOS ? 76 : 8,
                2 + (Platform.isMacOS ? 4 : 0),
                8,
                2,
              ),
              child: Row(
                children: [
                  IconButton(
                    tooltip: '返回书架 (Cmd/Ctrl+[)',
                    icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 18),
                    onPressed: () => Navigator.pop(context),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      widget.book.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: palette.primaryText,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: ref.watch(appStringsProvider).t(
                      '搜索本章 / 全书 (Cmd/Ctrl+F)',
                      'Search Chapter / Book (Cmd/Ctrl+F)',
                    ),
                    icon: const Icon(Icons.search_rounded, size: 21),
                    onPressed: _openInChapterSearch,
                  ),
                  IconButton(
                    tooltip: _isCurrentPageBookmarked
                        ? ref.watch(appStringsProvider).t('移除书签', 'Remove Bookmark')
                        : ref.watch(appStringsProvider).t('添加书签', 'Add Bookmark'),
                    icon: Icon(
                      _isCurrentPageBookmarked
                          ? Icons.bookmark_rounded
                          : Icons.bookmark_border_rounded,
                      size: 21,
                      color: _isCurrentPageBookmarked ? palette.accent : null,
                    ),
                    onPressed: () {
                      _toggleBookmark();
                      _scheduleChromeAutoHide();
                    },
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _openRoleVoiceSheet() async {
    final modelMgr = ref.read(modelManagerProvider.notifier);
    await modelMgr.ensureInitialized();
    if (!mounted) return;
    final tts = ref.read(ttsControllerProvider);
    final notifier = ref.read(ttsControllerProvider.notifier);
    final palette = ref.read(readerSettingsProvider).theme.palette;
    _setChromeVisible(false);

    // 打开角色配置时自动暂停朗读，避免与试听重叠；配置完成关闭后自动从当前句续播
    final wasPlaying = tts.isPlaying && tts.activeBookId == widget.book.id;
    bool configChanged = false;
    if (wasPlaying) {
      notifier.togglePlayPause();
    }

    final chapterRoles = _paragraphs.isNotEmpty
        ? RuleBasedRoleSplitter.splitChapter(_chapterIdx, _paragraphs)
            .map((s) => s.roleName)
            .toSet()
            .toList()
        : tts.detectedRoles;
    final mergedRoles = <String>{
      ...chapterRoles,
      if (tts.activeBookId == widget.book.id) ...tts.detectedRoles,
    }.toList();
    try {
      await showRoleVoiceSheet(
        context: context,
        bookId: widget.book.id,
        activeEngine: tts.engine,
        enableDenoise: tts.enableDenoise,
        detectedRoles: mergedRoles,
        palette: palette,
        installedModelDir:
            modelMgr.getInstalledDirForEngine(tts.engine.engineKey),
        kokoroModelDir: modelMgr.getInstalledDirForEngine('kokoro_v11'),
        qwen3ModelDir: modelMgr.getInstalledDirForEngine('qwen3_06b'),
        onSwitchEngine: (engine) {
          configChanged = true;
          return notifier.setEngine(
            engine,
            bookId: widget.book.id,
          );
        },
        onOpenModelManager: () {
          Navigator.of(context).push(
            MaterialPageRoute<void>(builder: (_) => const ModelManagerPage()),
          );
        },
        onToggleDenoise: () {
          configChanged = true;
          notifier.toggleDenoise();
        },
        onUpdated: () {
          configChanged = true;
          notifier.reloadRoles(widget.book.id);
        },
        onPronunciationsUpdated: () {
          notifier.reloadPronunciations(widget.book.id);
        },
        strings: ref.read(appStringsProvider),
      );
    } finally {
      if (mounted) {
        if (configChanged) {
          await notifier.reloadRoles(widget.book.id);
        }
        if (mounted && wasPlaying && (ModalRoute.of(context)?.isCurrent ?? true)) {
          final latest = ref.read(ttsControllerProvider);
          if (latest.isPaused && latest.activeBookId == widget.book.id) {
            notifier.togglePlayPause();
          }
        }
        _restoreKeyboardFocus();
      }
    }
  }

  Widget _buildBottomBar(ReaderPalette palette) {
    final displayChapterIdx = (_chapterSliderPreviewIdx ?? _chapterIdx)
        .clamp(0, (widget.book.totalChapters - 1).clamp(0, 1 << 20));
    return ClipRect(
      key: _bottomBarKey,
      child: _maybeBlur(
        enabled: _showChrome,
        sigma: 10,
        child: Container(
          decoration: BoxDecoration(
            color: palette.surface.withValues(alpha: 0.92),
            border: Border(
              top: BorderSide(
                color: palette.divider.withValues(alpha: 0.75),
                width: 0.6,
              ),
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.06),
                blurRadius: 12,
                offset: const Offset(0, -2),
              ),
            ],
          ),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: SafeArea(
            top: false,
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 680),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (widget.book.totalChapters > 1)
                      Row(
                        children: [
                          TextButton(
                            onPressed: _chapterIdx > 0
                                ? () {
                                    _followTtsPage = false;
                                    _loadChapter(_chapterIdx - 1);
                                    _scheduleChromeAutoHide();
                                  }
                                : null,
                            child: Text(
                              ref.watch(appStringsProvider).t('上一章', 'Prev'),
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                          Expanded(
                            child: Slider(
                              value: displayChapterIdx.toDouble(),
                              min: 0,
                              max: (widget.book.totalChapters - 1).toDouble(),
                              divisions: widget.book.totalChapters - 1,
                              label: ref.watch(appStringsProvider).t(
                                '第 ${displayChapterIdx + 1} 章',
                                'Chapter ${displayChapterIdx + 1}',
                              ),
                              onChangeStart: (_) =>
                                  _chromeAutoHideTimer?.cancel(),
                              onChanged: (v) => setState(
                                  () => _chapterSliderPreviewIdx = v.round()),
                                onChangeEnd: (v) {
                                  final target = v.round();
                                  setState(() {
                                    _chapterSliderPreviewIdx = null;
                                    _followTtsPage = false;
                                  });
                                  _loadChapter(target);
                                  _scheduleChromeAutoHide();
                                },
                            ),
                          ),
                          Text(
                            '${displayChapterIdx + 1}/${widget.book.totalChapters}',
                            style: TextStyle(
                              fontSize: 11,
                              color: palette.secondaryText,
                              fontFeatures: const [
                                FontFeature.tabularFigures()
                              ],
                            ),
                          ),
                          TextButton(
                            onPressed:
                                _chapterIdx + 1 < widget.book.totalChapters
                                    ? () {
                                        _followTtsPage = false;
                                        _loadChapter(_chapterIdx + 1);
                                        _scheduleChromeAutoHide();
                                      }
                                    : null,
                            child: Text(
                              ref.watch(appStringsProvider).t('下一章', 'Next'),
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                        ],
                      ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        _BottomAction(
                          icon: Icons.format_list_bulleted_rounded,
                          label: ref.watch(appStringsProvider).t('目录/笔记', 'TOC'),
                          onTap: _openTocAndNotesDrawer,
                        ),
                        _BottomAction(
                          icon: Icons.headphones_rounded,
                          label: ref.watch(appStringsProvider).t('朗读', 'Listen'),
                          onTap: () {
                            final tts = ref.read(ttsControllerProvider);
                            final page = _pages.isNotEmpty
                                ? _pages[_pageIndex.clamp(0, _pages.length - 1)]
                                : null;
                            _setChromeVisible(false);
                            if (tts.isActive &&
                                tts.activeBookId == widget.book.id) {
                              _expandTtsCapsule();
                              if (tts.isPaused) {
                                ref
                                    .read(ttsControllerProvider.notifier)
                                    .togglePlayPause();
                              }
                            } else {
                              _startTtsAtParagraph(
                                  page?.firstParagraphIdx ?? 0);
                            }
                          },
                        ),
                        _BottomAction(
                          icon: Icons.record_voice_over_outlined,
                          label: ref.watch(appStringsProvider).t('角色配置', 'Voices'),
                          onTap: _openRoleVoiceSheet,
                        ),
                        _BottomAction(
                          icon: Icons.text_fields_rounded,
                          label: ref.watch(appStringsProvider).t('排版/主题', 'Style'),
                          onTap: () {
                            _setChromeVisible(false);
                            _openTypographySheet();
                          },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTtsCapsule(ReaderPalette palette, TtsPlaybackState tts) {
    final notifier = ref.read(ttsControllerProvider.notifier);
    final seg = tts.currentSegment;
    final media = MediaQuery.of(context);
    final screenWidth =
        (media.size.width - media.padding.horizontal).clamp(240.0, 4000.0);
    final isNarrow = screenWidth < 390;

    return Center(
      child: ClipRRect(
        borderRadius: BorderRadius.circular(30),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
          child: Container(
            constraints: BoxConstraints(
              maxWidth: (screenWidth - 24).clamp(260.0, 440.0),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: palette.surface.withValues(alpha: 0.94),
              borderRadius: BorderRadius.circular(30),
              border: Border.all(
                color: palette.divider.withValues(alpha: 0.9),
                width: 0.8,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.12),
                  blurRadius: 18,
                  offset: const Offset(0, 6),
                ),
              ],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Tooltip(
                    message: ref.watch(appStringsProvider).t(
                      '当前角色 · ${tts.engine.shortLabel}',
                      'Role · ${tts.engine.shortLabel}',
                    ),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 9, vertical: 4),
                      decoration: BoxDecoration(
                        color: palette.accent.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Text(
                        seg?.roleName == null || seg?.roleName == '旁白'
                            ? ref.watch(appStringsProvider).t('旁白', 'Narrator')
                            : seg!.roleName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: palette.accent,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 2),
                IconButton(
                  tooltip: ref.watch(appStringsProvider).t('上一句', 'Previous'),
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.skip_previous_rounded, size: 20),
                  onPressed: () {
                    notifier.skipPrevious();
                    _scheduleTtsAutoCollapse();
                  },
                ),
                IconButton(
                  tooltip: tts.isSwitchingEngine
                      ? ref.watch(appStringsProvider).t('正在切换模型...', 'Switching engine...')
                      : (tts.isPlaying
                          ? ref.watch(appStringsProvider).t('暂停', 'Pause')
                          : ref.watch(appStringsProvider).t('继续', 'Resume')),
                  visualDensity: VisualDensity.compact,
                  icon: tts.isSwitchingEngine
                      ? SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.2,
                            color: palette.accent,
                          ),
                        )
                      : Icon(
                          tts.isPlaying
                              ? Icons.pause_circle_filled_rounded
                              : Icons.play_circle_filled_rounded,
                          size: 32,
                          color: palette.accent,
                        ),
                  onPressed: tts.isSwitchingEngine
                      ? null
                      : () {
                          notifier.togglePlayPause();
                          _scheduleTtsAutoCollapse();
                        },
                ),
                IconButton(
                  tooltip: ref.watch(appStringsProvider).t('下一句', 'Next'),
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.skip_next_rounded, size: 20),
                  onPressed: () {
                    notifier.skipNext();
                    _scheduleTtsAutoCollapse();
                  },
                ),
                if (!isNarrow)
                  PopupMenuButton<double>(
                    tooltip: ref.watch(appStringsProvider).t('调整语速', 'Playback Speed'),
                    onOpened: () => _ttsAutoCollapseTimer?.cancel(),
                    onCanceled: _scheduleTtsAutoCollapse,
                    onSelected: (speed) {
                      notifier.setSpeed(speed);
                      _scheduleTtsAutoCollapse();
                    },
                    itemBuilder: (_) => [
                      for (final s in const [0.75, 1.0, 1.25, 1.5, 1.75, 2.0])
                        PopupMenuItem<double>(
                          value: s,
                          child: Row(
                            children: [
                              if ((tts.speed - s).abs() < 0.05)
                                Icon(Icons.check_rounded,
                                    size: 16, color: palette.accent)
                              else
                                const SizedBox(width: 16),
                              const SizedBox(width: 8),
                              Text('${s.toStringAsFixed(s == s.roundToDouble() ? 1 : 2)}x'),
                            ],
                          ),
                        ),
                    ],
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 6),
                      child: Text(
                        '${tts.speed.toStringAsFixed(tts.speed == tts.speed.roundToDouble() ? 1 : 2)}x',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: palette.primaryText,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ),
                PopupMenuButton<String>(
                  tooltip: ref.watch(appStringsProvider).t(
                    '更多设置（语速 / 定时 / 模型 / 角色）',
                    'More (Speed / Timer / Models / Voices)',
                  ),
                  onOpened: () => _ttsAutoCollapseTimer?.cancel(),
                  onCanceled: _scheduleTtsAutoCollapse,
                  icon: Icon(
                    Icons.more_horiz_rounded,
                    size: 20,
                    color: tts.sleepTimerMinutes != null ||
                            tts.stopAfterCurrentChapter
                        ? palette.accent
                        : palette.secondaryText,
                  ),
                  onSelected: (val) async {
                    _scheduleTtsAutoCollapse();
                    if (val.startsWith('speed_')) {
                      final sp = double.tryParse(val.substring(6));
                      if (sp != null) notifier.setSpeed(sp);
                      return;
                    }
                    switch (val) {
                      case 'engine_kokoro':
                        await notifier.setEngine(
                          TtsEngineType.kokoroV11,
                          bookId: widget.book.id,
                        );
                        break;
                      case 'engine_qwen3':
                        final qwenDir = ref
                            .read(modelManagerProvider.notifier)
                            .getInstalledDirForEngine('qwen3_06b');
                        if (qwenDir == null) {
                          if (!mounted) return;
                          Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => const ModelManagerPage(),
                            ),
                          );
                        } else {
                          await notifier.setEngine(
                            TtsEngineType.qwen3CustomVoice,
                            bookId: widget.book.id,
                          );
                        }
                        break;
                      case 'timer_15':
                        notifier.setStopAfterCurrentChapter(false);
                        notifier.setSleepTimer(15);
                        break;
                      case 'timer_30':
                        notifier.setStopAfterCurrentChapter(false);
                        notifier.setSleepTimer(30);
                        break;
                      case 'timer_60':
                        notifier.setStopAfterCurrentChapter(false);
                        notifier.setSleepTimer(60);
                        break;
                      case 'timer_chapter':
                        notifier.setStopAfterCurrentChapter(true);
                        break;
                      case 'timer_off':
                        notifier.setStopAfterCurrentChapter(false);
                        notifier.setSleepTimer(null);
                        break;
                      case 'roles':
                        _openRoleVoiceSheet();
                        break;
                      case 'models':
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => const ModelManagerPage(),
                          ),
                        );
                        break;
                    }
                  },
                  itemBuilder: (_) {
                    final s = ref.read(appStringsProvider);
                    final supportsDesktopEngines = Platform.isMacOS ||
                        Platform.isWindows ||
                        Platform.isLinux;
                    final modelMgr = ref.read(modelManagerProvider.notifier);
                    final hasQwen3 =
                        modelMgr.getInstalledDirForEngine('qwen3_06b') != null;
                    Widget checkedItem(bool active, String text) => Row(
                          children: [
                            if (active)
                              Icon(Icons.check_rounded,
                                  size: 16, color: palette.accent)
                            else
                              const SizedBox(width: 16),
                            const SizedBox(width: 8),
                            Text(text),
                          ],
                        );
                    return [
                      if (supportsDesktopEngines) ...[
                        PopupMenuItem<String>(
                          value: 'engine_kokoro',
                          child: checkedItem(
                            tts.engine == TtsEngineType.kokoroV11,
                            'Kokoro 1.1 FP32',
                          ),
                        ),
                        PopupMenuItem<String>(
                          value: 'engine_qwen3',
                          child: checkedItem(
                            tts.engine == TtsEngineType.qwen3CustomVoice,
                            hasQwen3
                                ? 'Qwen3 0.6B'
                                : s.t('Qwen3 0.6B（去下载）', 'Qwen3 0.6B (Download)'),
                          ),
                        ),
                        const PopupMenuDivider(),
                      ],
                      if (isNarrow) ...[
                        for (final sp in const [0.75, 1.0, 1.25, 1.5, 2.0])
                          PopupMenuItem<String>(
                            value: 'speed_$sp',
                            child: checkedItem(
                              (tts.speed - sp).abs() < 0.05,
                              s.t('语速：${sp}x', 'Speed: ${sp}x'),
                            ),
                          ),
                        const PopupMenuDivider(),
                      ],
                      PopupMenuItem<String>(
                        value: 'timer_15',
                        child: checkedItem(
                          !tts.stopAfterCurrentChapter &&
                              tts.sleepTimerMinutes == 15,
                          s.t('定时：15 分钟后停止', 'Sleep Timer: 15 min'),
                        ),
                      ),
                      PopupMenuItem<String>(
                        value: 'timer_30',
                        child: checkedItem(
                          !tts.stopAfterCurrentChapter &&
                              tts.sleepTimerMinutes == 30,
                          s.t('定时：30 分钟后停止', 'Sleep Timer: 30 min'),
                        ),
                      ),
                      PopupMenuItem<String>(
                        value: 'timer_60',
                        child: checkedItem(
                          !tts.stopAfterCurrentChapter &&
                              tts.sleepTimerMinutes == 60,
                          s.t('定时：60 分钟后停止', 'Sleep Timer: 60 min'),
                        ),
                      ),
                      PopupMenuItem<String>(
                        value: 'timer_chapter',
                        child: checkedItem(
                          tts.stopAfterCurrentChapter,
                          s.t('定时：播完本章停止', 'Sleep Timer: End of chapter'),
                        ),
                      ),
                      PopupMenuItem<String>(
                        value: 'timer_off',
                        child: checkedItem(
                          !tts.stopAfterCurrentChapter &&
                              tts.sleepTimerMinutes == null,
                          s.t('关闭定时', 'Timer Off'),
                        ),
                      ),
                      const PopupMenuDivider(),
                      PopupMenuItem<String>(
                        value: 'roles',
                        child: Text(s.t('角色与音色配置', 'Characters & Voices')),
                      ),
                      PopupMenuItem<String>(
                        value: 'models',
                        child: Text(s.t('本地模型中心', 'Local Speech Models')),
                      ),
                    ];
                  },
                ),
                IconButton(
                  tooltip: ref.watch(appStringsProvider).t('收起为悬浮球', 'Minimize'),
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 19),
                  onPressed: _collapseTtsCapsule,
                ),
                IconButton(
                  tooltip: '停止朗读',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.close_rounded, size: 18),
                  onPressed: () {
                    _collapseTtsCapsule();
                    notifier.stop();
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTtsEdgeOrb(
    ReaderPalette palette,
    TtsPlaybackState tts, {
    required bool visible,
  }) {
    final media = MediaQuery.of(context);
    final screenWidth = media.size.width;
    final screenHeight = media.size.height;
    final minBottom = (media.padding.bottom + 48.0).clamp(48.0, 200.0);
    final maxBottom =
        (screenHeight - media.padding.top - _macTitlebarClearance - 92.0)
            .clamp(minBottom, 2000.0);
    final bottom = _ttsOrbBottomOffset.clamp(minBottom, maxBottom);
    final sidePaddingLeft = media.padding.left + 14.0;
    final sidePaddingRight = media.padding.right + 14.0;

    return AnimatedPositioned(
      duration: _isDraggingOrb
          ? Duration.zero
          : const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      right: _ttsOrbOnRight
          ? (sidePaddingRight - _ttsOrbDragDx).clamp(8.0, screenWidth - 60.0)
          : null,
      left: !_ttsOrbOnRight
          ? (sidePaddingLeft + _ttsOrbDragDx).clamp(8.0, screenWidth - 60.0)
          : null,
      bottom: bottom,
      child: IgnorePointer(
        ignoring: !visible,
        child: AnimatedScale(
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutBack,
          scale: visible ? (_isDraggingOrb ? 1.08 : 1.0) : 0.0,
          child: AnimatedOpacity(
            duration: const Duration(milliseconds: 180),
            opacity: visible ? 1.0 : 0.0,
            child: GestureDetector(
              onPanStart: (_) => setState(() {
                _isDraggingOrb = true;
                _ttsOrbDragDx = 0;
              }),
              onPanUpdate: (details) {
                setState(() {
                  _ttsOrbBottomOffset =
                      (_ttsOrbBottomOffset - details.delta.dy)
                          .clamp(minBottom, maxBottom);
                  _ttsOrbDragDx += details.delta.dx;
                });
              },
              onPanEnd: (_) {
                final centerX = _ttsOrbOnRight
                    ? screenWidth - sidePaddingRight - 24 + _ttsOrbDragDx
                    : sidePaddingLeft + 24 + _ttsOrbDragDx;
                setState(() {
                  _ttsOrbOnRight = centerX >= screenWidth / 2;
                  _ttsOrbDragDx = 0;
                  _isDraggingOrb = false;
                });
              },
              onPanCancel: () => setState(() {
                _ttsOrbDragDx = 0;
                _isDraggingOrb = false;
              }),
              onTap: _expandTtsCapsule,
              child: Tooltip(
                message: tts.isPlaying
                    ? '朗读中（${tts.currentSegment?.roleName ?? '旁白'}）· 点击展开 / 拖动贴边'
                    : '已暂停 · 点击展开控制',
                child: ClipOval(
                  child: BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 240),
                      width: 48,
                      height: 48,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: palette.surface.withValues(alpha: 0.94),
                        border: Border.all(
                          color:
                              tts.isPlaying ? palette.accent : palette.divider,
                          width: tts.isPlaying ? 2 : 1.1,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color:
                                (tts.isPlaying ? palette.accent : Colors.black)
                                    .withValues(
                                        alpha: tts.isPlaying ? 0.28 : 0.14),
                            blurRadius: tts.isPlaying ? 14 : 10,
                            offset: const Offset(0, 4),
                          ),
                        ],
                      ),
                      child: Icon(
                        tts.isPlaying
                            ? Icons.graphic_eq_rounded
                            : Icons.play_arrow_rounded,
                        size: 22,
                        color: tts.isPlaying
                            ? palette.accent
                            : palette.secondaryText,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  bool _shouldShowReturnToTtsPill(TtsPlaybackState tts) {
    final seg = tts.currentSegment;
    if (!tts.isActive ||
        tts.activeBookId != widget.book.id ||
        seg == null ||
        _pages.isEmpty) {
      return false;
    }
    if (seg.chapterIdx != _chapterIdx) return true;
    final leftIdx = _pageIndex.clamp(0, _pages.length - 1);
    final visiblePages = <RenderedPage>[
      _pages[leftIdx],
      if (_isDualColumn && leftIdx + 1 < _pages.length) _pages[leftIdx + 1],
    ];
    return !visiblePages.any(
      (p) => p.slices.any((s) => s.paragraphIdx == seg.paragraphIdx),
    );
  }

  Widget _buildReturnToTtsPill(ReaderPalette palette, TtsPlaybackState tts) {
    final seg = tts.currentSegment!;
    return FilledButton.tonalIcon(
      onPressed: () {
        setState(() => _followTtsPage = true);
        if (seg.chapterIdx == _chapterIdx && _pages.isNotEmpty) {
          final targetPage = _pages.indexWhere(
            (p) => p.slices.any((s) => s.paragraphIdx == seg.paragraphIdx),
          );
          if (targetPage >= 0) {
            final aligned =
                _isDualColumn ? (targetPage ~/ 2) * 2 : targetPage;
            setState(() {
              _lastTurnDirection = aligned >= _pageIndex ? 1 : -1;
              _pageIndex = aligned;
            });
            _persistProgress();
            return;
          }
        }
        _loadChapter(seg.chapterIdx, targetParagraphIdx: seg.paragraphIdx);
      },
      icon: const Icon(Icons.my_location_rounded, size: 16),
      label: const Text('回到朗读处'),
    );
  }
}

class _SelectionMenuLayoutDelegate extends SingleChildLayoutDelegate {
  final Rect targetRect;
  final EdgeInsets safeArea;
  final bool showBelow;
  static const double _gap = 8.0;

  _SelectionMenuLayoutDelegate({
    required this.targetRect,
    required this.safeArea,
    required this.showBelow,
  });

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    return constraints.loosen();
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final minX = safeArea.left;
    final maxX =
        (size.width - safeArea.right - childSize.width).clamp(minX, size.width);
    final dx = (targetRect.center.dx - childSize.width / 2).clamp(minX, maxX);

    final minY = safeArea.top;
    final maxY = (size.height - safeArea.bottom - childSize.height)
        .clamp(minY, size.height);
    final dy = showBelow
        ? (targetRect.bottom + _gap).clamp(minY, maxY)
        : (targetRect.top - childSize.height - _gap).clamp(minY, maxY);
    return Offset(dx, dy);
  }

  @override
  bool shouldRelayout(covariant _SelectionMenuLayoutDelegate oldDelegate) {
    return oldDelegate.targetRect != targetRect ||
        oldDelegate.safeArea != safeArea ||
        oldDelegate.showBelow != showBelow;
  }
}

class _MenuArrowPainter extends CustomPainter {
  final Color color;
  final Color borderColor;
  final bool pointsUp;

  const _MenuArrowPainter({
    required this.color,
    required this.borderColor,
    required this.pointsUp,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path();
    if (pointsUp) {
      path.moveTo(0, size.height);
      path.lineTo(size.width / 2, 0);
      path.lineTo(size.width, size.height);
    } else {
      path.moveTo(0, 0);
      path.lineTo(size.width / 2, size.height);
      path.lineTo(size.width, 0);
    }
    path.close();
    canvas.drawPath(path, Paint()..color = color);
    final stroke = Paint()
      ..color = borderColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.8;
    if (pointsUp) {
      canvas.drawLine(
          Offset(0, size.height), Offset(size.width / 2, 0), stroke);
      canvas.drawLine(
          Offset(size.width / 2, 0), Offset(size.width, size.height), stroke);
    } else {
      canvas.drawLine(Offset.zero, Offset(size.width / 2, size.height), stroke);
      canvas.drawLine(
          Offset(size.width / 2, size.height), Offset(size.width, 0), stroke);
    }
  }

  @override
  bool shouldRepaint(covariant _MenuArrowPainter oldDelegate) {
    return oldDelegate.color != color ||
        oldDelegate.borderColor != borderColor ||
        oldDelegate.pointsUp != pointsUp;
  }
}

class _FloatingSelectionMenu extends StatelessWidget {
  final ReaderPalette palette;
  final bool arrowPointsUp;
  final double arrowTargetGlobalX;
  final VoidCallback onPlayFromHere;
  final VoidCallback onLookup;
  final VoidCallback? onFixPronunciation;
  final VoidCallback onCopy;
  final VoidCallback onNote;

  const _FloatingSelectionMenu({
    required this.palette,
    required this.arrowPointsUp,
    required this.arrowTargetGlobalX,
    required this.onPlayFromHere,
    required this.onLookup,
    this.onFixPronunciation,
    required this.onCopy,
    required this.onNote,
  });

  Widget _actionButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool highlight = false,
  }) {
    final fg = highlight ? palette.accent : palette.primaryText;
    return InkWell(
      borderRadius: BorderRadius.circular(18),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 15, color: fg),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: highlight ? FontWeight.w600 : FontWeight.w500,
                color: fg,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _divider() => Container(
        width: 0.8,
        height: 18,
        color: palette.divider,
      );

  @override
  Widget build(BuildContext context) {
    final fillColor = palette.surface.withValues(alpha: 0.96);
    final arrow = CustomPaint(
      size: const Size(14, 7),
      painter: _MenuArrowPainter(
        color: fillColor,
        borderColor: palette.divider,
        pointsUp: arrowPointsUp,
      ),
    );
    final pill = Material(
      color: Colors.transparent,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(24),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            decoration: BoxDecoration(
              color: fillColor,
              borderRadius: BorderRadius.circular(24),
              border: Border.all(color: palette.divider),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.16),
                  blurRadius: 16,
                  offset: const Offset(0, 6),
                ),
              ],
            ),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _actionButton(
                    icon: Icons.play_arrow_rounded,
                    label: '朗读',
                    highlight: true,
                    onTap: onPlayFromHere,
                  ),
                  _divider(),
                  _actionButton(
                    icon: Icons.search_rounded,
                    label: '查询',
                    onTap: onLookup,
                  ),
                  if (onFixPronunciation != null) ...[
                    _divider(),
                    _actionButton(
                      icon: Icons.spellcheck_rounded,
                      label: '读音',
                      onTap: onFixPronunciation!,
                    ),
                  ],
                  _divider(),
                  _actionButton(
                    icon: Icons.copy_rounded,
                    label: '复制',
                    onTap: onCopy,
                  ),
                  _divider(),
                  _actionButton(
                    icon: Icons.edit_note_rounded,
                    label: '笔记',
                    onTap: onNote,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (arrowPointsUp) arrow,
        pill,
        if (!arrowPointsUp) arrow,
      ],
    );
  }
}

class _AnnotationEditorContent extends StatefulWidget {
  final String quoteText;
  final ReaderPalette palette;
  final bool showCloseButton;
  final VoidCallback onClose;
  final Future<void> Function(int colorValue) onHighlight;
  final Future<void> Function(String noteText, int colorValue) onSaveNote;

  const _AnnotationEditorContent({
    required this.quoteText,
    required this.palette,
    required this.showCloseButton,
    required this.onClose,
    required this.onHighlight,
    required this.onSaveNote,
  });

  @override
  State<_AnnotationEditorContent> createState() =>
      _AnnotationEditorContentState();
}

class _AnnotationEditorContentState extends State<_AnnotationEditorContent> {
  final TextEditingController _noteController = TextEditingController();
  final FocusNode _noteFocusNode = FocusNode();
  int _selectedColor = _highlightColors[0];
  static const _highlightColors = [
    0x66FFD54F,
    0x6681C784,
    0x6664B5F6,
    0x66F06292,
  ];
  Animation<double>? _routeAnim;
  bool _requestedInitialFocus = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_requestedInitialFocus) return;
    final anim = ModalRoute.of(context)?.animation;
    if (anim != null && anim.status != AnimationStatus.completed) {
      _routeAnim?.removeStatusListener(_onRouteAnimStatus);
      _routeAnim = anim;
      anim.addStatusListener(_onRouteAnimStatus);
    } else {
      _scheduleFocusAndShowKeyboard();
    }
  }

  void _onRouteAnimStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) {
      _routeAnim?.removeStatusListener(_onRouteAnimStatus);
      _scheduleFocusAndShowKeyboard();
    }
  }

  void _scheduleFocusAndShowKeyboard() {
    if (_requestedInitialFocus) return;
    _requestedInitialFocus = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _forceFocusKeyboard();
    });
  }

  void _forceFocusKeyboard() {
    if (!mounted) return;
    if (!_noteFocusNode.hasFocus) {
      _noteFocusNode.requestFocus();
    }
    SystemChannels.textInput.invokeMethod<void>('TextInput.show');
  }

  @override
  void dispose() {
    _routeAnim?.removeStatusListener(_onRouteAnimStatus);
    _noteFocusNode.dispose();
    _noteController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final hasNote = _noteController.text.trim().isNotEmpty;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        widget.showCloseButton ? 16 : 4,
        20,
        20,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '高亮与笔记',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: p.primaryText,
                ),
              ),
              const Spacer(),
              if (widget.showCloseButton)
                IconButton(
                  tooltip: '关闭',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.close_rounded, size: 18),
                  onPressed: widget.onClose,
                ),
            ],
          ),
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            decoration: BoxDecoration(
              color: Color(_selectedColor).withValues(alpha: 0.16),
              borderRadius: BorderRadius.circular(8),
              border: Border(
                left: BorderSide(
                  color: Color(_selectedColor).withValues(alpha: 0.95),
                  width: 3,
                ),
              ),
            ),
            child: Text(
              widget.quoteText,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13.5,
                height: 1.5,
                color: p.primaryText,
              ),
            ),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _noteController,
            focusNode: _noteFocusNode,
            keyboardType: TextInputType.multiline,
            textInputAction: TextInputAction.newline,
            minLines: 2,
            maxLines: 4,
            onTap: _forceFocusKeyboard,
            onChanged: (_) => setState(() {}),
            decoration: const InputDecoration(
              hintText: '写下此刻的想法…',
              border: OutlineInputBorder(),
              isDense: true,
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              for (final c in _highlightColors)
                Padding(
                  padding: const EdgeInsets.only(right: 10),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(15),
                    onTap: () => setState(() => _selectedColor = c),
                    child: Container(
                      width: 26,
                      height: 26,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: Color(c).withValues(alpha: 0.9),
                        border: Border.all(
                          color: _selectedColor == c
                              ? p.primaryText
                              : Colors.transparent,
                          width: 2,
                        ),
                      ),
                      child: _selectedColor == c
                          ? Icon(Icons.check_rounded,
                              size: 14, color: p.primaryText)
                          : null,
                    ),
                  ),
                ),
              const Spacer(),
              TextButton(
                onPressed: () => widget.onHighlight(_selectedColor),
                child: const Text('仅划线'),
              ),
              const SizedBox(width: 6),
              FilledButton(
                onPressed: hasNote
                    ? () => widget.onSaveNote(
                          _noteController.text.trim(),
                          _selectedColor,
                        )
                    : null,
                child: const Text('保存笔记'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SliceHighlight {
  final int start;
  final int end;
  final Color color;
  final bool isNote;

  const _SliceHighlight({
    required this.start,
    required this.end,
    required this.color,
    this.isNote = false,
  });
}

class _SliceTextPainter extends CustomPainter {
  final TextPainter textPainter;
  final List<_SliceHighlight> highlights;
  final _SliceHighlight? selection;

  _SliceTextPainter({
    required this.textPainter,
    required this.highlights,
    this.selection,
  });

  @override
  void paint(Canvas canvas, Size size) {
    for (final h in highlights) {
      _paintRange(canvas, h);
    }
    final sel = selection;
    if (sel != null) {
      _paintRange(canvas, sel);
    }
    textPainter.paint(canvas, Offset.zero);
  }

  void _paintRange(Canvas canvas, _SliceHighlight h) {
    if (h.end <= h.start) return;
    final boxes = textPainter.getBoxesForSelection(
      TextSelection(baseOffset: h.start, extentOffset: h.end),
      boxHeightStyle: BoxHeightStyle.max,
    );
    final bg = Paint()..color = h.color;
    for (final b in boxes) {
      final rect = Rect.fromLTRB(b.left, b.top, b.right, b.bottom);
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(3)),
        bg,
      );
      if (h.isNote) {
        final underline = Paint()
          ..color = h.color.withValues(alpha: 1.0)
          ..strokeWidth = 1.6;
        canvas.drawLine(
          Offset(b.left, b.bottom + 0.5),
          Offset(b.right, b.bottom + 0.5),
          underline,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _SliceTextPainter oldDelegate) {
    return oldDelegate.textPainter != textPainter ||
        oldDelegate.highlights != highlights ||
        oldDelegate.selection != selection;
  }
}

class _SelectableTextSlice extends StatefulWidget {
  final String text;
  final TextStyle style;
  final List<_SliceHighlight> highlights;
  final Color selectionColor;
  final int prefixLen;
  final int rawStartChar;
  final int rawEndChar;
  final void Function(
          int rawStart, int rawEnd, String quote, Offset anchor, Rect? globalRect)
      onSelectionComplete;
  final void Function(
          int rawStart, int rawEnd, String quote, Offset anchor, Rect? globalRect)?
      onLongPressWithoutDrag;

  const _SelectableTextSlice({
    super.key,
    required this.text,
    required this.style,
    required this.highlights,
    required this.selectionColor,
    required this.prefixLen,
    required this.rawStartChar,
    required this.rawEndChar,
    required this.onSelectionComplete,
    this.onLongPressWithoutDrag,
  });

  @override
  State<_SelectableTextSlice> createState() => _SelectableTextSliceState();
}

class _SelectableTextSliceState extends State<_SelectableTextSlice> {
  int _selStart = -1;
  int _selEnd = -1;
  bool _selecting = false;
  Offset _lastGlobalPos = Offset.zero;
  TextPainter? _cachedPainter;
  double? _cachedMaxWidth;
  TextScaler? _cachedTextScaler;

  static const Set<PointerDeviceKind> _precisionDevices = {
    PointerDeviceKind.mouse,
    PointerDeviceKind.trackpad,
    PointerDeviceKind.stylus,
    PointerDeviceKind.invertedStylus,
  };

  @override
  void didUpdateWidget(covariant _SelectableTextSlice oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text || oldWidget.style != widget.style) {
      _cachedPainter = null;
      _cachedMaxWidth = null;
      _cachedTextScaler = null;
    }
  }

  @override
  void dispose() {
    _cachedPainter?.dispose();
    super.dispose();
  }

  TextPainter _layout(double maxWidth, TextScaler textScaler) {
    if (_cachedPainter != null &&
        _cachedMaxWidth == maxWidth &&
        _cachedTextScaler == textScaler) {
      return _cachedPainter!;
    }
    _cachedPainter?.dispose();
    _cachedPainter = TextPainter(
      text: TextSpan(text: widget.text, style: widget.style),
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
    )..layout(maxWidth: maxWidth);
    _cachedMaxWidth = maxWidth;
    _cachedTextScaler = textScaler;
    return _cachedPainter!;
  }

  int _offsetAt(Offset local, TextPainter tp) {
    return tp.getPositionForOffset(local).offset.clamp(0, widget.text.length);
  }

  int _displayToRaw(int display) {
    return (widget.rawStartChar + display - widget.prefixLen)
        .clamp(widget.rawStartChar, widget.rawEndChar);
  }

  void _beginSelect(Offset local, Offset global, TextPainter tp) {
    _lastGlobalPos = global;
    setState(() {
      _selecting = true;
      _selStart = _selEnd = _offsetAt(local, tp);
    });
  }

  void _updateSelect(Offset local, Offset global, TextPainter tp) {
    _lastGlobalPos = global;
    setState(() => _selEnd = _offsetAt(local, tp));
  }

  void _cancelSelection() {
    setState(() {
      _selecting = false;
      _selStart = -1;
      _selEnd = -1;
    });
  }

  ({int start, int end, String text}) _sentenceAround(int offset) {
    final text = widget.text;
    if (text.isEmpty) return (start: 0, end: 0, text: '');
    final safeOffset = offset.clamp(0, text.length - 1);
    const breaks = '。！？；…!?\n';
    int start = safeOffset;
    while (start > 0 && !breaks.contains(text[start - 1])) {
      start--;
    }
    int end = safeOffset + 1;
    while (end < text.length && !breaks.contains(text[end - 1])) {
      end++;
    }
    while (start < end && text[start].trim().isEmpty) {
      start++;
    }
    while (end > start && text[end - 1].trim().isEmpty) {
      end--;
    }
    final slice = end > start ? text.substring(start, end) : text.trim();
    return (start: start, end: end, text: slice);
  }

  Rect? _globalRectForRange(int start, int end) {
    final tp = _cachedPainter;
    final box = context.findRenderObject() as RenderBox?;
    if (tp == null || box == null || !box.hasSize || end <= start) return null;
    final boxes = tp.getBoxesForSelection(
      TextSelection(
        baseOffset: start.clamp(0, widget.text.length),
        extentOffset: end.clamp(0, widget.text.length),
      ),
      boxHeightStyle: BoxHeightStyle.max,
    );
    if (boxes.isEmpty) return null;
    // 取选区首行/整体包围盒，菜单优先居中悬浮在选区上方
    double left = boxes.first.left;
    double top = boxes.first.top;
    double right = boxes.first.right;
    double bottom = boxes.first.bottom;
    for (final b in boxes.skip(1)) {
      if (b.left < left) left = b.left;
      if (b.top < top) top = b.top;
      if (b.right > right) right = b.right;
      if (b.bottom > bottom) bottom = b.bottom;
    }
    final topLeft = box.localToGlobal(Offset(left, top));
    final bottomRight = box.localToGlobal(Offset(right, bottom));
    return Rect.fromPoints(topLeft, bottomRight);
  }

  void _finishSelection() {
    if (!_selecting) return;
    final start = _selStart < _selEnd ? _selStart : _selEnd;
    final end = _selStart < _selEnd ? _selEnd : _selStart;
    final anchor = _lastGlobalPos;
    setState(() {
      _selecting = false;
      _selStart = -1;
      _selEnd = -1;
    });
    if (end > start && end <= widget.text.length) {
      final quote = widget.text.substring(start, end).trim();
      if (quote.isNotEmpty) {
        final rect = _globalRectForRange(start, end);
        widget.onSelectionComplete(
          _displayToRaw(start),
          _displayToRaw(end),
          quote,
          anchor,
          rect,
        );
        return;
      }
    }
    final sentence = _sentenceAround(start);
    if (sentence.text.isNotEmpty) {
      final rect = _globalRectForRange(sentence.start, sentence.end);
      widget.onLongPressWithoutDrag?.call(
        _displayToRaw(sentence.start),
        _displayToRaw(sentence.end),
        sentence.text,
        anchor,
        rect,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth =
            constraints.maxWidth.isFinite ? constraints.maxWidth : 600.0;
        final tp = _layout(maxWidth, MediaQuery.textScalerOf(context));
        final selection = _selecting && _selStart >= 0 && _selEnd >= 0
            ? _SliceHighlight(
                start: _selStart < _selEnd ? _selStart : _selEnd,
                end: _selStart < _selEnd ? _selEnd : _selStart,
                color: widget.selectionColor,
              )
            : null;

        // 按输入设备能力（PointerDeviceKind）分流手势：
        // - 鼠标/触控板/触控笔：左键即时拖选文本（兼容 iPad + 妙控键盘与桌面端）
        // - 触摸屏：仅长按后拖选，绝不抢占左右滑动翻页（兼容 Windows 触屏笔记本与手机）
        return RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            PanGestureRecognizer:
                GestureRecognizerFactoryWithHandlers<PanGestureRecognizer>(
              () => PanGestureRecognizer(supportedDevices: _precisionDevices),
              (instance) {
                instance.onStart = (details) {
                  InputModeTracker.record(
                      details.kind ?? PointerDeviceKind.mouse);
                  _beginSelect(
                      details.localPosition, details.globalPosition, tp);
                };
                instance.onUpdate = (details) => _updateSelect(
                    details.localPosition, details.globalPosition, tp);
                instance.onEnd = (_) => _finishSelection();
                instance.onCancel = _cancelSelection;
              },
            ),
            LongPressGestureRecognizer:
                GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
              () => LongPressGestureRecognizer(),
              (instance) {
                instance.onLongPressStart = (details) {
                  HapticFeedback.selectionClick();
                  _beginSelect(
                      details.localPosition, details.globalPosition, tp);
                };
                instance.onLongPressMoveUpdate = (details) => _updateSelect(
                    details.localPosition, details.globalPosition, tp);
                instance.onLongPressEnd = (_) => _finishSelection();
                instance.onLongPressCancel = _cancelSelection;
              },
            ),
          },
          child: CustomPaint(
            size: Size(maxWidth, tp.height),
            painter: _SliceTextPainter(
              textPainter: tp,
              highlights: widget.highlights,
              selection: selection,
            ),
          ),
        );
      },
    );
  }
}

class _BottomAction extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  const _BottomAction({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 22),
            const SizedBox(height: 3),
            Text(label, style: const TextStyle(fontSize: 11)),
          ],
        ),
      ),
    );
  }
}

/// 目录章节列表：
/// - 每次打开目录或切回目录标签页时，自动按固定行高 `O(1)` 定位到当前阅读章节（位于视口上方约 30% 处，方便直接往后找后续章节）
/// - 当用户手动滑动远离当前章节时，右下角浮出轻量「定位当前」按钮一键跳回
class _TocChapterList extends StatefulWidget {
  static const double itemExtent = 48.0;

  final List<Map<String, Object?>> toc;
  final int currentChapterIdx;
  final int openToken;
  final ScrollController? externalController;
  final ValueChanged<int> onSelectChapter;

  const _TocChapterList({
    required this.toc,
    required this.currentChapterIdx,
    required this.openToken,
    required this.onSelectChapter,
    this.externalController,
  });

  @override
  State<_TocChapterList> createState() => _TocChapterListState();
}

class _TocChapterListState extends State<_TocChapterList> {
  ScrollController? _ownedController;
  bool _showLocateButton = false;

  ScrollController get _controller =>
      widget.externalController ?? (_ownedController ??= ScrollController());

  int get _currentListIndex => widget.toc.indexWhere(
        (e) => (e['chapter_idx'] as int) == widget.currentChapterIdx,
      );

  @override
  void initState() {
    super.initState();
    _attachListener();
    _scheduleJumpToCurrent();
  }

  @override
  void didUpdateWidget(covariant _TocChapterList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.externalController != widget.externalController) {
      oldWidget.externalController?.removeListener(_updateLocateButton);
      _attachListener();
    }
    if (oldWidget.openToken != widget.openToken ||
        oldWidget.currentChapterIdx != widget.currentChapterIdx ||
        oldWidget.toc.length != widget.toc.length) {
      _scheduleJumpToCurrent();
    }
  }

  void _attachListener() {
    _controller.removeListener(_updateLocateButton);
    _controller.addListener(_updateLocateButton);
  }

  @override
  void dispose() {
    widget.externalController?.removeListener(_updateLocateButton);
    _ownedController?.removeListener(_updateLocateButton);
    _ownedController?.dispose();
    super.dispose();
  }

  void _updateLocateButton() {
    if (!mounted || !_controller.hasClients) return;
    final targetIdx = _currentListIndex;
    if (targetIdx < 0) {
      if (_showLocateButton) setState(() => _showLocateButton = false);
      return;
    }
    final pos = _controller.position;
    final targetTop = targetIdx * _TocChapterList.itemExtent;
    final isVisible = targetTop >= pos.pixels - _TocChapterList.itemExtent &&
        targetTop <= pos.pixels + pos.viewportDimension;
    final shouldShow = !isVisible;
    if (shouldShow != _showLocateButton) {
      setState(() => _showLocateButton = shouldShow);
    }
  }

  void _scheduleJumpToCurrent() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_controller.hasClients) return;
      _jumpToCurrent(animate: false);
    });
  }

  void _jumpToCurrent({required bool animate}) {
    final targetIdx = _currentListIndex;
    if (targetIdx < 0 || !_controller.hasClients) return;
    final pos = _controller.position;
    // 将当前章放在视口上方约 30% 处，既能看到前几章，又能直接看到往后 10+ 章
    final desired =
        targetIdx * _TocChapterList.itemExtent - pos.viewportDimension * 0.30;
    final offset = desired.clamp(pos.minScrollExtent, pos.maxScrollExtent);
    if (animate) {
      _controller.animateTo(
        offset,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    } else {
      _controller.jumpTo(offset);
    }
    _updateLocateButton();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Stack(
      children: [
        ListView.builder(
          controller: _controller,
          itemExtent: _TocChapterList.itemExtent,
          itemCount: widget.toc.length,
          itemBuilder: (_, i) {
            final idx = widget.toc[i]['chapter_idx'] as int;
            final title = widget.toc[i]['title'] as String;
            final isCurrent = idx == widget.currentChapterIdx;
            return ListTile(
              dense: true,
              selected: isCurrent,
              title: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
              trailing: isCurrent
                  ? Text(
                      '当前',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: colorScheme.primary,
                      ),
                    )
                  : null,
              onTap: () => widget.onSelectChapter(idx),
            );
          },
        ),
        if (_showLocateButton)
          Positioned(
            right: 12,
            bottom: 12,
            child: Material(
              elevation: 3,
              color: colorScheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(20),
              child: InkWell(
                borderRadius: BorderRadius.circular(20),
                onTap: () => _jumpToCurrent(animate: true),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.my_location_rounded,
                        size: 15,
                        color: colorScheme.primary,
                      ),
                      const SizedBox(width: 5),
                      Text(
                        '定位当前',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: colorScheme.onSurface,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}