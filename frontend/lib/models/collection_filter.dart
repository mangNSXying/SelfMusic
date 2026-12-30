import 'dart:convert';

import '../utils/play_stats.dart';
import 'collection_stats.dart';
import 'play_stat_metric.dart';
import 'song.dart';

/// 专辑 / 歌手页的筛选指标（按组内歌曲统计中位数过滤）。
///
/// 声明顺序与 [PlayStatMetric] 统一顺序一致；菜单/范围排序都走
/// [orderedFilterMetrics]（由统一清单派生），不依赖枚举本身顺序。
enum CollectionFilterMetric {
  duration,
  weight,
  startCount,
  playCount,
  playTime,
  skipRate,
  completeRate,
  netCompleteRate,
  avgProgress,
  progress,
  pointRate,
}

/// 统一播放指标顺序 → 筛选指标的映射。
extension PlayStatMetricFilter on PlayStatMetric {
  CollectionFilterMetric get filterMetric => switch (this) {
        PlayStatMetric.weight => CollectionFilterMetric.weight,
        PlayStatMetric.startCount => CollectionFilterMetric.startCount,
        PlayStatMetric.playCount => CollectionFilterMetric.playCount,
        PlayStatMetric.playTime => CollectionFilterMetric.playTime,
        PlayStatMetric.avgProgress => CollectionFilterMetric.avgProgress,
        PlayStatMetric.progress => CollectionFilterMetric.progress,
        PlayStatMetric.skipRate => CollectionFilterMetric.skipRate,
        PlayStatMetric.completeRate => CollectionFilterMetric.completeRate,
        PlayStatMetric.pointRate => CollectionFilterMetric.pointRate,
        PlayStatMetric.netCompleteRate =>
          CollectionFilterMetric.netCompleteRate,
        PlayStatMetric.duration => CollectionFilterMetric.duration,
      };
}

/// 所有筛选指标的固定展示/序列化顺序（直接派生自 [PlayStatMetric]）。
final List<CollectionFilterMetric> orderedFilterMetrics = [
  for (final m in PlayStatMetric.values) m.filterMetric,
];

/// 单个指标的中位统计区间（闭区间）。
class CollectionFilterRange {
  final CollectionFilterMetric metric;
  final num min;
  final num max;

  const CollectionFilterRange({
    required this.metric,
    required this.min,
    required this.max,
  });

  CollectionFilterSpec get spec => CollectionFilterSpec.of(metric);

  /// 是否覆盖该指标的全部档位（等价于没筛）。
  bool get isFullDomain => min <= spec.values.first && max >= spec.values.last;

  bool matches(CollectionStats? stats) {
    final v = spec.valueOf(stats);
    return v != null && v >= min - 1e-9 && v <= max + 1e-9;
  }

  bool matchesSong(
    Song song, {
    required double Function(Song) factorOf,
    required int Function(Song) playSecOf,
    double? Function(Song)? averageProgressOf,
    double? Function(Song)? progressOf,
    PlayCounters Function(Song)? countersOf,
  }) {
    final v = spec.songValueOf(song,
        factorOf: factorOf,
        playSecOf: playSecOf,
        averageProgressOf: averageProgressOf,
        progressOf: progressOf,
        countersOf: countersOf);
    return v != null && v >= min - 1e-9 && v <= max + 1e-9;
  }

  String get rangeLabel => spec.rangeLabel(min, max);

  Map<String, Object?> toJson() => {
        'm': metric.name,
        'min': min,
        'max': max,
      };

  @override
  bool operator ==(Object other) =>
      other is CollectionFilterRange &&
      other.metric == metric &&
      other.min == min &&
      other.max == max;

  @override
  int get hashCode => Object.hash(metric, min, max);
}

/// 多指标区间组合：所有条件同时满足（AND）。
///
/// 首个条件保留在 [metric]/[min]/[max]（旧单指标构造与读取兼容），其余在
/// [extra]；[ranges] 始终按指标固定顺序去重返回。
class CollectionFilter {
  final CollectionFilterMetric metric;
  final num min;
  final num max;
  final List<CollectionFilterRange> extra;

