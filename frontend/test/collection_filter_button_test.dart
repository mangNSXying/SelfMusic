import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/models/collection_filter.dart';
import 'package:selfmusic/widgets/collection_filter_button.dart';

void main() {
  testWidgets('筛选菜单：四个指标、激活范围与清除', (tester) async {
    var tapped = false;
    CollectionFilter? changed;
    const active = CollectionFilter(
      metric: CollectionFilterMetric.weight,
      min: 1.0,
      max: 1.2,
    );
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topRight,
          child: CollectionFilterButton(
            value: active,
            onChanged: (v) {
              tapped = true;
              changed = v;
            },
          ),
        ),
      ),
    ));

    await tester.tap(find.byIcon(Icons.filter_alt_outlined));
    await tester.pumpAndSettle();
    for (final label in ['权重', '播放时长', '播放次数', '时长']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    expect(find.text('1.0–1.2'), findsOneWidget);
    expect(find.text('清除筛选'), findsOneWidget);

    await tester.tap(find.text('清除筛选'));
    await tester.pumpAndSettle();
    expect(tapped, isTrue);
    expect(changed, isNull);
  });

  testWidgets('内联输入带单位时整体居中', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () => showCollectionFilterRangeDialog(
                context,
                metric: CollectionFilterMetric.playCount,
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    // 单位并入文案（「0.0 次」），输入框整体与列标题中心一致。
    final header = tester.getCenter(find.text('最小'));
    final input = tester.getCenter(find.byType(TextField).first);
    expect(input.dx, closeTo(header.dx, 0.5));
    final field = tester.widget<TextField>(find.byType(TextField).first);
    expect(field.controller!.text, endsWith('次'));

    // 文本本身也要在 40px 行内垂直居中。
    final fieldRect = tester.getRect(find.byType(TextField).first);
    final textRect = tester.getRect(find.byType(EditableText).first);
    expect(textRect.center.dy, closeTo(fieldRect.center.dy, 0.5));
  });

  testWidgets('带单位的输入文案可解析并在确认后保持', (tester) async {
    ({CollectionFilter? filter})? picked;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () async {
                picked = await showCollectionFilterRangeDialog(
                  context,
                  metric: CollectionFilterMetric.playCount,
                  initial: const CollectionFilter(
                    metric: CollectionFilterMetric.playCount,
                    min: 2.0,
                    max: 10.0,
                  ),
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    final fields = tester
        .widgetList<TextField>(find.byType(TextField))
        .toList();
    expect(fields[0].controller!.text, '2.0 次');
    expect(fields[1].controller!.text, '10.0 次');

    await tester.tap(find.widgetWithText(FilledButton, '确定'));
    await tester.pumpAndSettle();
    expect(picked?.filter?.metric, CollectionFilterMetric.playCount);
    expect(picked?.filter?.min, 2.0);
    expect(picked?.filter?.max, 10.0);
  });

  testWidgets('点指标打开双列内联输入的范围弹窗', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topRight,
          child: CollectionFilterButton(
            value: null,
            onChanged: (_) {},
          ),
        ),
      ),
    ));

    await tester.tap(find.byIcon(Icons.filter_alt_outlined));
    await tester.pumpAndSettle();
    expect(find.text('清除筛选'), findsNothing);

    await tester.tap(find.text('权重'));
    await tester.pumpAndSettle();
    expect(find.text('中位权重范围'), findsOneWidget);
    expect(find.text('最小'), findsOneWidget);
    expect(find.text('最大'), findsOneWidget);
    expect(find.byType(TextField), findsNWidgets(2));

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('中位权重范围'), findsNothing);
  });
}
