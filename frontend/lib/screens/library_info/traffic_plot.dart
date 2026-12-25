part of 'traffic_detail_screen.dart';

class _TrafficPlot extends StatelessWidget {
  const _TrafficPlot({
    required this.kind,
    required this.labels,
    required this.series,
    required this.values,
    required this.percent,
    required this.format,
    required this.onDrill,
    required this.colors,
  });

  final _PlotKind kind;
  final List<String> labels;
  final List<String> series;
  final List<List<int>> values;
  final bool percent;
  final String Function(int) format;
  final void Function(int row, int column) onDrill;
  final List<Color> colors;

  bool get split => series.length > 1 || series.first.isNotEmpty;

  Color color(int row, int column) {
    final i = split ? column : (kind == _PlotKind.line ? 0 : row);
    return i < colors.length
        ? colors[i]
        : _scenePalette[i % _scenePalette.length];
  }

  @override
  Widget build(BuildContext context) {
    if (labels.isEmpty || series.isEmpty || values.isEmpty) {
      return const Center(child: Text('暂无数据'));
    }
    final data = _TrafficPlotData(this);
    if (data.total == 0) return const Center(child: Text('暂无数据'));
    return LayoutBuilder(builder: (context, constraints) {
      final width = constraints.hasBoundedWidth
          ? constraints.maxWidth
          : MediaQuery.sizeOf(context).width;
      if (width <= 0) return const SizedBox.shrink();
      final chart = switch (kind) {
        _PlotKind.bars => _bars(context, data, width),
        _PlotKind.donut => _rings(context, data, width),
        _PlotKind.columns ||
        _PlotKind.line ||
        _PlotKind.heat =>
          _grid(context, data, width),
      };
      return SizedBox(width: width, child: chart);
    });
  }

