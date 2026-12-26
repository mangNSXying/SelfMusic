part of 'traffic_detail_screen.dart';

class _TrafficAnalysis extends StatefulWidget {
  const _TrafficAnalysis(
      {super.key,
      required this.config,
      required this.table,
      required this.freeze,
      required this.period,
      required this.custom,
      required this.direction,
      required this.server,
      required this.revision,
      required this.onRefresh,
      required this.onPeriodChanged});
  final _AnalysisConfig config;
  final bool table, freeze;
  final _Period period;
  final DateTimeRange? custom;
  final String? direction;
  final _ServerTrafficModel? server;
  final Object revision;
  final VoidCallback onRefresh;
  final void Function(_Period, DateTimeRange?) onPeriodChanged;
  @override
  State<_TrafficAnalysis> createState() => _TrafficAnalysisState();
}

class _TrafficAnalysisState extends State<_TrafficAnalysis>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  String get _key => widget.server == null
      ? 'traffic_analysis_presets_v1'
      : 'server_traffic_analysis_presets_v1';
  Iterable<MapEntry<TrafficDimension, String>> get dimensions => [
        for (final axis in _orderedAxes)
          if (widget.server == null || _serverAxes.contains(axis))
            MapEntry(axis, _axisNames[axis]!),
      ];
  final presets = <String>[];
  final titles = <String, String>{};
  _AnalysisConfig get config => widget.config;
  late Future<List<TrafficGroup>> result;
  int visible = 6;
  LocalIndex get index => context.read<DirectSourceManager>().index;

  @override
  void initState() {
    super.initState();
    config.period = widget.period;
    config.custom = widget.custom;
    final saved = index.settingsGet(_key);
    if (saved != null) {
      try {
        final items = jsonDecode(saved);
        if (items is List) {
          presets.addAll(items
              .whereType<String>()
              .where((s) => _AnalysisConfig.decode(s) != null));
        }
      } on FormatException {
        presets.clear();
      }
    }
    reload();
  }

  @override
  void didUpdateWidget(_TrafficAnalysis oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.period != oldWidget.period ||
        widget.custom != oldWidget.custom ||
        widget.direction != oldWidget.direction ||
        widget.revision != oldWidget.revision) {
      config.period = widget.period;
      config.custom = widget.custom;
      if (widget.direction != oldWidget.direction) {
        config.filters.remove(TrafficDimension.direction);
      }
      reload();
    }
  }

  Future<List<TrafficGroup>> query([TrafficDimension? optionsFor]) {
    final request =
        config.query(optionsFor: optionsFor, direction: widget.direction);
    final server = widget.server;
    return server == null
        ? index.trafficQuery(request)
        : Future.value(_serverGroups(server, request));
  }

  void reload() {
    visible = 6;
    result = query();
  }

  void change(VoidCallback update) {
    setState(() {
      update();
      reload();
    });
  }

  String label(TrafficDimension axis, String? raw) {
    if (raw == null) return '其余';
    if ((axis == TrafficDimension.song ||
            axis == TrafficDimension.triggerSong) &&
        raw.contains('\u0000')) {
      return titles.putIfAbsent(raw, () {
        final i = raw.indexOf('\u0000');
        final ref = raw.substring(i + 1);
        final song = index.songByRef(raw.substring(0, i), ref);
        return song != null && song.title.isNotEmpty ? song.title : ref;
      });
    }
    if (widget.server != null && axis == TrafficDimension.category) {
      return _kindLabels[raw] ?? raw;
    }
    return _axisValue(context, axis, raw);
  }

  Future<void> filter(TrafficDimension d) async {
    final options = query(d);
    final value = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
                title: Text('筛选${_axisNames[d]}'),
                content: SizedBox(
                    width: 360,
                    height: 320,
                    child: FutureBuilder<List<TrafficGroup>>(
                        future: options,
                        builder: (ctx, snap) {
                          if (snap.hasError) {
                            return const Center(child: Text('筛选项加载失败，请重新选择'));
                          }
                          if (!snap.hasData) {
                            return const Center(
                                child: CircularProgressIndicator());
                          }
                          final entries = snap.data!;
                          if (entries.isEmpty) {
                            return const Center(child: Text('当前范围没有可选项'));
                          }
                          return ListView.builder(
                              itemCount: entries.length,
                              itemBuilder: (_, i) {
                                final v = entries[i].dimensions[d]!;
                                return ListTile(
                                    title: Text(label(d, v)),
                                    selected: config.filters[d] == v,
                                    onTap: () => Navigator.pop(ctx, v));
                              });
                        })),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('取消'))
                ]));
    if (mounted && value != null) change(() => config.filters[d] = value);
  }

  Widget axisButton(String title, TrafficDimension? current,
      ValueChanged<TrafficDimension?> select,
      {bool optional = false}) {
    return LibraryFilterButton<String>(
        label: title,
        value: current?.name ?? '',
        active: current != null,
        groupOf: (v) => v.isEmpty
            ? '轴'
            : _axisGroupOf[_axisNames.keys.byName(v)] ?? '轴',
        options: [
          if (optional) ('', '无'),
          for (final e in dimensions)
            if (e.key == current || !config.axes.contains(e.key))
              (e.key.name, e.value)
        ],
        onChanged: (v) => change(() {
              select(v.isEmpty ? null : _axisNames.keys.byName(v));
              config.plot = null;
            }));
  }

  String summary(_AnalysisConfig c) => [
        c.period.label,
        ...c.axes.map((d) => _axisNames[d]!),
        c.metric.label,
        if (c.percent) '百分比',
        if (c.plot != null) c.plot!.label,
        for (final e in c.filters.entries)
          '${_axisNames[e.key]}：${label(e.key, e.value)}'
      ].join(' · ');

  Widget controls() {
    final c = config;
    final encoded = c.encode();
    final saved = presets.contains(encoded);
    return Wrap(
        spacing: kSpace8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          axisButton('行（分组）', c.x, (d) => c.x = d!),
          IconButton(
              tooltip: '交换行与列',
              onPressed: c.split == null
                  ? null
                  : () => change(() {
                        final old = c.x;
                        c.x = c.split!;
                        c.split = old;
                        c.plot = null;
                      }),
              icon: const Icon(Icons.swap_horiz)),
          axisButton('列（展开）', c.split, (d) => c.split = d, optional: true),
          axisButton('筛选', c.facet, (d) => c.facet = d, optional: true),
          LibraryFilterButton<_Measure>(
              label: '指标',
              value: c.metric,
              options: [
                for (final m in _Measure.values)
                  if (widget.server == null || m != _Measure.failed)
                    (m, m.label)
              ],
              onChanged: (m) => change(() {
                    c.metric = m;
                    if (m == _Measure.failed) {
                      c.filters.remove(TrafficDimension.status);
                    }
                  })),
          if (widget.table) ...[
            PopupMenuButton<TrafficDimension>(
              tooltip: '常用组合',
              icon: const Icon(Icons.view_list_outlined),
              itemBuilder: (_) => [
                const PopupMenuItem(
                    value: TrafficDimension.day, child: Text('每日功能构成')),
                const PopupMenuItem(
                    value: TrafficDimension.category, child: Text('功能与传输方向')),
                if (widget.server == null) ...[
                  const PopupMenuItem(
                      value: TrafficDimension.purpose, child: Text('用途与网络')),
                  const PopupMenuItem(
                      value: TrafficDimension.song, child: Text('单曲排行')),
                ] else
                  const PopupMenuItem(
                      value: TrafficDimension.device, child: Text('设备排行')),
              ],
              onSelected: (axis) => change(() {
                c.x = axis;
                c.split = switch (axis) {
                  TrafficDimension.day => TrafficDimension.category,
                  TrafficDimension.category => TrafficDimension.direction,
                  TrafficDimension.purpose => TrafficDimension.network,
                  _ => null,
                };
                c.facet = null;
                c.plot = null;
              }),
            ),
            IconButton(
                tooltip: '刷新流量',
                onPressed: widget.onRefresh,
                icon: const Icon(Icons.refresh)),
          ] else
            LibraryFilterButton<String>(
                label: '图表',
                value: c.plot?.name ?? '',
                options: [
                  ('', '自动'),
                  for (final p in c.choices) (p.name, p.label)
                ],
                onChanged: (v) => setState(() =>
                    c.plot = v.isEmpty ? null : _PlotKind.values.byName(v))),
          LibraryFilterButton<bool>(
              label: '显示',
              value: c.percent,
              options: const [(false, '绝对值'), (true, '百分比')],
              onChanged: (v) => setState(() => c.percent = v)),
          PopupMenuButton<TrafficDimension>(
              tooltip: '添加筛选',
              icon: const Icon(Icons.filter_alt_outlined),
              onSelected: filter,
              itemBuilder: (_) {
                final entries = dimensions
                    .where((e) =>
                        (widget.direction == null ||
                            e.key != TrafficDimension.direction) &&
                        (c.metric != _Measure.failed ||
                            e.key != TrafficDimension.status))
                    .toList();
                String? group;
                final items = <PopupMenuEntry<TrafficDimension>>[];
                for (final e in entries) {
                  final g = _axisGroupOf[e.key] ?? '';
                  if (g != group) {
                    group = g;
                    items.add(PopupMenuItem<TrafficDimension>(
                      enabled: false,
                      height: 30,
                      child: Text(g,
                          style: Theme.of(context)
                              .textTheme
                              .labelSmall
                              ?.copyWith(
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurface
                                    .withValues(alpha: 0.55),
                                fontWeight: FontWeight.w600,
                              )),
                    ));
                  }
                  items.add(
                      PopupMenuItem(value: e.key, child: Text(e.value)));
                }
                return items;
              }),
          IconButton(
              tooltip: saved ? '取消收藏' : '收藏当前分析',
              icon: Icon(saved ? Icons.bookmark : Icons.bookmark_border),
              onPressed: () => setState(() {
                    if (saved) {
                      presets.remove(encoded);
                    } else {
                      presets.insert(0, encoded);
                    }
                    index.settingsSet(_key, jsonEncode(presets));
                  })),
          if (presets.isNotEmpty)
            PopupMenuButton<String>(
                tooltip: '已收藏的分析',
                icon: const Icon(Icons.bookmarks_outlined),
                onSelected: (v) {
                  final saved = _AnalysisConfig.decode(v)!;
                  if (widget.direction != null) {
                    saved.filters.remove(TrafficDimension.direction);
                  }
                  change(() {
                    config
                      ..period = saved.period
                      ..custom = saved.custom
                      ..x = saved.x
                      ..split = saved.split
                      ..facet = saved.facet
                      ..metric = saved.metric
                      ..plot = saved.plot
                      ..percent = saved.percent;
                    config.filters
                      ..clear()
                      ..addAll(saved.filters);
                  });
                  if (saved.period != widget.period ||
                      saved.custom != widget.custom) {
                    widget.onPeriodChanged(saved.period, saved.custom);
                  }
                },
                itemBuilder: (_) => [
                      for (final s in presets)
                        PopupMenuItem(
                            value: s,
                            child: Text(summary(_AnalysisConfig.decode(s)!)))
                    ]),
          for (final e in c.filters.entries)
            InputChip(
                label: Text('${_axisNames[e.key]}：${label(e.key, e.value)}',
                    overflow: TextOverflow.ellipsis),
                onPressed: () => filter(e.key),
                onDeleted: () => change(() => c.filters.remove(e.key))),
          if (c.filters.length > 1)
            TextButton(
                onPressed: () => change(c.filters.clear),
                child: const Text('清除筛选')),
        ]);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final c = config;
    if (widget.table) {
      return LayoutBuilder(
          builder: (_, box) => Column(children: [
                ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: box.maxHeight * 0.4),
                    child: SingleChildScrollView(
                        child: Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: kSpace16),
                            child: SizedBox(
                                width: double.infinity, child: controls())))),
                Expanded(
                    child: FutureBuilder<List<TrafficGroup>>(
                        future: result,
                        builder: (_, snap) {
                          if (snap.connectionState != ConnectionState.done ||
                              snap.hasError) {
                            return DetailLoadingGuard(
                                failed: snap.hasError,
                                onRetry: () => setState(reload));
                          }
                          if (snap.data!.isEmpty) {
                            return const Center(
                                child: Text('没有符合条件的流量记录，请调整时间或筛选条件'));
                          }
                          return _TrafficTable(
                              key: ObjectKey(result),
                              config: c,
                              groups: snap.data!,
                              label: label,
                              freeze: widget.freeze,
                              onDrill: (filters) => change(() {
                                    c.filters.addAll(filters);
                                    if (widget.direction != null) {
                                      c.filters
                                          .remove(TrafficDimension.direction);
                                    }
                                    if (c.metric == _Measure.failed) {
                                      c.filters.remove(TrafficDimension.status);
                                    }
                                  }));
                        })),
              ]));
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      InfoCard(
          title: '多维分析',
          trailing: IconButton(
              tooltip: '刷新流量',
              onPressed: widget.onRefresh,
              icon: const Icon(Icons.refresh)),
          child: controls()),
      const SizedBox(height: kInfoCardGap),
      FutureBuilder<List<TrafficGroup>>(
          future: result,
          builder: (_, snap) {
            if (snap.connectionState != ConnectionState.done || snap.hasError) {
              return SizedBox(
                  height: 180,
                  child: DetailLoadingGuard(
                      failed: snap.hasError, onRetry: () => setState(reload)));
            }
            final groups = snap.data!;
            if (groups.isEmpty) {
              return const Center(child: Text('没有符合条件的流量记录，请调整时间或筛选条件'));
            }
            final facets = <String, List<TrafficGroup>>{};
            for (final g in groups) {
              (facets[g.dimensions[c.facet] ?? ''] ??= []).add(g);
            }
            final total =
                groups.fold<int>(0, (sum, g) => sum + c.metric.value(g));
            final palette = <String, Color>{};
            return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (c.facet != null)
                    Text(
                        '${_axisNames[c.facet]} · ${facets.length} 组 · 合计 ${c.metric.format(total)}'),
                  if (c.facet != null) const SizedBox(height: kInfoCardGap),
                  LayoutBuilder(builder: (_, box) {
                    final cols = ColumnGrid.columnCountFor(
                        box.maxWidth + kInfoCardGap,
                        math.min(visible, facets.length),
                        minColumnWidth: 420 + kInfoCardGap,
                        maxColumnWidth: 680 + kInfoCardGap);
                    final width =
                        (box.maxWidth - (cols - 1) * kInfoCardGap) / cols;
                    return Wrap(
                        spacing: kInfoCardGap,
                        runSpacing: kInfoCardGap,
                        children: [
                          for (final e in facets.entries.take(visible))
                            SizedBox(
                                width: width,
                                child:
                                    panel(e.key, _Pivot(c, e.value), palette)),
                        ]);
                  }),
                  if (facets.length > visible)
                    TextButton(
                        onPressed: () => setState(() => visible += 6),
                        child: const Text('显示更多分面')),
                ]);
          }),
    ]);
  }

  Widget panel(String facet, _Pivot pivot, Map<String, Color> palette) {
    final c = config;
    final split = c.split;
    final kind = c.recommend(pivot.totals.length);
    final items = split == null ? pivot.rows : pivot.columns;
    final colors = <Color>[
      for (final key in items)
        key == null
            ? _otherSliceColor
            : palette.putIfAbsent(
                key, () => _scenePalette[palette.length % _scenePalette.length])
    ];
    void drill(String? x, String? col) {
      change(() {
        if (x != null) c.filters[c.x] = x;
        if (split != null && col != null) c.filters[split] = col;
        if (c.facet != null) c.filters[c.facet!] = facet;
        if (widget.direction != null) {
          c.filters.remove(TrafficDimension.direction);
        }
        if (c.metric == _Measure.failed) {
          c.filters.remove(TrafficDimension.status);
        }
      });
    }

    final title = c.facet == null ? _axisNames[c.x]! : label(c.facet!, facet);
    final stacked =
        split != null && (kind == _PlotKind.columns || kind == _PlotKind.bars);
    return InfoCard(
        title: '$title · ${c.metric.format(pivot.total)}',
        subtitle: [
          if (c.percent && stacked) '100%',
          if (stacked) '堆叠',
          kind.label,
          if (widget.server == null && c.metric == _Measure.bytes) ' · 含估算',
          if (pivot.rows.contains(null) || pivot.columns.contains(null))
            ' · 其余分组见明细',
        ].join(),
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (pivot.total > 0) ...[
            _TrafficPlot(
                kind: kind,
                labels: [for (final r in pivot.rows) label(c.x, r)],
                series: [
                  for (final col in pivot.columns)
                    split == null ? '' : label(split, col)
                ],
                values: [
                  for (final r in pivot.rows)
                    [
                      for (final col in pivot.columns)
                        pivot.cells[(r, col)] ?? 0
                    ]
                ],
                percent: c.percent,
                format: c.metric.format,
                colors: colors,
                onDrill: (i, j) {
                  if (pivot.rows[i] == null || pivot.columns[j] == null) return;
                  drill(pivot.rows[i], pivot.columns[j]);
                }),
            if (split != null || kind == _PlotKind.donut)
              Wrap(spacing: kSpace8, children: [
                for (var i = 0; i < items.length; i++)
                  TextButton.icon(
                      onPressed: items[i] == null
                          ? null
                          : () => drill(split == null ? items[i] : null,
                              split == null ? null : items[i]),
                      icon: Icon(Icons.circle, size: 12, color: colors[i]),
                      label: Text(label(split ?? c.x, items[i]),
                          overflow: TextOverflow.ellipsis))
              ]),
          ] else
            const Text('当前指标为 0，可切换指标查看'),
          _GroupTable(
              key: ObjectKey(result),
              pivot: pivot,
              config: c,
              label: label,
              onDrill: drill),
        ]));
  }
}

