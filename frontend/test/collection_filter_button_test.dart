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

  testWidgets('内联输入带单位时数字仍对齐列中心', (tester) async {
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

    // 单位「次」只作右侧后缀，不能把数字挤偏：输入框中心应与列标题中心一致。
    final header = tester.getCenter(find.text('最小'));
    final input = tester.getCenter(find.byType(TextField).first);
    expect(input.dx, closeTo(header.dx, 0.5));
    expect(find.text('次'), findsNWidgets(4)); // 两个单位 ×（可见 + 布局占位）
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
