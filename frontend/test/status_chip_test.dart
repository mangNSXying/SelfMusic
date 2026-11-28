import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/theme/app_spacing.dart';
import 'package:selfmusic/widgets/status_chip.dart';

/// 这个组件是两份逐像素相同的拷贝合并而来，兼容约定的任何退化都会
/// 改变弹窗里的既有视觉，所以逐条钉死。
Future<void> _pump(WidgetTester tester, Widget child) {
  return tester.pumpWidget(
    MaterialApp(home: Scaffold(body: Center(child: child))),
  );
}

void main() {
  final fg = Colors.blue;

  testWidgets('无图标：不生成 Row，直接 Container > Text', (tester) async {
    await _pump(tester, StatusChip(text: '已验证', foreground: fg));

    // 原 _MiniChip 是 Container > Text；多一层 Row 会改变文字基线。
    expect(find.byType(Row), findsNothing);
    expect(find.text('已验证'), findsOneWidget);
  });

  testWidgets('无图标：长文案不省略（原 _MiniChip 会换行）', (tester) async {
    await _pump(
      tester,
      StatusChip(
        text: '这是一段很长很长的状态说明文字，应当允许换行而不是被截断',
        foreground: fg,
      ),
    );

    final text = tester.widget<Text>(find.byType(Text));
    expect(text.maxLines, isNull, reason: '无图标时不应限制行数');
    expect(text.overflow, isNot(TextOverflow.ellipsis));
  });

  testWidgets('有图标：图标 12px + 单行省略', (tester) async {
    await _pump(
      tester,
      StatusChip(
        text: '成功 120ms',
        foreground: fg,
        icon: Icons.check_circle,
        maxWidth: 168,
      ),
    );

    final icon = tester.widget<Icon>(find.byType(Icon));
    expect(icon.size, 12);

    final texts = tester.widgetList<Text>(find.byType(Text));
    expect(texts.single.maxLines, 1);
    expect(texts.single.overflow, TextOverflow.ellipsis);
  });

  testWidgets('maxWidth 为空时不施加约束', (tester) async {
    await _pump(tester, StatusChip(text: 'x', foreground: fg));
    final box = tester.widget<Container>(find.byType(Container).first);
    expect(box.constraints, isNull);
  });

  testWidgets('maxWidth 非空时施加约束', (tester) async {
    await _pump(tester, StatusChip(text: 'x', foreground: fg, maxWidth: 168));
    final box = tester.widget<Container>(find.byType(Container).first);
    expect(box.constraints, const BoxConstraints(maxWidth: 168));
  });

  testWidgets('默认底色是前景色 10% 透明', (tester) async {
    await _pump(tester, StatusChip(text: 'x', foreground: fg));
    final box = tester.widget<Container>(find.byType(Container).first);
    final decoration = box.decoration! as BoxDecoration;
    expect(decoration.color, fg.withValues(alpha: 0.10));
  });

  testWidgets('显式 background 覆盖默认底色（「测试中」态不走 alpha）', (tester) async {
    const bg = Colors.grey;
    await _pump(
      tester,
      StatusChip(text: '测试中', foreground: fg, background: bg),
    );
    final box = tester.widget<Container>(find.byType(Container).first);
    final decoration = box.decoration! as BoxDecoration;
    expect(decoration.color, bg);
  });

  testWidgets('内边距与胶囊圆角是唯一口径', (tester) async {
    await _pump(tester, StatusChip(text: 'x', foreground: fg));
    final box = tester.widget<Container>(find.byType(Container).first);
    expect(box.padding, kChipInset);
    expect(
      (box.decoration! as BoxDecoration).borderRadius,
      BorderRadius.circular(kRadiusPill),
    );
  });
}