  const CollectionFilter({
    required this.metric,
    required this.min,
    required this.max,
    this.extra = const [],
  });

  factory CollectionFilter.fromRanges(Iterable<CollectionFilterRange> ranges) {
    final ordered = _ordered(ranges);
    assert(ordered.isNotEmpty);
    final first = ordered.first;
    return CollectionFilter(
      metric: first.metric,
      min: first.min,
      max: first.max,
      extra: List.unmodifiable(ordered.skip(1)),
    );
  }

  static List<CollectionFilterRange> _ordered(
      Iterable<CollectionFilterRange> ranges) {
    final map = <CollectionFilterMetric, CollectionFilterRange>{
      for (final r in ranges) r.metric: r,
    };
    return [
      for (final m in orderedFilterMetrics)
        if (map[m] != null) map[m]!,
    ];
  }

  /// 所有条件（主条件 + extra），按指标固定顺序去重。
  List<CollectionFilterRange> get ranges => _ordered([
        CollectionFilterRange(metric: metric, min: min, max: max),
        ...extra,
      ]);

  CollectionFilterRange? rangeFor(CollectionFilterMetric m) {
    for (final r in ranges) {
      if (r.metric == m) return r;
    }
    return null;
  }

  CollectionFilter withRange(CollectionFilterRange range) =>
      CollectionFilter.fromRanges([
        for (final r in ranges)
          if (r.metric != range.metric) r,
        range,
      ]);

  /// 删除一个条件；删空返回 null（调用方回到「无筛选」）。
  CollectionFilter? without(CollectionFilterMetric m) {
    final next = [
      for (final r in ranges)
        if (r.metric != m) r,
    ];
    return next.isEmpty ? null : CollectionFilter.fromRanges(next);
  }

  CollectionFilterRange get primary =>
      CollectionFilterRange(metric: metric, min: min, max: max);

  CollectionFilterSpec get spec => CollectionFilterSpec.of(metric);

  /// 该集合是否所有条件都满足；无统计值视为不命中。
  bool matches(CollectionStats? stats) {
    final v = CollectionFilterSpec.of(metric).valueOf(stats);
    if (v == null || v < min - 1e-9 || v > max + 1e-9) return false;
    for (final r in extra) {
      if (!r.matches(stats)) return false;
    }
    return true;
  }

  /// 单曲是否所有条件都满足（歌曲列表用）。
  bool matchesSong(
    Song song, {
    required double Function(Song) factorOf,
    required int Function(Song) playSecOf,
    double? Function(Song)? averageProgressOf,
    double? Function(Song)? progressOf,
    PlayCounters Function(Song)? countersOf,
  }) {
    final v = CollectionFilterSpec.of(metric).songValueOf(song,
        factorOf: factorOf,
        playSecOf: playSecOf,
        averageProgressOf: averageProgressOf,
        progressOf: progressOf,
        countersOf: countersOf);
    if (v == null || v < min - 1e-9 || v > max + 1e-9) return false;
    for (final r in extra) {
      if (!r.matchesSong(song,
          factorOf: factorOf,
          playSecOf: playSecOf,
          averageProgressOf: averageProgressOf,
          progressOf: progressOf,
          countersOf: countersOf)) {
        return false;
      }
    }
    return true;
  }

  /// 是否有任一条件依赖权重 / 累计播放秒数（决定排序键预取）。
  bool get usesWeight =>
      metric == CollectionFilterMetric.weight ||
      extra.any((r) => r.metric == CollectionFilterMetric.weight);

  bool get usesPlaySec =>
      metric == CollectionFilterMetric.playTime ||
      metric == CollectionFilterMetric.playCount ||
      extra.any((r) =>
          r.metric == CollectionFilterMetric.playTime ||
          r.metric == CollectionFilterMetric.playCount);

  /// 是否有任一条件依赖长期平均/中位进度（决定进度键预取）。
  bool get usesProgress =>
      metric == CollectionFilterMetric.avgProgress ||
      metric == CollectionFilterMetric.progress ||
      extra.any((r) =>
          r.metric == CollectionFilterMetric.avgProgress ||
          r.metric == CollectionFilterMetric.progress);

