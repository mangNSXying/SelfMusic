import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/screens/sources/source_dialog/source_form_widgets.dart';
import 'package:selfmusic/theme/app_spacing.dart';

/// `SourceFieldRow` 在窄容器下把两个半宽字段折成上下排列。
///
/// 这个纵向间隔必须与 `SourceFormRenderer._buildRows` 的字段间隔一致，
/// 否则密码 / 端口这类 half 字段前面会多出一截空隙——看起来就像「标签
/// 离上一个输入框更远」，而其它字段正常。这曾是一个真实的视觉回归。
void main() {
  Future<void> pumpRow(WidgetTester tester, {required bool compact}) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: compact ? 300 : 700,
            child: SourceFieldRow(
              compact: compact,
              left: const SizedBox(height: 40, child: Text('左')),
              right: const SizedBox(height: 40, child: Text('右')),
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('compact：两字段上下排列，间隔与字段间隔一致', (tester) async {
    await pumpRow(tester, compact: true);

    final left = tester.getRect(find.text('左'));
    final right = tester.getRect(find.text('右'));
    final gap = right.top - left.bottom;

    expect(gap, kSpace4,
        reason: '上下排列的间隔必须是 kSpace4，与 _buildRows 的字段间隔相同');
  });

  testWidgets('非 compact：两字段并排，横向间隔是 kSpace12', (tester) async {
    await pumpRow(tester, compact: false);

    final left = tester.getRect(find.text('左'));
    final right = tester.getRect(find.text('右'));

    expect(right.left - left.right, kSpace12);
    expect(right.top, left.top, reason: '并排时两字段顶端对齐');
  });
}
