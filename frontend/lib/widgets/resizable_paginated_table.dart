import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../data/local/table_column_weights.dart';
import '../layout/screen_metrics.dart' show contentBottomInsetOf;
import '../providers/direct_source_manager.dart';
import 'resizable_table_header.dart';
import 'table_columns.dart';
import '../theme/app_spacing.dart';
import '../theme/app_surfaces.dart';

/// 通用「可拖拽列宽 + 分页」表格（元数据 / 播放 / 格式 / 歌手 / 总览共用）。
///
/// - 列宽：默认自适应，用户拖动表头分隔线改权重；双击恢复默认；按 [tableId]
///   持久化到 AppSettings。
/// - 分页：只构建当前页行，行高固定；[paginated] 为 false 时全量渲染。
/// - 排序：表头只负责发出列下标，升/降语义由页面决定。
/// - 宽度不足：可用宽 < 各列 [TableColumnSpec.minWidth] 之和时转横向滚动，
///   此时各列按 minWidth 固定排布；[freezeFirstColumn] 让首列停在左侧。
/// - 宽度充足：一律按权重 flex 铺满，**不做像素定宽**。
class ResizablePaginatedTable<T> extends StatefulWidget {
  final String tableId;
  final List<TableColumnSpec> columns;
  final List<T> rows;

  /// 排序/过滤/搜索变化时传一个新值，表格会回到第 1 页。
  final Object? resetToken;

  /// 当前排序列下标；null = 无排序列（表头不画箭头）。
  final int? sortIndex;
  final bool sortAscending;
  final ValueChanged<int> onSortColumn;

  final Widget Function(BuildContext context, T row, int column) cellBuilder;

  final double rowHeight;
  final EdgeInsets padding;
  final int initialRowsPerPage;
  final List<int> rowsPerPageOptions;

  /// 是否启用分页条。总览这类行数固定的短表传 false。
  final bool paginated;

  /// 横向滚动时首列是否冻结在左侧。
  final bool freezeFirstColumn;

  /// 强制表格最小总宽（像素）。null = 用各列 [TableColumnSpec.minWidth] 之和。
  final double? minTableWidth;

  /// 固定表头高度。
  final double headerHeight;

  const ResizablePaginatedTable({
    super.key,
    required this.tableId,
    required this.columns,
    required this.rows,
    required this.resetToken,
    required this.sortIndex,
    required this.sortAscending,
    required this.onSortColumn,
    required this.cellBuilder,
    this.rowHeight = 48,
    this.padding = const EdgeInsets.symmetric(horizontal: kSpace16),
    this.initialRowsPerPage = 25,
    this.rowsPerPageOptions = const [15, 25, 50, 100],
    this.paginated = true,
    this.freezeFirstColumn = false,
    this.minTableWidth,
    this.headerHeight = 44,
  });

  @override
  State<ResizablePaginatedTable<T>> createState() =>
      _ResizablePaginatedTableState<T>();
}

