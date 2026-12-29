import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../core/database/app_database.dart';
import '../../core/i18n/app_locale.dart';
import '../../core/models/book_models.dart';
import '../../core/parser/book_parser.dart';
import '../../core/parser/demo_novel.dart';
import '../../core/platform/interaction_mode.dart';
import '../../core/theme/reader_theme.dart';
import '../reader/reader_page.dart';
import '../settings/settings_page.dart';
import '../tts_player/tts_controller.dart';

enum BookshelfSortMode { recent, title, progress }

extension BookshelfSortModeExt on BookshelfSortMode {
  String get label {
    switch (this) {
      case BookshelfSortMode.recent:
        return '最近阅读';
      case BookshelfSortMode.title:
        return '书名排序';
      case BookshelfSortMode.progress:
        return '阅读进度';
    }
  }

  String labelFor(AppStrings s) {
    switch (this) {
      case BookshelfSortMode.recent:
        return s.t('最近阅读', 'Recent');
      case BookshelfSortMode.title:
        return s.t('书名排序', 'Title');
      case BookshelfSortMode.progress:
        return s.t('阅读进度', 'Progress');
    }
  }
}

class BookshelfPage extends ConsumerStatefulWidget {
  const BookshelfPage({super.key});

  @override
  ConsumerState<BookshelfPage> createState() => _BookshelfPageState();
}

class _BookshelfPageState extends ConsumerState<BookshelfPage> {
  static const _sortPrefKey = 'bookshelf_sort_mode';
  List<Book> _books = [];
  bool _loading = true;
  bool _showSearch = false;
  String _searchQuery = '';
  BookshelfSortMode _sortMode = BookshelfSortMode.recent;
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();

  @override
  void initState() {
    super.initState();
    _loadPrefsAndBooks();
  }

