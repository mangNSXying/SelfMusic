import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/models/collection_filter.dart';
import 'package:selfmusic/models/collection_stats.dart';

void main() {
  test('权重筛选：闭区间、空统计不命中', () {
    const f = CollectionFilter(
      metric: CollectionFilterMetric.weight,
      min: 1.0,
      max: 1.2,
    );
    expect(f.matches(const CollectionStats(weight: 1.0)), isTrue);
    expect(f.matches(const CollectionStats(weight: 1.2)), isTrue);
    expect(f.matches(const CollectionStats(weight: 0.99)), isFalse);
    expect(f.matches(const CollectionStats(weight: 1.21)), isFalse);
    expect(f.matches(null), isFalse);
    expect(f.rangeLabel, '1.0–1.2');
  });

  test('播放时长/时长按整分钟比较，播放次数按实际值', () {
    const playTime = CollectionFilter(
      metric: CollectionFilterMetric.playTime,
      min: 30,
      max: 120,
    );
    expect(playTime.matches(const CollectionStats(playSec: 30 * 60)), isTrue);
    expect(playTime.matches(const CollectionStats(playSec: 120 * 60)), isTrue);
    // 120 分 20 秒四舍五入仍是 120 分钟。
    expect(
        playTime.matches(const CollectionStats(playSec: 120 * 60 + 20)), isTrue);
    expect(playTime.matches(const CollectionStats(playSec: 121 * 60)), isFalse);
    expect(playTime.matches(const CollectionStats()), isFalse);

    const playCount = CollectionFilter(
      metric: CollectionFilterMetric.playCount,
      min: 2.0,
      max: 10.0,
    );
    expect(playCount.matches(const CollectionStats(playCount: 2.0)), isTrue);
    expect(playCount.matches(const CollectionStats(playCount: 10.0)), isTrue);
    expect(playCount.matches(const CollectionStats(playCount: 10.1)), isFalse);
    expect(playCount.matches(const CollectionStats(playCount: 1.9)), isFalse);

    const duration = CollectionFilter(
      metric: CollectionFilterMetric.duration,
      min: 3,
      max: 5,
    );
    expect(duration.matches(const CollectionStats(duration: 3 * 60)), isTrue);
    expect(duration.matches(const CollectionStats(duration: 5 * 60)), isTrue);
    expect(duration.matches(const CollectionStats(duration: 6 * 60)), isFalse);
    expect(duration.matches(const CollectionStats()), isFalse);
  });

  test('档位：权重含半档值，输入吸附最近档位', () {
    final spec = CollectionFilterSpec.of(CollectionFilterMetric.weight);
    expect(spec.values.first, 0.1);
    expect(spec.values.last, 1.5);
    expect(spec.nearestIndex(1.15), spec.values.indexOf(1.15));
    expect(spec.nearestIndex(1.13), spec.values.indexOf(1.15));
    expect(spec.format(1.15), '1.15');
    expect(spec.format(1.1), '1.1');
    expect(spec.rangeLabel(1.0, 1.2), '1.0–1.2');

    for (final metric in CollectionFilterMetric.values) {
      final s = CollectionFilterSpec.of(metric);
      expect(s.values, isNotEmpty);
      expect(s.format(s.values.first), isNotEmpty);
      expect(s.rangeLabel(s.values.first, s.values.last), isNotEmpty);
    }
  });

  test('JSON 往返与非法值回退', () {
    const f = CollectionFilter(
      metric: CollectionFilterMetric.playCount,
      min: 2.5,
      max: 10.0,
    );
    expect(CollectionFilter.fromJsonString(f.toJsonString()), f);
    expect(CollectionFilter.fromJsonString(null), isNull);
    expect(CollectionFilter.fromJsonString(''), isNull);
    expect(CollectionFilter.fromJsonString('bad'), isNull);
    expect(
      CollectionFilter.fromJsonString('{"m":"bad","min":1,"max":2}'),
      isNull,
    );
    expect(
      CollectionFilter.fromJsonString('{"m":"weight","min":2,"max":1}'),
      isNull,
    );
    expect(
      CollectionFilter.fromJsonString('{"m":"weight","min":"1","max":2}'),
      isNull,
    );
  });

  test('相等性用于列表缓存键', () {
    const a = CollectionFilter(
      metric: CollectionFilterMetric.weight,
      min: 1.0,
      max: 1.2,
    );
    const b = CollectionFilter(
      metric: CollectionFilterMetric.weight,
      min: 1.0,
      max: 1.2,
    );
    const c = CollectionFilter(
      metric: CollectionFilterMetric.weight,
      min: 1.0,
      max: 1.3,
    );
    expect(a, b);
    expect(a.hashCode, b.hashCode);
    expect(a, isNot(c));
  });
}
