import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType, Rect, Size;

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_reader/core/models/book_models.dart';
import 'package:novel_reader/core/platform/interaction_mode.dart';
import 'package:novel_reader/core/theme/reader_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Book.progress avoids showing 100% on unread single-chapter books', () {
    const unread = Book(
      id: 'b1',
      title: '单章测试',
      author: '作者',
      format: BookFormat.txt,
      filePath: 'builtin://b1',
      totalChapters: 1,
      lastReadAt: 0,
      updatedAt: 0,
    );
    expect(unread.progress, 0.0);

    final reading = unread.copyWith(lastParagraphIdx: 10);
    expect(reading.progress, greaterThan(0.0));
    expect(reading.progress, lessThan(1.0));

    const multi = Book(
      id: 'b2',
      title: '多章测试',
      author: '作者',
      format: BookFormat.epub,
      filePath: 'builtin://b2',
      totalChapters: 5,
      lastChapterIdx: 2,
      lastReadAt: 0,
      updatedAt: 0,
    );
    expect(multi.progress, 0.5);
  });

  test('ReaderSettingsNotifier.toggleNightMode preserves previous light theme', () async {
    SharedPreferences.setMockInitialValues({});
    final notifier = ReaderSettingsNotifier();
    await Future<void>.delayed(Duration.zero);

    notifier.setTheme(ReaderThemeMode.sage);
    expect(notifier.state.theme, ReaderThemeMode.sage);
    expect(notifier.state.lastLightTheme, ReaderThemeMode.sage);

    notifier.toggleNightMode();
    expect(notifier.state.theme, ReaderThemeMode.night);
    expect(notifier.state.lastLightTheme, ReaderThemeMode.sage);

    notifier.toggleNightMode();
    expect(notifier.state.theme, ReaderThemeMode.sage);

    notifier.setPageTransition(PageTransitionStyle.slide);
    expect(notifier.state.pageTransition, PageTransitionStyle.slide);
  });

  test('Interaction capability helpers distinguish pointer devices and breakpoints', () {
    expect(isPrecisionPointer(PointerDeviceKind.mouse), isTrue);
    expect(isPrecisionPointer(PointerDeviceKind.trackpad), isTrue);
    expect(isPrecisionPointer(PointerDeviceKind.stylus), isTrue);
    expect(isPrecisionPointer(PointerDeviceKind.touch), isFalse);

    expect(UiBreakpoints.isCompact(390), isTrue);
    expect(UiBreakpoints.isCompact(600), isFalse);
    expect(UiBreakpoints.isExpanded(839), isFalse);
    expect(UiBreakpoints.isExpanded(840), isTrue);
  });

  test('FoldableLayout detects vertical fold and adapts iPhone Duo dual-column spread', () {
    // iPhone Duo 展开竖屏（669×951）即使无显式 DisplayFeature 也应支持双栏
    expect(
      FoldableLayout.supportsDualColumnSpread(width: 669, height: 951),
      isTrue,
    );
    // 普通手机竖屏（390×844）和折叠外屏（466×678）保持单栏
    expect(
      FoldableLayout.supportsDualColumnSpread(width: 390, height: 844),
      isFalse,
    );
    expect(
      FoldableLayout.supportsDualColumnSpread(width: 466, height: 678),
      isFalse,
    );

    const hinge = DisplayFeature(
      bounds: Rect.fromLTWH(328, 0, 14, 951),
      type: DisplayFeatureType.hinge,
      state: DisplayFeatureState.postureHalfOpened,
    );
    final found =
        FoldableLayout.findVerticalFold([hinge], const Size(670, 951));
    expect(found, isNotNull);
    final metrics = FoldableLayout.computeSpreadMetrics(
      availableWidth: 670,
      safeLeft: 0,
      verticalFold: found,
    );
    expect(metrics.alignedToFold, isTrue);
    expect(metrics.centerGapWidth, greaterThanOrEqualTo(36));
    expect(metrics.uniformColumnWidth, greaterThanOrEqualTo(240));
  });
}
