import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/widgets/column_grid.dart';

/// 守卫：通用多列容器的算法。
///
/// 设置页用 `SettingsColumns`（列宽 500–660）封装它，歌手详情页的
/// 组合/角色/成员用 240–360 —— 这里只测算法参数化之后的通用行为。
void main() {
  const min = 240.0;
  const max = 360.0;

  int cols(double width, int count) => ColumnGrid.columnCountFor(
        width,
        count,
        minColumnWidth: min,
        maxColumnWidth: max,
      );
  double colWidth(double width, int count) => ColumnGrid.columnWidthFor(
        width,
        count,
        minColumnWidth: min,
        maxColumnWidth: max,
      );

  Widget cell(String label) => Container(
        key: ValueKey(label),
        height: 48,
        alignment: Alignment.centerLeft,
        child: Text(label),
      );

  Future<void> pump(WidgetTester tester, double width, int count) async {
    tester.view.physicalSize = Size(width, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: width,
            child: ColumnGrid(
              minColumnWidth: min,
              maxColumnWidth: max,
              children: [for (var i = 0; i < count; i++) cell('项 $i')],
            ),
          ),
        ),
      ),
    ));
    await tester.pump();
  }

  test('列数由宽度算出，列宽把整行铺满', () {
    // 不够两列：退回一列，且一列就是整行宽。
    expect(cols(min * 2 - 1, 6), 1);
    expect(colWidth(min * 2 - 1, 6), min * 2 - 1);
    // 刚好够两列。
    expect(cols(min * 2, 6), 2);

    for (final width in <double>[600, 1000, 1600, 2400, 1440, 1500]) {
      final c = cols(width, 99);
      final w = colWidth(width, 99);
      // 铺满：列宽 × 列数正好等于可用宽度（不留白，也不溢出）。
      expect(c * w, closeTo(width, 0.01), reason: '$width 宽时没有铺满整行');
      if (c > 1) {
        expect(w, greaterThanOrEqualTo(min - 0.01),
            reason: '$width 宽时 $c 列窄于下限');
      }
    }

    // 子项比列数少：列数收被子项数。
    expect(cols(2400, 2), 2);
  });

  testWidgets('宽屏：同一行多列，换行回到第一列', (tester) async {
    await pump(tester, 1000, 6);

    final c = cols(1000, 6);
    final w = colWidth(1000, 6);
    expect(c, greaterThan(1), reason: '这个宽度下必须真的分成多列才测得到');

    final first = tester.getTopLeft(find.text('项 0'));
    for (var i = 1; i < c; i++) {
      final cellPos = tester.getTopLeft(find.text('项 $i'));
      expect(cellPos.dy, first.dy, reason: '第 ${i + 1} 项应与第一项同行');
      // 以第一列为原点比较（居中时块左缘不一定落在 0）。
      expect(cellPos.dx - first.dx, closeTo(w * i, 0.01));
    }
    final wrapped = tester.getTopLeft(find.text('项 $c'));
    expect(wrapped.dx, first.dx);
    expect(wrapped.dy, greaterThan(first.dy));
  });

  testWidgets('孤列跨满整行（详情页 5 项 4 列的典型情况）', (tester) async {
    await pump(tester, 1280, 5);

    final c = cols(1280, 5);
    expect(c, 4, reason: '这个宽度下必须是 4 列才测得到孤列');

    final orphan = tester.getTopLeft(find.text('项 4'));
    expect(orphan.dx, tester.getTopLeft(find.text('项 0')).dx);
    expect(orphan.dy, greaterThan(tester.getTopLeft(find.text('项 0')).dy));
    // 跨满：宽度等于整块（4 列）宽度。
    final cellWidth = tester.getSize(find.byKey(const ValueKey('项 4'))).width;
    expect(cellWidth, closeTo(colWidth(1280, 5) * 4, 0.01));
  });

  testWidgets('子项少于列数时：已有列直接加宽铺满，不居中', (tester) async {
    const width = 1600.0;
    await pump(tester, width, 2);

    final w = colWidth(width, 2);
    expect(w, closeTo(width / 2, 0.01), reason: '两项应各占半行');
    expect(tester.getTopLeft(find.text('项 0')).dx, 0,
        reason: '铺满前提下左缘落在 0，不留居中富余');
    expect(tester.getTopLeft(find.text('项 1')).dx, closeTo(width / 2, 0.01));
    // 第二格贴到整行右边，没有右侧富余。
    expect(tester.getRect(find.byKey(const ValueKey('项 1'))).right,
        closeTo(width, 0.01));
  });
}
