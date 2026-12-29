import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 阅读字体配置项（内置阅读预设或用户导入的自定义字体）。
class ReaderFontOption {
  final String id;
  final String label;
  final String subtitle;
  final String? primaryFamily;
  final List<String> fallbackFamilies;
  final bool isCustom;
  final String? filePath;

  const ReaderFontOption({
    required this.id,
    required this.label,
    this.subtitle = '',
    this.primaryFamily,
    this.fallbackFamilies = const [],
    this.isCustom = false,
    this.filePath,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'label': label,
        'filePath': filePath,
      };

  static ReaderFontOption? fromJson(Map<String, dynamic> json) {
    final id = json['id'] as String?;
    final label = json['label'] as String?;
    final filePath = json['filePath'] as String?;
    if (id == null || id.isEmpty || label == null || filePath == null) {
      return null;
    }
    return ReaderFontOption(
      id: id,
      label: label,
      subtitle: '导入字体',
      primaryFamily: id,
      fallbackFamilies: ReaderFonts.customFallbackFamilies,
      isCustom: true,
      filePath: filePath,
    );
  }
}

/// 跨平台读书默认字体预设与自定义字体注册解析工具。
class ReaderFonts {
  static const String systemFontId = 'system';
  static const List<String> customFallbackFamilies = [
    'Microsoft YaHei',
    'PingFang SC',
    'Noto Sans SC',
    'sans-serif',
  ];

  static final List<ReaderFontOption> builtinFonts = [
    const ReaderFontOption(
      id: systemFontId,
      label: '系统默认',
      subtitle: '默认阅读字体',
      primaryFamily: null,
      fallbackFamilies: [],
    ),
    ReaderFontOption(
      id: 'song',
      label: '书卷宋体',
      subtitle: '纸书出版风味',
      primaryFamily: Platform.isWindows
          ? 'SimSun'
          : (Platform.isMacOS || Platform.isIOS)
              ? 'Songti SC'
              : 'Noto Serif CJK SC',
      fallbackFamilies: const [
        'SimSun',
        'STSong',
        'Songti SC',
        'Noto Serif SC',
        'Noto Serif CJK SC',
        'serif',
      ],
    ),
    ReaderFontOption(
      id: 'kaiti',
      label: '温润楷体',
      subtitle: '舒缓手写质感',
      primaryFamily: Platform.isWindows
          ? 'KaiTi'
          : (Platform.isMacOS || Platform.isIOS)
              ? 'Kaiti SC'
              : 'STKaiti',
      fallbackFamilies: const [
        'KaiTi',
        'STKaiti',
        'Kaiti SC',
        'Noto Serif SC',
        'serif',
      ],
    ),
    ReaderFontOption(
      id: 'fangsong',
      label: '清雅仿宋',
      subtitle: '秀丽清瘦长篇',
      primaryFamily: Platform.isWindows ? 'FangSong' : 'STFangsong',
      fallbackFamilies: const [
        'FangSong',
        'STFangsong',
        'Songti SC',
        'Noto Serif SC',
        'serif',
      ],
    ),
    ReaderFontOption(
      id: 'yahei',
      label: '现代黑体',
      subtitle: '清晰明快无衬线',
      primaryFamily: Platform.isWindows
          ? 'Microsoft YaHei'
          : (Platform.isMacOS || Platform.isIOS)
              ? 'PingFang SC'
              : 'Noto Sans SC',
      fallbackFamilies: const [
        'Microsoft YaHei',
        'PingFang SC',
        'Hiragino Sans GB',
        'Noto Sans SC',
        'sans-serif',
      ],
    ),
    const ReaderFontOption(
      id: 'georgia',
      label: 'Georgia',
      subtitle: '英文混排衬线',
      primaryFamily: 'Georgia',
      fallbackFamilies: [
        'Georgia',
        'Times New Roman',
        'STSong',
        'Songti SC',
        'SimSun',
        'serif',
      ],
    ),
  ];

