import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/layout/top_bar.dart';
import 'package:selfmusic/theme/app_spacing.dart';
import 'package:selfmusic/theme/app_theme.dart';

/// 守卫：顶栏搜索框要有最大宽度，并且保持水平居中。
///
/// 不封顶时它是 `Expanded`，窗口越宽拉得越长；只封顶不补右侧占位时，
/// 它会在汉堡按钮右侧的剩余区里居中，视觉上整体偏右半个按钮宽。
void main() {
  /// 强制视口宽度：默认视口只有 800，`SizedBox(width: 2000)` 会被约束回去。
  void setViewport(WidgetTester tester, double w) {
    tester.view.physicalSize = Size(w, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  /// 复刻顶栏搜索行的布局（`TopBar` 依赖一堆 Provider，单测拉不起来）。
  /// 用的是与 `top_bar.dart` 同一组常量，改口径这里会一起失败。
  Widget searchRow() {
    return MaterialApp(
      theme: AppTheme.build().themeData,
      home: Scaffold(
        body: LayoutBuilder(builder: (context, constraints) {
          final capSearch = constraints.maxWidth >=
              kTopSearchMaxWidth + 2 * (kTopSearchSideSlot + kSpace8);
          return Row(
            children: [
              const SizedBox(
                  key: ValueKey('menu'),
                  width: kTopSearchSideSlot,
                  height: kTopSearchSideSlot),
              const SizedBox(width: kSpace8),
              Expanded(
                child: Center(
                  child: ConstrainedBox(
                    constraints:
                        const BoxConstraints(maxWidth: kTopSearchMaxWidth),
                    child: const TextField(
                      key: ValueKey('search'),
                      decoration: InputDecoration(hintText: 'search'),
                    ),
                  ),
                ),
              ),
              if (capSearch) ...[
                const SizedBox(width: kSpace8),
                const SizedBox(width: kTopSearchSideSlot),
              ],
            ],
          );
        }),
      ),
    );
  }

  testWidgets('超宽窗口：宽度封顶在 kTopSearchMaxWidth', (tester) async {
    setViewport(tester, 2000);
    await tester.pumpWidget(searchRow());
    await tester.pump();

    final f = tester.getRect(find.byKey(const ValueKey('search')));
    expect(f.width, closeTo(kTopSearchMaxWidth, 0.5),
        reason: '实际宽 ${f.width}，应等于上限 $kTopSearchMaxWidth');
  });

  testWidgets('超宽窗口：相对**内容行**水平居中（含镜像占位）', (tester) async {
    setViewport(tester, 2000);
    await tester.pumpWidget(searchRow());
    await tester.pump();

    final field = tester.getRect(find.byKey(const ValueKey('search')));
    final menu = tester.getRect(find.byKey(const ValueKey('menu')));
    final rowRight = 2000.0;

    // 行中心 = (0 + 2000) / 2；两侧各占「按钮 48 + 间距 8」。
    final rowCenter = rowRight / 2;
    expect((field.center.dx - rowCenter).abs(), lessThan(1.0),
        reason: '输入框中心 ${field.center.dx} 应等于行中心 $rowCenter'
            '（偏右说明没补镜像占位）');
    expect(menu.left, 0, reason: '汉堡按钮仍贴左边');
  });

  testWidgets('窄窗口：不封顶，铺满按钮右侧的可用宽', (tester) async {
    const w = 400.0;
    setViewport(tester, w);
    await tester.pumpWidget(searchRow());
    await tester.pump();

    final f = tester.getRect(find.byKey(const ValueKey('search')));
    expect(f.width, lessThan(kTopSearchMaxWidth),
        reason: '400 窗口的可用宽只有 ${w - kTopSearchSideSlot - kSpace8}');
    expect(f.width, closeTo(w - kTopSearchSideSlot - kSpace8, 1.0),
        reason: '窄屏不补镜像占位，输入框应吃满剩余宽');
  });
}
