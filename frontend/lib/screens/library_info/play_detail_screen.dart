import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../data/local/local_index.dart';
import '../../layout/screen_metrics.dart';
import '../../models/play_stat_metric.dart';
import '../../providers/direct_source_manager.dart';
import '../../utils/format_bytes.dart';
import '../../utils/play_progress.dart';
import '../../utils/play_stats.dart';
import '../../utils/zh_variant.dart';
import '../../widgets/app_icons.dart';
import '../../widgets/search_input.dart';
import '../../widgets/resizable_paginated_table.dart';
import '../../widgets/table_columns.dart';
import '../../widgets/table_mode_toggle.dart';
import 'detail_shared.dart';
import '../../theme/app_spacing.dart';

/// 播放数据详情展示的指标（按统一顺序剔除不在此页的权重/歌曲时长）。
final List<PlayStatMetric> _detailMetrics = [
  for (final m in PlayStatMetric.values)
    if (m != PlayStatMetric.weight && m != PlayStatMetric.duration) m,
];
const int _detailStatsStart = 2;
final int _detailTrafficColumn = _detailStatsStart + _detailMetrics.length;
final int _detailSourceColumn = _detailTrafficColumn + 1;
int _detailColumnOf(PlayStatMetric m) =>
    _detailStatsStart + _detailMetrics.indexOf(m);

/// 歌曲信息 → 播放数据详情：全部有效歌曲的播放统计、排序与筛选。

class PlayDetailScreen extends StatefulWidget {
  const PlayDetailScreen({super.key});

  @override
  State<PlayDetailScreen> createState() => _PlayDetailScreenState();
}

