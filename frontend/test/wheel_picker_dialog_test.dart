import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/widgets/wheel_picker_dialog.dart';

void main() {
  testWidgets('数字滚轮：↑↓ 选择，Enter 确认', (tester) async {
    int? picked;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () async {
                picked = await showNumberWheelDialog(
                  context: context,
                  title: '测试滚轮',
                  value: 5,
                  values: wheelRange(1, 9, 1),
                  labelOf: (v) => '$v 秒',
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
    expect(find.text('测试滚轮'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(picked, 6);
  });

  testWidgets('多列滚轮：←→ 切换列，未选中有效值时禁用确定', (tester) async {
    int? picked;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () async {
                picked = await showWheelPickerDialog<int>(
                  context: context,
                  title: '测试时长',
                  columns: [
                    WheelColumn(labels: [for (var h = 0; h <= 2; h++) '$h 小时']),
                    WheelColumn(labels: [for (var m = 0; m <= 5; m++) '$m 分']),
                  ],
                  initialIndices: [0, 0],
                  resultOf: (idx) => idx[0] * 60 + idx[1],
                  valid: (v) => v > 0,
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

    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '确定'))
          .onPressed,
      isNull,
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '确定'))
          .onPressed,
      isNotNull,
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(picked, 1);
  });

  testWidgets('滚轮内联输入：键入值吸附到最近档位', (tester) async {
    int? picked;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () async {
                picked = await showWheelPickerDialog<int>(
                  context: context,
                  title: '测试输入',
                  columns: [
                    WheelColumn(
                      title: '最小',
                      labels: const ['1.0', '1.1', '1.2'],
                      input: WheelColumnInput(
                        values: const [1.0, 1.1, 1.2],
                        format: (v) => v.toStringAsFixed(1),
                        decimals: 1,
                      ),
                    ),
                  ],
                  initialIndices: const [0],
                  resultOf: (idx) => idx[0],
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
    expect(find.text('最小'), findsOneWidget);
    expect(find.byType(TextField), findsOneWidget);

    await tester.enterText(find.byType(TextField), '1.2');
    await tester.tap(find.widgetWithText(FilledButton, '确定'));
    await tester.pumpAndSettle();
    expect(picked, 2);
  });

  testWidgets('滚轮内联输入：normalizeIndices 联动修正另一列', (tester) async {
    (int, int)? picked;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () async {
                picked = await showWheelPickerDialog<(int, int)>(
                  context: context,
                  title: '测试范围',
                  columns: const [
                    WheelColumn(
                      title: '最小',
                      labels: ['0', '1', '2', '3'],
                      input: WheelColumnInput(
                        values: [0, 1, 2, 3],
                        format: _intText,
                      ),
                    ),
                    WheelColumn(
                      title: '最大',
                      labels: ['0', '1', '2', '3'],
                      input: WheelColumnInput(
                        values: [0, 1, 2, 3],
                        format: _intText,
                      ),
                    ),
                  ],
                  initialIndices: const [0, 2],
                  normalizeIndices: (column, indices) {
                    final next = List<int>.of(indices);
                    if (column == 0 && next[0] > next[1]) next[1] = next[0];
                    if (column == 1 && next[1] < next[0]) next[0] = next[1];
                    return next;
                  },
                  resultOf: (idx) => (idx[0], idx[1]),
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
    await tester.enterText(find.byType(TextField).first, '3');
    await tester.tap(find.widgetWithText(FilledButton, '确定'));
    await tester.pumpAndSettle();
    expect(picked, (3, 3));
  });
}

String _intText(num value) => '${value.round()}';
