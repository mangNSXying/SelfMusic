import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../data/local/local_index.dart';
import '../../layout/screen_metrics.dart';
import '../../models/song.dart';
import '../../providers/direct_source_manager.dart';
import '../../services/traffic_stats.dart';
import '../../theme/app_spacing.dart';
import '../../utils/format_bytes.dart';
import '../../widgets/column_grid.dart';
import '../../widgets/song_info_dialog.dart';
import '../../widgets/resizable_paginated_table.dart';
import '../../widgets/table_columns.dart';
import '../../widgets/table_mode_toggle.dart';
import 'detail_shared.dart';

part 'traffic_analysis.dart';
part 'traffic_axis_labels.dart';
part 'traffic_pivot.dart';
part 'traffic_plot.dart';
part 'traffic_table.dart';

/// 链路筛选（下行/上行）。
enum _DirFilter {
  all('全部'),
  down('下行'),
  up('上行');

  const _DirFilter(this.label);
  final String label;

  String? get dbValue => switch (this) {
        _DirFilter.all => null,
        _DirFilter.down => TrafficDirection.down.dbValue,
        _DirFilter.up => TrafficDirection.up.dbValue,
      };
}

class _Bucket {
  int exact = 0;
  int estimated = 0;
  int ops = 0;
}

class _Snapshot {
  final List<TrafficDailyRow> rows;
  final List<TrafficSongTotal> topSongs;
  const _Snapshot(this.rows, this.topSongs);
}

class _Fact {
  final TrafficScene scene;
  final String day;
  final String sourceKey;
  final int exact;
  final int estimated;
  final int ops;
  const _Fact(this.scene, this.day, this.sourceKey, this.exact,
      this.estimated, this.ops);
}

/// 一级分类颜色（趋势图、来源构成等使用）。
const Map<TrafficCategory, Color> _categoryColors = {
  TrafficCategory.play: Color(0xFF4F8EF7),
  TrafficCategory.sync: Color(0xFF2AA7B5),
  TrafficCategory.meta: Color(0xFF34B37A),
  TrafficCategory.scan: Color(0xFF8E6BE8),
  TrafficCategory.embed: Color(0xFFF2A93B),
  TrafficCategory.update: Color(0xFFE05B5B),
  TrafficCategory.other: Color(0xFF9E9E9E),
};

/// 二级场景色板：同一张分类环图内使用高对比的异色相。
const List<Color> _scenePalette = [
  Color(0xFF4F8EF7), // 蓝
  Color(0xFFF2994A), // 橙
  Color(0xFF27AE60), // 绿
  Color(0xFF9B51E0), // 紫
  Color(0xFFEB5757), // 红
  Color(0xFF56CCF2), // 青
  Color(0xFFF2C94C), // 黄
  Color(0xFF219653), // 深绿
];

const Color _otherSliceColor = Color(0xFF9E9E9E);

/// 歌曲信息 → 流量：按正交事实表（day×category×scene×direction×source×song）
/// 聚合展示（含估算）。一级分类内用环形图展示二级场景构成，图例与
/// 扇区支持悬停/点击联动高亮；「流量构成」卡片按可用宽度自适应多列排列。
class TrafficDetailScreen extends StatefulWidget {
  const TrafficDetailScreen({super.key});

  @override
  State<TrafficDetailScreen> createState() => _TrafficDetailScreenState();
}