class _PlayDetailScreenState extends State<PlayDetailScreen>
    with LibraryInfoTableState<PlayDetailScreen> {
  late final DetailDataLoader<List<PlayDetailRow>> _loader;

  String _query = '';
  bool _onlyWithPlay = false;
  bool _onlyWithTraffic = false;

  /// 0=歌曲名，1=歌手，中间按 [_detailMetrics] 统一顺序，末尾为播放源。
  int _sortColumn = _detailColumnOf(PlayStatMetric.playCount);
  bool _ascending = false;
  final _searchCtrl = TextEditingController();

  static bool _numericColumn(int column) =>
      column >= _detailStatsStart && column < _detailSourceColumn;

  static final List<(int, String)> _sortOptions = [
    (0, '歌曲名'),
    (1, '歌手'),
    for (var i = 0; i < _detailMetrics.length; i++)
      (_detailStatsStart + i, _detailMetrics[i].shortLabel),
    (_detailTrafficColumn, '流量'),
    (_detailSourceColumn, '源'),
  ];

  static TableColumnSpec _statColumn(PlayStatMetric m) {
    final (id, defaultWeight, minWeight, minWidth) = switch (m) {
      PlayStatMetric.startCount => ('start_count', 95.0, 46.0, 86.0),
      PlayStatMetric.playCount => ('count', 110.0, 50.0, 88.0),
      PlayStatMetric.playTime => ('play_time', 110.0, 50.0, 96.0),
      PlayStatMetric.avgProgress => ('average', 120.0, 50.0, 110.0),
      PlayStatMetric.progress => ('median', 120.0, 50.0, 110.0),
      PlayStatMetric.skipRate => ('skip_rate', 88.0, 44.0, 76.0),
      PlayStatMetric.completeRate => ('complete_rate', 88.0, 44.0, 76.0),
      PlayStatMetric.pointRate => ('point_rate', 88.0, 44.0, 76.0),
      PlayStatMetric.netCompleteRate => ('net_complete_rate', 96.0, 46.0, 82.0),
      _ => ('stat', 100.0, 50.0, 80.0),
    };
    return TableColumnSpec(
      id: id,
      label: m.detailLabel,
      defaultWeight: defaultWeight,
      minWeight: minWeight,
      minWidth: minWidth,
      rightPadding: 16,
      align: TextAlign.right,
      sortable: true,
    );
  }

  static final List<TableColumnSpec> _columns = [
    const TableColumnSpec(
        id: 'title',
        label: '歌曲名',
        defaultWeight: 220,
        minWeight: 80,
        minWidth: 160,
        rightPadding: 16,
        sortable: true),
    const TableColumnSpec(
        id: 'artist',
        label: '歌手',
        defaultWeight: 160,
        minWeight: 60,
        minWidth: 100,
        rightPadding: 16,
        sortable: true),
    for (final m in _detailMetrics) _statColumn(m),
    const TableColumnSpec(
        id: 'traffic',
        label: '流量',
        defaultWeight: 100,
        minWeight: 50,
        minWidth: 80,
        rightPadding: 16,
        align: TextAlign.right,
        sortable: true),
    const TableColumnSpec(
        id: 'source',
        label: '播放源',
        defaultWeight: 160,
        minWeight: 60,
        minWidth: 100,
        rightPadding: 0,
        sortable: true),
  ];

  @override
  void initState() {
    super.initState();
    _loader = DetailDataLoader<List<PlayDetailRow>>(() =>
        context.read<DirectSourceManager>().index.playDetailRowsInBackground());
    _loader.onUpdate = () {
      if (mounted) setState(() {});
    };
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 登记索引依赖：扫描/元数据写入等数据变更通知 → 重跑后台查询。
    context.watch<DirectSourceManager>();
    // 表格/冻结开关：轻量通道，只重绘不重查。
    watchLibraryInfoView();
    _scheduleLoad();
  }

  bool _loadScheduled = false;
  void _scheduleLoad() {
    if (_loadScheduled) return;
    _loadScheduled = true;
    // 首帧后再查：首帧只出页面框架，重查询不冻入场。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadScheduled = false;
      if (mounted) _loader.request();
    });
  }

  @override
  void dispose() {
    unwatchLibraryInfoView();
    _searchCtrl.dispose();
    super.dispose();
  }

  /// 表头点击：同列切方向；换列时数值列默认降序，文本列升序。
  void _onHeaderSort(int column) {
    setState(() {
      if (_sortColumn == column) {
        _ascending = !_ascending;
      } else {
        _sortColumn = column;
        _ascending = !_numericColumn(column);
      }
    });
  }

  void _onSortSelected(int mode) {
    setState(() {
      if (_sortColumn == mode) {
        _ascending = !_ascending;
      } else {
        _sortColumn = mode;
        // 数值列默认降序，文本列默认升序。
        _ascending = !_numericColumn(mode);
      }
    });
  }

  static double _countOf(PlayDetailRow r) {
    if (r.playSec <= 0) return 0;
    final d = r.duration;
    if (d == null || d <= 0) return 0;
    return r.playSec / d;
  }

  static String _metricText(PlayDetailRow r, PlayStatMetric m) => switch (m) {
        PlayStatMetric.startCount => startCountLabel(r.startCount),
        PlayStatMetric.playCount => playCountLabel(r.playSec, r.duration),
        PlayStatMetric.playTime => playSecLabel(r.playSec),
        PlayStatMetric.avgProgress => formatProgressPercent(r.averagePercent),
        PlayStatMetric.progress => formatProgressPercent(r.medianPercent),
        PlayStatMetric.skipRate => playRateLabel(r.counters.skipRate),
        PlayStatMetric.completeRate => playRateLabel(r.counters.completeRate),
        PlayStatMetric.pointRate => playRateLabel(r.counters.pointRate),
        PlayStatMetric.netCompleteRate =>
          playRateLabel(r.counters.netCompleteRate),
        _ => '—',
      };

  static num _metricSortValue(PlayDetailRow r, PlayStatMetric m) => switch (m) {
        PlayStatMetric.startCount => r.startCount,
        PlayStatMetric.playCount => _countOf(r),
        PlayStatMetric.playTime => r.playSec,
        PlayStatMetric.avgProgress =>
          r.averagePercent ?? double.negativeInfinity,
        PlayStatMetric.progress => r.medianPercent ?? double.negativeInfinity,
        PlayStatMetric.skipRate =>
          r.counters.skipRate ?? double.negativeInfinity,
        PlayStatMetric.completeRate =>
          r.counters.completeRate ?? double.negativeInfinity,
        PlayStatMetric.pointRate =>
          r.counters.pointRate ?? double.negativeInfinity,
        PlayStatMetric.netCompleteRate =>
          r.counters.netCompleteRate ?? double.negativeInfinity,
        _ => 0,
      };

  @override
  Widget build(BuildContext context) {
    final all = _loader.data;
    if (all == null) {
      return DetailLoadingGuard(
        failed: _loader.failed,
        onRetry: _loader.request,
      );
    }
    var totalSec = 0;
    var totalCount = 0.0;
    for (final r in all) {
      totalSec += r.playSec;
      totalCount += _countOf(r);
    }

    final q = zhSearchFold(_query.trim()).toLowerCase();
    var rows = all.where((r) {
      if (_onlyWithPlay && r.playSec <= 0) return false;
      if (_onlyWithTraffic && r.trafficBytes <= 0) return false;
      if (q.isEmpty) return true;
      final t = zhSearchFold(r.title).toLowerCase().contains(q);
      final a = zhSearchFold(r.artist).toLowerCase().contains(q);
      return t || a;
    }).toList();

    int cmp(PlayDetailRow a, PlayDetailRow b) {
      int c;
      if (_sortColumn == 0) {
        c = zhDisplay(a.title)
            .toLowerCase()
            .compareTo(zhDisplay(b.title).toLowerCase());
      } else if (_sortColumn == 1) {
        c = zhDisplay(a.artist ?? '')
            .toLowerCase()
            .compareTo(zhDisplay(b.artist ?? '').toLowerCase());
      } else if (_sortColumn == _detailSourceColumn) {
        c = a.sourceKey.toLowerCase().compareTo(b.sourceKey.toLowerCase());
      } else if (_sortColumn == _detailTrafficColumn) {
        c = a.trafficBytes.compareTo(b.trafficBytes);
      } else {
        final m = _detailMetrics[_sortColumn - _detailStatsStart];
        c = _metricSortValue(a, m).compareTo(_metricSortValue(b, m));
      }
      if (c == 0 && _sortColumn != 0) {
        c = zhDisplay(a.title)
            .toLowerCase()
            .compareTo(zhDisplay(b.title).toLowerCase());
      }
      return _ascending ? c : -c;
    }

    rows.sort(cmp);
    // 宽屏（含横屏手机）+ 用户选择表格 → 表格；其余一律卡片。
    final showTable = ScreenMetrics.of(context).isWide && tableEnabled;

    // 总览播放数据放在动作行的右侧（原先独占一行左上角）；有搜索/筛选时
    // 前置「过滤后 / 全部」，这样计数信息不会因为合并而丢失。
    final totals = '累计 ${totalCount.toStringAsFixed(1)} 次 · '
        '${playSecLabel(totalSec)}';
    final countLabel = rows.length == all.length
        ? '共 ${all.length} 首 · $totals'
        : '${rows.length} / ${all.length} 首 · $totals';

    return LibraryInfoPane(
      // 表格态铺满内容区；卡片态仍按 1080 居中。
      maxWidth: showTable ? null : kInfoContentMaxWidth,
      toolbar: LibraryDetailToolbar(
        search: SearchInput(
          controller: _searchCtrl,
          hintText: '按歌曲名 / 歌手过滤',
          onChanged: (v) => setState(() => _query = v),
        ),
        actions: [
          LibraryTogglePill(
            label: '仅看有播放',
            selected: _onlyWithPlay,
            appIcon: AppIconData.playCircleOutline,
            onChanged: (v) => setState(() => _onlyWithPlay = v),
          ),
          LibraryTogglePill(
            label: '仅看有流量',
            selected: _onlyWithTraffic,
            icon: Icons.data_usage,
            onChanged: (v) => setState(() => _onlyWithTraffic = v),
          ),
          // 排序入口互斥：表格态点表头，卡片态用下拉。
          if (!showTable)
            LibrarySortMenu(
              label: '排序',
              value: _sortColumn,
              ascending: _ascending,
              options: _sortOptions,
              onSelected: _onSortSelected,
            ),
        ],
        countLabel: countLabel,
      ),
      child: rows.isEmpty
          ? const Center(child: Text('无匹配歌曲'))
          : showTable
              ? _wideTable(rows)
              : _narrowCards(rows),
    );
  }

  /// 宽屏分页表格：列序 歌名/歌手 → 统一播放指标顺序 → 播放源。
  ///
  /// 只构建当前页若干行；表头列宽可拖拽（与歌曲表共用同一套表头核心）。
  Widget _wideTable(List<PlayDetailRow> rows) {
    return ResizablePaginatedTable<PlayDetailRow>(
      key: const Key('play-detail-table'),
      tableId: 'library_play_detail',
      columns: _columns,
      rows: rows,
      resetToken: '$_sortColumn|$_ascending|$_onlyWithPlay|$_query',
      sortIndex: _sortColumn,
      sortAscending: _ascending,
      onSortColumn: _onHeaderSort,
      padding: const EdgeInsets.symmetric(horizontal: kSpace16),
      rowHeight: 48,
      freezeFirstColumn: freezeEnabled,
      cellBuilder: _cell,
    );
  }

  Widget _cell(BuildContext context, PlayDetailRow r, int column) {
    final base = Theme.of(context).textTheme.bodySmall;
    Widget text(String s, {TextAlign align = TextAlign.left}) => Text(
          s,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: align,
          style: base,
        );
    if (column == 0) return text(zhDisplay(r.title));
    if (column == 1) return text(zhDisplay(r.artist ?? ''));
    if (column == _detailTrafficColumn) {
      return text(formatBytes(r.trafficBytes, minUnit: ByteUnit.b, zero: '—'),
          align: TextAlign.right);
    }
    if (column == _detailSourceColumn) return text(r.sourceKey);
    final metric = _detailMetrics[column - _detailStatsStart];
    return text(_metricText(r, metric), align: TextAlign.right);
  }

  /// 窄屏卡片：复用元数据详情页的 `Card + ExpansionTile` 样式。
  Widget _narrowCards(List<PlayDetailRow> rows) {
    final cs = Theme.of(context).colorScheme;
    return ListView.builder(
      padding: EdgeInsets.fromLTRB(kSpace16, kSpace12, kSpace16,
          kSpace24 + contentBottomInsetOf(context)),
      itemCount: rows.length,
      itemBuilder: (context, i) {
        final r = rows[i];
        final played = r.playSec > 0;
        final artist = (r.artist == null || r.artist!.isEmpty)
            ? '未知歌手'
            : zhDisplay(r.artist!);
        return Card(
          margin: const EdgeInsets.symmetric(vertical: kSpace4),
          child: ExpansionTile(
            dense: true,
            // 展开态默认画上下分割线（dividerColor），卡片本身已有边界，去掉。
            shape: const Border(),
            collapsedShape: const Border(),
            title: Text(zhDisplay(r.title),
                maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text('$artist · ${r.sourceKey}',
                maxLines: 1, overflow: TextOverflow.ellipsis),
            trailing: Container(
              padding: const EdgeInsets.symmetric(
                  horizontal: kSpace8, vertical: kSpace4),
              decoration: BoxDecoration(
                color:
                    (played ? cs.primary : cs.outline).withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(kRadius12),
              ),
              child: Text(
                playCountLabel(r.playSec, r.duration),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: played ? cs.primary : cs.outline,
                      fontWeight: FontWeight.w600,
                    ),
              ),
            ),
            children: [
              for (final m in _detailMetrics)
                _infoLine(m.detailLabel, _metricText(r, m)),
              _infoLine('流量',
                  formatBytes(r.trafficBytes, minUnit: ByteUnit.b, zero: '—')),
              _infoLine('播放源', r.sourceKey),
              _infoLine(
                  '歌曲时长',
                  r.duration != null && r.duration! > 0
                      ? '${r.duration} 秒'
                      : '未知'),
            ],
          ),
        );
      },
    );
  }

  Widget _infoLine(String label, String value) =>
      DetailInfoRow(label: label, value: value, labelWidth: 110);
}