class _ResizablePaginatedTableState<T>
    extends State<ResizablePaginatedTable<T>> {
  List<double> _weights = const [];
  bool _weightsLoaded = false;
  late int _rowsPerPage = widget.initialRowsPerPage;
  int _page = 0;

  /// 表头与表体各自的横向控制器（一个 controller 不能同时驱动两个滚动视图）。
  /// 二者靠 [_link] 双向同步，用户滚动任一侧另一侧跟手。
  final ScrollController _headerCtrl = ScrollController();
  final ScrollController _bodyCtrl = ScrollController();
  bool _syncing = false;

  @override
  void initState() {
    super.initState();
    TableColumnWeightsRevision.instance.addListener(_reloadWeights);
    _headerCtrl.addListener(() => _link(_headerCtrl, _bodyCtrl));
    _bodyCtrl.addListener(() => _link(_bodyCtrl, _headerCtrl));
  }

  void _link(ScrollController from, ScrollController to) {
    if (_syncing || !to.hasClients || !from.hasClients) return;
    if ((to.offset - from.offset).abs() < 0.5) return;
    _syncing = true;
    to.jumpTo(from.offset.clamp(0, to.position.maxScrollExtent));
    _syncing = false;
  }

  @override
  void dispose() {
    TableColumnWeightsRevision.instance.removeListener(_reloadWeights);
    _headerCtrl.dispose();
    _bodyCtrl.dispose();
    super.dispose();
  }

  void _reloadWeights() {
    if (!mounted || !_weightsLoaded) return;
    final stored = context
        .read<DirectSourceManager>()
        .settings
        .tableColumnWeights(widget.tableId);
    final next = sanitizeTableWeights(widget.columns, stored);
    if (listEquals(next, _weights)) return;
    setState(() => _weights = next);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_weightsLoaded) {
      _weightsLoaded = true;
      final stored = context
          .read<DirectSourceManager>()
          .settings
          .tableColumnWeights(widget.tableId);
      _weights = sanitizeTableWeights(widget.columns, stored);
    }
  }

  @override
  void didUpdateWidget(covariant ResizablePaginatedTable<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.resetToken != widget.resetToken) _page = 0;
    final maxPage = _maxPage(widget.rows.length);
    if (_page > maxPage) _page = maxPage;
  }

  int _maxPage(int total) =>
      widget.paginated ? (total == 0 ? 0 : (total - 1) ~/ _rowsPerPage) : 0;

  void _persist(List<double> weights) {
    context
        .read<DirectSourceManager>()
        .settings
        .setTableColumnWeights(widget.tableId, weights);
  }

  void _reset() {
    context
        .read<DirectSourceManager>()
        .settings
        .setTableColumnWeights(widget.tableId, null);
    setState(() => _weights = defaultTableWeights(widget.columns));
  }

  @override
  Widget build(BuildContext context) {
    final total = widget.rows.length;
    final maxPage = _maxPage(total);
    final page = widget.paginated ? _page.clamp(0, maxPage) : 0;
    final start = page * _rowsPerPage;
    final end =
        widget.paginated ? math.min(start + _rowsPerPage, total) : total;
    final pageRows = start < total ? widget.rows.sublist(start, end) : <T>[];
    final freeze = widget.freezeFirstColumn && widget.columns.length > 1;

    // 底部让出悬浮迷你条的占高：分页条（或末行）要浮在条上方，不被盖住。
    return Padding(
      padding: EdgeInsets.only(bottom: contentBottomInsetOf(context)),
      child: Column(
        children: [
          Expanded(child: _body(pageRows, freeze)),
          if (widget.paginated) _pager(total, page, maxPage, start, end),
        ],
      ),
    );
  }

  Widget _body(List<T> pageRows, bool freeze) {
    return LayoutBuilder(
      builder: (context, c) {
        final need = widget.minTableWidth ?? tableMinWidth(widget.columns);
        final available = c.maxWidth - widget.padding.horizontal;
        final overflow = available > 0 && need > available;

        if (!overflow) {
          // 宽松：权重自适应 + 纵向虚拟化，行为与改造前一致。
          final layout = TableColumnLayout(widget.columns, _weights);
          return Column(
            children: [
              _header(layout),
              Expanded(child: _virtualRows(pageRows, layout)),
            ],
          );
        }

        // 挤压：按可读下限定宽 + 横向滚动。
        //
        // 宽度口径：滚动内容总宽 = 左右页面内边距 + ΣminWidth。内边距单独作为
        // 首尾留白（见 _plainRows/_header 的 padRow），不再叠在每行外层，
        // 否则在 LayoutBuilder 有界宽度下内部 Row 会被顶出。
        final widths = [for (final col in widget.columns) col.minWidth];
        final layout =
            TableColumnLayout(widget.columns, _weights, widths: widths);
        final tableWidth = layout.totalWidth + widget.padding.horizontal;

        if (!freeze) {
          // 纵向滚动包横向滚动：外层给行块定高，内层才吃得到横向手势。
          return Column(
            children: [
              _hScroll(_header(layout), tableWidth, _headerCtrl),
              Expanded(
                child: SingleChildScrollView(
                  child: _hScroll(
                    _plainRows(pageRows, layout),
                    tableWidth,
                    _bodyCtrl,
                  ),
                ),
              ),
            ],
          );
        }

        // 冻结首列：首列宽 = 左内边距 + 该列 minWidth；其余列随后。
        final firstWidth = widget.columns.first.minWidth + widget.padding.left;
        final restWidth = tableWidth - firstWidth;
        return Column(
          children: [
            SizedBox(
              height: widget.headerHeight,
              child: Row(
                children: [
                  SizedBox(width: firstWidth, child: _frozenHeader()),
                  Expanded(
                    child: _hScroll(
                      _header(layout, skipFirst: true),
                      restWidth,
                      _headerCtrl,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: firstWidth,
                      child: _frozenRows(pageRows),
                    ),
                    Expanded(
                      child: _hScroll(
                        _plainRows(pageRows, layout, skipFirst: true),
                        restWidth,
                        _bodyCtrl,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _hScroll(Widget child, double width, ScrollController ctrl) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      controller: ctrl,
      child: SizedBox(width: width, child: child),
    );
  }

  Widget _header(TableColumnLayout layout, {bool skipFirst = false}) {
    final cols = skipFirst ? widget.columns.sublist(1) : widget.columns;
    final weights = skipFirst ? _weights.sublist(1) : _weights;
    final sortIndex = skipFirst
        ? (widget.sortIndex != null && widget.sortIndex! >= 1
            ? widget.sortIndex! - 1
            : null)
        : widget.sortIndex;
    // 固定像素模式下宽度已精确给定：内边距作为首尾留白单独加，且冻结模式下
    // 左内边距归首列所有（skipFirst 时不再重复加）。
    final fixed = layout.widths != null;
    final EdgeInsets pad;
    if (!fixed) {
      pad = widget.padding;
    } else if (skipFirst) {
      pad = EdgeInsets.only(right: widget.padding.right);
    } else {
      pad = EdgeInsets.only(
          left: widget.padding.left, right: widget.padding.right);
    }
    return Padding(
      padding: pad,
      child: ResizableTableHeader(
        columns: cols,
        weights: weights,
        widths: skipFirst ? layout.widths?.sublist(1) : layout.widths,
        sortIndex: sortIndex,
        sortDescending: !widget.sortAscending,
        onSortColumn: (i) => widget.onSortColumn(skipFirst ? i + 1 : i),
        onWeightsChanged: (w) => setState(() {
          _weights = skipFirst ? [_weights.first, ...w] : w;
        }),
        onWeightsCommitted: _persist,
        onResetWeights: _reset,
        height: widget.headerHeight,
      ),
    );
  }

  Widget _frozenHeader() {
    final cs = Theme.of(context).colorScheme;
    final spec = widget.columns.first;
    final active = widget.sortIndex == 0;
    final label = active
        ? '${spec.label} ${widget.sortAscending ? '↑' : '↓'}'
        : spec.label;
    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).scaffoldBackgroundColor,
        border: Border(
          bottom: BorderSide(color: cs.outlineVariant),
          right: BorderSide(color: cs.outlineVariant),
        ),
      ),
      child: InkWell(
        onTap: spec.sortable ? () => widget.onSortColumn(0) : null,
        child: Padding(
          padding: EdgeInsets.only(left: widget.padding.left),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: active ? cs.primary : cs.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _virtualRows(List<T> pageRows, TableColumnLayout layout) {
    if (pageRows.isEmpty) return _empty();
    final rowLine = surfacesOf(context).dividerSubtle;
    return ListView.builder(
      key: ValueKey('${widget.resetToken}|$_page|$_rowsPerPage'),
      itemExtent: widget.rowHeight,
      itemCount: pageRows.length,
      itemBuilder: (context, i) {
        final row = pageRows[i];
        return Padding(
          padding: widget.padding,
          child: Container(
            height: widget.rowHeight,
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: rowLine)),
            ),
            child: layout.buildCells(
              [
                for (var c = 0; c < widget.columns.length; c++)
                  widget.cellBuilder(context, row, c)
              ],
            ),
          ),
        );
      },
    );
  }

  /// 非虚拟化行块（横向滚动/冻结模式，分页后最多 100 行）。
  Widget _plainRows(
    List<T> pageRows,
    TableColumnLayout layout, {
    bool skipFirst = false,
  }) {
    if (pageRows.isEmpty) return _empty();
    final rowLine = surfacesOf(context).dividerSubtle;
    final cols = skipFirst ? widget.columns.sublist(1) : widget.columns;
    final rowLayout = skipFirst
        ? TableColumnLayout(
            cols,
            _weights.sublist(1),
            widths: layout.widths?.sublist(1),
          )
        : layout;
    final fixed = layout.widths != null;
    final rowPad = !fixed
        ? widget.padding
        : skipFirst
            ? EdgeInsets.only(right: widget.padding.right)
            : EdgeInsets.only(
                left: widget.padding.left, right: widget.padding.right);
    return Column(
      children: [
        for (final row in pageRows)
          Padding(
            padding: rowPad,
            child: Container(
              height: widget.rowHeight,
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: rowLine)),
              ),
              child: rowLayout.buildCells([
                for (var c = skipFirst ? 1 : 0; c < widget.columns.length; c++)
                  widget.cellBuilder(context, row, c),
              ]),
            ),
          ),
      ],
    );
  }

  /// 冻结首列的行块：与右侧行同高、同底线，右侧描边遮住滚过来的内容。
  ///
  /// 左内边距归首列所有（见 _body 的 firstWidth），故这里只留左侧对齐。
  Widget _frozenRows(List<T> pageRows) {
    final cs = Theme.of(context).colorScheme;
    final rowLine = surfacesOf(context).dividerSubtle;
    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).scaffoldBackgroundColor,
        border: Border(right: BorderSide(color: cs.outlineVariant)),
      ),
      child: Column(
        children: [
          for (final row in pageRows)
            Container(
              height: widget.rowHeight,
              padding: EdgeInsets.only(left: widget.padding.left),
              alignment: Alignment.centerLeft,
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: rowLine)),
              ),
              child: widget.cellBuilder(context, row, 0),
            ),
        ],
      ),
    );
  }

  Widget _empty() => const SizedBox(
        height: 120,
        child: Center(child: Text('无匹配歌曲')),
      );

  Widget _pager(int total, int page, int maxPage, int start, int end) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(kSpace16, kSpace4, kSpace8, kSpace8),
      child: Row(
        children: [
          const Text('每页'),
          const SizedBox(width: kSpace8),
          DropdownButton<int>(
            value: _rowsPerPage,
            underline: const SizedBox.shrink(),
            items: [
              for (final n in widget.rowsPerPageOptions)
                DropdownMenuItem(value: n, child: Text('$n')),
            ],
            onChanged: (v) {
              if (v == null) return;
              setState(() {
                _rowsPerPage = v;
                _page = 0;
              });
            },
          ),
          const Spacer(),
          Text(total == 0 ? '0 / 0' : '${start + 1}–$end / $total',
              style: Theme.of(context).textTheme.bodySmall),
          IconButton(
            tooltip: '上一页',
            icon: const Icon(Icons.chevron_left),
            onPressed: page > 0 ? () => setState(() => _page = page - 1) : null,
          ),
          IconButton(
            tooltip: '下一页',
            icon: const Icon(Icons.chevron_right),
            onPressed:
                page < maxPage ? () => setState(() => _page = page + 1) : null,
          ),
        ],
      ),
    );
  }
}
