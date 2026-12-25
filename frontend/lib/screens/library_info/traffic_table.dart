part of 'traffic_detail_screen.dart';

class _TrafficTable extends StatefulWidget {
  const _TrafficTable(
      {super.key,
      required this.config,
      required this.groups,
      required this.label,
      required this.freeze,
      required this.onDrill});
  final _AnalysisConfig config;
  final List<TrafficGroup> groups;
  final String Function(TrafficDimension, String?) label;
  final bool freeze;
  final ValueChanged<Map<TrafficDimension, String>> onDrill;

  @override
  State<_TrafficTable> createState() => _TrafficTableState();
}

class _TrafficRow {
  _TrafficRow(this.key, [this.facet]);
  final String? key, facet;
  final cells = <String, int>{};
  final children = <String, _TrafficRow>{};
  int total = 0;

  void add(String? column, int value) {
    total += value;
    if (column != null) {
      cells.update(column, (n) => n + value, ifAbsent: () => value);
    }
  }
}

class _TrafficTableState extends State<_TrafficTable> {
  static const pageSize = 16;
  final total = _TrafficRow(null);
  final roots = <String, _TrafficRow>{};
  final expanded = <String>{};
  late final List<String> columns;
  int offset = 0;
  int sort = -1;
  bool ascending = false;
  _AnalysisConfig get c => widget.config;

  @override
  void initState() {
    super.initState();
    for (final g in widget.groups) {
      final key = g.dimensions[c.x]!;
      final col = g.dimensions[c.split];
      final facet = g.dimensions[c.facet];
      final n = c.metric.value(g);
      total.add(col, n);
      final root = roots.putIfAbsent(key, () => _TrafficRow(key));
      root.add(col, n);
      if (facet != null) {
        root.children
            .putIfAbsent(facet, () => _TrafficRow(key, facet))
            .add(col, n);
      }
    }
    columns = total.cells.keys.toList()
      ..sort((a, b) => c.split == TrafficDimension.day
          ? a.compareTo(b)
          : total.cells[b]!.compareTo(total.cells[a]!));
    if (c.x == TrafficDimension.day) sort = 0;
  }

  String name(_TrafficRow row) => row.key == null
      ? '合计'
      : row.facet == null
          ? widget.label(c.x, row.key)
          : widget.label(c.facet!, row.facet);
  double share(int n, int base) => base == 0 ? 0 : n / base;
  String percent(int n, int base) =>
      base == 0 ? '—' : '${(share(n, base) * 100).toStringAsFixed(1)}%';

  @override
  Widget build(BuildContext context) {
    final cols = columns.skip(offset).take(pageSize).toList();
    final sumIndex = cols.length + 1;
    final selected = sort < 0 ? sumIndex : sort;
    num value(_TrafficRow r) {
      if (selected >= sumIndex) return r.total;
      final n = r.cells[cols[selected - 1]] ?? 0;
      return c.percent ? share(n, r.total) : n;
    }

    int compare(_TrafficRow a, _TrafficRow b) {
      final order = selected == 0
          ? name(a).compareTo(name(b))
          : value(a).compareTo(value(b));
      return ascending ? order : -order;
    }

    final rows = <_TrafficRow>[total];
    for (final r in roots.values.toList()..sort(compare)) {
      rows.add(r);
      if (expanded.contains(r.key)) {
        rows.addAll(r.children.values.toList()..sort(compare));
      }
    }
    TableColumnSpec column(String id, String title, {bool first = false}) =>
        TableColumnSpec(
            id: id,
            label: title,
            defaultWeight: first ? 220 : 136,
            minWidth: first ? 180 : 128,
            align: first ? TextAlign.left : TextAlign.right,
            sortable: true);
    void move(int delta) => setState(() {
          offset += delta;
          sort = -1;
          ascending = false;
        });
    return Column(children: [
      if (columns.length > pageSize)
        Row(mainAxisAlignment: MainAxisAlignment.end, children: [
          IconButton(
              tooltip: '上一组列',
              onPressed: offset == 0 ? null : () => move(-pageSize),
              icon: const Icon(Icons.chevron_left)),
          Text('${offset + 1}–${offset + cols.length} / ${columns.length} 列'),
          IconButton(
              tooltip: '下一组列',
              onPressed: offset + cols.length == columns.length
                  ? null
                  : () => move(pageSize),
              icon: const Icon(Icons.chevron_right)),
        ]),
      Expanded(
          child: ResizablePaginatedTable<_TrafficRow>(
        key: ValueKey((cols.length, offset)),
        tableId: 'library_traffic',
        rows: rows,
        columns: [
          column(
              'axis',
              [_axisNames[c.x], if (c.facet != null) _axisNames[c.facet]]
                  .join(' / '),
              first: true),
          for (var i = 0; i < cols.length; i++)
            column('split$i', widget.label(c.split!, cols[i])),
          column('total', c.metric.label),
          column('ratio', '总占比'),
        ],
        resetToken: (selected, ascending, c.percent),
        sortIndex: selected,
        sortAscending: ascending,
        onSortColumn: (i) => setState(() {
          ascending = i == selected ? !ascending : i == 0;
          sort = i;
        }),
        freezeFirstColumn: widget.freeze,
        cellBuilder: (context, r, i) {
          final col = i > 0 && i < sumIndex ? cols[i - 1] : null;
          final n = col == null ? r.total : r.cells[col] ?? 0;
          final text = i == 0
              ? name(r)
              : i > sumIndex
                  ? percent(n, total.total)
                  : col != null && c.percent
                      ? percent(n, r.total)
                      : c.metric.format(n);
          final filters = <TrafficDimension, String>{
            if (r.key != null) c.x: r.key!,
            if (r.facet != null) c.facet!: r.facet!,
            if (col != null) c.split!: col,
          };
          final canDrill =
              filters.isNotEmpty && (col == null || r.cells.containsKey(col));
          final cell = Tooltip(
              message: i == 0
                  ? text
                  : c.metric == _Measure.bytes
                      ? '$n B'
                      : '$n 次',
              child: InkWell(
                  onTap: canDrill ? () => widget.onDrill(filters) : null,
                  child: Align(
                      alignment:
                          i == 0 ? Alignment.centerLeft : Alignment.centerRight,
                      child: Text(text,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context)
                              .textTheme
                              .bodySmall
                              ?.copyWith(
                                  fontWeight: r.key == null
                                      ? FontWeight.w600
                                      : null)))));
          if (i != 0 || c.facet == null || r.key == null) return cell;
          final open = expanded.contains(r.key);
          return Row(children: [
            if (r.facet == null)
              IconButton(
                  tooltip: open ? '收起分面' : '展开分面',
                  icon: Icon(open ? Icons.expand_more : Icons.chevron_right),
                  onPressed: () => setState(() {
                        if (open) {
                          expanded.remove(r.key);
                        } else {
                          expanded.add(r.key!);
                        }
                      }))
            else
              const SizedBox(width: 48),
            Expanded(child: cell),
          ]);
        },
      )),
    ]);
  }
}