  /// 是否有任一条件依赖播放统计计数/比率（决定计数键预取）。
  bool get usesCounters =>
      _isCounterMetric(metric) || extra.any((r) => _isCounterMetric(r.metric));

  static bool _isCounterMetric(CollectionFilterMetric m) =>
      m == CollectionFilterMetric.startCount ||
      m == CollectionFilterMetric.skipRate ||
      m == CollectionFilterMetric.completeRate ||
      m == CollectionFilterMetric.pointRate ||
      m == CollectionFilterMetric.netCompleteRate;

  /// 首个区间文案（兼容旧调用）。
  String get rangeLabel => primary.rangeLabel;

  /// 菜单/提示里的全部条件文案（如「权重 1.0–1.2；播放次数 2.0–10.0 次」）。
  String get summaryLabel =>
      ranges.map((r) => '${r.spec.label} ${r.rangeLabel}').join('；');

  String toJsonString() => jsonEncode({
        'ranges': [for (final r in ranges) r.toJson()],
      });

  /// 解析持久化值；兼容旧单指标格式 `{m,min,max}`。空/损坏/反向区间丢弃。
  static CollectionFilter? fromJsonString(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final data = jsonDecode(raw);
      if (data is! Map) return null;
      final rawRanges = data['ranges'];
      final list = <CollectionFilterRange>[];
      if (rawRanges is List) {
        for (final item in rawRanges) {
          final r = _rangeFromJson(item);
          if (r != null) list.add(r);
        }
      } else {
        final r = _rangeFromJson(data);
        if (r != null) list.add(r);
      }
      if (list.isEmpty) return null;
      return CollectionFilter.fromRanges(list);
    } catch (_) {
      return null;
    }
  }

  static CollectionFilterRange? _rangeFromJson(Object? raw) {
    if (raw is! Map) return null;
    final rawMetric = raw['m'];
    if (rawMetric is! String) return null;
    final metric = CollectionFilterMetric.values.asNameMap()[rawMetric];
    final min = raw['min'];
    final max = raw['max'];
    if (metric == null || min is! num || max is! num) return null;
    if (!min.isFinite || !max.isFinite || min > max) return null;
    return CollectionFilterRange(metric: metric, min: min, max: max);
  }

  @override
  bool operator ==(Object other) {
    if (other is! CollectionFilter) return false;
    final a = ranges;
    final b = other.ranges;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(ranges);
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

  /// 长期平均进度：0–100%（平均百分比）。
  static final CollectionFilterSpec avgProgress = CollectionFilterSpec._(
    metric: CollectionFilterMetric.avgProgress,
    label: '平均进度',
    title: '平均进度范围',
    unit: '%',
    decimals: 0,
    values: [for (var p = 0; p <= 100; p++) p],
    valueOf: (s) => s?.avgProgress,
    format: (v) => '${v.round()}',
  );

  /// 长期中位进度：0–100%（中位百分比）。
  static final CollectionFilterSpec progress = CollectionFilterSpec._(
    metric: CollectionFilterMetric.progress,
    label: '中位进度',
    title: '中位进度范围',
    unit: '%',
    decimals: 0,
    values: [for (var p = 0; p <= 100; p++) p],
    valueOf: (s) => s?.progress,
    format: (v) => '${v.round()}',
  );

  /// 开播次数：0–1000 次（整数计数）。
  static final CollectionFilterSpec startCount = CollectionFilterSpec._(
    metric: CollectionFilterMetric.startCount,
    label: '开播次数',
    title: '中位开播次数范围',
    unit: '次',
    decimals: 0,
    values: [for (var i = 0; i <= 1000; i++) i],
    valueOf: (s) => s?.startCount,
    format: (v) => '${v.round()}',
  );

  /// 跳过率：0–100%。
  static final CollectionFilterSpec skipRate = CollectionFilterSpec._(
    metric: CollectionFilterMetric.skipRate,
    label: '跳过率',
    title: '中位跳过率范围',
    unit: '%',
    decimals: 0,
    values: [for (var p = 0; p <= 100; p++) p],
    valueOf: (s) => s?.skipRate,
    format: (v) => '${v.round()}',
  );

  /// 完播率：0–100%。
  static final CollectionFilterSpec completeRate = CollectionFilterSpec._(
    metric: CollectionFilterMetric.completeRate,
    label: '完播率',
    title: '中位完播率范围',
    unit: '%',
    decimals: 0,
    values: [for (var p = 0; p <= 100; p++) p],
    valueOf: (s) => s?.completeRate,
    format: (v) => '${v.round()}',
  );

  /// 点播率：0–100%。
  static final CollectionFilterSpec pointRate = CollectionFilterSpec._(
    metric: CollectionFilterMetric.pointRate,
    label: '点播率',
    title: '中位点播率范围',
    unit: '%',
    decimals: 0,
    values: [for (var p = 0; p <= 100; p++) p],
    valueOf: (s) => s?.pointRate,
    format: (v) => '${v.round()}',
  );

  /// 净完播率：-100%~100%。
  static final CollectionFilterSpec netCompleteRate = CollectionFilterSpec._(
    metric: CollectionFilterMetric.netCompleteRate,
    label: '净完播率',
    title: '中位净完播率范围',
    unit: '%',
    decimals: 0,
    values: [for (var p = -100; p <= 100; p++) p],
    valueOf: (s) => s?.netCompleteRate,
    format: (v) => '${v.round()}',
  );

  static CollectionFilterSpec of(CollectionFilterMetric metric) =>
      switch (metric) {
        CollectionFilterMetric.weight => weight,
        CollectionFilterMetric.playTime => playTime,
        CollectionFilterMetric.playCount => playCount,
        CollectionFilterMetric.duration => duration,
        CollectionFilterMetric.avgProgress => avgProgress,
        CollectionFilterMetric.progress => progress,
        CollectionFilterMetric.startCount => startCount,
        CollectionFilterMetric.skipRate => skipRate,
        CollectionFilterMetric.completeRate => completeRate,
        CollectionFilterMetric.pointRate => pointRate,
        CollectionFilterMetric.netCompleteRate => netCompleteRate,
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

  /// 单位后缀：百分比紧跟数字（`50%`），其余单位前留空格（`10 分钟`）。
  String get _unitSuffix => unit.isEmpty ? '' : (unit == '%' ? '%' : ' $unit');

  String rangeLabel(num min, num max) =>
      '${format(min)}–${format(max)}$_unitSuffix';

  /// 档位/输入框显示文本（含单位）：与睡眠定时滚轮的「0 小时 / 5 分」同形。
  String display(num value) => '${format(value)}$_unitSuffix';

  /// 单曲口径：权重取单曲 factor、播放统计按单曲 play_sec 派生、时长取歌曲自身、
  /// 平均/中位进度取单曲对应的长期计算值。缺失值返回 null（不命中）。
  num? songValueOf(
    Song song, {
    required double Function(Song) factorOf,
    required int Function(Song) playSecOf,
    double? Function(Song)? averageProgressOf,
    double? Function(Song)? progressOf,
    PlayCounters Function(Song)? countersOf,
  }) {
    return switch (metric) {
      CollectionFilterMetric.weight => factorOf(song),
      CollectionFilterMetric.playTime => (playSecOf(song) / 60).round(),
      CollectionFilterMetric.playCount =>
        playCountOf(playSecOf(song), song.duration),
      CollectionFilterMetric.duration =>
        song.duration == null ? null : (song.duration! / 60).round(),
      CollectionFilterMetric.avgProgress => averageProgressOf?.call(song),
      CollectionFilterMetric.progress => progressOf?.call(song),
      CollectionFilterMetric.startCount => countersOf?.call(song).startCount,
      CollectionFilterMetric.skipRate => countersOf?.call(song).skipRate,
      CollectionFilterMetric.completeRate =>
        countersOf?.call(song).completeRate,
      CollectionFilterMetric.pointRate => countersOf?.call(song).pointRate,
      CollectionFilterMetric.netCompleteRate =>
        countersOf?.call(song).netCompleteRate,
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
