import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'package:provider/provider.dart';

import '../../data/local/local_index.dart';
import '../../layout/screen_metrics.dart';
import '../../providers/direct_source_manager.dart';
import '../../utils/zh_variant.dart';
import '../../widgets/search_input.dart';
import '../../widgets/resizable_paginated_table.dart';
import '../../widgets/table_columns.dart';
import '../../widgets/table_mode_toggle.dart';
import 'detail_shared.dart';
import '../../theme/app_spacing.dart';

/// 歌曲信息 → 歌手详情：解析状态 + 关系/展开进度（与总览同口径）。
///
/// 宽屏走表格（每个歌手身份一行），窄屏保留原有两张汇总卡。
class ArtistDetailScreen extends StatefulWidget {
  const ArtistDetailScreen({super.key});

  @override
  State<ArtistDetailScreen> createState() => _ArtistDetailScreenState();
}

class _ArtistDetailScreenState extends State<ArtistDetailScreen>
    with LibraryInfoTableState<ArtistDetailScreen> {
  late final DetailDataLoader<List<ArtistDetailRow>> _loader;

  String _query = '';
  final _searchCtrl = TextEditingController();

  /// 0=曲目数，1=歌手名，2=状态
  int _sortMode = 0;
  bool _ascending = false;

  static const List<TableColumnSpec> _columns = [
    TableColumnSpec(
        id: 'name',
        label: '歌手',
        defaultWeight: 220,
        minWeight: 80,
        minWidth: 150,
        rightPadding: 12,
        sortable: true),
    TableColumnSpec(
        id: 'type',
        label: '类型',
        defaultWeight: 100,
        minWeight: 44,
        minWidth: 76,
        rightPadding: 12),
    TableColumnSpec(
        id: 'status',
        label: '解析状态',
        defaultWeight: 130,
        minWeight: 60,
        minWidth: 96,
        rightPadding: 12,
        sortable: true),
    TableColumnSpec(
        id: 'songs',
        label: '曲目',
        defaultWeight: 100,
        minWeight: 50,
        minWidth: 72,
        rightPadding: 12,
        align: TextAlign.right,
        sortable: true),
    TableColumnSpec(
        id: 'resolved',
        label: '最近解析',
        defaultWeight: 150,
        minWeight: 70,
        minWidth: 110,
        rightPadding: 0,
        align: TextAlign.right),
  ];

  static const _statusLabels = <String, String>{
    'resolved': '已解析',
    'ambiguous': '待确认',
    'local': '未命中',
    'pending': '待解析',
  };

  static String statusLabel(String status) =>
      _statusLabels[status] ?? status;

  @override
  void initState() {
    super.initState();
    _loader = DetailDataLoader<List<ArtistDetailRow>>(() => context
        .read<DirectSourceManager>()
        .index
        .artistDetailRowsInBackground());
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
    _searchCtrl.dispose();
    super.dispose();
  }

  /// 表头列序号 → 排序模式（只有 歌手/状态/曲目 可排）。
  static int? _modeOfColumn(int column) => switch (column) {
        0 => 1,
        2 => 2,
        3 => 0,
        _ => null,
      };

  int? get _sortedColumn => switch (_sortMode) {
        0 => 3,
        1 => 0,
        2 => 2,
        _ => null,
      };

  void _onSortColumn(int column) {
    final mode = _modeOfColumn(column);
    if (mode == null) return;
    setState(() {
      if (_sortMode == mode) {
        _ascending = !_ascending;
      } else {
        _sortMode = mode;
        // 歌手名默认升序，状态/曲目数默认降序。
        _ascending = mode == 1;
      }
    });
  }

  void _onSortSelected(int mode) {
    setState(() {
      if (_sortMode == mode) {
        _ascending = !_ascending;
      } else {
        _sortMode = mode;
        _ascending = mode == 1;
      }
    });
  }

  static const _sortOptions = <(int, String)>[
    (0, '曲目数'),
    (1, '歌手名'),
    (2, '状态'),
  ];

  @override
  Widget build(BuildContext context) {
    final all = _loader.data;
    if (all == null) {
      return DetailLoadingGuard(
        failed: _loader.failed,
        onRetry: _loader.request,
      );
    }

    final wide = ScreenMetrics.of(context).isWide;
    final showTable = wide && tableEnabled;

    // 汇总卡用汇总统计（与总览同口径），逐行表格用明细查询。
    final index = context.watch<DirectSourceManager>().index;
    final stats = index.artistStats();
    final total = stats['total'] ?? 0;

    if (total <= 0) {
      return const Center(child: Text('暂无歌手数据'));
    }

    final q = zhSearchFold(_query.trim()).toLowerCase();
    var rows = all.where((r) {
      if (q.isEmpty) return true;
      return zhSearchFold(r.displayName).toLowerCase().contains(q);
    }).toList();

    rows.sort((a, b) {
      final int c;
      switch (_sortMode) {
        case 1:
          c = zhDisplay(a.displayName)
              .toLowerCase()
              .compareTo(zhDisplay(b.displayName).toLowerCase());
          break;
        case 2:
          c = statusLabel(a.status).compareTo(statusLabel(b.status));
          break;
        default:
          c = a.songCount.compareTo(b.songCount);
      }
      if (c != 0) return _ascending ? c : -c;
      return zhDisplay(a.displayName)
          .toLowerCase()
          .compareTo(zhDisplay(b.displayName).toLowerCase());
    });

    return LibraryInfoPane(
      maxWidth: showTable ? null : kInfoContentMaxWidth,
      toolbar: LibraryDetailToolbar(
        search: SearchInput(
          controller: _searchCtrl,
          hintText: '按歌手名过滤',
          onChanged: (v) => setState(() => _query = v),
        ),
        actions: [
          // 排序入口互斥：表格态点表头，卡片态用下拉。
          if (!showTable)
            LibrarySortMenu(
              label: '排序',
              value: _sortMode,
              ascending: _ascending,
              options: _sortOptions,
              onSelected: _onSortSelected,
            ),
        ],
        countLabel: '${rows.length} / ${all.length} 个身份',
      ),
      child: showTable ? _table(rows) : _cards(stats, total),
    );
  }

  Widget _table(List<ArtistDetailRow> rows) {
    return ResizablePaginatedTable<ArtistDetailRow>(
      key: const Key('artist-detail-table'),
      tableId: 'library_artist_detail',
      columns: _columns,
      rows: rows,
      resetToken: '$_sortMode|$_ascending|$_query',
      sortIndex: _sortedColumn,
      sortAscending: _ascending,
      onSortColumn: _onSortColumn,
      padding: const EdgeInsets.symmetric(horizontal: kSpace16),
      rowHeight: 48,
      freezeFirstColumn: freezeEnabled,
      cellBuilder: (context, r, c) {
        final base = Theme.of(context).textTheme.bodySmall;
        final cs = Theme.of(context).colorScheme;
        final name = zhDisplay(r.displayName);
        final status = statusLabel(r.status);
        return switch (c) {
          0 => Text(name,
              maxLines: 1, overflow: TextOverflow.ellipsis, style: base),
          1 => Text(_typeLabel(r.type),
              maxLines: 1, overflow: TextOverflow.ellipsis, style: base),
          2 => Align(
              alignment: Alignment.centerLeft,
              child: _StatusBadge(status: r.status, label: status, cs: cs),
            ),
          3 => Text('${r.songCount}',
              textAlign: TextAlign.right, style: base),
          _ => Text(_formatEpoch(r.resolvedAtEpoch),
              textAlign: TextAlign.right, style: base),
        };
      },
    );
  }

  static String _typeLabel(String type) => switch (type) {
        'person' => '个人',
        'group' => '组合',
        'orchestra' => '乐团',
        'choir' => '合唱团',
        _ => type.isEmpty ? '—' : type,
      };

  static String _formatEpoch(int epoch) {
    if (epoch <= 0) return '—';
    final dt = DateTime.fromMillisecondsSinceEpoch(epoch * 1000);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${dt.year}-${two(dt.month)}-${two(dt.day)} '
        '${two(dt.hour)}:${two(dt.minute)}';
  }

  /// 窄屏保留原有汇总卡（解析状态 + 关系与展开），与总览同一口径。
  Widget _cards(Map<String, int> stats, int total) {
    final mapped = stats['mapped'] ?? 0;
    final withArtist = stats['withArtist'] ?? 0;
    final statusItems = [
      CoverageItem('已解析', stats['resolved'] ?? 0,
          valueLabel: infoCountLabel(stats['resolved'] ?? 0, total, '个')),
      CoverageItem('待确认', stats['ambiguous'] ?? 0,
          valueLabel: infoCountLabel(stats['ambiguous'] ?? 0, total, '个')),
      CoverageItem('未命中', stats['local'] ?? 0,
          valueLabel: infoCountLabel(stats['local'] ?? 0, total, '个')),
      CoverageItem('待解析', stats['pending'] ?? 0,
          valueLabel: infoCountLabel(stats['pending'] ?? 0, total, '个')),
    ];

    final statusCard = InfoCard(
      title: '解析状态',
      subtitle: '共 $total 个歌手身份',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CoverageGrid(items: statusItems, total: total, lowIsBad: false),
          const SizedBox(height: kSpace12),
          CoverageCell(
            label: '歌曲映射',
            got: mapped,
            total: withArtist,
            valueLabel: '$mapped / $withArtist 首 · '
                '${infoPercent(mapped, withArtist)}',
          ),
        ],
      ),
    );

    final relationCard = InfoCard(
      title: '关系与展开',
      child: Column(
        children: [
          _MetricRow(label: '成员关系', value: '${stats['members'] ?? 0} 条'),
          const Divider(height: 20),
          _MetricRow(
              label: '已展开组合', value: '${stats['expanded'] ?? 0} 个'),
          const Divider(height: 20),
          _MetricRow(
            label: '回落组合',
            value: '${stats['fallback'] ?? 0} 个',
            hint: '展开后没有成员，歌手页显示组合本身',
          ),
        ],
      ),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final available = math.max(
          0.0,
          math.min(constraints.maxWidth, kInfoContentMaxWidth) - 32,
        );
        final twoCol = available >= kInfoTwoColumnMinWidth;
        final half = (available - kInfoCardGap) / 2;
        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(
              kSpace16, kSpace12, kSpace16, kSpace24),
          child: twoCol
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(width: half, child: statusCard),
                    const SizedBox(width: kInfoCardGap),
                    SizedBox(width: half, child: relationCard),
                  ],
                )
              : Column(
                  children: [
                    statusCard,
                    const SizedBox(height: kInfoCardGap),
                    relationCard,
                  ],
                ),
        );
      },
    );
  }
}

