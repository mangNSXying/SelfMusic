import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/layout/screen_metrics.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/widgets/row_list.dart';
import 'package:selfmusic/widgets/square_card.dart';

/// 守卫：内容页的「留白口径」只有一份。
///
/// - 列表行、卡片、计数头必须共用同一个内容左缘，否则切换列表/卡片视图时
///   内容会横向跳动。
/// - 宽屏留白 32（列表行外壳 16 + ListTile 16），窄屏收紧到 16（去掉外壳
///   那层），由 [isWideWindow] 判定——全 App 同一个判屏口径。
void main() {
  /// 设置测试视口尺寸（`isWideWindow` 读的是 `MediaQuery.sizeOf`，
  /// 它由 View 决定，包一层 MediaQuery 会被 MaterialApp 覆盖）。
  Future<void> pumpAt(
      WidgetTester tester, Size size, Widget Function(BuildContext) body) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.build().themeData,
      home: Scaffold(body: Builder(builder: body)),
    ));
    await tester.pump();
  }

  group('contentInsetLeft', () {
    testWidgets('宽屏 32 / 窄屏 16', (tester) async {
      await pumpAt(tester, const Size(900, 900), (c) {
        expect(contentInsetLeft(c), 32, reason: '宽屏应有外层 16 内缩');
        return const SizedBox();
      });

      await pumpAt(tester, const Size(400, 800), (c) {
        expect(contentInsetLeft(c), 16, reason: '窄屏去掉外层内缩');
        return const SizedBox();
      });
    });

    testWidgets('行内缩 = 内容左缘 − ListTile 的 16', (tester) async {
      await pumpAt(tester, const Size(400, 800), (c) {
        expect(rowListInsetOf(c), contentInsetLeft(c) - 16);
        expect(rowListInsetOf(c), 0, reason: '窄屏不再额外内缩');
        return const SizedBox();
      });
    });
  });

  group('列表与卡片同左缘', () {
    Future<double> rowCoverX(WidgetTester tester, Size size) async {
      await pumpAt(
        tester,
        size,
        (c) => RowList(
          count: 1,
          itemBuilder: (c, i) => ListTile(
            leading: const SizedBox(
                key: ValueKey('cover'), width: 44, height: 44),
            title: const Text('row'),
          ),
        ),
      );
      return tester.getTopLeft(find.byKey(const ValueKey('cover')).first).dx;
    }

    Future<double> cardX(WidgetTester tester, Size size) async {
      await pumpAt(
        tester,
        size,
        (c) => SquareCardGrid(
          itemCount: 2,
          itemBuilder: (c, i) =>
              const ColoredBox(key: ValueKey('card'), color: Colors.red),
        ),
      );
      return tester.getTopLeft(find.byKey(const ValueKey('card')).first).dx;
    }

    testWidgets('宽屏：列表封面 x == 卡片左缘 x', (tester) async {
      const wide = Size(900, 900);
      final row = await rowCoverX(tester, wide);
      final card = await cardX(tester, wide);
      expect(card, row,
          reason: '切换列表/卡片视图时内容不该横向跳动（列表 $row / 卡片 $card）');
    });

    testWidgets('窄屏：两者同样一致', (tester) async {
      const narrow = Size(380, 800);
      final row = await rowCoverX(tester, narrow);
      final card = await cardX(tester, narrow);
      expect(card, row, reason: '窄屏也要同口径（列表 $row / 卡片 $card）');
    });
  });
}
