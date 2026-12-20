import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../data/local/local_index.dart';
import '../../layout/screen_metrics.dart';
import '../../providers/direct_source_manager.dart';
import '../../utils/play_progress.dart';
import '../../utils/play_stats.dart';
import '../../utils/zh_variant.dart';
import '../../widgets/search_input.dart';
import '../../widgets/resizable_paginated_table.dart';
import '../../widgets/table_columns.dart';
import '../../widgets/table_mode_toggle.dart';
import 'detail_shared.dart';
import '../../theme/app_spacing.dart';

/// 歌曲信息 → 播放数据详情：全部有效歌曲的播放次数、播放时长与长期中位进度。
///
/// 口径：次数 = play_sec / 歌曲时长（见 [playCountOf]），未知时长按 0 次；
/// 长期中位进度为全历史本轮进度直方图的中位数（见 [PlayProgressHistogram]）。
/// 数据入场走后台 isolate（[DetailDataLoader]），宽屏用可拖拽列宽的分页表格
/// （[ResizablePaginatedTable]），窄屏用卡片。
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

  /// 0=歌曲名，1=歌手，2=播放次数，3=播放时长，4=长期中位进度，5=开播次数，
  /// 6=跳过率，7=完播率，8=点播率，9=净完播率，10=播放源。
  int _sortColumn = 2;
  bool _ascending = false;
  final _searchCtrl = TextEditingController();

  static bool _numericColumn(int column) => column >= 2 && column <= 9;

  static const _sortOptions = <(int, String)>[
    (0, '歌曲名'),
    (1, '歌手'),
    (2, '次数'),
    (3, '时长'),
    (4, '长期中位进度'),
    (5, '开播次数'),
    (6, '跳过率'),
    (7, '完播率'),
    (8, '点播率'),
    (9, '净完播率'),
    (10, '源'),
  ];

  static const List<TableColumnSpec> _columns = [
    TableColumnSpec(
        id: 'title',
        label: '歌曲名',
        defaultWeight: 220,
        minWeight: 80,
        minWidth: 160,
        rightPadding: 16,
        sortable: true),
    TableColumnSpec(
        id: 'artist',
        label: '歌手',
        defaultWeight: 160,
        minWeight: 60,
        minWidth: 100,
        rightPadding: 16,
        sortable: true),
    TableColumnSpec(
        id: 'count',
        label: '播放次数',
        defaultWeight: 110,
        minWeight: 50,
        minWidth: 88,
        rightPadding: 16,
        align: TextAlign.right,
        sortable: true),
    TableColumnSpec(
        id: 'play_time',
        label: '播放时长',
        defaultWeight: 110,
        minWeight: 50,
        minWidth: 96,
        rightPadding: 16,
        align: TextAlign.right,
        sortable: true),
    TableColumnSpec(
        id: 'median',
        label: '长期中位进度',
        defaultWeight: 120,
        minWeight: 50,
        minWidth: 110,
        rightPadding: 16,
        align: TextAlign.right,
        sortable: true),
    TableColumnSpec(
        id: 'start_count',
        label: '开播次数',
        defaultWeight: 95,
        minWeight: 46,
        minWidth: 86,
        rightPadding: 16,
        align: TextAlign.right,
        sortable: true),
    TableColumnSpec(
        id: 'skip_rate',
        label: '跳过率',
        defaultWeight: 88,
        minWeight: 44,
        minWidth: 76,
        rightPadding: 16,
        align: TextAlign.right,
        sortable: true),
    TableColumnSpec(
        id: 'complete_rate',
        label: '完播率',
        defaultWeight: 88,
        minWeight: 44,
        minWidth: 76,
        rightPadding: 16,
        align: TextAlign.right,
        sortable: true),
    TableColumnSpec(
        id: 'point_rate',
        label: '点播率',
        defaultWeight: 88,
        minWeight: 44,
        minWidth: 76,
        rightPadding: 16,
        align: TextAlign.right,
        sortable: true),
    TableColumnSpec(
        id: 'net_complete_rate',
        label: '净完播率',
        defaultWeight: 96,
        minWeight: 46,
        minWidth: 82,
        rightPadding: 16,
        align: TextAlign.right,
        sortable: true),
    TableColumnSpec(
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
      if (q.isEmpty) return true;
      final t = zhSearchFold(r.title).toLowerCase().contains(q);
      final a = zhSearchFold(r.artist).toLowerCase().contains(q);
      return t || a;
    }).toList();

    int cmp(PlayDetailRow a, PlayDetailRow b) {
      int c;
      switch (_sortColumn) {
        case 0:
          c = zhDisplay(a.title)
              .toLowerCase()
              .compareTo(zhDisplay(b.title).toLowerCase());
          break;
        case 1:
          c = zhDisplay(a.artist ?? '')
              .toLowerCase()
              .compareTo(zhDisplay(b.artist ?? '').toLowerCase());
          if (c == 0) {
            c = zhDisplay(a.title)
                .toLowerCase()
                .compareTo(zhDisplay(b.title).toLowerCase());
          }
          break;
        case 2:
          c = _countOf(a).compareTo(_countOf(b));
          if (c == 0) c = a.playSec.compareTo(b.playSec);
          if (c == 0) {
            c = zhDisplay(a.title)
                .toLowerCase()
                .compareTo(zhDisplay(b.title).toLowerCase());
          }
          break;
        case 3:
          c = a.playSec.compareTo(b.playSec);
          if (c == 0) c = _countOf(a).compareTo(_countOf(b));
          if (c == 0) {
            c = zhDisplay(a.title)
                .toLowerCase()
                .compareTo(zhDisplay(b.title).toLowerCase());
          }
          break;
        case 4:
          c = (a.medianPercent ?? -1).compareTo(b.medianPercent ?? -1);
          if (c == 0) {
            c = zhDisplay(a.title)
                .toLowerCase()
                .compareTo(zhDisplay(b.title).toLowerCase());
          }
          break;
        case 5:
          c = a.startCount.compareTo(b.startCount);
          if (c == 0) {
            c = zhDisplay(a.title)
                .toLowerCase()
                .compareTo(zhDisplay(b.title).toLowerCase());
          }
          break;
        case 6:
        case 7:
        case 8:
        case 9:
          num valueOf(PlayDetailRow r) {
            final c = r.counters;
            return switch (_sortColumn) {
              6 => c.skipRate ?? double.negativeInfinity,
              7 => c.completeRate ?? double.negativeInfinity,
              8 => c.pointRate ?? double.negativeInfinity,
              _ => c.netCompleteRate ?? double.negativeInfinity,
            };
          }

          c = valueOf(a).compareTo(valueOf(b));
          if (c == 0) {
            c = zhDisplay(a.title)
                .toLowerCase()
                .compareTo(zhDisplay(b.title).toLowerCase());
          }
          break;
        case 10:
        default:
          c = a.sourceKey.toLowerCase().compareTo(b.sourceKey.toLowerCase());
          if (c == 0) {
            c = zhDisplay(a.title)
                .toLowerCase()
                .compareTo(zhDisplay(b.title).toLowerCase());
          }
          break;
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
            icon: Icons.play_circle_outline,
            onChanged: (v) => setState(() => _onlyWithPlay = v),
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

  /// 宽屏分页表格：列序 歌名、歌手、播放次数、播放时长、长期中位进度、播放源。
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
    return switch (column) {
      0 => text(zhDisplay(r.title)),
      1 => text(zhDisplay(r.artist ?? '')),
      2 => text(playCountLabel(r.playSec, r.duration), align: TextAlign.right),
      3 => text(playSecLabel(r.playSec), align: TextAlign.right),
      4 => text(formatMedianProgress(r.medianPercent), align: TextAlign.right),
      5 => text(startCountLabel(r.startCount), align: TextAlign.right),
      6 => text(playRateLabel(r.counters.skipRate), align: TextAlign.right),
      7 => text(playRateLabel(r.counters.completeRate), align: TextAlign.right),
      8 => text(playRateLabel(r.counters.pointRate), align: TextAlign.right),
      9 => text(playRateLabel(r.counters.netCompleteRate),
          align: TextAlign.right),
      _ => text(r.sourceKey),
    };
  }

  /// 窄屏卡片：复用元数据详情页的 `Card + ExpansionTile` 样式。
  Widget _narrowCards(List<PlayDetailRow> rows) {
    final cs = Theme.of(context).colorScheme;
    return ListView.builder(
      padding: EdgeInsets.fromLTRB(kSpace16, kSpace4, kSpace16,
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
              _infoLine('播放次数', playCountLabel(r.playSec, r.duration)),
              _infoLine('播放时长', playSecLabel(r.playSec)),
              _infoLine('长期中位进度', formatMedianProgress(r.medianPercent)),
              _infoLine('开播次数', startCountLabel(r.startCount)),
              _infoLine('跳过率', playRateLabel(r.counters.skipRate)),
              _infoLine('完播率', playRateLabel(r.counters.completeRate)),
              _infoLine('点播率', playRateLabel(r.counters.pointRate)),
              _infoLine('净完播率', playRateLabel(r.counters.netCompleteRate)),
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
