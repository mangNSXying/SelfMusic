import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/theme/app_spacing.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/widgets/app_icons.dart';
import 'package:selfmusic/widgets/count_header.dart';
import 'package:selfmusic/widgets/locate_current_button.dart';
import 'package:selfmusic/widgets/selection_bar.dart';
import 'package:selfmusic/widgets/toolbar_icon_button.dart';

/// 统计栏工具条按钮的共同规格：36×36 正圆水波区、20px 图标、紧贴 36 命中区。
void _expectToolbarButton(WidgetTester tester, Finder button) {
  expect(tester.getSize(button), const Size(36, 36));

  final materialFinder =
      find.descendant(of: button, matching: find.byType(Material));
  expect(materialFinder, findsOneWidget);
  final material = tester.widget<Material>(materialFinder);
  expect(tester.getSize(materialFinder), const Size(36, 36));
  expect(material.shape, isA<StadiumBorder>());

  final inkFinder = find.descendant(of: button, matching: find.byType(InkWell));
  expect(inkFinder, findsOneWidget);
  final ink = tester.widget<InkWell>(inkFinder);
  expect(tester.getSize(inkFinder), const Size(36, 36));
  expect(ink.customBorder, isA<StadiumBorder>());

  final iconFinder = find.descendant(
    of: button,
    matching: find.byWidgetPredicate((w) => w is Icon || w is AppIcon),
  );
  expect(iconFinder, findsOneWidget);
  expect(tester.getSize(iconFinder), const Size(20, 20));
}

Color _iconColor(Element element) {
  final widget = element.widget;
  if (widget is Icon) return widget.color ?? IconTheme.of(element).color!;
  if (widget is AppIcon) return widget.color ?? IconTheme.of(element).color!;
  throw StateError('not an icon: $widget');
}

Color? _overlay(InkWell ink, WidgetState state) =>
    ink.overlayColor?.resolve({state});

