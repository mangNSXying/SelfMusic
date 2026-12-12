import 'dart:convert';

import '../utils/play_stats.dart';
import 'collection_stats.dart';
import 'song.dart';

/// 专辑 / 歌手页的筛选指标（按组内歌曲统计中位数过滤）。
enum CollectionFilterMetric { weight, playTime, playCount, duration }

/// 中位统计的数值范围筛选（闭区间）。
class CollectionFilter {
  final CollectionFilterMetric metric;
  final num min;
  final num max;

  const CollectionFilter({
    required this.metric,
    required this.min,
    required this.max,
  });

  CollectionFilterSpec get spec => CollectionFilterSpec.of(metric);

  /// 该集合（专辑/歌手）是否命中筛选；无统计值视为不命中。
  bool matches(CollectionStats? stats) {
    final v = spec.valueOf(stats);
    if (v == null) return false;
    return v >= min - 1e-9 && v <= max + 1e-9;
  }

  /// 单曲是否命中筛选（歌曲列表用：单曲权重/播放统计/时长，非中位数）。
  bool matchesSong(
    Song song, {
    required double Function(Song) factorOf,
    required int Function(Song) playSecOf,
  }) {
    final v = spec.songValueOf(song,
        factorOf: factorOf, playSecOf: playSecOf);
    if (v == null) return false;
    return v >= min - 1e-9 && v <= max + 1e-9;
  }

  /// 筛选是否依赖权重 / 累计播放秒数（决定排序键预取范围）。
  bool get usesWeight => metric == CollectionFilterMetric.weight;
  bool get usesPlaySec =>
      metric == CollectionFilterMetric.playTime ||
      metric == CollectionFilterMetric.playCount;

  /// 菜单/提示里的范围文案（如「1.0–1.2」「30–120 分钟」）。
  String get rangeLabel => spec.rangeLabel(min, max);

  String toJsonString() => jsonEncode({
        'm': metric.name,
        'min': min,
        'max': max,
      });

  /// 解析持久化值；空串/损坏/未知指标/反向区间一律回到「无筛选」。
  static CollectionFilter? fromJsonString(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final data = jsonDecode(raw);
      if (data is! Map) return null;
      final rawMetric = data['m'];
      if (rawMetric is! String) return null;
      final metric = CollectionFilterMetric.values.asNameMap()[rawMetric];
      final min = data['min'];
      final max = data['max'];
      if (metric == null || min is! num || max is! num) return null;
      if (!min.isFinite || !max.isFinite || min > max) return null;
      return CollectionFilter(metric: metric, min: min, max: max);
    } catch (_) {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is CollectionFilter &&
      other.metric == metric &&
      other.min == min &&
      other.max == max;

  @override
  int get hashCode => Object.hash(metric, min, max);
}

/// 指标口径：滚轮档位、输入精度、取值与文案。全部为纯数据，供 UI 与测试共用。
class CollectionFilterSpec {
  final CollectionFilterMetric metric;
  final String label;
  final String title;
  final String unit;
  final int decimals;
  final List<num> values;
  final num? Function(CollectionStats? stats) valueOf;
  final String Function(num value) format;

  const CollectionFilterSpec._({
    required this.metric,
    required this.label,
    required this.title,
    required this.unit,
    required this.decimals,
    required this.values,
    required this.valueOf,
    required this.format,
  });

  /// 权重：0.1–1.5，步进 0.05（中位数可能是 1.15 这类半档值）。
  static final CollectionFilterSpec weight = CollectionFilterSpec._(
    metric: CollectionFilterMetric.weight,
    label: '权重',
    title: '中位权重范围',
    unit: '',
    decimals: 2,
    values: [for (var i = 2; i <= 30; i++) i / 20],
    valueOf: (s) => s?.weight,
    format: _formatWeight,
  );

  /// 播放时长：0–600 分钟（每秒累计的组内中位数）。
  static final CollectionFilterSpec playTime = CollectionFilterSpec._(
    metric: CollectionFilterMetric.playTime,
    label: '播放时长',
    title: '中位播放时长范围',
    unit: '分钟',
    decimals: 0,
    values: [for (var m = 0; m <= 600; m++) m],
    valueOf: (s) {
      final sec = s?.playSec;
      return sec == null ? null : (sec / 60).round();
    },
    format: (v) => '${v.round()}',
  );

  /// 播放次数：0–100，步进 0.1（与展示同口径，保留 1 位小数）。
  static final CollectionFilterSpec playCount = CollectionFilterSpec._(
    metric: CollectionFilterMetric.playCount,
    label: '播放次数',
    title: '中位播放次数范围',
    unit: '次',
    decimals: 1,
    values: [for (var i = 0; i <= 1000; i++) i / 10],
    valueOf: (s) => s?.playCount,
    format: (v) => v.toStringAsFixed(1),
  );

  /// 歌曲时长中位数：0–180 分钟。
  static final CollectionFilterSpec duration = CollectionFilterSpec._(
    metric: CollectionFilterMetric.duration,
    label: '时长',
    title: '中位时长范围',
    unit: '分钟',
    decimals: 0,
    values: [for (var m = 0; m <= 180; m++) m],
    valueOf: (s) {
      final d = s?.duration;
      return d == null ? null : (d / 60).round();
    },
    format: (v) => '${v.round()}',
  );

  static CollectionFilterSpec of(CollectionFilterMetric metric) =>
      switch (metric) {
        CollectionFilterMetric.weight => weight,
        CollectionFilterMetric.playTime => playTime,
        CollectionFilterMetric.playCount => playCount,
        CollectionFilterMetric.duration => duration,
      };

  /// 输入值吸附到最近的滚轮档位。
  int nearestIndex(num value) {
    var best = 0;
    var bestDiff = (values[0] - value).abs();
    for (var i = 1; i < values.length; i++) {
      final diff = (values[i] - value).abs();
      if (diff < bestDiff) {
        best = i;
        bestDiff = diff;
      }
    }
    return best;
  }

  String rangeLabel(num min, num max) =>
      '${format(min)}–${format(max)}${unit.isEmpty ? '' : ' $unit'}';

  /// 档位/输入框显示文本（含单位）：与睡眠定时滚轮的「0 小时 / 5 分」同形。
  String display(num value) =>
      unit.isEmpty ? format(value) : '${format(value)} $unit';

  /// 单曲口径：权重取单曲 factor、播放统计按单曲 play_sec 派生、时长取歌曲自身。
  /// 缺失 [Song.duration] 的时长筛选返回 null（不命中）。
  num? songValueOf(
    Song song, {
    required double Function(Song) factorOf,
    required int Function(Song) playSecOf,
  }) {
    return switch (metric) {
      CollectionFilterMetric.weight => factorOf(song),
      CollectionFilterMetric.playTime => (playSecOf(song) / 60).round(),
      CollectionFilterMetric.playCount =>
        playCountOf(playSecOf(song), song.duration),
      CollectionFilterMetric.duration =>
        song.duration == null ? null : (song.duration! / 60).round(),
    };
  }

  /// 权重按 1 位小数展示；半档值（如 1.05/1.15）保留 2 位。
  static String _formatWeight(num value) {
    final v = value.toDouble();
    final tenths = (v * 10).round() / 10;
    if ((v - tenths).abs() < 1e-9) return tenths.toStringAsFixed(1);
    return v.toStringAsFixed(2);
  }
}
