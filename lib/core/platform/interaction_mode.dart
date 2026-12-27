import 'dart:math' as math;
import 'dart:ui' show DisplayFeature, DisplayFeatureType;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

/// 统一窗口断点与输入能力辅助：
/// - 布局形态由窗口宽度与折叠屏形态（DisplayFeature）共同决定（而非 OS 类型）
/// - 交互手势由输入设备类型（PointerDeviceKind）决定，兼容 Windows 触屏笔记本与 iPad 键鼠
class UiBreakpoints {
  UiBreakpoints._();

  static const double compact = 600.0;
  /// 折叠屏展开竖屏（如 iPhone Duo 内屏 669×951 dp）即可启用舒适的双栏书页
  static const double foldableSpread = 640.0;
  static const double expanded = 840.0;

  /// 为 iOS 左缘右滑返回、Android 预测性返回保留的边缘手势排除宽度
  static const double systemEdgeGestureInset = 24.0;

  static bool isCompact(double width) => width < compact;
  static bool isExpanded(double width) => width >= expanded;
}

class FoldableSpreadMetrics {
  final double leftColWidth;
  final double rightColWidth;
  final double centerGapWidth;
  final double outerPadding;
  final bool alignedToFold;

  const FoldableSpreadMetrics({
    required this.leftColWidth,
    required this.rightColWidth,
    required this.centerGapWidth,
    required this.outerPadding,
    required this.alignedToFold,
  });

  /// 用于统一分页的列宽：取左右半屏中较窄者确保两页排版完全一致、不越过折痕
  double get uniformColumnWidth => math.min(leftColWidth, rightColWidth);
}

class FoldableLayout {
  FoldableLayout._();

  /// 识别跨越垂直中线的折叠折痕 / 物理铰链（如折叠屏内屏展开态）
  static DisplayFeature? findVerticalFold(
    List<DisplayFeature> features,
    Size viewport,
  ) {
    if (viewport.isEmpty) return null;
    for (final f in features) {
      if (f.type != DisplayFeatureType.fold &&
          f.type != DisplayFeatureType.hinge) {
        continue;
      }
      final b = f.bounds;
      final spansHeight =
          b.top <= viewport.height * 0.45 && b.bottom >= viewport.height * 0.55;
      final isVertical = b.width <= 140 &&
          b.left > 120 &&
          b.right < viewport.width - 120;
      if (spansHeight && isVertical) return f;
    }
    return null;
  }

  /// 是否启用双栏翻页模式：
  /// - 存在垂直折痕/铰链时强制双栏避开折痕
  /// - 标准宽屏（>= 840 dp，含 iPad / 桌面 / iPhone Duo 展开横屏 951 dp）
  /// - 折叠屏展开竖屏（>= 640×560 dp，如 iPhone Duo 内屏竖屏 669×951 dp）
  static bool supportsDualColumnSpread({
    required double width,
    required double height,
    DisplayFeature? verticalFold,
  }) {
    if (verticalFold != null) return true;
    if (UiBreakpoints.isExpanded(width)) return true;
    return width >= UiBreakpoints.foldableSpread && height >= 560.0;
  }

  /// 计算双栏宽度与中缝宽度：有物理折痕时严格居中对齐折痕两侧，否则对称分布
  static FoldableSpreadMetrics computeSpreadMetrics({
    required double availableWidth,
    required double safeLeft,
    DisplayFeature? verticalFold,
  }) {
    if (verticalFold != null) {
      const sidePad = 24.0;
      const minHalfGap = 16.0;
      final foldLeftLocal = verticalFold.bounds.left - safeLeft;
      final foldRightLocal = verticalFold.bounds.right - safeLeft;
      final rawGap = verticalFold.bounds.width;
      final gapPad = math.max(minHalfGap, (36.0 - rawGap) / 2);
      final leftAvail =
          (foldLeftLocal - sidePad - gapPad).clamp(200.0, 560.0);
      final rightAvail =
          (availableWidth - foldRightLocal - sidePad - gapPad)
              .clamp(200.0, 560.0);
      final centerGap = math.max(rawGap + gapPad * 2, 36.0);
      return FoldableSpreadMetrics(
        leftColWidth: leftAvail,
        rightColWidth: rightAvail,
        centerGapWidth: centerGap,
        outerPadding: sidePad,
        alignedToFold: true,
      );
    }

    final isWide = UiBreakpoints.isExpanded(availableWidth);
    final totalMargin = isWide ? 136.0 : 96.0;
    final colWidth =
        ((availableWidth - totalMargin) / 2).clamp(240.0, 560.0);
    final centerGap = isWide ? 57.0 : 41.0;
    return FoldableSpreadMetrics(
      leftColWidth: colWidth,
      rightColWidth: colWidth,
      centerGapWidth: centerGap,
      outerPadding: isWide ? 39.0 : 27.0,
      alignedToFold: false,
    );
  }
}

/// 判断给定指针设备是否为精密指针（鼠标 / 触控板 / 手写笔等），
/// 支持即时拖选与悬停反馈，而不抢占触摸屏左右滑动翻页。
bool isPrecisionPointer(PointerDeviceKind kind) {
  return kind == PointerDeviceKind.mouse ||
      kind == PointerDeviceKind.trackpad ||
      kind == PointerDeviceKind.stylus ||
      kind == PointerDeviceKind.invertedStylus;
}

/// 跟踪当前会话最近一次活跃输入设备类型，方便在混合设备（Windows 二合一 / iPad + 妙控键盘）上自适应。
class InputModeTracker {
  InputModeTracker._();

  static final ValueNotifier<PointerDeviceKind> lastPointerKind =
      ValueNotifier<PointerDeviceKind>(PointerDeviceKind.touch);

  static void record(PointerDeviceKind kind) {
    if (lastPointerKind.value != kind) {
      lastPointerKind.value = kind;
    }
  }

  static bool get lastWasPrecision => isPrecisionPointer(lastPointerKind.value);
}
