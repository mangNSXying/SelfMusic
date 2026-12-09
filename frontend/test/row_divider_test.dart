import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/widgets/row_list.dart';

/// 守卫：行分隔线前后两段都要留白。
///
/// 此前只设 `indent`（左缩进），右端一路划到列表边缘，视觉上像没画完；
/// 现在 `endIndent` 默认跟随 `indent`，两端对称。
///
/// 这条线只有一处实现（[rowSeparator]），三个列表外壳与歌曲列表共用，
/// 所以在这里断言一次就覆盖了内容页列表和歌曲列表。
void main() {
  Future<List<Divider>> dividers(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.build().themeData,
      home: Scaffold(
        body: RowList(
          count: 3,
          itemBuilder: (c, i) => ListTile(title: Text('row$i')),
        ),
      ),
    ));
    await tester.pump();
    return tester.widgetList<Divider>(find.byType(Divider)).toList();
  }

  testWidgets('每行分隔线两端缩进相等且非零', (tester) async {
    final items = await dividers(tester);

    expect(items, isNotEmpty, reason: '3 行之间应有 2 条分隔线');
    for (final d in items) {
      expect(d.endIndent, isNotNull, reason: '右端必须留白');
      expect(d.endIndent, d.indent, reason: '两端留白应相等');
      expect(d.endIndent, greaterThan(0), reason: '留白不能是 0');
    }
  });

  testWidgets('末行不带分隔线', (tester) async {
    final items = await dividers(tester);
    expect(items.length, 2, reason: '3 行的列表只有 2 条线');
  });
}
