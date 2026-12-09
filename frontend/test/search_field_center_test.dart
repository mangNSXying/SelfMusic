import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/widgets/search_field.dart';

/// 守卫：搜索框内的文字必须垂直居中。
///
/// 默认 `TextField` 按顶部基线对齐，再叠加 `isDense` 的窄文字区与
/// 48 高的 `prefixIcon` 约束，文字会明显偏上。这里断言文字与输入框的
/// 上下留白对称（2px 以内——hint 的 textBaseline 本身有亚像素差）。
void main() {
  testWidgets('SearchField 文字垂直居中', (tester) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.build().themeData,
      home: Scaffold(
        body: SearchField(
          controller: controller,
          hintText: '搜索歌曲',
          query: '',
          onChanged: (_) {},
        ),
      ),
    ));
    await tester.pump();

    final box = tester.getRect(find.byType(TextField));
    final text = tester.getRect(find.text('搜索歌曲'));

    final above = text.top - box.top;
    final below = box.bottom - text.bottom;
    final delta = (above - below).abs();

    expect(delta, lessThan(1.0),
        reason: 'SearchField 的输入文字与提示语同为 13，必须精确居中：'
            '上 ${above.toStringAsFixed(2)} / 下 ${below.toStringAsFixed(2)}');
  });
}
