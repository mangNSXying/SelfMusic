import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/models/collection_filter.dart';
import 'package:selfmusic/models/collection_stats.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/utils/play_stats.dart';

Song _song({int? duration}) => Song(
      id: 1,
      sourceKey: 'local:x',
      title: 't',
      source: 'local',
      sourceRef: 'r',
      fileSize: 0,
      duration: duration,
    );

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
    expect(playTime.matches(const CollectionStats(playSec: 120 * 60 + 20)),
        isTrue);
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
    expect(spec.display(1.15), '1.15'); // 权重无单位
    expect(
      CollectionFilterSpec.of(CollectionFilterMetric.playTime).display(10),
      '10 分钟',
    );
    expect(
      CollectionFilterSpec.of(CollectionFilterMetric.playCount).display(2),
      '2.0 次',
    );

    for (final metric in CollectionFilterMetric.values) {
      final s = CollectionFilterSpec.of(metric);
      expect(s.values, isNotEmpty);
      expect(s.format(s.values.first), isNotEmpty);
      expect(s.rangeLabel(s.values.first, s.values.last), isNotEmpty);
    }
  });

  test('单曲口径：权重/播放统计/时长按歌曲实际值过滤', () {
    final song = _song(duration: 240); // 4 分钟
    double factor(Song s) => 1.1;
    int playSec(Song s) => 600; // 10 分钟

    const weight = CollectionFilter(
      metric: CollectionFilterMetric.weight,
      min: 1.0,
      max: 1.2,
    );
    expect(weight.usesWeight, isTrue);
    expect(weight.usesPlaySec, isFalse);
    expect(
        weight.matchesSong(song, factorOf: factor, playSecOf: playSec), isTrue);

    const playTime = CollectionFilter(
      metric: CollectionFilterMetric.playTime,
      min: 10,
      max: 10,
    );
    expect(playTime.usesWeight, isFalse);
    expect(playTime.usesPlaySec, isTrue);
    expect(playTime.matchesSong(song, factorOf: factor, playSecOf: playSec),
        isTrue);

    // 播放次数 = 600s ÷ 240s = 2.5 次（与展示同口径）。
    const playCount = CollectionFilter(
      metric: CollectionFilterMetric.playCount,
      min: 2.5,
      max: 2.5,
    );
    expect(playCount.usesPlaySec, isTrue);
    expect(playCount.matchesSong(song, factorOf: factor, playSecOf: playSec),
        isTrue);

    const duration = CollectionFilter(
      metric: CollectionFilterMetric.duration,
      min: 4,
      max: 4,
    );
    expect(duration.matchesSong(song, factorOf: factor, playSecOf: playSec),
        isTrue);
    // 时长未知：时长筛选不命中；其余指标不受影响。
    final noDuration = _song();
    expect(
        duration.matchesSong(noDuration, factorOf: factor, playSecOf: playSec),
        isFalse);
    expect(weight.matchesSong(noDuration, factorOf: factor, playSecOf: playSec),
        isTrue);
    expect(
        playTime.matchesSong(noDuration, factorOf: factor, playSecOf: playSec),
        isTrue);
    expect(
        playCount.matchesSong(noDuration, factorOf: factor, playSecOf: playSec),
        isFalse); // duration 未知 → playCountOf 为 0，不命中 2.5
  });

  test('中位进度：规范档位、集合/单曲口径与单位文案', () {
    final spec = CollectionFilterSpec.of(CollectionFilterMetric.progress);
    expect(spec.label, '中位进度');
    expect(spec.values.first, 0);
    expect(spec.values.last, 100);
    expect(spec.display(50), '50%');
    expect(spec.rangeLabel(30, 80), '30–80%');

    const f = CollectionFilter(
      metric: CollectionFilterMetric.progress,
      min: 50,
      max: 90,
    );
    expect(f.usesProgress, isTrue);
    expect(f.matches(const CollectionStats(progress: 60)), isTrue);
    expect(f.matches(const CollectionStats(progress: 40)), isFalse);
    expect(f.matches(const CollectionStats()), isFalse);

    final song = _song(duration: 200);
    expect(
      f.matchesSong(song,
          factorOf: (_) => 1.0, playSecOf: (_) => 0, progressOf: (_) => 70),
      isTrue,
    );
    expect(
      f.matchesSong(song,
          factorOf: (_) => 1.0, playSecOf: (_) => 0, progressOf: (_) => 30),
      isFalse,
    );
    expect(
      f.matchesSong(song,
          factorOf: (_) => 1.0, playSecOf: (_) => 0, progressOf: (_) => null),
      isFalse,
    );
  });

  test('平均进度：规范档位、集合/单曲口径与单位文案', () {
    final spec = CollectionFilterSpec.of(CollectionFilterMetric.avgProgress);
    expect(spec.label, '平均进度');
    expect(spec.title, '平均进度范围');
    expect(spec.values.first, 0);
    expect(spec.values.last, 100);
    expect(spec.display(50), '50%');
    expect(spec.rangeLabel(30, 80), '30–80%');

    const f = CollectionFilter(
      metric: CollectionFilterMetric.avgProgress,
      min: 50,
      max: 90,
    );
    expect(f.usesProgress, isTrue);
    expect(f.matches(const CollectionStats(avgProgress: 60, progress: 10)),
        isTrue);
    expect(f.matches(const CollectionStats(avgProgress: 40, progress: 80)),
        isFalse);
    expect(f.matches(const CollectionStats()), isFalse);

    final song = _song(duration: 200);
    expect(
      f.matchesSong(song,
          factorOf: (_) => 1.0,
          playSecOf: (_) => 0,
          averageProgressOf: (_) => 70),
      isTrue,
    );
    expect(
      f.matchesSong(song,
          factorOf: (_) => 1.0,
          playSecOf: (_) => 0,
          averageProgressOf: (_) => 30),
      isFalse,
    );
    expect(
      f.matchesSong(song,
          factorOf: (_) => 1.0,
          playSecOf: (_) => 0,
          averageProgressOf: (_) => null),
      isFalse,
    );
  });

  test('开播次数与四项比率：档位、集合/单曲口径', () {
    final song = _song(duration: 200);
    PlayCounters counters(Song s) => const PlayCounters(
        startCount: 4, skipCount: 1, completeCount: 2, manualCompleteCount: 1);
    double factor(Song s) => 1.0;
    int sec(Song s) => 0;

    final startSpec =
        CollectionFilterSpec.of(CollectionFilterMetric.startCount);
    expect(startSpec.label, '开播次数');
    expect(startSpec.display(3), '3 次');
    final skipSpec = CollectionFilterSpec.of(CollectionFilterMetric.skipRate);
    expect(skipSpec.label, '跳过率');
    expect(skipSpec.display(25), '25%');
    final netSpec =
        CollectionFilterSpec.of(CollectionFilterMetric.netCompleteRate);
    expect(netSpec.values.first, -100);
    expect(netSpec.values.last, 100);

    const start = CollectionFilter(
      metric: CollectionFilterMetric.startCount,
      min: 4,
      max: 4,
    );
    expect(start.usesCounters, isTrue);
    expect(
        const CollectionFilter(
          metric: CollectionFilterMetric.skipRate,
          min: 20,
          max: 30,
        ).matches(const CollectionStats(skipRate: 25)),
        isTrue);
    expect(
        start.matchesSong(song,
            factorOf: factor, playSecOf: sec, countersOf: counters),
        isTrue);
    expect(
        const CollectionFilter(
          metric: CollectionFilterMetric.pointRate,
          min: 25,
          max: 25,
        ).matchesSong(song,
            factorOf: factor, playSecOf: sec, countersOf: counters),
        isTrue);
    expect(
        const CollectionFilter(
          metric: CollectionFilterMetric.netCompleteRate,
          min: 30,
          max: 30,
        ).matchesSong(song,
            factorOf: factor, playSecOf: sec, countersOf: counters),
        isFalse);
    // 无开播：比率为 null，不命中。
    expect(
        const CollectionFilter(
          metric: CollectionFilterMetric.completeRate,
          min: 0,
          max: 100,
        ).matchesSong(song,
            factorOf: factor,
            playSecOf: sec,
            countersOf: (_) => PlayCounters.empty),
        isFalse);
  });

  test('多指标：AND 组合、增删、摘要与 JSON 往返', () {
    const wRange = CollectionFilterRange(
      metric: CollectionFilterMetric.weight,
      min: 1.0,
      max: 1.2,
    );
    const cRange = CollectionFilterRange(
      metric: CollectionFilterMetric.playCount,
      min: 2.0,
      max: 10.0,
    );
    final f = CollectionFilter.fromRanges([wRange, cRange]);
    expect(f.ranges.length, 2);
    expect(f.usesWeight, isTrue);
    expect(f.usesPlaySec, isTrue);
    expect(f.rangeFor(CollectionFilterMetric.weight), wRange);
    expect(f.rangeFor(CollectionFilterMetric.duration), isNull);
    expect(f.summaryLabel, '权重 1.0–1.2；播放次数 2.0–10.0 次');

    // 集合口径：任一条件不满足即不命中。
    expect(f.matches(const CollectionStats(weight: 1.1, playCount: 5)), isTrue);
    expect(
        f.matches(const CollectionStats(weight: 1.3, playCount: 5)), isFalse);
    expect(
        f.matches(const CollectionStats(weight: 1.1, playCount: 11)), isFalse);

    // 单曲口径同样 AND（1200s / 240s = 5 次）。
    final song = _song(duration: 240);
    double factor(Song s) => 1.1;
    int sec(Song s) => 1200;
    expect(f.matchesSong(song, factorOf: factor, playSecOf: sec), isTrue);
    expect(
      CollectionFilter.fromRanges([wRange])
          .matchesSong(song, factorOf: (_) => 1.3, playSecOf: sec),
      isFalse,
    );

    // 替换同一指标不新增条件；删除后主条件自动切换，删空返回 null。
    final f2 = f.withRange(const CollectionFilterRange(
      metric: CollectionFilterMetric.playCount,
      min: 5,
      max: 20,
    ));
    expect(f2.ranges.length, 2);
    expect(f2.rangeFor(CollectionFilterMetric.playCount)?.min, 5);
    expect(f.without(CollectionFilterMetric.playCount)?.ranges.length, 1);
    expect(
      f
          .without(CollectionFilterMetric.weight)
          ?.rangeFor(CollectionFilterMetric.playCount),
      cRange,
    );
    expect(
      f.without(CollectionFilterMetric.weight)?.usesWeight,
      isFalse,
    );
    expect(
      CollectionFilter.fromRanges([wRange])
          .without(CollectionFilterMetric.weight),
      isNull,
    );

    // 新格式往返；旧单指标 JSON 仍可读；条件顺序不影响相等。
    expect(CollectionFilter.fromJsonString(f.toJsonString()), f);
    expect(
      CollectionFilter.fromJsonString('{"m":"weight","min":1.0,"max":1.2}'),
      CollectionFilter.fromRanges([wRange]),
    );
    expect(CollectionFilter.fromRanges([cRange, wRange]), f);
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
