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

/// 歌曲信息 → 元数据详情：精确到每一首歌，各维度“有没有 / 是什么”。
///
/// 过滤：搜索（歌名/歌手/专辑）+ 维度缺失过滤；排序：歌曲名 / 歌手 / 缺失数。
/// 数据入场走后台 isolate（[DetailDataLoader]），宽屏用可拖拽列宽的分页表格
/// （[ResizablePaginatedTable]），窄屏用卡片。
class MetaDetailScreen extends StatefulWidget {
  const MetaDetailScreen({super.key});

  @override
  State<MetaDetailScreen> createState() => _MetaDetailScreenState();
}

class _MetaDetailScreenState extends State<MetaDetailScreen>
    with LibraryInfoTableState<MetaDetailScreen> {
  late final DetailDataLoader<List<MetaDetailRow>> _loader;

  String _query = '';
  String _dimFilter = 'all';
  int _sortMode = 0; // 0=歌曲名，1=歌手，2=缺失数
  bool _ascending = true;
  final _searchCtrl = TextEditingController();

  static const dims = [
    ('meta_read', '已读'),
    ('artist', '歌手'),
    ('album', '专辑'),
    ('album_artist', '专辑歌手'),
    ('genre', '流派'),
    ('track_no', '曲目号'),
    ('year', '年份'),
    ('duration', '时长'),
    ('cover', '封面'),
    ('lyrics', '歌词'),
    ('format', '格式'),
    ('bitrate', '码率'),
  ];

  static const _filters = <(String, String)>[
    ('all', '全部'),
    ('missing_any', '有缺失'),
    ('meta_read', '缺已读元数据'),
    ('artist', '缺歌手'),
    ('album', '缺专辑'),
    ('album_artist', '缺专辑歌手'),
    ('genre', '缺流派'),
    ('track_no', '缺曲目号'),
    ('year', '缺年份'),
    ('duration', '缺时长'),
    ('cover', '缺封面'),
    ('lyrics', '缺歌词'),
    ('format', '缺格式'),
    ('bitrate', '缺码率'),
  ];

  static const _sortOptions = <(int, String)>[
    (0, '歌曲名'),
    (1, '歌手'),
    (2, '缺失数'),
  ];

  /// 宽屏表格的维度列：除歌手（已有独立列）外的 11 维，直接显示值。
  static const wideDims = [
    ('meta_read', '已读'),
    ('album', '专辑'),
    ('album_artist', '专辑歌手'),
    ('genre', '流派'),
    ('track_no', '曲目号'),
    ('year', '年份'),
    ('duration', '时长'),
    ('cover', '封面'),
    ('lyrics', '歌词'),
    ('format', '格式'),
    ('bitrate', '码率'),
  ];

  /// 宽屏表格列：前三列可排序，其余维度直接显示值。
  ///
  /// [TableColumnSpec.minWidth] 是可读下限：仅在可用宽放不下全部下限之和时
  /// 生效（此时转横向滚动），正常宽度下仍按 defaultWeight 铺满。
  static final List<TableColumnSpec> _columns = [
    const TableColumnSpec(
        id: 'title',
        label: '歌曲名',
        defaultWeight: 200,
        minWeight: 70,
        minWidth: 140,
        rightPadding: 12,
        sortable: true),
    const TableColumnSpec(
        id: 'artist',
        label: '歌手',
        defaultWeight: 140,
        minWeight: 50,
        minWidth: 96,
        rightPadding: 12,
        sortable: true),
    const TableColumnSpec(
        id: 'missing',
        label: '缺失数',
        defaultWeight: 80,
        minWeight: 40,
        minWidth: 64,
        rightPadding: 12,
        align: TextAlign.right,
        sortable: true),
    for (final d in wideDims)
      TableColumnSpec(
        id: 'dim_${d.$1}',
        label: d.$2,
        defaultWeight: 90,
        minWeight: 36,
        minWidth: 76,
        rightPadding: 12,
      ),
  ];

  @override
  void initState() {
    super.initState();
    _loader = DetailDataLoader<List<MetaDetailRow>>(() =>
        context.read<DirectSourceManager>().index.metaDetailRowsInBackground());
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

  /// 表头点击：同列切方向；换列时缺失数默认降序，文本列升序。
  void _onHeaderSort(int column) {
    setState(() {
      if (_sortMode == column) {
        _ascending = !_ascending;
      } else {
        _sortMode = column;
        _ascending = column != 2;
      }
    });
  }

  void _onSortSelected(int mode) {
    setState(() {
      if (_sortMode == mode) {
        _ascending = !_ascending;
      } else {
        _sortMode = mode;
        _ascending = mode != 2;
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

    final q = zhSearchFold(_query.trim()).toLowerCase();
    var rows = all.where((r) {
      if (q.isNotEmpty) {
        final hit = zhSearchFold(r.title).toLowerCase().contains(q) ||
            zhSearchFold(r.artist).toLowerCase().contains(q) ||
            zhSearchFold(r.album).toLowerCase().contains(q);
        if (!hit) return false;
      }
      if (_dimFilter == 'all') return true;
      if (_dimFilter == 'missing_any') return r.missingCount > 0;
      return !r.hasDim(_dimFilter);
    }).toList();

    int cmp(MetaDetailRow a, MetaDetailRow b) {
      int c;
      switch (_sortMode) {
        case 1:
          c = zhDisplay(a.artist ?? '')
              .toLowerCase()
              .compareTo(zhDisplay(b.artist ?? '').toLowerCase());
          if (c == 0) {
            c = _cmpTitle(a, b);
          }
          break;
        case 2:
          c = a.missingCount.compareTo(b.missingCount);
          if (c == 0) {
            c = _cmpTitle(a, b);
          }
          break;
        case 0:
        default:
          c = _cmpTitle(a, b);
          break;
      }
      return _ascending ? c : -c;
    }

    rows.sort(cmp);
    // 宽屏（含横屏手机）+ 用户选择表格 → 表格；其余一律卡片。
    final showTable = ScreenMetrics.of(context).isWide && tableEnabled;

    return LibraryInfoPane(
      // 表格态铺满内容区（14 列需要横向空间）；卡片态仍按 1080 居中。
      maxWidth: showTable ? null : kInfoContentMaxWidth,
      toolbar: LibraryDetailToolbar(
        search: SearchInput(
          controller: _searchCtrl,
          hintText: '按歌曲名 / 歌手 / 专辑过滤',
          onChanged: (v) => setState(() => _query = v),
        ),
        actions: [
          LibraryFilterButton<String>(
            label: '筛选',
            value: _dimFilter,
            options: _filters,
            active: _dimFilter != 'all',
            onChanged: (v) => setState(() => _dimFilter = v),
          ),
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
        countLabel: '${rows.length} / ${all.length} 首',
      ),
      child: rows.isEmpty
          ? const Center(child: Text('无匹配歌曲'))
          : showTable
              ? _wideTable(rows)
              : _narrowCards(rows),
    );
  }

  /// 宽屏分页表格：歌曲 / 歌手 / 缺失数（可排序表头）+ 其余 11 维直接显示值。
  /// 缺失值红色显示，有值显示原文；表头列宽可拖拽。
  Widget _wideTable(List<MetaDetailRow> rows) {
    return ResizablePaginatedTable<MetaDetailRow>(
      key: const Key('meta-detail-table'),
      tableId: 'library_meta_detail',
      columns: _columns,
      rows: rows,
      resetToken: '$_sortMode|$_ascending|$_dimFilter|$_query',
      sortIndex: _sortMode,
      sortAscending: _ascending,
      onSortColumn: _onHeaderSort,
      padding: const EdgeInsets.symmetric(horizontal: kSpace16),
      rowHeight: 48,
      freezeFirstColumn: freezeEnabled,
      cellBuilder: _cell,
    );
  }

  Widget _cell(BuildContext context, MetaDetailRow r, int column) {
    final cs = Theme.of(context).colorScheme;
    final base = Theme.of(context).textTheme.bodySmall;
    TextStyle? missingStyle(bool ok) => ok
        ? base
        : base?.copyWith(color: cs.error, fontWeight: FontWeight.w600);
    Widget text(String s,
            {TextStyle? style, TextAlign align = TextAlign.left}) =>
        Text(
          s,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: align,
          style: style ?? base,
        );
    if (column == 0) return text(zhDisplay(r.title));
    if (column == 1) {
      return text(metaDimValue(r, 'artist'), style: missingStyle(r.hasArtist));
    }
    if (column == 2) {
      return text('${r.missingCount}', align: TextAlign.right);
    }
    final d = wideDims[column - 3];
    return text(
      metaDimValue(r, d.$1),
      style: missingStyle(r.hasDim(d.$1)),
    );
  }

  /// 窄屏卡片：标题=歌名，副标题=歌手·专辑·源，展开看 12 维值。
  Widget _narrowCards(List<MetaDetailRow> rows) {
    final cs = Theme.of(context).colorScheme;
    return ListView.builder(
      padding: EdgeInsets.fromLTRB(kSpace16, kSpace12, kSpace16,
          kSpace24 + contentBottomInsetOf(context)),
      itemCount: rows.length,
      itemBuilder: (context, i) {
        final r = rows[i];
        final missing = r.missingCount;
        return Card(
          margin: const EdgeInsets.symmetric(vertical: kSpace4),
          child: ExpansionTile(
            dense: true,
            // 展开态默认画上下分割线（dividerColor），卡片本身已有边界，去掉。
            shape: const Border(),
            collapsedShape: const Border(),
            title: Text(zhDisplay(r.title),
                maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text(
              '${(r.artist == null || r.artist!.isEmpty) ? '未知歌手' : zhDisplay(r.artist!)} · '
              '${(r.album == null || r.album!.isEmpty) ? '未知专辑' : zhDisplay(r.album!)} · '
              '${r.sourceKey}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: Container(
              padding: const EdgeInsets.symmetric(
                  horizontal: kSpace8, vertical: kSpace4),
              decoration: BoxDecoration(
                color: (missing == 0 ? cs.primary : cs.error)
                    .withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(kRadius12),
              ),
              child: Text(
                missing == 0 ? '全齐' : '缺 $missing 项',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: missing == 0 ? cs.primary : cs.error,
                    ),
              ),
            ),
            children: [
              Padding(
                padding:
                    const EdgeInsets.fromLTRB(kSpace16, 0, kSpace16, kSpace12),
                child: LayoutBuilder(
                  builder: (context, c) {
                    const gap = 12.0;
                    final width = (c.maxWidth - gap) / 2 - 0.5;
                    return Wrap(
                      spacing: gap,
                      runSpacing: kSpace12,
                      children: [
                        for (final d in dims)
                          SizedBox(
                            width: width,
                            child: _DimCell(
                              label: d.$2,
                              value: _dimValue(r, d.$1),
                              ok: r.hasDim(d.$1),
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  String _dimValue(MetaDetailRow r, String dim) => metaDimValue(r, dim);
}

/// 窄屏卡片里的维度格：标签上、值下。
class _DimCell extends StatelessWidget {
  final String label;
  final String value;
  final bool ok;

  const _DimCell({
    required this.label,
    required this.value,
    required this.ok,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: text.labelSmall?.copyWith(
            color: cs.onSurface.withValues(alpha: 0.55),
          ),
        ),
        const SizedBox(height: kSpace4),
        Text(
          value,
          style: text.bodySmall?.copyWith(
            color: ok ? null : cs.error,
            fontWeight: ok ? null : FontWeight.w600,
          ),
        ),
      ],
    );
  }
}

/// 维度展示值：文本空/数字缺 → `缺失`（卡片与宽屏表格共用）。
String metaDimValue(MetaDetailRow r, String dim) => switch (dim) {
      'meta_read' => r.metaRead ? '已读' : '待读取',
      'artist' => metaText(r.artist),
      'album' => metaText(r.album),
      'album_artist' => metaText(r.albumArtist),
      'genre' => metaText(r.genre),
      'track_no' => r.trackNo?.toString() ?? '缺失',
      'year' => r.year?.toString() ?? '缺失',
      'duration' =>
        r.duration != null && r.duration! > 0 ? '${r.duration} 秒' : '缺失',
      'cover' => r.hasCover ? '有' : '缺失',
      'lyrics' => r.hasLyrics ? '有' : '缺失',
      'format' => metaText(r.format),
      'bitrate' => r.bitrateEstimable ? '可估算' : '缺失',
      _ => '',
    };

String metaText(String? s) => (s == null || s.isEmpty) ? '缺失' : zhDisplay(s);

int _cmpTitle(MetaDetailRow a, MetaDetailRow b) => zhDisplay(a.title)
    .toLowerCase()
    .compareTo(zhDisplay(b.title).toLowerCase());
