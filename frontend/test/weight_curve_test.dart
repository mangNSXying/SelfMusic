import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/utils/weight_curve.dart';

void main() {
  group('WeightCurve 分段一次函数（线性时长轴）', () {
    WeightCurve build(List<Map<String, Object?>> pts, {bool enabled = true}) =>
        WeightCurve.fromSettings(enabled, pts);

    test('区间内按时长线性插值，端点取点值', () {
      final c = build(const [
        {'sec': 60.0, 'factor': 1.0},
        {'sec': 660.0, 'factor': 0.6},
      ]);
      // 中点是线性插值（不是阶梯，也不是对数）。
      expect(c.multiplierFor(360), closeTo(0.8, 1e-9));
      expect(c.multiplierFor(60), closeTo(1.0, 1e-9));
      expect(c.multiplierFor(660), closeTo(0.6, 1e-9));
      // 四等分验证线性（而非对数：对数下 1/4 处约为 0.919）。
      expect(c.multiplierFor(210), closeTo(0.9, 1e-9));
      expect(c.multiplierFor(510), closeTo(0.7, 1e-9));
    });

    test('两端外推为常数：≤首点取首点、≥末点取末点', () {
      final c = build(const [
        {'sec': 300.0, 'factor': 0.8},
        {'sec': 600.0, 'factor': 0.5},
      ]);
      expect(c.multiplierFor(10), closeTo(0.8, 1e-9));
      expect(c.multiplierFor(299), closeTo(0.8, 1e-9));
      expect(c.multiplierFor(601), closeTo(0.5, 1e-9));
      expect(c.multiplierFor(3600), closeTo(0.5, 1e-9));
    });

    test('多段各自插值，拐点处连续', () {
      final c = build(const [
        {'sec': 60.0, 'factor': 1.0},
        {'sec': 300.0, 'factor': 0.8},
        {'sec': 900.0, 'factor': 1.2},
      ]);
      expect(c.multiplierFor(180), closeTo(0.9, 1e-9)); // 第 1 段中点
      expect(c.multiplierFor(300), closeTo(0.8, 1e-9)); // 拐点
      expect(c.multiplierFor(600), closeTo(1.0, 1e-9)); // 第 2 段中点
      expect(c.multiplierFor(900), closeTo(1.2, 1e-9));
    });

    test('单点退化为常数；空列表与关闭 / 时长未知 → 1.0', () {
      final single = build(const [
        {'sec': 300.0, 'factor': 0.7},
      ]);
      expect(single.multiplierFor(1), closeTo(0.7, 1e-9));
      expect(single.multiplierFor(3600), closeTo(0.7, 1e-9));

      expect(build(const []).multiplierFor(300), 1.0);
      expect(
          build(const [
            {'sec': 60.0, 'factor': 0.5},
          ], enabled: false)
              .multiplierFor(300),
          1.0);
      expect(
          build(const [
            {'sec': 60.0, 'factor': 0.5},
          ]).multiplierFor(null),
          1.0);
      expect(
          build(const [
            {'sec': 60.0, 'factor': 0.5},
          ]).multiplierFor(0),
          1.0);
    });

    test('倍率越界钳回 [0.5, 1.5]；坏点静默丢弃', () {
      final c = build(const [
        {'sec': 60.0, 'factor': 2.0},
        {'sec': 120.0, 'factor': 0.2},
        {'sec': 180.0, 'factor': 1.0}, // 正常
        {'sec': 'bad', 'factor': 1.0}, // 时长非数字
        {'factor': 0.6}, // 缺 sec
        {'sec': 240.0}, // 缺 factor
      ]);
      // 排序后：60→1.5、120→0.5、180→1.0，共 3 点。
      expect(c.points.length, 3);
      expect(c.points.first.factor, WeightCurve.maxFactor);
      expect(c.multiplierFor(120), closeTo(0.5, 1e-9));
      expect(c.multiplierFor(180), closeTo(1.0, 1e-9));
    });

    test('乱序输入按 sec 升序；过近点（< minGapSec）被丢弃', () {
      final c = build(const [
        {'sec': 600.0, 'factor': 0.6},
        {'sec': 60.0, 'factor': 1.0},
        {'sec': 62.0, 'factor': 0.5}, // 与 60 只差 2 秒 → 丢弃
      ]);
      expect(c.points.map((p) => p.sec).toList(), [60.0, 600.0]);
      expect(c.multiplierFor(60), closeTo(1.0, 1e-9));
    });

    test('时长超出横轴范围被钳到 [minSec, maxSec]', () {
      final c = build(const [
        {'sec': -30.0, 'factor': 1.2},
        {'sec': 99999.0, 'factor': 0.8},
      ]);
      expect(c.points.first.sec, WeightCurve.minSec);
      expect(c.points.last.sec, WeightCurve.defaultMaxSec);
    });

    test('控制点数量上限 maxPoints', () {
      final raw = [
        for (var i = 0; i < 20; i++)
          {'sec': (i * 100 + 10).toDouble(), 'factor': 1.0},
      ];
      final c = build(raw);
      expect(c.points.length, WeightCurve.maxPoints);
    });
  });

  group('WeightCurve.normalizePoints 编辑期规范化', () {
    test('排序 + 钳制 + 去近点 + 截断', () {
      final out = WeightCurve.normalizePoints(const [
        WeightCurvePoint(sec: 900, factor: 2.0),
        WeightCurvePoint(sec: 60, factor: 0.1),
        WeightCurvePoint(sec: 63, factor: 1.0), // 与 60 过近
      ]);
      expect(out.map((p) => p.sec).toList(), [60.0, 900.0]);
      expect(out.first.factor, WeightCurve.minFactor);
      expect(out.last.factor, WeightCurve.maxFactor);
    });

    test('空列表原样返回（未设置 = 不削弱）', () {
      expect(WeightCurve.normalizePoints(const []), isEmpty);
    });
  });

  group('WeightCurve.presets 内置预设', () {
    test('三档预设：轻度 / 中等 / 强削长', () {
      expect(WeightCurve.presets.map((p) => p.name).toList(),
          ['轻度削长', '中等削长', '强削长']);
      final medium = WeightCurve.presets[1];
      expect(medium.points.map((p) => p.sec).toList(), [480.0, 600.0, 900.0]);
      expect(medium.points.map((p) => p.factor).toList(), [1.0, 0.75, 0.5]);

      final c = WeightCurve.fromSettings(
        true,
        [for (final p in medium.points) p.toJson()],
      );
      expect(c.multiplierFor(300), closeTo(1.0, 1e-9));
      expect(c.multiplierFor(480), closeTo(1.0, 1e-9));
      expect(c.multiplierFor(540), closeTo(0.875, 1e-9));
      expect(c.multiplierFor(600), closeTo(0.75, 1e-9));
      expect(c.multiplierFor(900), closeTo(0.5, 1e-9));
      expect(c.multiplierFor(1800), closeTo(0.5, 1e-9));
    });

    test('matchingPreset：逐点相等命中预设，手调后为 null', () {
      for (final preset in WeightCurve.presets) {
        expect(WeightCurve.matchingPreset(preset.points), preset);
      }
      expect(
        WeightCurve.matchingPreset(const [
          WeightCurvePoint(sec: 480, factor: 1.0),
          WeightCurvePoint(sec: 600, factor: 0.75),
        ]),
        isNull,
      );
      expect(WeightCurve.matchingPreset(const []), isNull);
    });
  });

  group('WeightCurvePoint', () {
    test('copyWith / toJson / 相等语义', () {
      const p = WeightCurvePoint(sec: 120, factor: 0.8);
      expect(p.copyWith(factor: 1.1).factor, 1.1);
      expect(p.copyWith(sec: 300).sec, 300);
      expect(p.toJson(), {'sec': 120.0, 'factor': 0.8});
      expect(p, const WeightCurvePoint(sec: 120, factor: 0.8));
      expect(p == const WeightCurvePoint(sec: 120, factor: 0.9), isFalse);
    });
  });
}
