import 'dart:io';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import 'interaction_mode.dart';

/// 系统原生查词桥接（配套 native_bridges/ 下的 iOS/Android/macOS 插件源码）
class SystemDictionary {
  static const _channel = MethodChannel('com.novelreader/system_dictionary');

  /// 智能查询：
  /// - 短词/成语（<= 6 字）优先调用各端系统原生词典弹窗
  /// - 较长短语/整句（> 6 字）直接通过系统浏览器搜索释义与背景，避免原生词典报错「未找到定义」
  static Future<void> lookupSmart(BuildContext context, String text) async {
    final cleaned = text.trim();
    if (cleaned.isEmpty) return;
    if (cleaned.runes.length > 6) {
      final uri = Uri.parse(
        'https://www.bing.com/search?q=${Uri.encodeComponent(cleaned)}',
      );
      try {
        final launched =
            await launchUrl(uri, mode: LaunchMode.externalApplication);
        if (launched) return;
      } catch (_) {
        // 无法唤起外部浏览器时回退到弹窗
      }
      if (!context.mounted) return;
      _showFallbackLookup(context, cleaned);
      return;
    }
    await lookup(context, cleaned);
  }

  static Future<void> lookup(BuildContext context, String word) async {
    final cleaned = word.trim();
    if (cleaned.isEmpty) return;

    try {
      await _channel.invokeMethod('lookup', {'word': cleaned});
    } on MissingPluginException {
      if (Platform.isMacOS) {
        final uri = Uri.parse('dict://${Uri.encodeComponent(cleaned)}');
        if (await canLaunchUrl(uri)) {
          await launchUrl(uri);
          return;
        }
      }
      if (!context.mounted) return;
      _showFallbackLookup(context, cleaned);
    } catch (_) {
      if (!context.mounted) return;
      _showFallbackLookup(context, cleaned);
    }
  }

  static void _showFallbackLookup(BuildContext context, String word) {
    final isWide = UiBreakpoints.isExpanded(MediaQuery.sizeOf(context).width);
    Widget buildContent(BuildContext ctx) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('系统查词', style: Theme.of(ctx).textTheme.labelMedium),
          const SizedBox(height: 6),
          Text(word, style: Theme.of(ctx).textTheme.titleLarge),
          const SizedBox(height: 12),
          Text(
            '当前平台尚未挂载原生词典插件，可直接在系统浏览器查询释义或复制词条。',
            style: Theme.of(ctx).textTheme.bodyMedium,
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 12,
            runSpacing: 8,
            children: [
              FilledButton.tonal(
                onPressed: () async {
                  final uri = Uri.parse(
                    'https://www.bing.com/dict/search?q=${Uri.encodeComponent(word)}',
                  );
                  await launchUrl(uri, mode: LaunchMode.externalApplication);
                  if (ctx.mounted) Navigator.pop(ctx);
                },
                child: const Text('在系统浏览器查词'),
              ),
              TextButton(
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: word));
                  Navigator.pop(ctx);
                },
                child: const Text('复制词条'),
              ),
            ],
          ),
        ],
      );
    }

    if (isWide) {
      showDialog<void>(
        context: context,
        builder: (ctx) => Dialog(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: buildContent(ctx),
            ),
          ),
        ),
      );
      return;
    }

    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
          child: buildContent(ctx),
        ),
      ),
    );
  }
}
