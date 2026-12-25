part of 'traffic_detail_screen.dart';

enum _PlotKind {
  line('折线图'),
  donut('环形图'),
  bars('条形图'),
  columns('柱状图'),
  heat('热力图');

  const _PlotKind(this.label);
  final String label;
}

enum _Measure {
  bytes('流量大小'),
  ops('传输次数'),
  failed('失败次数');

  const _Measure(this.label);
  final String label;
  int value(TrafficGroup group) => this == bytes ? group.bytes : group.ops;
  String format(int n) =>
      this == bytes ? formatBytes(n, minUnit: ByteUnit.b) : '$n 次';
}

enum _Period {
  today('今日'),
  d7('近7日'),
  d30('近30日'),
  month('本月'),
  all('累计'),
  custom('自定义');

  const _Period(this.label);
  final String label;
}

class _AnalysisConfig {
  _Period period = _Period.d30;
  DateTimeRange? custom;
  TrafficDimension x = TrafficDimension.day;
  TrafficDimension? split, facet;
  _Measure metric = _Measure.bytes;
  _PlotKind? plot;
  bool percent = false;
  final filters = <TrafficDimension, String>{};

  List<TrafficDimension> get axes =>
      [x, if (split != null) split!, if (facet != null) facet!];
  List<_PlotKind> get choices => [
        if (x == TrafficDimension.day) _PlotKind.line,
        if (split == null && x != TrafficDimension.day) _PlotKind.donut,
        _PlotKind.columns,
        _PlotKind.bars,
        if (split != null) _PlotKind.heat,
      ];

  _PlotKind recommend(int count) {
    if (plot != null && choices.contains(plot)) return plot!;
    if (x == TrafficDimension.day) {
      return split == null || (split == TrafficDimension.network && !percent)
          ? _PlotKind.line
          : _PlotKind.columns;
    }
    if (count > 8 ||
        [
          TrafficDimension.song,
          TrafficDimension.triggerSong,
          TrafficDimension.librarySource,
          TrafficDimension.peer
        ].contains(x)) {
      return _PlotKind.bars;
    }
    if (split == null) return _PlotKind.donut;
    if (!percent &&
        x == TrafficDimension.purpose &&
        split == TrafficDimension.resource) {
      return _PlotKind.heat;
    }
    return _PlotKind.columns;
  }

  TrafficQuery query({TrafficDimension? optionsFor, String? direction}) {
    final now = DateTime.now();
    final start = switch (period) {
      _Period.today => now,
      _Period.d7 => DateTime(now.year, now.month, now.day - 6),
      _Period.d30 => DateTime(now.year, now.month, now.day - 29),
      _Period.month => DateTime(now.year, now.month),
      _Period.custom => custom!.start,
      _Period.all => null,
    };
    return TrafficQuery(
        fromDay: start == null ? null : TrafficStats.dayOf(start),
        throughDay:
            TrafficStats.dayOf(period == _Period.custom ? custom!.end : now),
        groupBy: optionsFor == null ? axes : [optionsFor],
        filters: {
          for (final e in filters.entries)
            if (e.key != optionsFor) e.key: {e.value},
          if (metric == _Measure.failed) TrafficDimension.status: {'failed'},
          if (direction != null) TrafficDimension.direction: {direction},
        });
  }

  String encode() => jsonEncode({
        'period': period.name,
        'start': custom?.start.toIso8601String(),
        'end': custom?.end.toIso8601String(),
        'x': x.name,
        'split': split?.name,
        'facet': facet?.name,
        'metric': metric.name,
        'plot': plot?.name,
        'percent': percent,
        'filters': {for (final e in filters.entries) e.key.name: e.value},
      });

