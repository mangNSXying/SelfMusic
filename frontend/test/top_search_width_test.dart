import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/theme/app_spacing.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/widgets/search_input.dart';

/// 守卫：搜索框的最大宽度是**组件自身**的行为，不是顶栏的局部实现。
///
/// 封顶与居中都收在 [SearchInput] 里：任何调用方（顶栏、设置侧栏、列表内、
/// 明细工具栏）都自动获得同一个上限，不必各写一遍 `ConstrainedBox`。
void main() {
  /// 强制视口宽度：默认视口只有 800，`SizedBox(width: 2000)` 会被约束回去。
  void setViewport(WidgetTester tester, double w) {
    tester.view.physicalSize = Size(w, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  Future<void> pumpSearch(WidgetTester tester, {double? wrapWidth}) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    final field = SearchInput(controller: controller, hintText: 'search');
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.build().themeData,
      home: Scaffold(
        body:
            wrapWidth == null ? field : SizedBox(width: wrapWidth, child: field),
      ),
    ));
    await tester.pump();
  }

  testWidgets('超宽容器：宽度封顶在 kSearchInputMaxWidth', (tester) async {
    setViewport(tester, 2000);
    await pumpSearch(tester, wrapWidth: 2000);

    final f = tester.getRect(find.byType(TextField));
    expect(f.width, closeTo(kSearchInputMaxWidth, 0.5),
        reason: '实际宽 ${f.width}，应等于上限 $kSearchInputMaxWidth');
  });

  testWidgets('超宽容器：在容器内水平居中', (tester) async {
    setViewport(tester, 2000);
    await pumpSearch(tester, wrapWidth: 2000);

    final f = tester.getRect(find.byType(TextField));
    expect((f.center.dx - 1000).abs(), lessThan(1.0),
        reason: '输入框中心 ${f.center.dx} 应等于容器中心 1000');
  });

  testWidgets('窄容器：不封顶，铺满可用宽', (tester) async {
    const w = 400.0;
    setViewport(tester, w);
    await pumpSearch(tester, wrapWidth: w);

    final f = tester.getRect(find.byType(TextField));
    expect(f.width, lessThan(kSearchInputMaxWidth));
    expect(f.width, closeTo(w, 1.0), reason: '窄屏应吃满容器宽');
  });

  testWidgets('顶栏排布：镜像占位让输入框居中于整条搜索行', (tester) async {
    setViewport(tester, 2000);
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    const side = 48.0;

    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.build().themeData,
      home: Scaffold(
        body: LayoutBuilder(builder: (context, constraints) {
          final capSearch = constraints.maxWidth >=
              kSearchInputMaxWidth + 2 * (side + kSpace4);
          return Row(
            children: [
              const SizedBox(key: ValueKey('menu'), width: side, height: side),
              const SizedBox(width: kSpace4),
              Expanded(
                child: SearchInput(controller: controller, hintText: 'search'),
              ),
              if (capSearch) ...[
                const SizedBox(width: kSpace4),
                const SizedBox(width: side),
              ],
            ],
          );
        }),
      ),
    ));
    await tester.pump();

    final field = tester.getRect(find.byType(TextField));
    final menu = tester.getRect(find.byKey(const ValueKey('menu')));
    expect((field.center.dx - 1000).abs(), lessThan(1.0),
        reason: '输入框中心 ${field.center.dx} 应等于行中心 1000'
            '（偏右说明没补镜像占位）');
    expect(menu.left, 0, reason: '汉堡按钮仍贴左边');
  });
}
