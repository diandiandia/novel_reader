import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../core/database/app_database.dart';
import '../../core/models/book_models.dart';
import '../../core/parser/book_parser.dart';
import '../../core/parser/demo_novel.dart';
import '../../core/platform/interaction_mode.dart';
import '../../core/theme/reader_theme.dart';
import '../model_manager/model_manager_page.dart';
import '../reader/reader_page.dart';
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
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text(
                  '已导入《${parsed.book.title}》（共 ${parsed.chapters.length} 章）')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('导入失败：$e')),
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
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已重置《${book.title}》阅读进度')),
      );
    }
  }

  Future<void> _editBookInfo(Book book) async {
    final result = await showDialog<({String title, String author})>(
      context: context,
      builder: (ctx) => _EditBookInfoDialog(book: book),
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
        SnackBar(content: Text('已更新《${result.title}》信息')),
      );
    }
  }

  Future<void> _deleteBook(Book book) async {
    final colorScheme = Theme.of(context).colorScheme;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('移除书籍'),
        content: Text('确定从书架移除《${book.title}》吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: colorScheme.error,
              foregroundColor: colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('移除'),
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
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final selected = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        globalPosition & const Size(2, 2),
        Offset.zero & overlay.size,
      ),
      items: [
        const PopupMenuItem(
          value: 'open',
          child: Row(
            children: [
              Icon(Icons.menu_book_rounded, size: 18),
              SizedBox(width: 10),
              Text('打开阅读'),
            ],
          ),
        ),
        const PopupMenuItem(
          value: 'edit',
          child: Row(
            children: [
              Icon(Icons.edit_outlined, size: 18),
              SizedBox(width: 10),
              Text('详情与编辑'),
            ],
          ),
        ),
        const PopupMenuItem(
          value: 'reset',
          child: Row(
            children: [
              Icon(Icons.restart_alt_rounded, size: 18),
              SizedBox(width: 10),
              Text('重置阅读进度'),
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
                '从书架移除',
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
                    '${book.author} · ${book.format.name.toUpperCase()} · ${book.totalChapters} 章',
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
              title: const Text('打开阅读'),
              onTap: () => Navigator.pop(ctx, 'open'),
            ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('详情与编辑'),
              onTap: () => Navigator.pop(ctx, 'edit'),
            ),
            ListTile(
              leading: const Icon(Icons.restart_alt_rounded),
              title: const Text('重置阅读进度'),
              onTap: () => Navigator.pop(ctx, 'reset'),
            ),
            ListTile(
              leading: Icon(
                Icons.delete_outline_rounded,
                color: Theme.of(ctx).colorScheme.error,
              ),
              title: Text(
                '从书架移除',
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
            '书架',
            style: TextStyle(
              fontSize: 24,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.3,
              color: palette.primaryText,
            ),
          ),
          actions: [
            IconButton(
              tooltip: _showSearch ? '收起搜索' : '搜索书架',
              icon: Icon(_showSearch
                  ? Icons.search_off_rounded
                  : Icons.search_rounded),
              onPressed: _toggleSearch,
            ),
            PopupMenuButton<BookshelfSortMode>(
              tooltip: '排序方式（当前：${_sortMode.label}）',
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
                        Text(mode.label),
                      ],
                    ),
                  ),
              ],
            ),
            IconButton(
              tooltip: '本地语音模型中心',
              icon: const Icon(Icons.downloading_rounded),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const ModelManagerPage()),
              ),
            ),
            IconButton(
              tooltip: settings.theme == ReaderThemeMode.night
                  ? '切回浅色主题（${settings.lastLightTheme.palette.label}）'
                  : '切换深色模式',
              icon: Icon(
                settings.theme == ReaderThemeMode.night
                    ? Icons.light_mode_outlined
                    : Icons.dark_mode_outlined,
              ),
              onPressed: () =>
                  ref.read(readerSettingsProvider.notifier).toggleNightMode(),
            ),
            if (!isCompact)
              Padding(
                padding: const EdgeInsets.only(right: 12),
                child: FilledButton.tonalIcon(
                  onPressed: _importBook,
                  icon: const Icon(Icons.add_rounded, size: 18),
                  label: const Text('导入 TXT / EPUB'),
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
                label: const Text('导入'),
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
                          hintText: '搜索书名、作者或格式…',
                          prefixIcon: const Icon(Icons.search_rounded, size: 20),
                          suffixIcon: _searchQuery.isNotEmpty
                              ? IconButton(
                                  tooltip: '清除',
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
                                      ? '未找到匹配“$_searchQuery”的书籍'
                                      : '书架空空如也',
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
                                    label: const Text('导入第一本书'),
                                  )
                                else
                                  TextButton(
                                    onPressed: () {
                                      _searchController.clear();
                                      setState(() => _searchQuery = '');
                                    },
                                    child: const Text('清除筛选'),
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
  const _EditBookInfoDialog({required this.book});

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
    final percent = (widget.book.progress * 100).round();
    return AlertDialog(
      title: const Text('书籍详情与编辑'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _titleCtrl,
              decoration: const InputDecoration(
                labelText: '书名',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _authorCtrl,
              decoration: const InputDecoration(
                labelText: '作者',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              '格式：${widget.book.format.name.toUpperCase()} · 共 ${widget.book.totalChapters} 章 · 进度 $percent%',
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
          child: const Text('取消'),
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
          child: const Text('保存'),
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