  @override
  void dispose() {
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  Future<void> _loadPrefsAndBooks() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final idx = prefs.getInt(_sortPrefKey) ?? 0;
      if (mounted) {
        _sortMode = BookshelfSortMode
            .values[idx.clamp(0, BookshelfSortMode.values.length - 1)];
      }
    } catch (_) {
      // 测试环境忽略偏好读取异常
    }
    await _loadBooks();
  }

  Future<void> _setSortMode(BookshelfSortMode mode) async {
    setState(() => _sortMode = mode);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_sortPrefKey, mode.index);
    } catch (_) {
      // 忽略写入异常
    }
  }

  List<Book> get _displayedBooks {
    final q = _searchQuery.trim().toLowerCase();
    final filtered = q.isEmpty
        ? List<Book>.of(_books)
        : _books
            .where((b) =>
                b.title.toLowerCase().contains(q) ||
                b.author.toLowerCase().contains(q) ||
                b.format.name.toLowerCase().contains(q))
            .toList();

    switch (_sortMode) {
      case BookshelfSortMode.recent:
        filtered.sort((a, b) => b.lastReadAt.compareTo(a.lastReadAt));
        break;
      case BookshelfSortMode.title:
        filtered.sort((a, b) => a.title.compareTo(b.title));
        break;
      case BookshelfSortMode.progress:
        filtered.sort((a, b) => b.progress.compareTo(a.progress));
        break;
    }
    return filtered;
  }

  Future<void> _loadBooks() async {
    if (!mounted) return;
    setState(() => _loading = true);
    var books = await AppDatabase.instance.listBooks();
    if (books.isEmpty) {
      final sample = createSampleNovel();
      await AppDatabase.instance
          .insertBookWithChapters(sample.book, sample.chapters);
      books = await AppDatabase.instance.listBooks();
    }
    if (mounted) {
      setState(() {
        _books = books;
        _loading = false;
      });
    }
  }

  Future<void> _importBook() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['txt', 'epub'],
    );
    final path = result?.files.single.path;
    if (path == null) return;

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('正在探测编码并建立章节索引...')),
    );

    try {
      final parsed = await BookParser.parseFile(path);
      await AppDatabase.instance
          .insertBookWithChapters(parsed.book, parsed.chapters);
      await _loadBooks();
      if (mounted) {
        final s = ref.read(appStringsProvider);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              s.t(
                '已导入《${parsed.book.title}》（共 ${parsed.chapters.length} 章）',
                'Imported "${parsed.book.title}" (${parsed.chapters.length} chapters)',
              ),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        final s = ref.read(appStringsProvider);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(s.t('导入失败：$e', 'Import failed: $e'))),
        );
      }
    }
  }

  Future<void> _openBook(Book book) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => ReaderPage(book: book)),
    );
    await _loadBooks();
  }

  Future<void> _resetProgress(Book book) async {
    await AppDatabase.instance.updateBookProgress(book.id, 0, 0, 0);
    await _loadBooks();
    if (mounted) {
      final s = ref.read(appStringsProvider);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            s.t(
              '已重置《${book.title}》阅读进度',
              'Reset progress for "${book.title}"',
            ),
          ),
        ),
      );
    }
  }

  Future<void> _editBookInfo(Book book) async {
    final s = ref.read(appStringsProvider);
    final result = await showDialog<({String title, String author})>(
      context: context,
      builder: (ctx) => _EditBookInfoDialog(book: book, s: s),
    );
    if (result == null) return;
    await AppDatabase.instance.updateBookMetadata(
      bookId: book.id,
      title: result.title,
      author: result.author,
    );
    await _loadBooks();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            s.t('已更新《${result.title}》信息', 'Updated "${result.title}"'),
          ),
        ),
      );
    }
  }

  Future<void> _deleteBook(Book book) async {
    final s = ref.read(appStringsProvider);
    final colorScheme = Theme.of(context).colorScheme;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.t('移除书籍', 'Remove Book')),
        content: Text(
          s.t(
            '确定从书架移除《${book.title}》吗？',
            'Remove "${book.title}" from your library?',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(s.t('取消', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: colorScheme.error,
              foregroundColor: colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(s.t('移除', 'Remove')),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      ref.read(ttsControllerProvider.notifier).stopIfBook(book.id);
      await AppDatabase.instance.softDeleteBook(book.id);
      await _loadBooks();
    }
  }

  Future<void> _handleBookAction(Book book, String action) async {
    switch (action) {
      case 'open':
        await _openBook(book);
        break;
      case 'edit':
        await _editBookInfo(book);
        break;
      case 'reset':
        await _resetProgress(book);
        break;
      case 'delete':
        await _deleteBook(book);
        break;
    }
  }

  Future<void> _showBookContextMenu(Book book, Offset globalPosition) async {
    final s = ref.read(appStringsProvider);
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final selected = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        globalPosition & const Size(2, 2),
        Offset.zero & overlay.size,
      ),
      items: [
        PopupMenuItem(
          value: 'open',
          child: Row(
            children: [
              const Icon(Icons.menu_book_rounded, size: 18),
              const SizedBox(width: 10),
              Text(s.t('打开阅读', 'Open')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'edit',
          child: Row(
            children: [
              const Icon(Icons.edit_outlined, size: 18),
              const SizedBox(width: 10),
              Text(s.t('详情与编辑', 'Details & Edit')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'reset',
          child: Row(
            children: [
              const Icon(Icons.restart_alt_rounded, size: 18),
              const SizedBox(width: 10),
              Text(s.t('重置阅读进度', 'Reset Progress')),
            ],
          ),
        ),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: 'delete',
          child: Row(
            children: [
              Icon(
                Icons.delete_outline_rounded,
                size: 18,
                color: Theme.of(context).colorScheme.error,
              ),
              const SizedBox(width: 10),
              Text(
                s.t('从书架移除', 'Remove'),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
          ),
        ),
      ],
    );
    if (selected != null && mounted) {
      await _handleBookAction(book, selected);
    }
  }

  Future<void> _showBookActionSheet(Book book) async {
    final s = ref.read(appStringsProvider);
    final palette = ref.read(readerSettingsProvider).theme.palette;
    final selected = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    book.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: palette.primaryText,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    s.t(
                      '${book.author} · ${book.format.name.toUpperCase()} · ${book.totalChapters} 章',
                      '${book.author} · ${book.format.name.toUpperCase()} · ${book.totalChapters} chapters',
                    ),
                    style: TextStyle(
                      fontSize: 12,
                      color: palette.secondaryText,
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.menu_book_rounded),
              title: Text(s.t('打开阅读', 'Open')),
              onTap: () => Navigator.pop(ctx, 'open'),
            ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: Text(s.t('详情与编辑', 'Details & Edit')),
              onTap: () => Navigator.pop(ctx, 'edit'),
            ),
            ListTile(
              leading: const Icon(Icons.restart_alt_rounded),
              title: Text(s.t('重置阅读进度', 'Reset Progress')),
              onTap: () => Navigator.pop(ctx, 'reset'),
            ),
            ListTile(
              leading: Icon(
                Icons.delete_outline_rounded,
                color: Theme.of(ctx).colorScheme.error,
              ),
              title: Text(
                s.t('从书架移除', 'Remove'),
                style: TextStyle(color: Theme.of(ctx).colorScheme.error),
              ),
              onTap: () => Navigator.pop(ctx, 'delete'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (selected != null && mounted) {
      await _handleBookAction(book, selected);
    }
  }

  void _toggleSearch() {
    setState(() {
      _showSearch = !_showSearch;
      if (!_showSearch) {
        _searchQuery = '';
        _searchController.clear();
      }
    });
    if (_showSearch) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _searchFocusNode.requestFocus();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(readerSettingsProvider);
    final s = ref.watch(appStringsProvider);
    final palette = settings.theme.palette;
    final screenWidth = MediaQuery.sizeOf(context).width;
    final isCompact = UiBreakpoints.isCompact(screenWidth);
    final visibleBooks = _displayedBooks;

    return Listener(
      onPointerDown: (e) => InputModeTracker.record(e.kind),
      onPointerHover: (e) => InputModeTracker.record(e.kind),
      child: Scaffold(
        backgroundColor: palette.background,
        appBar: AppBar(
          titleSpacing: Platform.isMacOS ? 76 : NavigationToolbar.kMiddleSpacing,
          title: Text(
            s.t('书架', 'Library'),
            style: TextStyle(
              fontSize: 24,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.3,
              color: palette.primaryText,
            ),
          ),
          actions: [
            IconButton(
              tooltip: _showSearch
                  ? s.t('收起搜索', 'Hide Search')
                  : s.t('搜索书架', 'Search Library'),
              icon: Icon(_showSearch
                  ? Icons.search_off_rounded
                  : Icons.search_rounded),
              onPressed: _toggleSearch,
            ),
            PopupMenuButton<BookshelfSortMode>(
              tooltip: s.t(
                '排序方式（当前：${_sortMode.labelFor(s)}）',
                'Sort (${_sortMode.labelFor(s)})',
              ),
              icon: const Icon(Icons.sort_rounded),
              onSelected: _setSortMode,
              itemBuilder: (_) => [
                for (final mode in BookshelfSortMode.values)
                  PopupMenuItem<BookshelfSortMode>(
                    value: mode,
                    child: Row(
                      children: [
                        if (_sortMode == mode)
                          Icon(Icons.check_rounded,
                              size: 16, color: palette.accent)
                        else
                          const SizedBox(width: 16),
                        const SizedBox(width: 8),
                        Text(mode.labelFor(s)),
                      ],
                    ),
                  ),
              ],
            ),
            IconButton(
              tooltip: s.t('系统设置', 'Settings'),
              icon: const Icon(Icons.settings_outlined),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const SettingsPage()),
              ),
            ),
            if (!isCompact)
              Padding(
                padding: const EdgeInsets.only(right: 12),
                child: FilledButton.tonalIcon(
                  onPressed: _importBook,
                  icon: const Icon(Icons.add_rounded, size: 18),
                  label: Text(s.t('导入 TXT / EPUB', 'Import TXT / EPUB')),
                ),
              )
            else
              const SizedBox(width: 6),
          ],
        ),
        floatingActionButton: isCompact
            ? FloatingActionButton.extended(
                onPressed: _importBook,
                icon: const Icon(Icons.add_rounded),
                label: Text(s.t('导入', 'Import')),
              )
            : null,
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : Column(
                children: [
                  if (_showSearch)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
                      child: TextField(
                        controller: _searchController,
                        focusNode: _searchFocusNode,
                        decoration: InputDecoration(
                          hintText: s.t('搜索书名、作者或格式…', 'Search title, author, or format…'),
                          prefixIcon: const Icon(Icons.search_rounded, size: 20),
                          suffixIcon: _searchQuery.isNotEmpty
                              ? IconButton(
                                  tooltip: s.t('清除', 'Clear'),
                                  icon: const Icon(Icons.clear_rounded, size: 18),
                                  onPressed: () {
                                    _searchController.clear();
                                    setState(() => _searchQuery = '');
                                  },
                                )
                              : null,
                          filled: true,
                          fillColor: palette.surface,
                          isDense: true,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: palette.divider),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: palette.divider),
                          ),
                        ),
                        onChanged: (v) => setState(() => _searchQuery = v),
                      ),
                    ),
                  Expanded(
                    child: visibleBooks.isEmpty
                        ? Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  _searchQuery.isNotEmpty
                                      ? Icons.search_off_rounded
                                      : Icons.menu_book_outlined,
                                  size: 48,
                                  color: palette.secondaryText
                                      .withValues(alpha: 0.6),
                                ),
                                const SizedBox(height: 12),
                                Text(
                                  _searchQuery.isNotEmpty
                                      ? s.t(
                                          '未找到匹配“$_searchQuery”的书籍',
                                          'No books match "$_searchQuery"',
                                        )
                                      : s.t('书架空空如也', 'Your library is empty'),
                                  style: TextStyle(
                                    fontSize: 15,
                                    color: palette.secondaryText,
                                  ),
                                ),
                                const SizedBox(height: 16),
                                if (_searchQuery.isEmpty)
                                  FilledButton.tonalIcon(
                                    onPressed: _importBook,
                                    icon:
                                        const Icon(Icons.add_rounded, size: 18),
                                    label: Text(s.t('导入第一本书', 'Import Your First Book')),
                                  )
                                else
                                  TextButton(
                                    onPressed: () {
                                      _searchController.clear();
                                      setState(() => _searchQuery = '');
                                    },
                                    child: Text(s.t('清除筛选', 'Clear Filter')),
                                  ),
                              ],
                            ),
                          )
                        : LayoutBuilder(
                            builder: (context, constraints) {
                              final width = constraints.maxWidth;
                              final crossAxisCount = width >= 1100
                                  ? 6
                                  : width >= UiBreakpoints.expanded
                                      ? 4
                                      : width >= 540
                                          ? 3
                                          : 2;
                              return GridView.builder(
                                padding: EdgeInsets.fromLTRB(
                                  20,
                                  16,
                                  20,
                                  isCompact ? 92 : 24,
                                ),
                                gridDelegate:
                                    SliverGridDelegateWithFixedCrossAxisCount(
                                  crossAxisCount: crossAxisCount,
                                  childAspectRatio: 0.64,
                                  crossAxisSpacing: 18,
                                  mainAxisSpacing: 22,
                                ),
                                itemCount: visibleBooks.length,
                                itemBuilder: (context, index) {
                                  final book = visibleBooks[index];
                                  return _BookCard(
                                    book: book,
                                    palette: palette,
                                    onTap: () => _openBook(book),
                                    onLongPress: () =>
                                        _showBookActionSheet(book),
                                    onSecondaryTapDown: (details) =>
                                        _showBookContextMenu(
                                            book, details.globalPosition),
                                  );
                                },
                              );
                            },
                          ),
                  ),
                ],
              ),
      ),
    );
  }
}

