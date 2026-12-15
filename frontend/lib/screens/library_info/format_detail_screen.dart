import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../data/local/local_index.dart';
import '../../layout/screen_metrics.dart';
import '../../providers/direct_source_manager.dart';
import '../../utils/duration_format.dart';
import '../../utils/format_bytes.dart';
import '../../widgets/resizable_paginated_table.dart';
import '../../widgets/table_columns.dart';
import '../../widgets/table_mode_toggle.dart';
import 'detail_shared.dart';
import '../../theme/app_spacing.dart';

/// 歌曲信息 → 格式详情：格式分布 + 每种格式的大小/时长聚合。
///
/// 宽屏走表格（与其余子页同一套 [ResizablePaginatedTable]），窄屏回落
/// 条状卡（[CoverageCell]，与总览「格式分布」卡同口径）。
class FormatDetailScreen extends StatefulWidget {
  const FormatDetailScreen({super.key});

  @override
  State<FormatDetailScreen> createState() => _FormatDetailScreenState();
}

class _FormatDetailScreenState extends State<FormatDetailScreen>
    with LibraryInfoTableState<FormatDetailScreen> {
  late final DetailDataLoader<List<FormatDetailRow>> _loader;

  bool _ascending = false;

  /// 当前排序模式（与表头列序号解耦）：0=数量，1=格式名，2=总大小，3=平均时长。
  int _sortMode = 0;

  static const List<TableColumnSpec> _columns = [
    TableColumnSpec(
        id: 'format',
        label: '格式',
        defaultWeight: 120,
        minWeight: 60,
        minWidth: 96,
        rightPadding: 12,
        sortable: true),
    TableColumnSpec(
        id: 'count',
        label: '曲目',
        defaultWeight: 100,
        minWeight: 50,
        minWidth: 76,
        rightPadding: 12,
        align: TextAlign.right,
        sortable: true),
    TableColumnSpec(
        id: 'percent',
        label: '占比',
        defaultWeight: 90,
        minWeight: 44,
        minWidth: 64,
        rightPadding: 12,
        align: TextAlign.right),
    TableColumnSpec(
        id: 'total_size',
        label: '总大小',
        defaultWeight: 110,
        minWeight: 60,
        minWidth: 88,
        rightPadding: 12,
        align: TextAlign.right,
        sortable: true),
    TableColumnSpec(
        id: 'avg_size',
        label: '平均大小',
        defaultWeight: 110,
        minWeight: 60,
        minWidth: 88,
        rightPadding: 12,
        align: TextAlign.right),
    TableColumnSpec(
        id: 'avg_duration',
        label: '平均时长',
        defaultWeight: 100,
        minWeight: 56,
        minWidth: 84,
        rightPadding: 12,
        align: TextAlign.right,
        sortable: true),
    TableColumnSpec(
        id: 'bitrate',
        label: '估算码率',
        defaultWeight: 100,
        minWeight: 56,
        minWidth: 88,
        rightPadding: 0,
        align: TextAlign.right),
  ];

  @override
  void initState() {
    super.initState();
    _loader = DetailDataLoader<List<FormatDetailRow>>(() => context
        .read<DirectSourceManager>()
        .index
        .formatDetailRowsInBackground());
    _loader.onUpdate = () {
      if (mounted) setState(() {});
    };
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    context.watch<DirectSourceManager>();
    // 表格/冻结开关：轻量通道，只重绘不重查。
    watchLibraryInfoView();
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

  @override
  void dispose() {
    unwatchLibraryInfoView();
    super.dispose();
  }

  /// 表头列序号 → 排序模式（只有 格式/曲目/总大小/平均时长 可排）。
  static int _modeOfColumn(int column) => switch (column) {
        0 => 1,
        1 => 0,
        3 => 2,
        5 => 3,
        _ => -1,
      };

  /// 表头当前排序列（无对应可排序列时为 null）。
  int? get _sortedColumn => switch (_sortMode) {
        0 => 1,
        1 => 0,
        2 => 3,
        3 => 5,
        _ => null,
      };

  void _onSortColumn(int column) {
    final mode = _modeOfColumn(column);
    if (mode < 0) return;
    setState(() {
      if (_sortMode == mode) {
        _ascending = !_ascending;
      } else {
        _sortMode = mode;
        // 格式名默认升序，数量/大小/时长默认降序。
        _ascending = mode == 1;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final all = _loader.data;
    if (all == null) {
      return DetailLoadingGuard(
        failed: _loader.failed,
        onRetry: _loader.request,
      );
    }

    final total = all.fold<int>(0, (sum, r) => sum + r.count);
    final rows = all.toList();
    rows.sort((a, b) {
      final int c;
      switch (_sortMode) {
        case 1:
          c = a.format.toLowerCase().compareTo(b.format.toLowerCase());
          break;
        case 2:
          c = a.totalSize.compareTo(b.totalSize);
          break;
        case 3:
          c = a.avgDurationSec.compareTo(b.avgDurationSec);
          break;
        default:
          c = a.count.compareTo(b.count);
      }
      if (c != 0) return _ascending ? c : -c;
      // 同值按格式名兜底，避免顺序抖动。
      return a.format.toLowerCase().compareTo(b.format.toLowerCase());
    });

    final wide = ScreenMetrics.of(context).isWide;
    final showTable = wide && tableEnabled;

    return LibraryInfoPane(
      maxWidth: showTable ? null : kInfoContentMaxWidth,
      toolbar: LibraryDetailToolbar(
        actions: [
          // 排序入口互斥：表格态点表头，卡片态用下拉（卡片只暴露两种）。
          if (!showTable)
            LibrarySortMenu(
              label: '排序',
              value: _sortMode == 1 ? 1 : 0,
              ascending: _ascending,
              options: const [(0, '数量'), (1, '格式名')],
              onSelected: (v) => setState(() {
                if (v == _sortMode) {
                  _ascending = !_ascending;
                } else {
                  _sortMode = v;
                  // 格式名默认升序，数量默认降序。
                  _ascending = v == 1;
                }
              }),
            ),
        ],
        countLabel: '共 $total 首 · ${rows.length} 种格式',
      ),
      child: rows.isEmpty
          ? const Center(child: Text('暂无格式数据'))
          : showTable
              ? _table(rows, total)
              : _cards(rows, total),
    );
  }

  /// 估算码率（kbps）：平均大小 × 8 / 平均时长。无时长返回 null。
  static int? _bitrateOf(FormatDetailRow r) {
    if (r.avgDurationSec <= 0 || r.avgSize <= 0) return null;
    return (r.avgSize * 8 / r.avgDurationSec / 1000).round();
  }

  Widget _table(List<FormatDetailRow> rows, int total) {
    return ResizablePaginatedTable<FormatDetailRow>(
      key: const Key('format-detail-table'),
      tableId: 'library_format_detail',
      columns: _columns,
      rows: rows,
      resetToken: '$_sortMode|$_ascending',
      sortIndex: _sortedColumn,
      sortAscending: _ascending,
      onSortColumn: _onSortColumn,
      padding: const EdgeInsets.symmetric(horizontal: kSpace16),
      rowHeight: 48,
      freezeFirstColumn: freezeEnabled,
      cellBuilder: (context, r, c) {
        final base = Theme.of(context).textTheme.bodySmall;
        final pct = total <= 0 ? 0.0 : (r.count / total).clamp(0.0, 1.0);
        final bitrate = _bitrateOf(r);
        return switch (c) {
          0 => Text(r.format,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: base),
          1 => Text('${r.count}',
              textAlign: TextAlign.right, style: base),
          2 => Text('${(pct * 100).toStringAsFixed(1)}%',
              textAlign: TextAlign.right, style: base),
          3 => Text(formatBytes(r.totalSize),
              textAlign: TextAlign.right, style: base),
          4 => Text(formatBytes(r.avgSize),
              textAlign: TextAlign.right, style: base),
          5 => Text(r.avgDurationSec <= 0
              ? '—'
              : formatDuration(r.avgDurationSec),
              textAlign: TextAlign.right, style: base),
          _ => Text(bitrate == null ? '—' : '$bitrate kbps',
              textAlign: TextAlign.right, style: base),
        };
      },
    );
  }

  Widget _cards(List<FormatDetailRow> rows, int total) {
    return ListView(
      padding: EdgeInsets.fromLTRB(kSpace16, kSpace12, kSpace16,
          kSpace24 + contentBottomInsetOf(context)),
      children: [
        InfoCard(
          title: '格式分布',
          subtitle: '${rows.length} 种格式',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var i = 0; i < rows.length; i++) ...[
                if (i > 0) const SizedBox(height: kSpace12),
                CoverageCell(
                  label: rows[i].format,
                  got: rows[i].count,
                  total: total,
                  lowIsBad: false,
                  valueLabel: infoCountLabel(rows[i].count, total, '首'),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