  /// 同步解析指定 fontId 对应的 Flutter `fontFamily` 与 `fontFamilyFallback`。
  static ({String? family, List<String>? fallback}) resolve(String fontId) {
    if (fontId.startsWith('custom_')) {
      return (family: fontId, fallback: customFallbackFamilies);
    }
    for (final opt in builtinFonts) {
      if (opt.id == fontId) {
        return (
          family: opt.primaryFamily,
          fallback: opt.fallbackFamilies.isEmpty ? null : opt.fallbackFamilies,
        );
      }
    }
    return (family: null, fallback: null);
  }
}

class CustomFontState {
  final List<ReaderFontOption> fonts;
  final bool isLoading;
  final bool isImporting;
  final int revision;
  final String? error;

  const CustomFontState({
    this.fonts = const [],
    this.isLoading = false,
    this.isImporting = false,
    this.revision = 0,
    this.error,
  });

  CustomFontState copyWith({
    List<ReaderFontOption>? fonts,
    bool? isLoading,
    bool? isImporting,
    int? revision,
    String? error,
    bool clearError = false,
  }) {
    return CustomFontState(
      fonts: fonts ?? this.fonts,
      isLoading: isLoading ?? this.isLoading,
      isImporting: isImporting ?? this.isImporting,
      revision: revision ?? this.revision,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

class CustomFontNotifier extends StateNotifier<CustomFontState> {
  static const String _prefsKey = 'reader_custom_fonts';
  static const Set<String> allowedExtensions = {'ttf', 'otf', 'ttc'};
  static final Set<String> _registeredFamilies = {};
  Future<void>? _initFuture;

  CustomFontNotifier() : super(const CustomFontState()) {
    _initFuture = ensureLoaded();
  }

  Future<void> ensureLoaded() {
    return _initFuture ??= _loadSavedFonts();
  }

  Future<void> _loadSavedFonts() async {
    if (!mounted) return;
    state = state.copyWith(isLoading: true);
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw == null || raw.isEmpty) {
        if (mounted) state = state.copyWith(isLoading: false);
        return;
      }
      final decoded = jsonDecode(raw) as List<dynamic>;
      final valid = <ReaderFontOption>[];
      bool changed = false;
      for (final item in decoded) {
        if (item is! Map<String, dynamic>) continue;
        final opt = ReaderFontOption.fromJson(item);
        if (opt == null || opt.filePath == null) {
          changed = true;
          continue;
        }
        final file = File(opt.filePath!);
        if (!await file.exists()) {
          changed = true;
          continue;
        }
        try {
          final bytes = await file.readAsBytes();
          await _registerFontBytes(opt.id, bytes);
          valid.add(opt);
        } catch (_) {
          changed = true;
        }
      }
      if (changed) {
        await prefs.setString(
          _prefsKey,
          jsonEncode(valid.map((e) => e.toJson()).toList()),
        );
      }
      if (mounted) {
        state = state.copyWith(
          fonts: valid,
          isLoading: false,
          revision: state.revision + 1,
        );
      }
    } catch (e) {
      if (mounted) {
        state = state.copyWith(isLoading: false, error: '加载自定义字体失败：$e');
      }
    }
  }

  static Future<void> _registerFontBytes(String familyId, Uint8List bytes) async {
    if (bytes.isEmpty) {
      throw const FormatException('字体文件为空');
    }
    if (_registeredFamilies.contains(familyId)) return;
    final loader = FontLoader(familyId);
    loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
    await loader.load();
    _registeredFamilies.add(familyId);
  }

  /// 打开系统文件选择器导入 `.ttf` / `.otf` / `.ttc` 字体文件。
  Future<ReaderFontOption?> pickAndImportFont() async {
    if (state.isImporting) return null;
    state = state.copyWith(isImporting: true, clearError: true);
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: allowedExtensions.toList(),
        withData: false,
      );
      if (result == null || result.files.isEmpty) {
        if (mounted) state = state.copyWith(isImporting: false);
        return null;
      }
      final picked = result.files.first;
      final ext = p.extension(picked.name).toLowerCase().replaceFirst('.', '');
      if (!allowedExtensions.contains(ext)) {
        throw const FormatException('仅支持 .ttf / .otf / .ttc 字体文件');
      }

      Uint8List bytes;
      if (picked.path != null && picked.path!.isNotEmpty) {
        bytes = await File(picked.path!).readAsBytes();
      } else if (picked.bytes != null) {
        bytes = picked.bytes!;
      } else {
        throw const FileSystemException('无法读取所选字体文件');
      }

      return await _importFontBytes(
        fileName: picked.name,
        bytes: bytes,
      );
    } catch (e) {
      if (mounted) {
        state = state.copyWith(isImporting: false, error: '导入字体失败：$e');
      }
      return null;
    }
  }