  static _AnalysisConfig? decode(String raw) {
    try {
      final data = jsonDecode(raw) as Map<String, dynamic>;
      TrafficDimension axis(String key) => _axisNames.keys.byName(key);
      final c = _AnalysisConfig()
        ..period = _Period.values.byName(data['period'])
        ..x = axis(data['x'])
        ..split = data['split'] == null ? null : axis(data['split'])
        ..facet = data['facet'] == null ? null : axis(data['facet'])
        ..metric = _Measure.values.byName(data['metric'])
        ..plot =
            data['plot'] == null ? null : _PlotKind.values.byName(data['plot'])
        ..percent = data['percent'];
      if (c.axes.toSet().length != c.axes.length) return null;
      if (c.period == _Period.custom) {
        final start = DateTime.parse(data['start']);
        final end = DateTime.parse(data['end']);
        if (end.isBefore(start)) return null;
        c.custom = DateTimeRange(start: start, end: end);
      }
      for (final e in (data['filters'] as Map<String, dynamic>).entries) {
        c.filters[axis(e.key)] = e.value as String;
      }
      return c;
    } on Object {
      return null;
    }
  }
}

const _serverAxes = {
  TrafficDimension.day,
  TrafficDimension.category,
  TrafficDimension.scene,
  TrafficDimension.direction,
  TrafficDimension.device,
  TrafficDimension.peerType,
  TrafficDimension.measurement,
};

List<TrafficGroup> _serverGroups(
    _ServerTrafficModel server, TrafficQuery query) {
  final groups = <(String, String?, String?), TrafficGroup>{};
  final axes = query.groupBy;
  for (final item in server.items) {
    final values = item.dimensions;
    if (query.filters.entries.any((e) => !e.value.contains(values[e.key]))) {
      continue;
    }
    final key = (
      values[axes.first]!,
      axes.length > 1 ? values[axes[1]] : null,
      axes.length > 2 ? values[axes[2]] : null
    );
    final old = groups[key];
    groups[key] = TrafficGroup(
        old?.dimensions ?? {for (final d in axes) d: values[d]!},
        (old?.bytes ?? 0) + item.bytes,
        (old?.ops ?? 0) + item.ops);
  }
  return groups.values.toList()..sort((a, b) => b.bytes.compareTo(a.bytes));
}

class _Pivot {
  final List<TrafficGroup> groups;
  final totals = <String, int>{};
  final sums = <String, int>{};
  final cells = <(String?, String?), int>{};
  late final List<String?> rows, columns;
  int total = 0;

  _Pivot(_AnalysisConfig config, this.groups) {
    final x = config.x;
    final split = config.split;
    for (final g in groups) {
      final key = g.dimensions[x]!;
      final col = g.dimensions[split] ?? '';
      final n = config.metric.value(g);
      totals[key] = (totals[key] ?? 0) + n;
      sums[col] = (sums[col] ?? 0) + n;
      total += n;
    }
    int compare(String a, String b) => x == TrafficDimension.day
        ? a.compareTo(b)
        : totals[b]!.compareTo(totals[a]!);
    groups.sort((a, b) => compare(a.dimensions[x]!, b.dimensions[x]!));
    final keys = totals.keys.toList()..sort(compare);
    if (x == TrafficDimension.day && keys.length > 1) {
      final start = DateTime.tryParse('${keys.first}T00:00:00Z');
      final end = DateTime.tryParse('${keys.last}T00:00:00Z');
      if (start != null && end != null && end.difference(start).inDays < 180) {
        keys.clear();
        for (var d = start;
            !d.isAfter(end);
            d = d.add(const Duration(days: 1))) {
          keys.add(TrafficStats.dayOf(d));
        }
      }
    }
    final cols = sums.keys.toList()
      ..sort((a, b) => sums[b]!.compareTo(sums[a]!));
    List<String?> limited(List<String> values, int limit) =>
        values.length <= limit ? values : [...values.take(limit - 1), null];
    rows = limited(keys, x == TrafficDimension.day ? 180 : 12);
    columns = limited(cols, _scenePalette.length);
    final visibleRows = rows.toSet(), visibleCols = columns.toSet();
    for (final g in groups) {
      final row = g.dimensions[x]!;
      final col = g.dimensions[split] ?? '';
      final cell = (
        visibleRows.contains(row) ? row : null,
        visibleCols.contains(col) ? col : null
      );
      cells[cell] = (cells[cell] ?? 0) + config.metric.value(g);
    }
  }
}
