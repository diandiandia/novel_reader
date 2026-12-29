import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import '../../core/i18n/app_locale.dart';
import '../../core/theme/reader_fonts.dart';
import '../../core/theme/reader_theme.dart';
import '../model_manager/model_manager_page.dart';

/// 全局系统设置页：集中管理界面语言、默认主题、自定义字体与本地语音模型
class SettingsPage extends ConsumerStatefulWidget {
  final bool scrollToFonts;

  const SettingsPage({
    super.key,
    this.scrollToFonts = false,
  });

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  final GlobalKey _fontsSectionKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    if (widget.scrollToFonts) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final ctx = _fontsSectionKey.currentContext;
        if (ctx != null && mounted) {
          Scrollable.ensureVisible(
            ctx,
            duration: const Duration(milliseconds: 260),
            curve: Curves.easeOutCubic,
            alignment: 0.08,
          );
        }
      });
    }
  }

  String _themeLabel(ReaderThemeMode mode, AppStrings s) {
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

  Future<void> _confirmDeleteFont(
    BuildContext context,
    ReaderFontOption font,
    AppStrings s,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.t('删除自定义字体', 'Remove Custom Font')),
        content: Text(
          s.t(
            '确定删除字体「${font.label}」吗？若当前正在使用，将自动切回系统默认字体。',
            'Remove "${font.label}"? If currently selected, the reader will fall back to the system default font.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(s.t('取消', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(s.t('删除', 'Remove')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final readerSettings = ref.read(readerSettingsProvider);
    await ref.read(customFontProvider.notifier).removeCustomFont(font.id);
    if (readerSettings.fontId == font.id) {
      ref.read(readerSettingsProvider.notifier).setFontId(ReaderFonts.systemFontId);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(readerSettingsProvider);
    final readerNotifier = ref.read(readerSettingsProvider.notifier);
    final langMode = ref.watch(appLocaleProvider);
    final s = ref.watch(appStringsProvider);
    final customFontState = ref.watch(customFontProvider);
    final customFontNotifier = ref.read(customFontProvider.notifier);
    final palette = settings.theme.palette;

    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(
        title: Text(s.t('系统设置', 'Settings')),
        backgroundColor: palette.surface,
        foregroundColor: palette.primaryText,
        elevation: 0,
      ),
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 40),
            children: [
              _SectionCard(
                palette: palette,
                title: s.t('通用与外观', 'General & Appearance'),
                children: [
                  Text(
                    s.t('界面语言 / Language', 'Language / 界面语言'),
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: palette.primaryText,
                    ),
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    child: SegmentedButton<AppLanguageMode>(
                      segments: [
                        for (final m in AppLanguageMode.values)
                          ButtonSegment(value: m, label: Text(m.labelFor(s))),
                      ],
                      selected: {langMode},
                      onSelectionChanged: (sel) =>
                          ref.read(appLocaleProvider.notifier).setMode(sel.first),
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    s.t('默认主题', 'Default Theme'),
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: palette.primaryText,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      for (final mode in ReaderThemeMode.values)
                        Expanded(
                          child: Padding(
                            padding: EdgeInsets.only(
                              right: mode == ReaderThemeMode.values.last ? 0 : 8,
                            ),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(10),
                              onTap: () => readerNotifier.setTheme(mode),
                              child: Container(
                                padding: const EdgeInsets.symmetric(vertical: 10),
                                decoration: BoxDecoration(
                                  color: mode.palette.background,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: settings.theme == mode
                                        ? mode.palette.accent
                                        : mode.palette.divider,
                                    width: settings.theme == mode ? 2 : 1,
                                  ),
                                ),
                                alignment: Alignment.center,
                                child: Text(
                                  _themeLabel(mode, s),
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: settings.theme == mode
                                        ? FontWeight.w600
                                        : FontWeight.w400,
                                    color: mode.palette.primaryText,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Container(
                key: _fontsSectionKey,
                child: _SectionCard(
                  palette: palette,
                  title: s.t('阅读字体管理', 'Reading Fonts'),
                  trailing: FilledButton.tonalIcon(
                    onPressed: customFontState.isImporting
                        ? null
                        : () async {
                            final imported =
                                await customFontNotifier.pickAndImportFont();
                            if (imported != null) {
                              readerNotifier.setFontId(imported.id);
                              readerNotifier.bumpFontRevision();
                            }
                          },
                    icon: customFontState.isImporting
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.add_rounded, size: 17),
                    label: Text(s.t('导入字体', 'Import Font')),
                  ),
                  children: [
                    Text(
                      s.t(
                        '支持导入 .ttf / .otf / .ttc 字体文件，导入后即可在阅读页排版面板中选择使用。',
                        'Import .ttf / .otf / .ttc font files here, then select them in the reader layout panel.',
                      ),
                      style: TextStyle(
                        fontSize: 12.5,
                        color: palette.secondaryText,
                      ),
                    ),
                    if (customFontState.error != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        customFontState.error!,
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ],
                    const SizedBox(height: 14),
                    Text(
                      s.t('已导入字体', 'Imported Fonts'),
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: palette.secondaryText,
                      ),
                    ),
                    const SizedBox(height: 8),
                    if (customFontState.fonts.isEmpty)
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 14,
                        ),
                        decoration: BoxDecoration(
                          color: palette.background,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: palette.divider),
                        ),
                        child: Text(
                          s.t(
                            '尚未导入自定义字体，点击右上角「导入字体」添加。',
                            'No custom fonts yet. Tap "Import Font" to add one.',
                          ),
                          style: TextStyle(
                            fontSize: 12.5,
                            color: palette.secondaryText,
                          ),
                        ),
                      )
                    else
                      for (final font in customFontState.fonts)
                        _FontListTile(
                          font: font,
                          selected: settings.fontId == font.id,
                          palette: palette,
                          s: s,
                          onSelect: () => readerNotifier.setFontId(font.id),
                          onDelete: () => _confirmDeleteFont(context, font, s),
                        ),
                    const SizedBox(height: 16),
                    Text(
                      s.t('内置字体', 'Built-in Fonts'),
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: palette.secondaryText,
                      ),
                    ),
                    const SizedBox(height: 8),
                    for (final font in ReaderFonts.builtinFonts)
                      _FontListTile(
                        font: font,
                        selected: settings.fontId == font.id,
                        palette: palette,
                        s: s,
                        onSelect: () => readerNotifier.setFontId(font.id),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              _SectionCard(
                palette: palette,
                title: s.t('语音与模型', 'Speech & Models'),
                children: [
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.downloading_rounded, color: palette.accent),
                    title: Text(
                      s.t('本地语音模型中心', 'Local Speech Models'),
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        color: palette.primaryText,
                      ),
                    ),
                    subtitle: Text(
                      s.t(
                        '下载与管理 Kokoro / Qwen3-TTS 离线语音模型',
                        'Download and manage offline Kokoro / Qwen3-TTS models',
                      ),
                      style: TextStyle(
                        fontSize: 12.5,
                        color: palette.secondaryText,
                      ),
                    ),
                    trailing: Icon(
                      Icons.chevron_right_rounded,
                      color: palette.secondaryText,
                    ),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const ModelManagerPage(),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SectionCard extends StatelessWidget {
  final ReaderPalette palette;
  final String title;
  final Widget? trailing;
  final List<Widget> children;

  const _SectionCard({
    required this.palette,
    required this.title,
    this.trailing,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: palette.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: palette.divider),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w700,
                      color: palette.primaryText,
                    ),
                  ),
                ),
                if (trailing != null) trailing!,
              ],
            ),
            const SizedBox(height: 14),
            ...children,
          ],
        ),
      ),
    );
  }
}