class _GroupTable extends StatefulWidget {
  const _GroupTable(
      {super.key,
      required this.pivot,
      required this.config,
      required this.label,
      required this.onDrill});
  final _Pivot pivot;
  final _AnalysisConfig config;
  final String Function(TrafficDimension, String?) label;
  final void Function(String?, String?) onDrill;
  @override
  State<_GroupTable> createState() => _GroupTableState();
}

class _GroupTableState extends State<_GroupTable> {
  int limit = 10;
  @override
  Widget build(BuildContext context) {
    final c = widget.config;
    final p = widget.pivot;
    final split = c.split;
    return Column(children: [
      const Divider(),
      Row(children: [
        Expanded(
            child: Text([
          _axisNames[c.x]!,
          if (split != null) _axisNames[split]!
        ].join(' / '))),
        Text('${c.metric.label} · ${split == null ? '占比' : '组内占比'}')
      ]),
      for (final g in p.groups.take(limit))
        Builder(builder: (_) {
          final x = g.dimensions[c.x]!;
          final col = g.dimensions[split];
          final value = c.metric.value(g);
          final base = split == null ? p.total : p.totals[x]!;
          final ratio =
              base == 0 ? '—' : '${(100 * value / base).toStringAsFixed(1)}%';
          return InkWell(
              onTap: () => widget.onDrill(x, col),
              child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 44),
                  child: Row(children: [
                    Expanded(
                        child: Text([
                      widget.label(c.x, x),
                      if (split != null) widget.label(split, col)
                    ].join(' / '))),
                    const SizedBox(width: kSpace8),
                    Text('${c.metric.format(value)} · $ratio',
                        style: Theme.of(context).textTheme.bodySmall),
                  ])));
        }),
      if (limit < p.groups.length)
        TextButton(
            onPressed: () => setState(() => limit += 20),
            child: Text('更多明细（$limit/${p.groups.length}）')),
    ]);
  }
}