  Widget _bars(BuildContext context, _TrafficPlotData data, double width) {
    final theme = Theme.of(context);
    final compact = width < 360;
    final height = compact ? 60.0 : 40.0;
    return SizedBox(
      height: math.min(360.0, height * labels.length),
      child: ListView.builder(
        primary: false,
        itemExtent: height,
        itemCount: labels.length,
        itemBuilder: (context, row) {
          final name = Tooltip(
              message: labels[row],
              child: Text(labels[row],
                  style: theme.textTheme.bodySmall,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis));
          final value = Text(data.display(row, data.sums[row]),
              textAlign: TextAlign.end,
              style: theme.textTheme.bodySmall
                  ?.copyWith(fontWeight: FontWeight.w600),
              maxLines: 1,
              overflow: TextOverflow.ellipsis);
          final bar = ClipRRect(
            borderRadius: BorderRadius.circular(kRadius4),
            child: ColoredBox(
              color: theme.colorScheme.outlineVariant.withValues(alpha: 0.3),
              child: SizedBox(
                  height: 20,
                  child: LayoutBuilder(builder: (context, box) {
                    var x = 0.0;
                    final parts = <Widget>[];
                    for (var c = 0; c < series.length; c++) {
                      if (values[row][c] == 0) continue;
                      final w = box.maxWidth * data.fraction(row, c);
                      parts.add(Positioned(
                        left: x,
                        width: w,
                        top: 0,
                        bottom: 0,
                        child: Tooltip(
                            message: data.description(row, c),
                            child: MouseRegion(
                                cursor: SystemMouseCursors.click,
                                child: GestureDetector(
                                  onTap: () => onDrill(row, c),
                                  child: ColoredBox(color: color(row, c)),
                                ))),
                      ));
                      x += w;
                    }
                    return Stack(fit: StackFit.expand, children: parts);
                  })),
            ),
          );
          if (compact) {
            return Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Row(children: [
                    Expanded(child: name),
                    Flexible(child: value)
                  ]),
                  const SizedBox(height: kSpace4),
                  bar,
                ]);
          }
          return Row(children: [
            SizedBox(width: math.min(140.0, width * 0.25), child: name),
            const SizedBox(width: kSpace8),
            Expanded(child: bar),
            SizedBox(width: 88, child: value),
          ]);
        },
      ),
    );
  }

  Widget _rings(BuildContext context, _TrafficPlotData data, double width) {
    final count = split ? labels.length : 1;
    final extent = math.min(width, count == 1 ? 248.0 : 184.0);
    final diameter = math.max(0.0, extent - kSpace16);
    return Center(
        child: SizedBox(
      width: math.min(width, extent * count),
      height: diameter + 32,
      child: ListView.builder(
        scrollDirection: Axis.horizontal,
        itemExtent: extent,
        itemCount: count,
        itemBuilder: (context, index) {
          final total = split ? data.sums[index] : data.total;
          final slices = <(_TrafficCell, double)>[];
          if (total > 0) {
            for (var i = 0; i < (split ? series.length : labels.length); i++) {
              final cell = split ? (index, i) : (i, 0);
              final raw = values[cell.$1][cell.$2];
              if (raw > 0) slices.add((cell, raw / total * math.pi * 2));
            }
          }
          final radius = diameter / 2;
          return Column(children: [
            SizedBox.square(
                dimension: diameter,
                child: _TrafficSurface(
                  data: data,
                  hit: (point) {
                    final delta = point - Offset(radius, radius);
                    if (delta.distance < radius * 0.62 ||
                        delta.distance > radius) {
                      return null;
                    }
                    var angle = (delta.direction + math.pi / 2) % (2 * math.pi);
                    for (final (cell, sweep) in slices) {
                      if (angle < sweep) return cell;
                      angle -= sweep;
                    }
                    return null;
                  },
                  builder: (active) => CustomPaint(
                    painter: _TrafficRingPainter(this, slices, active,
                        Theme.of(context).colorScheme.outlineVariant),
                    child: Center(
                        child: SizedBox(
                            width: diameter * 0.54,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                  active == null
                                      ? data.display(index, total)
                                      : data.display(active.$1,
                                          values[active.$1][active.$2]),
                                  style:
                                      Theme.of(context).textTheme.titleSmall),
                            ))),
                  ),
                )),
            if (split)
              Padding(
                  padding: const EdgeInsets.only(top: kSpace4),
                  child: Text(labels[index],
                      style: Theme.of(context).textTheme.bodySmall,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis)),
          ]);
        },
      ),
    ));
  }

  Widget _grid(BuildContext context, _TrafficPlotData data, double width) {
    final theme = Theme.of(context);
    final heat = kind == _PlotKind.heat;
    final axis = math.min(heat && split ? 112.0 : 80.0, width * 0.3);
    final height = heat ? series.length * 36.0 : 192.0;
    final step = math.max(heat ? 52.0 : 28.0, (width - axis) / labels.length);
    final style = (theme.textTheme.bodySmall ?? const TextStyle())
        .copyWith(color: theme.colorScheme.onSurfaceVariant, fontSize: 11);
    final ticks = heat
        ? series.length
        : percent
            ? 4
            : math.min(4, data.maximum);
    return SizedBox(
        height: height + 48,
        child: Row(children: [
          SizedBox(
              width: axis,
              child: Stack(children: [
                for (var i = 0; i < (heat ? ticks : ticks + 1); i++)
                  Positioned(
                    left: 0,
                    right: kSpace4,
                    top: height * (heat ? (i + 0.5) : i) / ticks,
                    height: 24,
                    child: Align(
                        alignment: Alignment.centerRight,
                        child: Text(
                          heat
                              ? (split ? series[i] : '合计')
                              : percent
                                  ? '${100 - 25 * i}%'
                                  : format((data.maximum * (ticks - i) / ticks)
                                      .round()),
                          style: style,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        )),
                  ),
              ])),
          Expanded(
              child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: SizedBox(
                    width: step * labels.length,
                    height: height + 48,
                    child: _TrafficSurface(
                      data: data,
                      hit: (point) =>
                          data.hit(point - const Offset(0, 12), step, height),
                      builder: (active) => CustomPaint(
                          painter: _TrafficGridPainter(data, step, height,
                              style, theme.colorScheme, active)),
                    ),
                  ))),
        ]));
  }
}

typedef _TrafficCell = (int, int);

class _TrafficPlotData {
  _TrafficPlotData(this.plot);
  final _TrafficPlot plot;
  late final sums = [
    for (final row in plot.values) row.fold<int>(0, (a, b) => a + b)
  ];
  late final total = sums.fold<int>(0, (a, b) => a + b);
  late final maximum =
      (plot.kind == _PlotKind.line || plot.kind == _PlotKind.heat
              ? plot.values.expand((row) => row)
              : sums)
          .reduce(math.max);

