import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/widgets/section_title.dart' show secondaryTextStyle;

/// 守卫：提示语可以比输入文字小，但不能因此明显偏离垂直中心。
///
/// Material 用**输入文字**的 font metrics 定位提示语。`TextField.style` 为
/// null 时回退到 `bodyLarge`（fontSize 为 null，实际落到引擎默认 14），
/// 一旦提示语字号不同，两者行高不一致，提示语就会偏下。
///
/// 实测残差约等于「字号差 × 1px」：
/// - 输入 14 / 提示 13 → 1px（当前口径，可接受）
/// - 输入 14 / 提示 13.5 → 0px
/// - 输入 16 / 提示 13 → 2px（明显可见，即用户最初报的"偏下"）
void main() {
  Future<({double above, double below})> measure(
    WidgetTester tester, {
    required TextStyle? fieldStyle,
    required double hintSize,
  }) async {
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.build().themeData,
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 400,
            child: TextField(
              style: fieldStyle,
              decoration: InputDecoration(
                hintText: '搜索歌曲',
                hintStyle: TextStyle(fontSize: hintSize),
                prefixIcon: const Icon(Icons.search),
                prefixIconConstraints:
                    const BoxConstraints(minWidth: 24, minHeight: 24),
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(vertical: 8),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.pump();
    final box = tester.getRect(find.byType(TextField));
    final text = tester.getRect(find.text('搜索歌曲'));
    return (above: text.top - box.top, below: box.bottom - text.bottom);
  }

  testWidgets('当前口径（输入 14 / 提示 13）偏移不超过 1px', (tester) async {
    final m = await measure(
      tester,
      fieldStyle: const TextStyle(fontSize: 14),
      hintSize: 13,
    );
    expect((m.above - m.below).abs(), lessThanOrEqualTo(1.0),
        reason: '上 ${m.above.toStringAsFixed(2)} / '
            '下 ${m.below.toStringAsFixed(2)}');
  });

  testWidgets('⚠️ 不显式给 style 就会偏下（2px）——这正是必须写 style 的原因',
      (tester) async {
    final m = await measure(tester, fieldStyle: null, hintSize: 13);
    expect(m.above, greaterThan(m.below),
        reason: '上 ${m.above.toStringAsFixed(2)} / '
            '下 ${m.below.toStringAsFixed(2)}');
  });

  testWidgets('提示语确实比输入文字小', (tester) async {
    late BuildContext ctx;
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.build().themeData,
      home: Builder(builder: (context) {
        ctx = context;
        return const SizedBox();
      }),
    ));
    final hint = secondaryTextStyle(ctx, fontSize: 13)!;
    expect(hint.fontSize, 13);
    expect(Theme.of(ctx).textTheme.bodyMedium!.fontSize, greaterThan(13));
  });
}