class _FontListTile extends StatelessWidget {
  final ReaderFontOption font;
  final bool selected;
  final ReaderPalette palette;
  final AppStrings s;
  final VoidCallback onSelect;
  final VoidCallback? onDelete;

  const _FontListTile({
    required this.font,
    required this.selected,
    required this.palette,
    required this.s,
    required this.onSelect,
    this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: selected
            ? palette.accent.withValues(alpha: 0.1)
            : palette.background,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onSelect,
          child: Container(
            padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: selected ? palette.accent : palette.divider,
                width: selected ? 1.5 : 1,
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        font.label,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                          color: selected ? palette.accent : palette.primaryText,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        s.t('春江花月夜 · AaBb 123', 'Quiet Reading · AaBb 123'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: font.primaryFamily,
                          fontFamilyFallback: font.fallbackFamilies.isEmpty
                              ? null
                              : font.fallbackFamilies,
                          fontSize: 13,
                          color: palette.secondaryText,
                        ),
                      ),
                    ],
                  ),
                ),
                if (selected)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    child: Icon(
                      Icons.check_circle_rounded,
                      size: 18,
                      color: palette.accent,
                    ),
                  ),
                if (onDelete != null)
                  IconButton(
                    tooltip: s.t('删除字体', 'Remove Font'),
                    visualDensity: VisualDensity.compact,
                    icon: Icon(
                      Icons.delete_outline_rounded,
                      size: 18,
                      color: palette.secondaryText,
                    ),
                    onPressed: onDelete,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
