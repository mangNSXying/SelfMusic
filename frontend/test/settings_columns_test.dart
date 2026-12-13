import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/theme/app_metrics.dart';
import 'package:selfmusic/theme/app_spacing.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/widgets/settings_columns.dart';
import 'package:selfmusic/widgets/settings_tile.dart';

/// 守卫：设置组内的多列容器。
///
/// 契约：列数由可用宽度算出（不写死）、列宽 = **可用宽度 / 列数**（整行永远
/// 铺满，不封顶、不居中）。[kSettingsColumnMinWidth] 只用来「列太窄就减一列」，
/// [kSettingsColumnMaxWidth] 只用来「每列不超过它所需的列数」。
///
/// 断言里一律用常量推导，不写死魔数：这两个值会按需求调，调完这条测试还应
/// 该继续表达同一条规则。
void main() {
  List<Widget> rows(int n) => [
        for (var i = 0; i < n; i++)
          SettingsTile.toggle(
            title: '开关 $i',
            value: false,
            onChanged: (_) {},
          ),
      ];

  Future<void> pump(WidgetTester tester, double width, int count) async {
    tester.view.physicalSize = Size(width, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.build().themeData,
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: width,
            child: SettingsColumns(children: rows(count)),
          ),
        ),
      ),
    ));
    await tester.pump();
  }

  test('列数/列宽由宽度算出', () {
    // 不够两列（哪怕差 1px）时退回一列，且一列就是整行宽。
    final narrow = kSettingsColumnMinWidth * 2 - 1;
    expect(SettingsColumns.columnCountFor(narrow, 6), 1);
    expect(SettingsColumns.columnWidthFor(narrow, 6), narrow);

    // 刚好够两列。
    expect(SettingsColumns.columnCountFor(kSettingsColumnMinWidth * 2, 6), 2);

    // 任何宽度下都不变的两条：列宽 × 列数 == 可用宽度（铺满，不居中也不溢出），
    // 且多列时每列不窄于下限。
    for (final width in <double>[1000, 1600, 2400, 3200, 4321, 1440, 1500]) {
      final cols = SettingsColumns.columnCountFor(width, 99);
      final colWidth = SettingsColumns.columnWidthFor(width, 99);
      expect(cols * colWidth, closeTo(width, 0.01),
          reason: '$width 宽时 $cols 列没有铺满整行');
      if (cols > 1) {
        expect(colWidth, greaterThanOrEqualTo(kSettingsColumnMinWidth - 0.01),
            reason: '$width 宽时 $cols 列窄于下限');
      }
    }

    // 子项数量少于算出的列数：列数收被子项数。
    expect(SettingsColumns.columnCountFor(3200, 2), 2);
  });

  testWidgets('窄屏：一行一列', (tester) async {
    await pump(tester, 360, 3);

    final first = tester.getTopLeft(find.text('开关 0'));
    final second = tester.getTopLeft(find.text('开关 1'));
    final third = tester.getTopLeft(find.text('开关 2'));

    expect(first.dx, 16);
    expect(second.dx, 16);
    expect(third.dx, 16);
    expect(second.dy, greaterThan(first.dy));
    expect(third.dy, greaterThan(second.dy));
  });

  testWidgets('宽屏：同一行多列，列宽正好铺满', (tester) async {
    await pump(tester, 1200, 6);

    final cols = SettingsColumns.columnCountFor(1200, 6);
    final colWidth = SettingsColumns.columnWidthFor(1200, 6);
    final first = tester.getTopLeft(find.text('开关 0'));

    // 铺满时没有富余，第一列左缘仍是 16。
    expect(first.dx, 16);
    expect(cols, greaterThan(1), reason: '这个宽度下必须真的分成多列才测得到');

    for (var i = 1; i < cols; i++) {
      final cell = tester.getTopLeft(find.text('开关 $i'));
      expect(cell.dy, first.dy, reason: '第 ${i + 1} 项应与第一项同行');
      expect(cell.dx, closeTo(16 + colWidth * i, 0.01),
          reason: '第 ${i + 1} 项应正好前进一个列宽');
    }

    // 换行后回到第一列。
    final wrapped = tester.getTopLeft(find.text('开关 $cols'));
    expect(wrapped.dx, 16);
    expect(wrapped.dy, greaterThan(first.dy));
  });

  testWidgets('列数不够填满时：列宽加宽铺满整行，不居中', (tester) async {
    // 子项数少于算出的列数：列数收被子项数，列宽随之加宽。
    const width = 1600.0;
    await pump(tester, width, 2);

    final colWidth = SettingsColumns.columnWidthFor(width, 2);
    expect(colWidth, closeTo(width / 2, 0.01),
        reason: '两项时应各占半行，而不是封顶后居中');

    final a = tester.getTopLeft(find.text('开关 0'));
    final b = tester.getTopLeft(find.text('开关 1'));
    // 第一列的标题仍落在内容左缘 16（行自带 16 内边距）。
    expect(a.dx, closeTo(kSettingsTileInset.left, 0.01),
        reason: '左端不能留白，铺满前提下左缘就是内容基线');
    expect(b.dx, closeTo(colWidth + kSettingsTileInset.left, 0.01));
    expect(b.dy, a.dy);
    // 右侧也没有富余：第二行的右缘贴到整行右边。
    expect(tester.getRect(find.byType(SettingsTile).at(1)).right,
        closeTo(width, 0.01));
  });

  testWidgets('只有一项时退回整行宽，不残留列宽', (tester) async {
    await pump(tester, 1200, 1);

    final row = tester.getRect(find.byType(SettingsTile));
    expect(row.width, 1200);
  });

  testWidgets('奇数项 + 偶数列数：孤列跨满整行', (tester) async {
    // 3 项两列：最后一行只剩 1 项。
    await pump(tester, 1200, 3);

    final cols = SettingsColumns.columnCountFor(1200, 3);
    expect(cols, 2, reason: '这个宽度下必须是两列才测得到孤列');

    final first = tester.getTopLeft(find.text('开关 0'));
    final second = tester.getTopLeft(find.text('开关 1'));
    final orphan = tester.getTopLeft(find.text('开关 2'));

    expect(second.dy, first.dy);
    expect(orphan.dy, greaterThan(first.dy), reason: '孤列应换到下一行');
    // 跨满整行：从与第一列相同的左缘开始，宽度等于整块宽度。
    expect(orphan.dx, first.dx);
    final orphanTile = tester.getRect(find.byType(SettingsTile).at(2));
    expect(orphanTile.width, 1200, reason: '孤列应铺满整行，而不是只占一列');
    expect(orphanTile.left, 0);
  });

  testWidgets('最后一行剩两项：保持列宽靠左，不做等分拉伸', (tester) async {
    // 5 项三列：最后一行剩 2 项。
    const width = 1660.0;
    await pump(tester, width, 5);

    final cols = SettingsColumns.columnCountFor(width, 5);
    final colWidth = SettingsColumns.columnWidthFor(width, 5);
    expect(cols, 3, reason: '这个宽度下必须是三列才测得到「剩两项」');

    final lastRunFirst = tester.getTopLeft(find.text('开关 3'));
    final lastRunSecond = tester.getTopLeft(find.text('开关 4'));
    final first = tester.getTopLeft(find.text('开关 0'));

    expect(lastRunFirst.dy, lastRunSecond.dy);
    expect(lastRunFirst.dy, greaterThan(first.dy));
    // 靠左：与第一列同左缘，第二项前进一个列宽；没有居中 / 拉伸。
    expect(lastRunFirst.dx, first.dx);
    expect(lastRunSecond.dx, closeTo(first.dx + colWidth, 0.01));
  });
}
