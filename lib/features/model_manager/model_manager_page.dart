import 'dart:io';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/theme/reader_theme.dart';
import '../tts_player/tts_controller.dart';
import 'model_manager_service.dart';
import 'model_manifest.dart';

class ModelManagerPage extends ConsumerWidget {
  const ModelManagerPage({super.key});

  Future<void> _confirmDeleteModel(
    BuildContext context,
    ModelManagerNotifier notifier,
    ModelPackageSpec spec,
  ) async {
    final colorScheme = Theme.of(context).colorScheme;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除本地模型'),
        content: Text(
          '确定删除「${spec.displayName}」吗？\n删除后将释放约 ${spec.approxSizeMb} MB 存储空间，后续如需使用需重新下载。',
        ),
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
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await notifier.deleteModel(spec.id);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final models = ref.watch(modelManagerProvider).values.toList();
    final notifier = ref.read(modelManagerProvider.notifier);
    final activeIds = ref.watch(activeModelIdsProvider);
    final ttsState = ref.watch(ttsControllerProvider);
    final ttsNotifier = ref.read(ttsControllerProvider.notifier);
    final palette = ref.watch(readerSettingsProvider).theme.palette;

    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(
        toolbarHeight: Platform.isMacOS ? 60 : kToolbarHeight,
        leading: (Platform.isMacOS && Navigator.of(context).canPop())
            ? Padding(
                padding: const EdgeInsets.only(left: 68),
                child: IconButton(
                  tooltip: '返回',
                  icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 18),
                  onPressed: () => Navigator.of(context).maybePop(),
                ),
              )
            : null,
        leadingWidth:
            (Platform.isMacOS && Navigator.of(context).canPop()) ? 112 : null,
        titleSpacing: (Platform.isMacOS && !Navigator.of(context).canPop())
            ? 76
            : null,
        title: const Text('本地语音模型中心'),
      ),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: palette.surface,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: palette.divider),
            ),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              runSpacing: 8,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.public_rounded,
                      size: 18,
                      color: palette.secondaryText,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '模型下载源',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: palette.primaryText,
                      ),
                    ),
                  ],
                ),
                SegmentedButton<ModelDownloadMirror>(
                  segments: const [
                    ButtonSegment(
                      value: ModelDownloadMirror.cnMirror,
                      label: Text('国内镜像'),
                    ),
                    ButtonSegment(
                      value: ModelDownloadMirror.official,
                      label: Text('官方源'),
                    ),
                  ],
                  selected: {ref.watch(modelMirrorProvider)},
                  onSelectionChanged: (s) =>
                      ref.read(modelMirrorProvider.notifier).state = s.first,
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          for (int index = 0; index < models.length; index++) ...[
            if (index > 0) const SizedBox(height: 14),
            _buildModelCard(
              context: context,
              item: models[index],
              notifier: notifier,
              activeIds: activeIds,
              ttsState: ttsState,
              ttsNotifier: ttsNotifier,
              palette: palette,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildModelCard({
    required BuildContext context,
    required ModelItemState item,
    required ModelManagerNotifier notifier,
    required Map<String, String> activeIds,
    required TtsPlaybackState ttsState,
    required TtsController ttsNotifier,
    required ReaderPalette palette,
  }) {
    final spec = item.spec;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: palette.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  spec.displayName,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: palette.primaryText,
                  ),
                ),
              ),
              if (spec.recommended)
                Container(
                  margin: const EdgeInsets.only(left: 8),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: palette.accent.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    '推荐',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: palette.accent,
                    ),
                  ),
                ),
              if (!spec.available)
                Container(
                  margin: const EdgeInsets.only(left: 6),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: palette.secondaryText.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    '开发中',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: palette.secondaryText,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            spec.description,
            style: TextStyle(
                fontSize: 13, color: palette.secondaryText, height: 1.4),
          ),
          const SizedBox(height: 10),
          Text(
            '版本：${spec.version} · 约 ${spec.approxSizeMb} MB',
            style: TextStyle(fontSize: 12, color: palette.secondaryText),
          ),
          if (item.status == ModelInstallStatus.downloading ||
              item.status == ModelInstallStatus.extracting) ...[
            const SizedBox(height: 12),
            LinearProgressIndicator(
              value: item.status == ModelInstallStatus.extracting
                  ? null
                  : item.progress,
            ),
            const SizedBox(height: 6),
            Text(
              item.status == ModelInstallStatus.extracting
                  ? '正在校验并解压模型权重...'
                  : '下载中 ${(item.progress * 100).toStringAsFixed(1)}%（支持断点续传）',
              style: TextStyle(fontSize: 12, color: palette.secondaryText),
            ),
          ],
          if (item.errorMessage != null) ...[
            const SizedBox(height: 8),
            Text(
              '下载失败：${item.errorMessage}',
              style: const TextStyle(fontSize: 12, color: Colors.redAccent),
            ),
          ],
          const SizedBox(height: 12),
          if (item.status == ModelInstallStatus.downloading)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: () => notifier.cancelDownload(spec.id),
                child: const Text('取消'),
              ),
            )
          else if (item.status == ModelInstallStatus.installed)
            Builder(
              builder: (btnCtx) {
                final activeId = activeIds[spec.engineKind] ??
                    notifier.getActiveModelIdForEngine(spec.engineKind);
                final isActive = ttsState.engine.engineKey == spec.engineKind &&
                    activeId == spec.id;
                return SizedBox(
                  width: double.infinity,
                  child: Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 10,
                    runSpacing: 8,
                    children: [
                      Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                isActive
                                    ? Icons.check_circle_rounded
                                    : Icons.radio_button_unchecked_rounded,
                                size: 18,
                                color: isActive
                                    ? palette.accent
                                    : palette.secondaryText,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                isActive ? '当前使用' : '已安装',
                                style: TextStyle(
                                  color: isActive
                                      ? palette.accent
                                      : palette.secondaryText,
                                  fontWeight: isActive
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                  fontSize: 13,
                                ),
                              ),
                            ],
                          ),
                          if (!isActive)
                            FilledButton.tonal(
                              onPressed: () async {
                                await notifier.setActiveModel(spec.id);
                                final targetEngine =
                                    spec.engineKind == 'qwen3_06b'
                                        ? TtsEngineType.qwen3CustomVoice
                                        : TtsEngineType.kokoroV11;
                                final ok =
                                    await ttsNotifier.setEngine(targetEngine);
                                if (btnCtx.mounted && ok) {
                                  ScaffoldMessenger.of(btnCtx).showSnackBar(
                                    SnackBar(
                                      content:
                                          Text('已设为当前默认引擎：${spec.displayName}'),
                                    ),
                                  );
                                }
                              },
                              child: const Text('设为当前使用'),
                            ),
                        ],
                      ),
                      TextButton.icon(
                        style: TextButton.styleFrom(
                          foregroundColor: Theme.of(context).colorScheme.error,
                        ),
                        onPressed: () =>
                            _confirmDeleteModel(context, notifier, spec),
                        icon: const Icon(Icons.delete_outline, size: 18),
                        label: const Text('删除释放空间'),
                      ),
                    ],
                  ),
                );
              },
            )
          else if (!spec.available)
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                Icon(Icons.hourglass_empty_rounded,
                    size: 18, color: palette.secondaryText),
                const SizedBox(width: 6),
                Text('暂未开放下载',
                    style:
                        TextStyle(color: palette.secondaryText, fontSize: 13)),
              ],
            )
          else
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.tonalIcon(
                onPressed: () => notifier.downloadModel(spec.id),
                icon: Icon(
                  item.status == ModelInstallStatus.error
                      ? Icons.refresh_rounded
                      : Icons.download_rounded,
                  size: 18,
                ),
                label: Text(
                  item.status == ModelInstallStatus.error ? '重试下载' : '按需下载',
                ),
              ),
            ),
        ],
      ),
    );
  }
}