class _EditBookInfoDialog extends StatefulWidget {
  final Book book;
  final AppStrings s;
  const _EditBookInfoDialog({required this.book, required this.s});

  @override
  State<_EditBookInfoDialog> createState() => _EditBookInfoDialogState();
}

class _EditBookInfoDialogState extends State<_EditBookInfoDialog> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _authorCtrl;

  @override
  void initState() {
    super.initState();
    _titleCtrl = TextEditingController(text: widget.book.title);
    _authorCtrl = TextEditingController(text: widget.book.author);
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _authorCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    final percent = (widget.book.progress * 100).round();
    return AlertDialog(
      title: Text(s.t('书籍详情与编辑', 'Book Details & Edit')),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _titleCtrl,
              decoration: InputDecoration(
                labelText: s.t('书名', 'Title'),
                border: const OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _authorCtrl,
              decoration: InputDecoration(
                labelText: s.t('作者', 'Author'),
                border: const OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              s.t(
                '格式：${widget.book.format.name.toUpperCase()} · 共 ${widget.book.totalChapters} 章 · 进度 $percent%',
                'Format: ${widget.book.format.name.toUpperCase()} · ${widget.book.totalChapters} chapters · $percent%',
              ),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 4),
            Text(
              widget.book.filePath,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(s.t('取消', 'Cancel')),
        ),
        FilledButton(
          onPressed: () {
            final title = _titleCtrl.text.trim();
            if (title.isEmpty) return;
            Navigator.pop(
              context,
              (title: title, author: _authorCtrl.text.trim()),
            );
          },
          child: Text(s.t('保存', 'Save')),
        ),
      ],
    );
  }
}

class _BookCard extends StatelessWidget {
  final Book book;
  final ReaderPalette palette;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final void Function(TapDownDetails details) onSecondaryTapDown;

  const _BookCard({
    required this.book,
    required this.palette,
    required this.onTap,
    required this.onLongPress,
    required this.onSecondaryTapDown,
  });

  @override
  Widget build(BuildContext context) {
    final percent = (book.progress * 100).round();
    return GestureDetector(
      onSecondaryTapDown: onSecondaryTapDown,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        onLongPress: onLongPress,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: palette.surface,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: palette.divider),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.05),
                      blurRadius: 12,
                      offset: const Offset(0, 6),
                    ),
                  ],
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: palette.accent.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        book.format.name.toUpperCase(),
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: palette.accent,
                        ),
                      ),
                    ),
                    const Spacer(),
                    Text(
                      book.title,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 16,
                        height: 1.35,
                        fontWeight: FontWeight.w600,
                        color: palette.primaryText,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      book.author,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style:
                          TextStyle(fontSize: 12, color: palette.secondaryText),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: book.progress,
                      minHeight: 3,
                      backgroundColor: palette.divider,
                      color: palette.accent,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '$percent%',
                  style: TextStyle(fontSize: 11, color: palette.secondaryText),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}