  int denominator(int row) => plot.split ? sums[row] : total;
  double fraction(int row, int column) =>
      plot.values[row][column] /
      math.max(1, plot.percent ? denominator(row) : maximum);

  String display(int row, int value) {
    if (!plot.percent) return plot.format(value);
    final pct = value / math.max(1, denominator(row)) * 100;
    return '${pct.toStringAsFixed(pct == pct.round() ? 0 : 1)}%';
  }

  String description(int row, int column) {
    final raw = plot.values[row][column];
    return [
      plot.labels[row],
      if (plot.split) plot.series[column],
      display(row, raw),
      if (plot.percent) plot.format(raw)
    ].join(' · ');
  }

  _TrafficCell? hit(Offset p, double step, double height) {
    final row = (p.dx / step).floor();
    if (row < 0 || row >= sums.length) return null;
    final dx = (p.dx - (row + 0.5) * step).abs();
    if (plot.kind == _PlotKind.line) {
      var distance = 18.0;
      _TrafficCell? nearest;
      for (var c = 0; c < plot.series.length; c++) {
        final dy = p.dy - height * (1 - fraction(row, c));
        final d = Offset(dx, dy).distance;
        if (d <= distance) {
          nearest = (row, c);
          distance = d;
        }
      }
      if (nearest != null) return nearest;
      final x = (row + 0.5) * step;
      final other = p.dx < x ? row - 1 : row + 1;
      if (other < 0 || other >= sums.length) return null;
      distance = 10;
      for (var c = 0; c < plot.series.length; c++) {
        final start = Offset(x, height * (1 - fraction(row, c)));
        final end =
            Offset((other + 0.5) * step, height * (1 - fraction(other, c)));
        final v = end - start;
        final delta = p - start;
        final t = ((delta.dx * v.dx + delta.dy * v.dy) / v.distanceSquared)
            .clamp(0.0, 1.0)
            .toDouble();
        final d = (delta - v * t).distance;
        if (d <= distance) {
          nearest = (t > 0.5 ? other : row, c);
          distance = d;
        }
      }
      return nearest;
    }
    if (p.dy < 0 || p.dy >= height) return null;
    if (plot.kind == _PlotKind.heat) return (row, (p.dy / 36).floor());
    if (dx > columnWidth(step) / 2) return null;
    var y = height;
    for (var c = 0; c < plot.series.length; c++) {
      y -= height * fraction(row, c);
      if (p.dy >= y) return (row, c);
    }
    return null;
  }

  double columnWidth(double step) => math.min(48.0, step * 0.68);
}

class _TrafficSurface extends StatefulWidget {
  const _TrafficSurface(
      {required this.data, required this.hit, required this.builder});
  final _TrafficPlotData data;
  final _TrafficCell? Function(Offset) hit;
  final Widget Function(_TrafficCell?) builder;

  @override
  State<_TrafficSurface> createState() => _TrafficSurfaceState();
}

class _TrafficSurfaceState extends State<_TrafficSurface> {
  _TrafficCell? active;

  @override
  void didUpdateWidget(_TrafficSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.data != widget.data) active = null;
  }

  final tip = GlobalKey<TooltipState>();
  Offset anchor = Offset.zero;

  void select(Offset? point) {
    final cell = point == null ? null : widget.hit(point);
    if (active == cell) return;
    setState(() {
      active = cell;
      anchor = point ?? Offset.zero;
    });
    if (cell != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && active == cell) tip.currentState?.ensureTooltipVisible();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cell = active;
    final child = widget.builder(cell);
    return MouseRegion(
      cursor: cell == null ? MouseCursor.defer : SystemMouseCursors.click,
      onHover: (e) => select(e.localPosition),
      onExit: (_) => select(null),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapUp: (e) {
          final target = widget.hit(e.localPosition);
          if (target != null) widget.data.plot.onDrill(target.$1, target.$2);
        },
        onLongPressStart: (e) => select(e.localPosition),
        onLongPressEnd: (_) => select(null),
        child: Stack(fit: StackFit.expand, children: [
          child,
          if (cell != null)
            Positioned(
              left: anchor.dx,
              top: anchor.dy,
              child: Tooltip(
                key: tip,
                triggerMode: TooltipTriggerMode.manual,
                message: widget.data.description(cell.$1, cell.$2),
                child: const SizedBox.shrink(),
              ),
            ),
        ]),
      ),
    );
  }
}