class _TrafficDetailScreenState extends State<TrafficDetailScreen>
    with LibraryInfoTableState<TrafficDetailScreen> {
  final _localConfig = _AnalysisConfig();
  final _serverConfig = _AnalysisConfig();

  @override
  void dispose() {
    unwatchLibraryInfoView();
    super.dispose();
  }
  late final DetailDataLoader<_Snapshot> _loader;

  _Period _period = _Period.all;
  DateTimeRange? _custom;
  int _localRevision = 0;
  _DirFilter _dir = _DirFilter.all;

  /// 视角：false=本机（traffic_daily），true=服务端（/admin/traffic）。
  bool _serverMode = false;
  int _serverRequest = 0;
  bool _serverLoading = false;
  String? _serverError;
  Map<String, dynamic>? _serverData;

  @override
  void initState() {
    super.initState();
    _loader = DetailDataLoader<_Snapshot>(_loadSnapshot);
    _loader.onUpdate = () {
      if (mounted) setState(() {});
    };
  }

  Future<_Snapshot> _loadSnapshot() async {
    final index = context.read<DirectSourceManager>().index;
    final revision = _localRevision;
    final query = _timeQuery;
    final dir = _dir.dbValue;
    await TrafficStats.instance.flush(reason: 'ui');
    final rows = await index.trafficDailyRowsInBackground(
        fromDay: query.fromDay, throughDay: query.throughDay);
    final songs = await index.trafficTopSongsInBackground(
        fromDay: query.fromDay, throughDay: query.throughDay, direction: dir, limit: 10);
    if (revision != _localRevision) throw StateError('筛选条件已更新');
    return _Snapshot(
        dir == null ? rows : rows.where((r) => r.direction == dir).toList(),
        songs);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    watchLibraryInfoView();
    context.watch<DirectSourceManager>();
    _scheduleLoad();
  }

  bool _loadScheduled = false;
  void _scheduleLoad() {
    if (_loadScheduled) return;
    _loadScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadScheduled = false;
      if (mounted) _loader.request();
    });
  }

  TrafficQuery get _timeQuery => (_AnalysisConfig()
        ..period = _period
        ..custom = _custom)
      .query();

  DateTime _firstDate(DateTime now) => _serverMode
      ? DateTime(now.year, now.month, now.day - 364)
      : DateTime(2000);

  Future<void> _selectPeriod(_Period period) async {
    DateTimeRange? dates;
    if (period == _Period.custom) {
      final now = DateTime.now();
      dates = await showDateRangePicker(
        context: context,
        firstDate: _firstDate(now),
        lastDate: now,
        initialDateRange: _custom,
        helpText: '选择统计范围',
        saveText: '应用',
      );
      if (!mounted || dates == null) return;
    }
    _changePeriod(period, dates);
  }

  void _changePeriod(_Period period, DateTimeRange? dates) {
    final today = DateUtils.dateOnly(DateTime.now());
    final first = _firstDate(today);
    if (period == _Period.custom) {
      if (dates == null || dates.end.isBefore(first) || dates.start.isAfter(today)) {
        period = _Period.all;
        dates = null;
      } else {
        dates = DateTimeRange(
          start: dates.start.isBefore(first) ? first : dates.start,
          end: dates.end.isAfter(today) ? today : dates.end,
        );
      }
    }
    setState(() {
      _period = period;
      _custom = period == _Period.custom ? dates : null;
      _localRevision++;
    });
    if (_serverMode) {
      _loadServerTraffic();
    } else {
      _loader.request();
    }
  }

  Future<void> _loadServerTraffic() async {
    final request = ++_serverRequest;
    final query = _timeQuery;
    final api = context.read<DirectSourceManager>().api;
    if (api == null || api.baseUrl.isEmpty) {
      setState(() {
        _serverLoading = false;
        _serverError = '未配置服务端';
        _serverData = null;
      });
      return;
    }
    setState(() {
      _serverLoading = true;
      _serverError = null;
    });
    try {
      final start = query.fromDay;
      final now = DateTime.now();
      final days = start == null ? 365 : DateTime.utc(now.year, now.month, now.day)
          .difference(DateTime.parse('${start}T00:00:00Z')).inDays + 1;
      final data = await api.fetchServerTraffic(days: days.clamp(1, 365).toInt());
      if (!mounted || request != _serverRequest) return;
      setState(() {
        _serverLoading = false;
        _serverData = data;
        if (data == null) _serverError = '服务端不支持流量统计';
      });
    } catch (e) {
      if (!mounted || request != _serverRequest) return;
      setState(() {
        _serverLoading = false;
        _serverData = null;
        _serverError = '获取服务端流量失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final snap = _loader.data;
    if (!_serverMode && snap == null) {
      return DetailLoadingGuard(
        failed: _loader.failed,
        onRetry: _loader.request,
      );
    }
    final wide = ScreenMetrics.of(context).isWide;
    final showTable = wide && tableEnabled;
    final facts = <_Fact>[
      if (snap != null)
        for (final r in snap.rows)
          _Fact(TrafficScene.parse(r.scene), r.day, r.sourceKey, r.exactBytes,
              r.estimatedBytes, r.ops)
    ];
    final data =
        snap == null ? null : _TrafficScreenData(facts, snap.topSongs);
    final server = _ServerTrafficModel.from(_serverData, _timeQuery);

    final toolbar = LibraryDetailToolbar(
      actions: [
        LibraryFilterButton<_Period>(
          label: '时间',
          value: _period,
          options: [for (final p in _Period.values) (p, p.label)],
          active: _period != _Period.all,
          onChanged: _selectPeriod,
        ),
        LibraryFilterButton<bool>(
          label: '视角',
          value: _serverMode,
          options: const [(false, '本机'), (true, '服务端')],
          active: _serverMode,
          onChanged: (v) {
            if (v == _serverMode) return;
            _serverRequest++;
            _serverMode = v;
            _changePeriod(_period, _custom);
          },
        ),
        if (!_serverMode)
          LibraryFilterButton<_DirFilter>(
            label: '链路',
            value: _dir,
            options: [for (final d in _DirFilter.values) (d, d.label)],
            active: _dir != _DirFilter.all,
            onChanged: (v) {
              setState(() {
                _dir = v;
                _localRevision++;
              });
              _loader.request();
            },
          ),
        if (!_serverMode)
          TextButton(onPressed: _confirmClear, child: const Text('清空')),
      ],
      countLabel: showTable ? null : _serverMode
          ? (server.total <= 0
              ? ''
              : '共 ${server.items.length} 条 · '
                  '${formatBytes(server.total, minUnit: ByteUnit.b)}')
          : (snap == null
              ? ''
              : '共 ${facts.length} 条 · '
                  '${formatBytes(data!.total, minUnit: ByteUnit.b)}'),
    );

    final Widget body;
    if (showTable && (!_serverMode || (_serverData != null && _serverError == null))) {
      body = _analysis(_serverMode ? server : null, table: true);
    } else if (_serverMode) {
      body = _serverBody(context, server);
    } else if (snap == null || (facts.isEmpty && snap.topSongs.isEmpty)) {
      body = const Center(
        child: Text('暂无流量记录\n播放、同步或补读元数据后会自动累计'),
      );
    } else {
      final d = data!;
      body = ListView(
        padding: EdgeInsets.fromLTRB(kSpace16, kSpace4, kSpace16,
            kSpace24 + contentBottomInsetOf(context)),
        children: [
          _kpiCard(context, d),
          const SizedBox(height: kInfoCardGap),
          _compositionCard(context, d),
          const SizedBox(height: kInfoCardGap),
          _trendCard(context, d, wide),
          const SizedBox(height: kInfoCardGap),
          _sourceCard(context, d),
          if (d.topSongs.isNotEmpty) ...[
            const SizedBox(height: kInfoCardGap),
            _songCard(context, d),
          ],
          const SizedBox(height: kInfoCardGap),
          _analysis(null),
        ],
      );
    }

    return LibraryInfoPane(
      maxWidth: wide ? double.infinity : kInfoContentMaxWidth,
      toolbar: toolbar,
      child: body,
    );
  }

  // ---------- 服务端视角 ----------

  Widget _analysis(_ServerTrafficModel? server, {bool table = false}) {
    final local = server == null;
    return _TrafficAnalysis(
      key: ValueKey(local),
      table: table,
      freeze: freezeEnabled,
      config: local ? _localConfig : _serverConfig,
      period: _period,
      custom: _custom,
      direction: local ? _dir.dbValue : null,
      server: server,
      revision: local ? _loader.data! : _serverData!,
      onRefresh: local ? _loader.request : _loadServerTraffic,
      onPeriodChanged: _changePeriod,
    );
  }

  Widget _serverBody(BuildContext context, _ServerTrafficModel? model) {
    if (_serverLoading && _serverData == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_serverError != null) {
      return Center(child: Text(_serverError!));
    }
    if (model == null || model.total <= 0) {
      return const Center(child: Text('暂无服务端流量记录'));
    }
    final kinds = model.totals.entries
        .where((e) => e.value > 0)
        .toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final kpi = [
      ('服务端总流量', model.total),
      (
        '转码',
        (model.totals['transcode_down'] ?? 0) +
            (model.totals['transcode_origin'] ?? 0)
      ),
      ('同步', model.totals['sync'] ?? 0),
      (
        '内嵌',
        (model.totals['embed_down'] ?? 0) + (model.totals['embed_up'] ?? 0)
      ),
    ];
    final dayTotals = <String, Map<String, int>>{};
    for (final it in model.items) {
      if (it.bytes <= 0) continue;
      final m = dayTotals.putIfAbsent(it.day, () => {});
      m[it.kind] = (m[it.kind] ?? 0) + it.bytes;
    }
    final trendDays = dayTotals.keys.toList()..sort();

    return ListView(
      padding: EdgeInsets.fromLTRB(
          kSpace16, kSpace4, kSpace16, kSpace24 + contentBottomInsetOf(context)),
      children: [
        InfoCard(
          title: '服务端流量',
          child: LayoutBuilder(
            builder: (context, c) {
              const gap = 16.0;
              final cols = c.maxWidth >= 560 ? 4 : 2;
              final width = (c.maxWidth - gap * (cols - 1)) / cols - 0.5;
              return Wrap(
                spacing: gap,
                runSpacing: kSpace16,
                children: [
                  for (final r in kpi)
                    SizedBox(
                      width: width,
                      child: StatTile(
                        label: r.$1,
                        value: formatBytes(r.$2, minUnit: ByteUnit.b),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
        const SizedBox(height: kInfoCardGap),
        InfoCard(
          title: '服务端构成',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < kinds.length; i++) ...[
                if (i > 0) const SizedBox(height: kSpace12),
                Row(
                  children: [
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: _kindColors[kinds[i].key] ??
                            _categoryColors[TrafficCategory.other],
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    const SizedBox(width: kSpace8),
                    Expanded(
                      child: Text(
                        _kindLabels[kinds[i].key] ?? kinds[i].key,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    Text(
                      formatBytes(kinds[i].value, minUnit: ByteUnit.b),
                      style: Theme.of(context)
                          .textTheme
                          .bodySmall
                          ?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(width: kSpace8),
                    SizedBox(
                      width: 40,
                      child: Text(
                        infoPercent(kinds[i].value, model.total),
                        textAlign: TextAlign.right,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: kSpace4),
                ClipRRect(
                  borderRadius: BorderRadius.circular(kRadius4),
                  child: LinearProgressIndicator(
                    value: (kinds[i].value / model.total).clamp(0.0, 1.0),
                    minHeight: 4,
                    backgroundColor: Theme.of(context)
                        .colorScheme
                        .outlineVariant
                        .withValues(alpha: 0.3),
                    color: _kindColors[kinds[i].key] ??
                        _categoryColors[TrafficCategory.other],
                  ),
                ),
              ],
            ],
          ),
        ),
        if (trendDays.isNotEmpty) ...[
          const SizedBox(height: kInfoCardGap),
          InfoCard(
            title: '服务端按日趋势',
            child: Column(
              children: [
                for (final day in trendDays.reversed)
                  _ServerTrendRow(day: day, kinds: dayTotals[day]!),
              ],
            ),
          ),
        ],
        const SizedBox(height: kInfoCardGap),
        _analysis(model),
      ],
    );
  }

  Future<void> _confirmClear() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('清空流量统计？'),
        content: const Text('本机全部流量记录将被删除，无法恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(c).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(c).pop(true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final index = context.read<DirectSourceManager>().index;
    TrafficStats.instance.reset();
    await index.trafficClear();
    if (mounted) _loader.request();
  }

  // ---------- 顶部 KPI ----------

  Widget _kpiCard(BuildContext context, _TrafficScreenData d) {
    final rows = [
      ('总流量', d.total),
      ('播放', d.of(TrafficCategory.play)),
      ('同步', d.of(TrafficCategory.sync)),
      (
        '后台与其他',
        d.of(TrafficCategory.meta) +
            d.of(TrafficCategory.scan) +
            d.of(TrafficCategory.embed) +
            d.of(TrafficCategory.update) +
            d.of(TrafficCategory.other),
      ),
      if (d.estimatedTotal > 0) ('直连估算', d.estimatedTotal),
    ];
    return InfoCard(
      title: '流量概览',
      child: LayoutBuilder(
        builder: (context, c) {
          const gap = 16.0;
          final cols = rows.length >= 5
              ? (c.maxWidth >= 760 ? 5 : (c.maxWidth >= 520 ? 3 : 2))
              : (c.maxWidth >= 560 ? 4 : 2);
          final width = (c.maxWidth - gap * (cols - 1)) / cols - 0.5;
          return Wrap(
            spacing: gap,
            runSpacing: kSpace16,
            children: [
              for (final r in rows)
                SizedBox(
                  width: width,
                  child: StatTile(
                    label: r.$1,
                    value: formatBytes(r.$2, minUnit: ByteUnit.b),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  // ---------- 流量构成：每个一级分类一张环形图（分类内二级场景） ----------

  Widget _compositionCard(BuildContext context, _TrafficScreenData d) {
    final cats = d.categories.where((c) => d.of(c) > 0).toList()
      ..sort((a, b) => d.of(b).compareTo(d.of(a)));
    return InfoCard(
      title: '流量构成',
      child: ColumnGrid(
        minColumnWidth: 380,
        maxColumnWidth: 600,
        stretchOrphan: true,
        children: [
          for (final cat in cats)
            Padding(
              padding: const EdgeInsets.only(
                  right: kInfoCardGap, bottom: kInfoCardGap),
              child: _CategoryPiePanel(
                category: cat,
                bucket: d.byCategory[cat]!,
                sceneBuckets: d.scenesOf(cat),
                grandTotal: d.total,
              ),
            ),
        ],
      ),
    );
  }

  // ---------- 按日趋势 ----------

  Widget _trendCard(BuildContext context, _TrafficScreenData d, bool wide) {
    final days = _trendDays(d);
    final dayVals = <String, Map<TrafficCategory, int>>{};
    var maxDay = 0;
    for (final day in days) {
      final m = <TrafficCategory, int>{};
      for (final c in TrafficCategory.values) {
        final v = d.dayCategoryValue(day, c);
        if (v > 0) m[c] = v;
      }
      final sum = m.values.fold<int>(0, (a, b) => a + b);
      if (sum > maxDay) maxDay = sum;
      dayVals[day] = m;
    }
    return InfoCard(
      title: '按日趋势',
      child: days.isEmpty || maxDay <= 0
          ? const Text('暂无数据')
          : wide
              ? _TrendBars(days: days, dayVals: dayVals, maxDay: maxDay)
              : Column(
                  children: [
                    for (final day in days.reversed)
                      _TrendRow(
                        day: day,
                        cats: dayVals[day]!,
                        maxDay: maxDay,
                      ),
                  ],
                ),
    );
  }

  List<String> _trendDays(_TrafficScreenData d) {
    final query = _timeQuery;
    final from = query.fromDay;
    if (from == null) return d.dayCategory.keys.toList()..sort();
    final start = DateTime.parse('${from}T00:00:00Z');
    final end = DateTime.parse('${query.throughDay}T00:00:00Z');
    return [
      for (var day = start; !day.isAfter(end); day = day.add(const Duration(days: 1)))
        TrafficStats.dayOf(day),
    ];
  }

  // ---------- 来源分布 ----------

  Widget _sourceCard(BuildContext context, _TrafficScreenData d) {
    final mgr = context.read<DirectSourceManager>();
    String labelOf(String key) {
      if (key.isEmpty) return '未归属';
      if (key == 'server') return '服务端';
      if (key == 'online') return '在线服务';
      for (final s in mgr.sources) {
        if (s.key == key) return s.name;
      }
      return key;
    }

    final keys = d.sourceTotal.keys.where((k) => d.ofSource(k) > 0).toList()
      ..sort((a, b) => d.ofSource(b).compareTo(d.ofSource(a)));
    const maxSlices = 8;
    final slices = <_PieSlice>[];
    var otherVal = 0;
    for (var i = 0; i < keys.length; i++) {
      final v = d.ofSource(keys[i]);
      if (i < maxSlices) {
        slices.add(_PieSlice(
          labelOf(keys[i]),
          v,
          _scenePalette[i % _scenePalette.length],
        ));
      } else {
        otherVal += v;
      }
    }
    if (otherVal > 0) slices.add(_PieSlice('其他', otherVal, _otherSliceColor));

    return InfoCard(
      title: '按来源',
      child: keys.isEmpty
          ? const Text('暂无数据')
          : _SourcePiePanel(slices: slices, grandTotal: d.total),
    );
  }

  // ---------- 单曲 Top ----------

  Widget _songCard(BuildContext context, _TrafficScreenData d) {
    final mgr = context.read<DirectSourceManager>();
    final top = d.topSongs.take(10).toList();
    final maxVal = top.isEmpty ? 1 : math.max(1, top.first.$2);
    int separator(String key) => key.contains('\u0000') ? key.indexOf('\u0000') : key.indexOf('|');
    Song? songOf(String songKey) {
      final sep = separator(songKey);
      if (sep <= 0) return null;
      return mgr.index.songByRef(
          songKey.substring(0, sep), songKey.substring(sep + 1));
    }

    String titleOf(String songKey, Song? song) {
      if (song != null && song.title.isNotEmpty) {
        return '${song.title}${song.artist != null && song.artist!.isNotEmpty ? ' - ${song.artist}' : ''}';
      }
      final sep = separator(songKey);
      final ref = sep > 0 ? songKey.substring(sep + 1) : songKey;
      final slash = ref.lastIndexOf('/');
      return slash >= 0 && slash + 1 < ref.length
          ? ref.substring(slash + 1)
          : ref;
    }

    return InfoCard(
      title: '单曲流量 Top ${top.length}',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < top.length; i++) ...[
            if (i > 0) const SizedBox(height: kSpace4),
            Builder(builder: (context) {
              final song = songOf(top[i].$1);
              final row = Padding(
                padding: const EdgeInsets.symmetric(vertical: kSpace4),
                child: Row(
                  children: [
                    SizedBox(
                        width: 24,
                        child: Text('${i + 1}',
                            style: Theme.of(context).textTheme.bodySmall)),
                    Expanded(
                      flex: 4,
                      child: Text(titleOf(top[i].$1, song),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall),
                    ),
                    const SizedBox(width: kSpace8),
                    Expanded(
                      flex: 3,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(kRadius4),
                        child: LinearProgressIndicator(
                          value: (top[i].$2 / maxVal).clamp(0.0, 1.0),
                          minHeight: 4,
                          backgroundColor: Theme.of(context)
                              .colorScheme
                              .primary
                              .withValues(alpha: 0.12),
                          color: _categoryColors[TrafficCategory.play],
                        ),
                      ),
                    ),
                    const SizedBox(width: kSpace8),
                    SizedBox(
                      width: 72,
                      child: Text(
                        formatBytes(top[i].$2, minUnit: ByteUnit.b),
                        textAlign: TextAlign.right,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context)
                            .textTheme
                            .bodySmall
                            ?.copyWith(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
              );
              if (song == null) return row;
              return InkWell(
                borderRadius: BorderRadius.circular(kRadius8),
                onTap: () => showDialog<void>(
                  context: context,
                  builder: (_) => SongInfoDialog(song: song),
                ),
                child: row,
              );
            }),
          ],
        ],
      ),
    );
  }
}

// ---------- 服务端流量模型 ----------

const Map<String, String> _kindLabels = {
  'transcode_down': '转码下行',
  'transcode_origin': '转码回源',
  'embed_down': '内嵌下载',
  'embed_up': '内嵌上传',
  'sync': '同步',
  'other': '其他',
};

const Map<String, Color> _kindColors = {
  'transcode_down': Color(0xFF4F8EF7),
  'transcode_origin': Color(0xFFF2994A),
  'embed_down': Color(0xFF27AE60),
  'embed_up': Color(0xFF9B51E0),
  'sync': Color(0xFF2AA7B5),
  'other': Color(0xFF9E9E9E),
};

class _ServerItem {
  final String day;
  final String kind;
  final String device;
  final int bytes;
  final int ops;
  final Map<TrafficDimension, String> dimensions;
  const _ServerItem(this.day, this.kind, this.device, this.bytes, this.ops,
      this.dimensions);
}

class _ServerTrafficModel {
  final List<_ServerItem> items;
  final Map<String, int> totals;
  final int total;

  const _ServerTrafficModel(this.items, this.totals, this.total);

  factory _ServerTrafficModel.from(Map<String, dynamic>? data, TrafficQuery query) {
    final from = query.fromDay;
    final through = query.throughDay;
    final items = <_ServerItem>[];
    final rawItems = data?['items'];
    if (rawItems is List) {
      for (final r in rawItems) {
        if (r is! Map) continue;
        final day = '${r['day'] ?? ''}';
        final kind = '${r['kind'] ?? ''}';
        final bytes = (r['bytes'] as num?)?.toInt() ?? 0;
        if (day.isEmpty || kind.isEmpty || bytes < 0) continue;
        if (from != null && day.compareTo(from) < 0) continue;
        if (through != null && day.compareTo(through) > 0) continue;
        final device = '${r['device_client_id'] ?? ''}';
        items.add(_ServerItem(day, kind, device, bytes,
            (r['ops'] as num?)?.toInt() ?? 0, {
          TrafficDimension.day: day,
          TrafficDimension.category: kind,
          TrafficDimension.device: device,
          TrafficDimension.direction: '${r['direction'] ?? ''}',
          TrafficDimension.peerType: '${r['peer_type'] ?? ''}',
          TrafficDimension.scene: '${r['scene'] ?? ''}',
          TrafficDimension.measurement: '${r['measurement'] ?? ''}',
        }));
      }
    }
    final totals = <String, int>{};
    for (final it in items) {
      totals[it.kind] = (totals[it.kind] ?? 0) + it.bytes;
    }
    final total = totals.values.fold<int>(0, (a, b) => a + b);
    return _ServerTrafficModel(items, totals, total);
  }
}

class _ServerTrendRow extends StatelessWidget {
  final String day;
  final Map<String, int> kinds;

  const _ServerTrendRow({required this.day, required this.kinds});

  @override
  Widget build(BuildContext context) {
    final base = Theme.of(context).textTheme.bodySmall;
    final total = kinds.values.fold<int>(0, (a, b) => a + b);
    final entries = kinds.entries.where((e) => e.value > 0).toList();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: kSpace4),
      child: Row(
        children: [
          SizedBox(width: 80, child: Text(day, style: base)),
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(kRadius4),
              child: SizedBox(
                height: 8,
                child: Row(
                  children: [
                    for (final e in entries)
                      Expanded(
                        flex: e.value,
                        child: Container(
                          color: _kindColors[e.key] ??
                              _categoryColors[TrafficCategory.other],
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: kSpace8),
          SizedBox(
            width: 72,
            child: Text(formatBytes(total, minUnit: ByteUnit.b),
                textAlign: TextAlign.right, style: base),
          ),
        ],
      ),
    );
  }
}

// ---------- 聚合模型 ----------

class _TrafficScreenData {
  _TrafficScreenData(this.facts, List<TrafficSongTotal> topSongs) {
    for (final f in facts) {
      final c = f.scene.category;
      _add(byCategory, c, f);
      final cs = catScenes.putIfAbsent(c, () => {});
      _add(cs, f.scene, f);
      final bySrc = sourceCategory.putIfAbsent(f.sourceKey, () => {});
      _add(bySrc, c, f);
      final src = sourceTotal.putIfAbsent(f.sourceKey, () => _Bucket());
      _addBucket(src, f);
      final byDay = dayCategory.putIfAbsent(f.day, () => {});
      _add(byDay, c, f);
    }
    for (final s in topSongs) {
      if (s.bytes > 0) this.topSongs.add((s.songKey, s.bytes));
    }
  }

  final List<_Fact> facts;

  final Map<TrafficCategory, _Bucket> byCategory = {};
  final Map<TrafficCategory, Map<TrafficScene, _Bucket>> catScenes = {};
  final Map<String, Map<TrafficCategory, _Bucket>> sourceCategory = {};
  final Map<String, _Bucket> sourceTotal = {};
  final Map<String, Map<TrafficCategory, _Bucket>> dayCategory = {};
  final List<(String, int)> topSongs = [];

  static void _add<K>(Map<K, _Bucket> map, K key, _Fact f) {
    _addBucket(map.putIfAbsent(key, () => _Bucket()), f);
  }

  static void _addBucket(_Bucket b, _Fact f) {
    b.exact += f.exact;
    b.estimated += f.estimated;
    b.ops += f.ops;
  }

  int _value(_Bucket b) => b.exact + b.estimated;

  int of(TrafficCategory c) {
    final b = byCategory[c];
    return b == null ? 0 : _value(b);
  }

  int estimatedOf(TrafficCategory c) => byCategory[c]?.estimated ?? 0;

  int ofSource(String key) {
    final b = sourceTotal[key];
    return b == null ? 0 : _value(b);
  }

  int dayCategoryValue(String day, TrafficCategory c) {
    final b = dayCategory[day]?[c];
    return b == null ? 0 : _value(b);
  }

  Map<TrafficScene, _Bucket> scenesOf(TrafficCategory c) =>
      catScenes[c] ?? const {};

  List<TrafficCategory> get categories => TrafficCategory.values;

  int get total => byCategory.values.fold<int>(0, (a, b) => a + _value(b));
  int get estimatedTotal => catScenes[TrafficCategory.play]?[TrafficScene.stream]?.estimated ?? 0;
}

// ---------- 分类环图面板（自发高亮 + 图例联动） ----------

class _PieSlice {
  final String label;
  final int value;
  final Color color;
  const _PieSlice(this.label, this.value, this.color);
}

/// 环图点击/悬停命中：按相对圆心角度定位扇区。
int? _pieSliceAt(Offset local, Size size, List<_PieSlice> slices) {
  if (slices.isEmpty) return null;
  final dx = local.dx - size.width / 2;
  final dy = local.dy - size.height / 2;
  var angle = math.atan2(dy, dx) + math.pi / 2;
  if (angle < 0) angle += math.pi * 2;
  final total = slices.fold<int>(0, (a, b) => a + b.value);
  if (total <= 0) return null;
  var acc = 0.0;
  for (var i = 0; i < slices.length; i++) {
    acc += slices[i].value / total * math.pi * 2;
    if (angle <= acc) return i;
  }
  return slices.length - 1;
}

class _CategoryPiePanel extends StatefulWidget {
  final TrafficCategory category;
  final _Bucket bucket;
  final Map<TrafficScene, _Bucket> sceneBuckets;
  final int grandTotal;

  const _CategoryPiePanel({
    required this.category,
    required this.bucket,
    required this.sceneBuckets,
    required this.grandTotal,
  });

  @override
  State<_CategoryPiePanel> createState() => _CategoryPiePanelState();
}

class _CategoryPiePanelState extends State<_CategoryPiePanel> {
  int? _active;
  bool _pinned = false;

  int _value(_Bucket b) => b.exact + b.estimated;

  List<_PieSlice> _buildSlices() {
    final scenes = widget.sceneBuckets.entries
        .where((e) => _value(e.value) > 0)
        .toList()
      ..sort((a, b) => _value(b.value).compareTo(_value(a.value)));
    const maxSlices = 8;
    final slices = <_PieSlice>[];
    var otherVal = 0;
    final offset = widget.category.index * 2;
    for (var i = 0; i < scenes.length; i++) {
      final e = scenes[i];
      final v = _value(e.value);
      if (i < maxSlices) {
        slices.add(_PieSlice(
          e.key.label,
          v,
          _scenePalette[(offset + i) % _scenePalette.length],
        ));
      } else {
        otherVal += v;
      }
    }
    if (otherVal > 0) slices.add(_PieSlice('其他', otherVal, _otherSliceColor));
    return slices;
  }

  void _hover(int? idx) {
    if (_pinned) return;
    if (_active != idx) {
      setState(() {
        _active = idx;
      });
    }
  }

  void _tap(int idx) {
    if (_active == idx && _pinned) {
      setState(() {
        _active = null;
        _pinned = false;
      });
    } else {
      setState(() {
        _active = idx;
        _pinned = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final base = Theme.of(context).textTheme.bodySmall;
    final catValue = _value(widget.bucket);
    final slices = _buildSlices();
    final active = _active != null && _active! < slices.length ? _active : null;

    final donut = _Donut(
      slices: slices,
      activeIndex: active,
      centerText: active == null
          ? infoPercent(catValue, widget.grandTotal)
          : infoPercent(slices[active].value, catValue),
      onHover: _hover,
      onTap: _tap,
      sliceAt: _pieSliceAt,
    );

    final legend = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < slices.length; i++)
          _LegendRow(
            slice: slices[i],
            categoryValue: catValue,
            active: active == i,
            onHover: (v) => _hover(v ? i : null),
            onTap: () => _tap(i),
          ),
      ],
    );

    return Container(
      padding: const EdgeInsets.all(kSpace12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(kRadius12),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  color: _categoryColors[widget.category],
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: kSpace8),
              Expanded(
                child: Text(widget.category.label,
                    style: base?.copyWith(fontWeight: FontWeight.w600)),
              ),
              Text(
                formatBytes(catValue, minUnit: ByteUnit.b),
                style: base?.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: kSpace8),
              SizedBox(
                width: 40,
                child: Text(
                  infoPercent(catValue, widget.grandTotal),
                  textAlign: TextAlign.right,
                  style: base,
                ),
              ),
            ],
          ),
          const SizedBox(height: kSpace12),
          LayoutBuilder(
            builder: (context, c) {
              final inner = c.maxWidth;
              if (inner >= 340) {
                final size =
                    (inner * 0.36).clamp(144.0, 184.0).toDouble();
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    SizedBox(width: size, height: size, child: donut),
                    const SizedBox(width: kSpace16),
                    Expanded(child: legend),
                  ],
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: SizedBox(width: 176, height: 176, child: donut),
                  ),
                  const SizedBox(height: kSpace12),
                  legend,
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _Donut extends StatelessWidget {
  final List<_PieSlice> slices;
  final int? activeIndex;
  final String centerText;
  final ValueChanged<int?> onHover;
  final ValueChanged<int> onTap;
  final int? Function(Offset local, Size size, List<_PieSlice> slices) sliceAt;

  const _Donut({
    required this.slices,
    required this.activeIndex,
    required this.centerText,
    required this.onHover,
    required this.onTap,
    required this.sliceAt,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final base = Theme.of(context).textTheme.bodySmall;
    return LayoutBuilder(
      builder: (context, c) {
        final size = Size(c.maxWidth, c.maxHeight);
        return MouseRegion(
          onHover: (e) {
            final idx = sliceAt(e.localPosition, size, slices);
            onHover(idx);
          },
          onExit: (_) => onHover(null),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (d) {
              final idx = sliceAt(d.localPosition, size, slices);
              if (idx != null) onTap(idx);
            },
            child: Stack(
              alignment: Alignment.center,
              children: [
                CustomPaint(
                  size: size,
                  painter: _DonutPainter(
                    slices: slices,
                    activeIndex: activeIndex,
                    background:
                        cs.surfaceContainerHighest.withValues(alpha: 0.5),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 22),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      centerText,
                      style: base?.copyWith(
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _LegendRow extends StatelessWidget {
  final _PieSlice slice;
  final int categoryValue;
  final bool active;
  final ValueChanged<bool> onHover;
  final VoidCallback onTap;

  const _LegendRow({
    required this.slice,
    required this.categoryValue,
    required this.active,
    required this.onHover,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final base = Theme.of(context).textTheme.bodySmall;
    return MouseRegion(
      onEnter: (_) => onHover(true),
      onExit: (_) => onHover(false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          padding: const EdgeInsets.symmetric(
              horizontal: kSpace4, vertical: kSpace4),
          decoration: BoxDecoration(
            color: active
                ? cs.primary.withValues(alpha: 0.12)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(kRadius8),
          ),
          child: Row(
            children: [
              AnimatedContainer(
                duration: const Duration(milliseconds: 120),
                width: active ? 10 : 8,
                height: active ? 10 : 8,
                decoration: BoxDecoration(
                  color: slice.color,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: kSpace8),
              Expanded(
                child: Text(
                  slice.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: base?.copyWith(
                    fontWeight: active ? FontWeight.w700 : null,
                    color: active ? cs.primary : null,
                  ),
                ),
              ),
              const SizedBox(width: kSpace4),
              Text(
                formatBytes(slice.value, minUnit: ByteUnit.b),
                style: base?.copyWith(
                  fontWeight: active ? FontWeight.w700 : FontWeight.w600,
                ),
              ),
              const SizedBox(width: kSpace4),
              SizedBox(
                width: 38,
                child: Text(
                  infoPercent(slice.value, categoryValue),
                  textAlign: TextAlign.right,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: base?.copyWith(
                    color: active
                        ? cs.primary
                        : cs.onSurface.withValues(alpha: 0.6),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DonutPainter extends CustomPainter {
  final List<_PieSlice> slices;
  final int? activeIndex;
  final Color background;

  const _DonutPainter(
      {required this.slices, required this.activeIndex, required this.background});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    const activeStroke = 26.0;
    const stroke = 18.0;
    final maxStroke = activeIndex == null ? stroke : activeStroke;
    final radius = math.min(size.width, size.height) / 2 - maxStroke / 2 - 1;
    final rect = Rect.fromCircle(center: center, radius: radius);
    final bgPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = maxStroke
      ..color = background;
    canvas.drawCircle(center, radius, bgPaint);

    final total = slices.fold<int>(0, (a, b) => a + b.value);
    if (total <= 0) return;
    final multi = slices.where((s) => s.value > 0).length > 1;
    final gap = multi ? 0.02 : 0.0;
    final starts = List<double>.filled(slices.length, 0);
    var acc = -math.pi / 2;
    for (var i = 0; i < slices.length; i++) {
      starts[i] = acc;
      acc += math.pi * 2 * (slices[i].value / total);
    }

    void drawSlice(int i, {required bool highlighted}) {
      final s = slices[i];
      if (s.value <= 0) return;
      final sweep = math.pi * 2 * (s.value / total);
      final color = highlighted || activeIndex == null
          ? s.color
          : s.color.withValues(alpha: 0.25);
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = highlighted ? activeStroke : stroke
        ..strokeCap = StrokeCap.butt
        ..color = color;
      final drawSweep = sweep > gap * 2 ? sweep - gap : sweep;
      canvas.drawArc(rect, starts[i], drawSweep, false, paint);
    }

    for (var i = 0; i < slices.length; i++) {
      if (i == activeIndex) continue;
      drawSlice(i, highlighted: false);
    }
    if (activeIndex != null && activeIndex! < slices.length) {
      drawSlice(activeIndex!, highlighted: true);
    }
  }

  @override
  bool shouldRepaint(covariant _DonutPainter oldDelegate) {
    if (oldDelegate.background != background) return true;
    if (oldDelegate.activeIndex != activeIndex) return true;
    if (oldDelegate.slices.length != slices.length) return true;
    for (var i = 0; i < slices.length; i++) {
      if (oldDelegate.slices[i].value != slices[i].value ||
          oldDelegate.slices[i].color != slices[i].color) {
        return true;
      }
    }
    return false;
  }
}

// ---------- 来源环图面板 ----------

class _SourcePiePanel extends StatefulWidget {
  final List<_PieSlice> slices;
  final int grandTotal;

  const _SourcePiePanel({required this.slices, required this.grandTotal});

  @override
  State<_SourcePiePanel> createState() => _SourcePiePanelState();
}

class _SourcePiePanelState extends State<_SourcePiePanel> {
  int? _active;
  bool _pinned = false;

  void _hover(int? idx) {
    if (_pinned) return;
    if (_active != idx) {
      setState(() {
        _active = idx;
      });
    }
  }

  void _tap(int idx) {
    if (_active == idx && _pinned) {
      setState(() {
        _active = null;
        _pinned = false;
      });
    } else {
      setState(() {
        _active = idx;
        _pinned = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final slices = widget.slices;
    final active = _active != null && _active! < slices.length ? _active : null;
    final donut = _Donut(
      slices: slices,
      activeIndex: active,
      centerText: active == null
          ? formatBytes(widget.grandTotal, minUnit: ByteUnit.b)
          : infoPercent(slices[active].value, widget.grandTotal),
      onHover: _hover,
      onTap: _tap,
      sliceAt: _pieSliceAt,
    );
    final legend = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < slices.length; i++)
          _LegendRow(
            slice: slices[i],
            categoryValue: widget.grandTotal,
            active: active == i,
            onHover: (v) => _hover(v ? i : null),
            onTap: () => _tap(i),
          ),
      ],
    );
    return LayoutBuilder(
      builder: (context, c) {
        if (c.maxWidth >= 360) {
          final size = (c.maxWidth * 0.28).clamp(150.0, 220.0).toDouble();
          return Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              SizedBox(width: size, height: size, child: donut),
              const SizedBox(width: kSpace16),
              Expanded(child: legend),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: SizedBox(width: 180, height: 180, child: donut),
            ),
            const SizedBox(height: kSpace12),
            legend,
          ],
        );
      },
    );
  }
}

// ---------- 趋势图 ----------

class _TrendBars extends StatelessWidget {
  final List<String> days;
  final Map<String, Map<TrafficCategory, int>> dayVals;
  final int maxDay;

  const _TrendBars(
      {required this.days, required this.dayVals, required this.maxDay});

  @override
  Widget build(BuildContext context) {
    final base = Theme.of(context).textTheme.bodySmall;
    const barH = 120.0;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          for (final day in days) ...[
            SizedBox(
              width: 28,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    height: barH,
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        for (final c in TrafficCategory.values)
                          if ((dayVals[day]?[c] ?? 0) > 0)
                            Container(
                              height: barH * (dayVals[day]![c]! / maxDay),
                              color: _categoryColors[c],
                            ),
                      ],
                    ),
                  ),
                  const SizedBox(height: kSpace4),
                  Text(day.length >= 10 ? day.substring(5) : day,
                      style: base?.copyWith(fontSize: 10)),
                ],
              ),
            ),
            const SizedBox(width: 4),
          ],
        ],
      ),
    );
  }
}

class _TrendRow extends StatelessWidget {
  final String day;
  final Map<TrafficCategory, int> cats;
  final int maxDay;

  const _TrendRow(
      {required this.day, required this.cats, required this.maxDay});

  @override
  Widget build(BuildContext context) {
    final base = Theme.of(context).textTheme.bodySmall;
    final total = cats.values.fold<int>(0, (a, b) => a + b);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: kSpace4),
      child: Row(
        children: [
          SizedBox(width: 80, child: Text(day, style: base)),
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(kRadius4),
              child: SizedBox(
                height: 8,
                child: Row(
                  children: [
                    for (final c in TrafficCategory.values)
                      if ((cats[c] ?? 0) > 0)
                        Expanded(
                          flex: cats[c]!,
                          child: Container(color: _categoryColors[c]),
                        ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: kSpace8),
          SizedBox(
            width: 72,
            child: Text(formatBytes(total, minUnit: ByteUnit.b),
                textAlign: TextAlign.right, style: base),
          ),
        ],
      ),
    );
  }
}