void main() {
  testWidgets('统计栏：定位当前曲禁用态仍保持 36 正圆与 20 图标', (tester) async {
    tester.view.physicalSize = const Size(1000, 400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.build().themeData,
        home: const Scaffold(
          body: CountHeader(
            count: 0,
            trailing: LocateCurrentButton(onPressed: null),
          ),
        ),
      ),
    );
    await tester.pump();

    final button = find.byType(IconButton);
    expect(button, findsOneWidget);
    _expectToolbarButton(tester, button);
  });

  testWidgets('统计栏：默认态图标色、悬停/按下圆斑颜色与形状完全一致', (tester) async {
    tester.view.physicalSize = const Size(1000, 400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final theme = AppTheme.build().themeData;
    final cs = theme.colorScheme;
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: Scaffold(
          body: CountHeader(
            count: 3,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                LocateCurrentButton(onPressed: () {}),
                ToolbarIconButton(
                  icon: Icons.checklist,
                  tooltip: '多选',
                  onPressed: () {},
                ),
                ToolbarIconButton(
                  appIcon: AppIconData.plus,
                  tooltip: '新建',
                  onPressed: () {},
                ),
                ToolbarPopupMenuButton<int>(
                  icon: Icons.filter_alt_outlined,
                  tooltip: '筛选',
                  itemBuilder: (_) => const [],
                ),
                ToolbarPopupMenuButton<int>(
                  appIcon: AppIconData.moreVert,
                  tooltip: '更多操作',
                  itemBuilder: (_) => const [],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final buttons = find.byType(IconButton);
    expect(buttons, findsNWidgets(5));
    for (var i = 0; i < 5; i++) {
      final button = buttons.at(i);
      _expectToolbarButton(tester, button);

      final iconElement = tester.element(find.descendant(
        of: button,
        matching: find.byWidgetPredicate((w) => w is Icon || w is AppIcon),
      ));
      expect(_iconColor(iconElement), cs.onSurfaceVariant);

      final ink = tester.widget<InkWell>(
        find.descendant(of: button, matching: find.byType(InkWell)),
      );
      final hover = _overlay(ink, WidgetState.hovered)!;
      final pressed = _overlay(ink, WidgetState.pressed)!;
      expect(hover.r, closeTo(cs.onSurfaceVariant.r, 0.001));
      expect(hover.g, closeTo(cs.onSurfaceVariant.g, 0.001));
      expect(hover.b, closeTo(cs.onSurfaceVariant.b, 0.001));
      expect(hover.a, closeTo(0.08, 0.01));
      expect(pressed.a, closeTo(0.10, 0.01));
    }
  });

  testWidgets('多选栏：取消/全选/更多三个按钮与统计栏同一圆形规格与配色', (tester) async {
    tester.view.physicalSize = const Size(1000, 400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final theme = AppTheme.build().themeData;
    final cs = theme.colorScheme;
    var cancelled = 0;
    var removed = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: Scaffold(
          body: SelectionBar(
            total: 3,
            selectedCount: 1,
            onSelectAll: () {},
            onSelectNone: () {},
            onCancel: () => cancelled++,
            actions: [
              SelectionAction(
                appIcon: AppIconData.delete,
                label: '删除选中',
                onPressed: () => removed++,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    final bar = find.byType(SelectionBar);
    final buttons = find.descendant(
      of: bar,
      matching: find.byType(IconButton),
    );
    expect(buttons, findsNWidgets(3));
    for (var i = 0; i < 3; i++) {
      final button = buttons.at(i);
      _expectToolbarButton(tester, button);
      final iconElement = tester.element(find.descendant(
        of: button,
        matching: find.byWidgetPredicate((w) => w is Icon || w is AppIcon),
      ));
      expect(_iconColor(iconElement), cs.onSurfaceVariant);

      final ink = tester.widget<InkWell>(
        find.descendant(of: button, matching: find.byType(InkWell)),
      );
      final hover = _overlay(ink, WidgetState.hovered)!;
      expect(hover.r, closeTo(cs.onSurfaceVariant.r, 0.001));
      expect(hover.g, closeTo(cs.onSurfaceVariant.g, 0.001));
      expect(hover.b, closeTo(cs.onSurfaceVariant.b, 0.001));
      expect(hover.a, closeTo(0.08, 0.01));
    }

    // 与计数头同一视觉中线：栏高 48，按钮垂直居中；首尾图标与栏边留白对齐。
    final barRect = tester.getRect(bar);
    final closeCenter = tester.getCenter(buttons.at(0));
    final moreRect = tester.getRect(buttons.at(2));
    expect(closeCenter.dy, closeTo(barRect.center.dy, 0.01));
    expect(closeCenter.dx, closeTo(24, 0.01));
    expect(moreRect.center.dy, closeTo(barRect.center.dy, 0.01));
    expect(barRect.right - moreRect.right, closeTo(kSpace8, 0.01));

    await tester.tap(find.byTooltip('取消选择'));
    expect(cancelled, 1);
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除选中'));
    await tester.pumpAndSettle();
    expect(removed, 1);
  });

  testWidgets('统计栏：激活色按钮的图标与悬停圆斑随前景色一致', (tester) async {
    tester.view.physicalSize = const Size(1000, 400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final theme = AppTheme.build().themeData;
    final cs = theme.colorScheme;
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: Scaffold(
          body: CountHeader(
            count: 3,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                ToolbarIconButton(
                  icon: Icons.unfold_more,
                  tooltip: '展开',
                  color: cs.primary,
                  onPressed: () {},
                ),
                ToolbarPopupMenuButton<int>(
                  icon: Icons.filter_alt_outlined,
                  tooltip: '筛选',
                  color: cs.primary,
                  itemBuilder: (_) => const [],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final buttons = find.byType(IconButton);
    expect(buttons, findsNWidgets(2));
    for (var i = 0; i < 2; i++) {
      final button = buttons.at(i);
      _expectToolbarButton(tester, button);

      final iconElement = tester.element(find.descendant(
        of: button,
        matching: find.byWidgetPredicate((w) => w is Icon || w is AppIcon),
      ));
      expect(_iconColor(iconElement), cs.primary);

      final ink = tester.widget<InkWell>(
        find.descendant(of: button, matching: find.byType(InkWell)),
      );
      final hover = _overlay(ink, WidgetState.hovered)!;
      final pressed = _overlay(ink, WidgetState.pressed)!;
      expect(hover.r, closeTo(cs.primary.r, 0.001));
      expect(hover.g, closeTo(cs.primary.g, 0.001));
      expect(hover.b, closeTo(cs.primary.b, 0.001));
      expect(hover.a, closeTo(0.08, 0.01));
      expect(pressed.a, closeTo(0.10, 0.01));
    }
  });
}