  /// 从指定磁盘文件导入字体（便于测试与拖放复用）。
  Future<ReaderFontOption?> importFontFile(File sourceFile) async {
    if (state.isImporting) return null;
    state = state.copyWith(isImporting: true, clearError: true);
    try {
      final fileName = p.basename(sourceFile.path);
      final ext = p.extension(fileName).toLowerCase().replaceFirst('.', '');
      if (!allowedExtensions.contains(ext)) {
        throw const FormatException('仅支持 .ttf / .otf / .ttc 字体文件');
      }
      final bytes = await sourceFile.readAsBytes();
      return await _importFontBytes(fileName: fileName, bytes: bytes);
    } catch (e) {
      if (mounted) {
        state = state.copyWith(isImporting: false, error: '导入字体失败：$e');
      }
      return null;
    }
  }

  Future<ReaderFontOption> _importFontBytes({
    required String fileName,
    required Uint8List bytes,
  }) async {
    final id = 'custom_${DateTime.now().microsecondsSinceEpoch}';
    final label = _cleanLabelFromFileName(fileName);
    final docsDir = await getApplicationDocumentsDirectory();
    final fontsDir = Directory(p.join(docsDir.path, 'fonts'));
    if (!await fontsDir.exists()) {
      await fontsDir.create(recursive: true);
    }
    final safeName = fileName.replaceAll(RegExp(r'[^\w.\-\u4e00-\u9fa5]'), '_');
    final targetPath = p.join(fontsDir.path, '${id}_$safeName');
    await File(targetPath).writeAsBytes(bytes, flush: true);

    try {
      await _registerFontBytes(id, bytes);
    } catch (e) {
      // 注册失败时回滚清理无效文件
      try {
        final f = File(targetPath);
        if (await f.exists()) await f.delete();
      } catch (_) {}
      rethrow;
    }

    final option = ReaderFontOption(
      id: id,
      label: label,
      subtitle: '导入字体',
      primaryFamily: id,
      fallbackFamilies: ReaderFonts.customFallbackFamilies,
      isCustom: true,
      filePath: targetPath,
    );

    final nextList = [...state.fonts, option];
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefsKey,
      jsonEncode(nextList.map((e) => e.toJson()).toList()),
    );
    if (mounted) {
      state = state.copyWith(
        fonts: nextList,
        isImporting: false,
        revision: state.revision + 1,
        clearError: true,
      );
    }
    return option;
  }

  Future<void> removeCustomFont(String fontId) async {
    final target = state.fonts.where((f) => f.id == fontId).firstOrNull;
    final nextList = state.fonts.where((f) => f.id != fontId).toList();
    if (target?.filePath != null) {
      try {
        final f = File(target!.filePath!);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefsKey,
      jsonEncode(nextList.map((e) => e.toJson()).toList()),
    );
    if (mounted) {
      state = state.copyWith(
        fonts: nextList,
        revision: state.revision + 1,
        clearError: true,
      );
    }
  }

  static String _cleanLabelFromFileName(String fileName) {
    final stem = p.basenameWithoutExtension(fileName).trim();
    if (stem.isEmpty) return '自定义字体';
    return stem.length > 20 ? '${stem.substring(0, 20)}…' : stem;
  }
}

final customFontProvider =
    StateNotifierProvider<CustomFontNotifier, CustomFontState>(
  (ref) => CustomFontNotifier(),
);