class _TrafficRingPainter extends CustomPainter {
  const _TrafficRingPainter(
      this.plot, this.slices, this.active, this.background);
  final _TrafficPlot plot;
  final List<(_TrafficCell, double)> slices;
  final _TrafficCell? active;
  final Color background;

  @override
  void paint(Canvas canvas, Size size) {
    final radius = size.shortestSide / 2;
    final center = size.center(Offset.zero);
    final rect = Rect.fromCircle(center: center, radius: radius * 0.81);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = radius * 0.38
      ..color = background;
    canvas.drawCircle(center, rect.width / 2, paint);
    var start = -math.pi / 2;
    for (final (cell, sweep) in slices) {
      final color = plot.color(cell.$1, cell.$2);
      paint.color = active == null || active == cell
          ? color
          : color.withValues(alpha: 0.35);
      canvas.drawArc(rect, start, sweep, false, paint);
      start += sweep;
    }
  }

  @override
  bool shouldRepaint(_TrafficRingPainter old) =>
      old.slices != slices ||
      old.active != active ||
      old.background != background;
}

class _TrafficGridPainter extends CustomPainter {
  const _TrafficGridPainter(
      this.data, this.step, this.height, this.style, this.scheme, this.active);
  final _TrafficPlotData data;
  final double step;
  final double height;
  final TextStyle style;
  final ColorScheme scheme;
  final _TrafficCell? active;

  @override
  void paint(Canvas canvas, Size size) {
    final plot = data.plot;
    final heat = plot.kind == _PlotKind.heat;
    canvas.save();
    canvas.translate(0, 12);
    final paint = Paint()
      ..color = scheme.outlineVariant.withValues(alpha: 0.55)
      ..strokeWidth = 1;
    if (!heat) {
      final ticks = plot.percent ? 4 : math.min(4, data.maximum);
      for (var i = 0; i <= ticks; i++) {
        final y = height * i / ticks;
        canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
      }
    }
    final stride = (64 / step).ceil();
    final previous = List<Offset?>.filled(plot.series.length, null);
    for (var r = 0; r < plot.labels.length; r++) {
      final x = (r + 0.5) * step;
      if (r % stride == 0) {
        final label = TextPainter(
            text: TextSpan(text: plot.labels[r], style: style),
            textDirection: TextDirection.ltr,
            maxLines: 1,
            ellipsis: '…')
          ..layout(maxWidth: math.min(132.0, step * stride - kSpace4));
        final left = (x - label.width / 2)
            .clamp(0.0, math.max(0.0, size.width - label.width));
        label.paint(canvas, Offset(left.toDouble(), height + kSpace8));
        label.dispose();
      }
      var bottom = height;
      for (var c = 0; c < plot.series.length; c++) {
        final f = data.fraction(r, c);
        final color = plot.color(r, c);
        final selected = active == (r, c);
        paint.color = color;
        if (heat) {
          final rect = Rect.fromLTWH(r * step, c * 36.0, step, 36).deflate(2);
          paint.color = Color.lerp(scheme.surfaceContainerHighest, color, f)!;
          canvas.drawRRect(
              RRect.fromRectAndRadius(rect, const Radius.circular(kRadius4)),
              paint);
          if (selected) {
            canvas.drawRect(
                rect,
                Paint()
                  ..style = PaintingStyle.stroke
                  ..color = scheme.onSurface);
          }
        } else if (plot.kind == _PlotKind.columns) {
          final w = data.columnWidth(step);
          final top = bottom - height * f;
          if (active != null && !selected) {
            paint.color = color.withValues(alpha: 0.55);
          }
          if (f > 0) {
            canvas.drawRect(
                Rect.fromLTRB(x - w / 2, top, x + w / 2, bottom), paint);
          }
          bottom = top;
        } else {
          final point = Offset(x, height * (1 - f));
          final from = previous[c];
          paint.strokeWidth = 2;
          if (from != null) canvas.drawLine(from, point, paint);
          canvas.drawCircle(point, selected ? 5 : 3, paint);
          previous[c] = point;
        }
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_TrafficGridPainter old) =>
      old.data != data ||
      old.active != active ||
      old.step != step ||
      old.style != style ||
      old.scheme != scheme;
}
