import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/widgets/search_input.dart';

/// 守卫：搜索框内的文字必须垂直居中，且提示语比常规次要文字更浅。
///
/// 默认 `TextField` 按顶部基线对齐，再叠加 `isDense` 的窄文字区与
/// 48 高的 `prefixIcon` 约束，文字会明显偏上；提示语字号与输入文字不一致时
/// 还会再偏一点。这些口径都封在 [SearchInput] 里，这里断言结果。
void main() {
  Future<({double above, double below})> pump(WidgetTester tester,
      {double fontSize = 13}) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.build().themeData,
      home: Scaffold(
        body: Center(
          child: SearchInput(
            controller: controller,
            hintText: '搜索歌曲',
            fontSize: fontSize,
            onChanged: (_) {},
          ),
        ),
      ),
    ));
    await tester.pump();

    final box = tester.getRect(find.byType(TextField));
    final text = tester.getRect(find.text('搜索歌曲'));
    return (above: text.top - box.top, below: box.bottom - text.bottom);
  }

  testWidgets('列表内口径（13）：精确居中', (tester) async {
    final m = await pump(tester);
    expect((m.above - m.below).abs(), lessThan(1.0),
        reason: '上 ${m.above.toStringAsFixed(2)} / 下 ${m.below.toStringAsFixed(2)}');
  });

  testWidgets('顶栏口径（14）：偏移不超过 1px', (tester) async {
    final m = await pump(tester, fontSize: 14);
    expect((m.above - m.below).abs(), lessThanOrEqualTo(1.0),
        reason: '上 ${m.above.toStringAsFixed(2)} / 下 ${m.below.toStringAsFixed(2)}');
  });

  testWidgets('提示语比常规次要文字更浅', (tester) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    late Color hintColor;
    late Color secondary;
    late Color fill;

    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.build().themeData,
      home: Scaffold(
        body: Builder(builder: (context) {
          secondary = Theme.of(context).colorScheme.onSurfaceVariant;
          fill = Theme.of(context).inputDecorationTheme.fillColor ??
              Theme.of(context).colorScheme.surface;
          return SearchInput(
            controller: controller,
            hintText: '搜索歌曲',
            onChanged: (_) {},
          );
        }),
      ),
    ));
    await tester.pump();

    hintColor = tester
        .widget<TextField>(find.byType(TextField))
        .decoration!
        .hintStyle!
        .color!;

    expect(hintColor.a, lessThan(1.0), reason: '提示语应当带透明度（更浅）');

    // computeLuminance() 忽略 alpha，必须先在输入框填充上合成再比。
    final rendered = Color.alphaBlend(hintColor, fill);
    expect(rendered.computeLuminance(), greaterThan(secondary.computeLuminance()),
        reason: '合成后应比常规次要文字更接近背景色');
  });

  testWidgets('有文字时才出现清除按钮', (tester) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.build().themeData,
      home: Scaffold(
        body: SearchInput(
          controller: controller,
          hintText: '搜索歌曲',
          onChanged: (_) {},
        ),
      ),
    ));
    await tester.pump();
    expect(find.byTooltip('清空'), findsNothing);

    controller.text = 'a';
    await tester.pump();
    expect(find.byTooltip('清空'), findsOneWidget);
  });
}
