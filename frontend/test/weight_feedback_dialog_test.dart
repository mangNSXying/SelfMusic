import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/utils/weight_curve.dart';
import 'package:selfmusic/utils/weight_feedback.dart';
import 'package:selfmusic/widgets/weight_curve_dialog.dart';
import 'package:selfmusic/widgets/weight_feedback_dialog.dart';

void main() {
  Future<void> setWide(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  testWidgets('表现调权弹窗：预设切换、档位表与保存', (tester) async {
    await setWide(tester);
    WeightFeedbackRule? saved;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () => showWeightFeedbackDialog(
                context,
                initialRule: WeightFeedback.presetRule(
                    WeightFeedbackRuleKind.skip, WeightFeedbackTier.normal),
                onSaved: (rule) => saved = rule,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('预设'), findsOneWidget);
    expect(find.text('跳过率'), findsOneWidget);
    expect(find.text('负增益'), findsOneWidget);
    expect(find.text('上限锁'), findsOneWidget);
    expect(find.text('3/5'), findsOneWidget);
    expect(find.text('40%'), findsOneWidget);
    expect(find.text('×0.90'), findsOneWidget);

    await tester.tap(find.text('强'));
    await tester.pumpAndSettle();
    expect(find.text('×0.85'), findsOneWidget);

    await tester.tap(find.text('添加档位'));
    await tester.pumpAndSettle();
    expect(find.text('4/5'), findsOneWidget);
    expect(find.text('90%'), findsOneWidget);

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(saved, isNotNull);
    expect(saved!.enabled, isTrue);
    expect(saved!.steps, hasLength(4));
    expect(saved!.steps.last.at, 90);
    expect(
        WeightFeedback.matchingPresetTier(
            WeightFeedbackRuleKind.skip, saved!.steps),
        isNull);
  });

  testWidgets('完播弹窗：双阈值列与说明', (tester) async {
    await setWide(tester);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () => showWeightFeedbackDialog(
                context,
                initialRule: WeightFeedback.presetRule(
                    WeightFeedbackRuleKind.complete, WeightFeedbackTier.normal),
                onSaved: (_) {},
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('完播率'), findsOneWidget);
    expect(find.text('净完播率'), findsOneWidget);
    expect(find.text('正增益'), findsOneWidget);
    expect(find.text('70%'), findsOneWidget);
    expect(find.text('60%'), findsOneWidget);
    expect(find.textContaining('合计封顶 ×1.40'), findsOneWidget);
  });

  testWidgets('表现调权弹窗：窄屏三列不溢出', (tester) async {
    tester.view.physicalSize = const Size(420, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () => showWeightFeedbackDialog(
                context,
                initialRule: WeightFeedback.presetRule(
                    WeightFeedbackRuleKind.complete, WeightFeedbackTier.normal),
                onSaved: (_) {},
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('预设'), findsOneWidget);
  });

  testWidgets('时长增益弹窗：选择预设并保存为对应控制点', (tester) async {
    await setWide(tester);
    bool? savedEnabled;
    List<Map<String, Object?>>? savedPoints;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () => showWeightCurveDialog(
                context,
                initialEnabled: true,
                initialPoints: const [],
                initialMaxSec: 1200,
                onSaved: (enabled, points, _) {
                  savedEnabled = enabled;
                  savedPoints = points;
                },
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('预设'), findsOneWidget);
    expect(find.text('轻度削长'), findsOneWidget);
    expect(find.text('中等削长'), findsOneWidget);
    expect(find.text('强削长'), findsOneWidget);

    await tester.tap(find.text('中等削长'));
    await tester.pumpAndSettle();
    expect(find.text('自定义'), findsNothing);

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(savedEnabled, isTrue);
    expect(savedPoints, hasLength(3));
    final curve = WeightCurve.fromSettings(
      true,
      savedPoints!,
      maxSec: 1200,
    );
    expect(curve.multiplierFor(600), closeTo(0.75, 1e-9));
    expect(curve.multiplierFor(900), closeTo(0.5, 1e-9));
  });
}
