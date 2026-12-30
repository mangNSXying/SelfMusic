import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/utils/play_progress.dart';

PlayProgressHistogram _hist(List<int> percents) {
  var h = PlayProgressHistogram.empty();
  for (final p in percents) {
    h = h.record(p);
  }
  return h;
}

void main() {
  group('PlayProgressHistogram', () {
    test('空直方图：无样本、无中位数、序列化为 null', () {
      final h = PlayProgressHistogram.empty();
      expect(h.total, 0);
      expect(h.isEmpty, isTrue);
      expect(h.medianPercent, isNull);
      expect(h.meanPercent, isNull);
      expect(h.toJsonOrNull(), isNull);
    });

    test('奇数样本取中间桶', () {
      final h = _hist([40, 100, 100]);
      expect(h.total, 3);
      expect(h.medianPercent, 100);
    });

    test('偶数样本取中间两桶均值', () {
      final h = _hist([40, 40, 100, 100]);
      expect(h.medianPercent, 70);
    });

    test('平均进度：按桶号加权平均，可超过 100%', () {
      expect(_hist([40, 60, 100]).meanPercent, closeTo(200 / 3, 1e-9));
      expect(_hist([20, 80]).meanPercent, 50);
      expect(_hist([100, 300]).meanPercent, 200);
    });

    test('record 保留 >100% 样本，只钳到安全上限', () {
      final h = PlayProgressHistogram.empty().record(-5).record(120);
      expect(h.total, 2);
      expect(h.toList()[0], 1);
      expect(h.toList()[120], 1);
      expect(h.toList().length, 121);

      final capped = h.record(2000);
      expect(capped.total, 3);
      expect(capped.toList()[1000], 1);
      expect(capped.toList().length, 1001);
    });

    test('fromJson 兼容旧 101 桶与更长的进度数组', () {
      final old = PlayProgressHistogram.fromJson(List<int>.filled(101, 0));
      expect(old.total, 0);
      expect(old.toList().length, 101);

      final high = List<int>.filled(151, 0)..[150] = 1;
      final parsed = PlayProgressHistogram.fromJson(high);
      expect(parsed.total, 1);
      expect(parsed.medianPercent, 150);
      expect(parsed.toList().length, 151);
    });

    test('mergeMax 兼容不同长度的进度数组', () {
      final a = PlayProgressHistogram.empty().record(150);
      final b = PlayProgressHistogram.empty().record(50);
      final merged = a.mergeMax(b);
      expect(merged.toList().length, 151);
      expect(merged.toList()[50], 1);
      expect(merged.toList()[150], 1);
    });

    test('JSON 字符串/数组解析，坏数据回落空直方图', () {
      expect(
          PlayProgressHistogram.fromJson(_hist([1, 2, 3]).toJsonOrNull()).total,
          3);
      expect(PlayProgressHistogram.fromJson([0, 1, 0]).total, 1);
      expect(PlayProgressHistogram.fromJson('not-json').total, 0);
      expect(PlayProgressHistogram.fromJson({'x': 1}).total, 0);
    });

    test('mergeMax 按桶取 max（不累加）', () {
      final a = _hist([40, 40, 100]);
      final b = _hist([40, 100]);
      final merged = a.mergeMax(b);
      expect(merged.total, 3);
      expect(merged.toList()[40], 2);
      expect(merged.toList()[100], 1);
    });
  });

  group('本轮进度百分比', () {
    const dur = Duration(minutes: 4); // 240s

    test('按 本轮实播秒数/duration 向下取整', () {
      expect(progressPercentOf(dur, 120), 50);
      expect(progressPercentOf(dur, 1), 0);
      expect(progressPercentOf(dur, 228), 95);
      expect(progressPercentOf(dur, 240), 100);
    });

    test('超过 100% 保留，只钳到安全上限；未知时长返回 null', () {
      expect(progressPercentOf(dur, 300), 125);
      expect(progressPercentOf(dur, 2400), 1000);
      expect(progressPercentOf(dur, 3000), 1000);
      expect(progressPercentOf(dur, -1), 0);
      expect(progressPercentOf(dur, 0), 0);
      expect(progressPercentOf(null, 1), isNull);
      expect(progressPercentOf(Duration.zero, 1), isNull);
    });
  });

  group('长期资格档', () {
    test('样本不足 3 条不设上限', () {
      expect(maxSupportedFactor(PlayProgressHistogram.empty()), isNull);
      expect(maxSupportedFactor(_hist([100, 100])), isNull);
    });

    test('长期中位映射最高权重', () {
      expect(maxSupportedFactor(_hist([49, 49, 49])), 1.0);
      expect(maxSupportedFactor(_hist([50, 50, 50])), 1.1);
      expect(maxSupportedFactor(_hist([55, 55, 55])), 1.1);
      expect(maxSupportedFactor(_hist([59, 59, 59])), 1.1);
      expect(maxSupportedFactor(_hist([60, 60, 60])), 1.2);
      expect(maxSupportedFactor(_hist([70, 70, 70])), 1.3);
      expect(maxSupportedFactor(_hist([80, 80, 80])), 1.4);
      expect(maxSupportedFactor(_hist([90, 90, 90])), 1.5);
      expect(maxSupportedFactor(_hist([100, 100, 100])), 1.5);
    });

    test('偶数样本中位 x.5 落在低档', () {
      expect(maxSupportedFactor(_hist([59, 59, 60, 60])), 1.1);
      expect(maxSupportedFactor(_hist([89, 89, 90, 90])), 1.4);
    });
  });

  group('中位升权闸门', () {
    test('门槛随目标档位递增，目标 <=1.0 不设闸门', () {
      expect(requiredMedianPercent(1.0), isNull);
      expect(requiredMedianPercent(1.05), 45);
      expect(requiredMedianPercent(1.1), 50);
      expect(requiredMedianPercent(1.2), 60);
      expect(requiredMedianPercent(1.5), 90);
    });

    test('目标 <=1.0 无样本也放行', () {
      expect(allowsUpgrade(PlayProgressHistogram.empty(), 1.0), isTrue);
      expect(allowsUpgrade(PlayProgressHistogram.empty(), 0.9), isTrue);
    });

    test('1.1 需 >=3 条样本且中位 >=50%', () {
      expect(allowsUpgrade(PlayProgressHistogram.empty(), 1.1), isFalse);
      expect(allowsUpgrade(_hist([100, 100]), 1.1), isFalse);
      expect(allowsUpgrade(_hist([49, 49, 100]), 1.1), isFalse);
      expect(allowsUpgrade(_hist([50, 50, 100]), 1.1), isTrue);
    });

    test('1.2 需中位 >=60%', () {
      expect(allowsUpgrade(_hist([59, 59, 100]), 1.2), isFalse);
      expect(allowsUpgrade(_hist([60, 60, 100]), 1.2), isTrue);
    });

    test('展示格式', () {
      expect(formatMedianProgress(null), '—');
      expect(formatMedianProgress(87), '87%');
      expect(formatMedianProgress(87.5), '87.5%');
      expect(formatProgressPercent(75), '75%');
      expect(formatProgressPercent(75.25), '75.3%');
      expect(formatProgressPercent(null), '—');
    });
  });
}