/// 解析状态徽标：色 + 文字双通道，不单靠颜色。
class _StatusBadge extends StatelessWidget {
  final String status;
  final String label;
  final ColorScheme cs;

  const _StatusBadge({
    required this.status,
    required this.label,
    required this.cs,
  });

  @override
  Widget build(BuildContext context) {
    final (fg, bg) = switch (status) {
      'resolved' => (cs.primary, cs.primary.withValues(alpha: 0.12)),
      'ambiguous' => (const Color(0xFF8A4E00), const Color(0x1F8A4E00)),
      _ => (cs.onSurfaceVariant, cs.onSurfaceVariant.withValues(alpha: 0.12)),
    };
    return Container(
      height: 20,
      padding: const EdgeInsets.symmetric(horizontal: kSpace8),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(kRadius8),
      ),
      alignment: Alignment.center,
      child: Text(
        label,
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: fg,
              fontWeight: FontWeight.w600,
              fontSize: 11,
            ),
      ),
    );
  }
}

class _MetricRow extends StatelessWidget {
  final String label;
  final String value;
  final String? hint;

  const _MetricRow({
    required this.label,
    required this.value,
    this.hint,
  });

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: text.bodyMedium),
              if (hint != null) ...[
                const SizedBox(height: kSpace4),
                Text(
                  hint!,
                  style: text.bodySmall?.copyWith(
                    color: cs.onSurface.withValues(alpha: 0.55),
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(width: kSpace12),
        Text(
          value,
          style: text.titleMedium?.copyWith(
            fontWeight: FontWeight.w600,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }
}
