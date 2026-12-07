import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/utils/weight_curve.dart';
import 'package:selfmusic/widgets/app_toast.dart';
import 'package:selfmusic/widgets/weight_curve_dialog.dart';
import 'package:selfmusic/widgets/weight_curve_editor.dart';

void main() {
  group('WeightCurveGeometry：线性坐标换算', () {
    const size = Size(400, 220);

    test('横轴线性映射，0 秒在左缘、maxSec 在右缘', () {
      final plot = WeightCurveGeometry.plotRect(size);
      expect(WeightCurveGeometry.xForSec(WeightCurve.minSec, size),
          closeTo(plot.left, 1e-9));
      expect(
          WeightCurveGeometry.xForSec(WeightCurve.defaultMaxSec, size),
          closeTo(plot.right, 1e-9));
      // 中点在正中（线性，不是对数）。
      const mid = (WeightCurve.minSec + WeightCurve.defaultMaxSec) / 2;
      expect(WeightCurveGeometry.xForSec(mid, size),
          closeTo(plot.center.dx, 1e-9));
    });

    test('纵轴线性映射，factor 上大下小', () {
      final plot = WeightCurveGeometry.plotRect(size);
      final topY =
          WeightCurveGeometry.yForFactor(WeightCurve.maxFactor, size);
      final bottomY =
          WeightCurveGeometry.yForFactor(WeightCurve.minFactor, size);
      expect(topY, closeTo(plot.top, 1e-9));
      expect(bottomY, closeTo(plot.bottom, 1e-9));
      // 1.0 在正中。
      expect(WeightCurveGeometry.yForFactor(1.0, size),
          closeTo(plot.center.dy, 1e-9));
    });

    test('x/sec、y/factor 互为逆运算', () {
      for (final sec in [10.0, 120.0, 900.0, 3600.0]) {
        final x = WeightCurveGeometry.xForSec(sec, size);
        expect(WeightCurveGeometry.secForX(x, size), closeTo(sec, 1e-6));
      }
      for (final f in [0.5, 0.75, 1.0, 1.25, 1.5]) {
        final y = WeightCurveGeometry.yForFactor(f, size);
        expect(WeightCurveGeometry.factorForY(y, size), closeTo(f, 1e-6));
      }
    });

    test('越界值钳制在绘图区内', () {
      final plot = WeightCurveGeometry.plotRect(size);
      expect(WeightCurveGeometry.xForSec(-100, size),
          closeTo(plot.left, 1e-9));
      expect(WeightCurveGeometry.xForSec(1e9, size),
          closeTo(plot.right, 1e-9));
      expect(WeightCurveGeometry.yForFactor(9, size), closeTo(plot.top, 1e-9));
      expect(
          WeightCurveGeometry.yForFactor(-9, size), closeTo(plot.bottom, 1e-9));
    });

    test('inPlot：绘图区内为真，远处为假', () {
      final plot = WeightCurveGeometry.plotRect(size);
      expect(WeightCurveGeometry.inPlot(size, plot.center), isTrue);
      expect(WeightCurveGeometry.inPlot(size, const Offset(-100, -100)),
          isFalse);
    });
  });

  group('WeightCurveEditor 交互', () {
    testWidgets('点空白新增控制点并回调', (tester) async {
      var points = const <WeightCurvePoint>[];
      int? selected;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 400,
            child: WeightCurveEditor(
              points: points,
              enabled: true,
              selectedIndex: selected,
              onSelect: (i) => selected = i,
              onChanged: (p) => points = p,
            ),
          ),
        ),
      ));
      await tester.tapAt(const Offset(200, 130));
      await tester.pumpAndSettle();
      expect(points, hasLength(1));
      expect(selected, 0);
    });

    testWidgets('关闭态点击不新增控制点', (tester) async {
      var points = const <WeightCurvePoint>[];
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 400,
            child: WeightCurveEditor(
              points: points,
              enabled: false,
              onChanged: (p) => points = p,
            ),
          ),
        ),
      ));
      await tester.tapAt(const Offset(200, 130));
      await tester.pumpAndSettle();
      expect(points, isEmpty);
    });

    testWidgets('已达上限时回调 onLimitReached', (tester) async {
      var limited = false;
      final points = [
        for (var i = 0; i < WeightCurve.maxPoints; i++)
          WeightCurvePoint(sec: 10.0 + i * 100, factor: 1.0),
      ];
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 400,
            child: WeightCurveEditor(
              points: points,
              enabled: true,
              onChanged: (_) {},
              onLimitReached: () => limited = true,
            ),
          ),
        ),
      ));
      await tester.tapAt(const Offset(200, 130));
      await tester.pumpAndSettle();
      expect(limited, isTrue);
    });

    testWidgets('拖动节点改变倍率并吸附 0.05 档', (tester) async {
      var points = const [
        WeightCurvePoint(sec: 600, factor: 1.0),
      ];
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 400,
            child: StatefulBuilder(
              builder: (context, setState) => WeightCurveEditor(
                points: points,
                enabled: true,
                onChanged: (p) => setState(() => points = p),
              ),
            ),
          ),
        ),
      ));
      const size = Size(400, 220);
      final start = WeightCurveGeometry.offsetFor(
          point: points.first, size: size);
      // 向下拖动 40px → 倍率降低，量化为 0.05 的整数倍。
      await tester.dragFrom(start, const Offset(0, 40));
      await tester.pumpAndSettle();
      final f = points.first.factor;
      expect(f, lessThan(1.0));
      expect((f * 100).round() % 5, 0, reason: '应吸附到 0.05 档: $f');
    });
  });

  group('时长增益弹窗布局', () {
    Future<void> open(WidgetTester tester, Size window) async {
      tester.view.physicalSize = window;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        // toast 通过全局 appNavigatorKey 弹到根 Overlay，测试里必须挂上它。
        navigatorKey: appNavigatorKey,
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: ElevatedButton(
                onPressed: () => showWeightCurveDialog(
                  context,
                  initialEnabled: true,
                  initialPoints: const [
                    {'sec': 300.0, 'factor': 0.8},
                  ],
                  initialMaxSec: WeightCurve.defaultMaxSec,
                  onSaved: (_, __, ___) {},
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    testWidgets('宽屏：开关组与控制器列表左右并排，无横屏提示 toast',
        (tester) async {
      await open(tester, const Size(1200, 900));
      expect(find.text('时长增益'), findsOneWidget);
      expect(find.text('增益曲线'), findsOneWidget);
      expect(find.text('时间上限'), findsOneWidget);
      expect(find.text('控制点'), findsOneWidget);
      expect(find.text('横屏调整更佳'), findsNothing);

      // 控制点列表（右栏）在图的右侧。
      final toggle = tester.getCenter(find.text('增益曲线'));
      final list = tester.getCenter(find.text('控制点'));
      expect(list.dx, greaterThan(toggle.dx));
    });

    testWidgets('控制点逐行列出（一个点一行）', (tester) async {
      await open(tester, const Size(1200, 900));
      // 初始 1 个点 → 行内序号 1 与它的两个可编辑值都在。
      expect(find.text('1'), findsOneWidget);
      expect(find.text('05:00'), findsWidgets);
      expect(find.text('×0.80'), findsOneWidget);
      expect(find.text('1/8'), findsOneWidget);
    });

    testWidgets('窄屏：上下堆叠，并用 toast 提示横屏更佳', (tester) async {
      await open(tester, const Size(420, 800));
      // toast 是 Overlay 气泡（不是版面条），文案仍可见。
      expect(find.text('横屏调整更佳'), findsOneWidget);
      final toggle = tester.getCenter(find.text('增益曲线'));
      final list = tester.getCenter(find.text('控制点'));
      expect(list.dy, greaterThan(toggle.dy), reason: '窄屏应上下排布');
      // toast 会自行消失，避免影响后续帧。
      await tester.pump(const Duration(seconds: 3));
    });
  });

  group('时间上限', () {
    test('默认 1 小时；越界钳到 [5 分钟, 2 小时]；非法回退默认', () {
      expect(WeightCurve.clampMaxSec(WeightCurve.defaultMaxSec), 3600);
      expect(WeightCurve.clampMaxSec(1), WeightCurve.minMaxSec);
      expect(WeightCurve.clampMaxSec(999999), WeightCurve.maxMaxSec);
      expect(WeightCurve.clampMaxSec(double.nan), WeightCurve.defaultMaxSec);
    });

    test('刻度按上限等距排布，且优先整除', () {
      // 3600 / 5 = 720 → 选能整除的 600（每 10 分钟一条）。
      expect(WeightCurveGeometry.tickStepSec(3600), 600);
      final ticks = WeightCurveGeometry.ticks(3600);
      expect(ticks, [600.0, 1200.0, 1800.0, 2400.0, 3000.0]);
      // 等距（线性轴）而不是对数：相邻差恒为 step。
      for (var i = 1; i < ticks.length; i++) {
        expect(ticks[i] - ticks[i - 1], 600);
      }
      // 上限 30 分钟 → 6 分钟一条。
      expect(WeightCurveGeometry.tickStepSec(1800), 300);
    });

    test('上限参与 x 轴映射：末点在右缘', () {
      const size = Size(400, 220);
      final plot = WeightCurveGeometry.plotRect(size);
      expect(WeightCurveGeometry.xForSec(1800, size, maxSec: 1800),
          closeTo(plot.right, 1e-9));
      expect(WeightCurveGeometry.secForX(plot.right, size, maxSec: 1800),
          closeTo(1800, 1e-6));
    });

    test('构建时控制点被钳进新上限', () {
      final curve = WeightCurve.fromSettings(
        true,
        const [
          {'sec': 300.0, 'factor': 1.0},
          {'sec': 3600.0, 'factor': 0.5},
        ],
        maxSec: 1800,
      );
      expect(curve.maxSec, 1800);
      expect(curve.points.last.sec, 1800);
    });
  });
}
