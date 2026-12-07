import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../theme/app_spacing.dart';
import '../utils/weight_curve.dart';
import 'package:selfmusic/services/haptics.dart';

/// 时长增益曲线编辑器：线性时长轴 + 线性倍率轴，控制点可自由拖动。
///
/// 与 `EqCurveEditor`（对数频率轴 + 固定频段）刻意分开：这里横轴是**线性时长**、
/// 节点横坐标是**曲线形状的一部分**（可拖），两者几何完全不同，共用会互相绑死。
/// 视觉语言保持一致（网格、1.0 加重线、accent 曲线 + 圆形节点、面渐变）。
///
/// 手势：
/// - 点节点 → 选中并回调 [onSelect]；
/// - 拖节点 → 2D 拖动，横轴吸附 [stepSec] 并钳在相邻点之间，纵轴吸附
///   [WeightCurve.minFactor] 步进；
/// - 点空白 → 新增节点并选中（已达上限时回调 [onLimitReached]）；
/// - 把节点拖出绘图区松手 → 删除该点（至少保留 1 个点）。
class WeightCurveEditor extends StatefulWidget {
  const WeightCurveEditor({
    super.key,
    required this.points,
    required this.enabled,
    required this.onChanged,
    this.selectedIndex,
    this.onSelect,
    this.onCommit,
    this.onLimitReached,
    this.height = 220,
  });

  final List<WeightCurvePoint> points;

  /// 曲线开关；关闭时整体灰化且不可交互（图内仍画出形状，便于回看）。
  final bool enabled;

  final void Function(List<WeightCurvePoint> points) onChanged;
  final int? selectedIndex;
  final ValueChanged<int?>? onSelect;
  final VoidCallback? onCommit;

  /// 已达 [WeightCurve.maxPoints] 仍尝试新增时的提示出口。
  final VoidCallback? onLimitReached;

  final double height;

  /// 拖动吸附步长（秒）：手势精度没必要低于 5 秒。
  static const double stepSec = 5;

  /// 纵轴吸附步长（倍率）。
  static const double stepFactor = 0.05;

  @override
  State<WeightCurveEditor> createState() => _WeightCurveEditorState();
}

class _WeightCurveEditorState extends State<WeightCurveEditor> {
  /// 拖动中的节点下标（未拖动为 null）。
  int? _dragging;
  Offset _dragPos = Offset.zero;

  /// 拖动期间是否已到「拖出图外」，松手即删。
  bool _willDelete = false;

  List<WeightCurvePoint> get _points => widget.points;

  /// 命中半径：手指比鼠标粗，取 20（逻辑像素），不小于 Material 建议的 24 直径附近。
  static const double _hitRadius = 20;

  void _onTapDown(Size size, Offset local) {
    if (!widget.enabled) return;
    final hit = _hitIndex(size, local);
    if (hit != null) {
      Haptics.fire(HapticStrength.selection);
      widget.onSelect?.call(hit);
      return;
    }
    if (!WeightCurveGeometry.inPlot(size, local)) return;
    if (_points.length >= WeightCurve.maxPoints) {
      widget.onLimitReached?.call();
      return;
    }
    final point = WeightCurvePoint(
      sec: WeightCurveGeometry.secForX(local.dx, size),
      factor: WeightCurveGeometry.factorForY(local.dy, size),
    );
    final next = WeightCurve.normalizePoints([..._points, point]);
    // normalize 可能因为与邻点过近丢掉新点：此时不选中任何东西，避免误报新增。
    final index = next.indexOf(point);
    widget.onChanged(next);
    widget.onSelect?.call(index < 0 ? null : index);
    Haptics.fire(HapticStrength.light);
    widget.onCommit?.call();
  }

  void _onPanStart(Size size, Offset local) {
    if (!widget.enabled) return;
    final hit = _hitIndex(size, local);
    if (hit == null) {
      _dragging = null;
      return;
    }
    _dragging = hit;
    _dragPos = WeightCurveGeometry.offsetFor(point: _points[hit], size: size);
    _willDelete = false;
    widget.onSelect?.call(hit);
    Haptics.fire(HapticStrength.selection);
    setState(() {});
  }

  void _onPanUpdate(Size size, Offset local) {
    if (!widget.enabled || _dragging == null) return;
    _dragPos = _dragPos + Offset.zero;
    final next = _movedPoint(_dragging!, local, size);
    _willDelete = !WeightCurveGeometry.inPlot(size, local);
    final updated = [..._points];
    updated[_dragging!] = next;
    widget.onChanged(WeightCurve.normalizePoints(updated));
    setState(() {});
  }

  void _onPanEnd() {
    if (!widget.enabled || _dragging == null) return;
    final index = _dragging!;
    if (_willDelete) {
      _deleteAt(index);
    } else {
      Haptics.fire(HapticStrength.light);
      widget.onCommit?.call();
    }
    _dragging = null;
    _willDelete = false;
    setState(() {});
  }

  void _deleteAt(int index) {
    if (_points.length <= 1) return;
    final updated = [..._points]..removeAt(index);
    widget.onChanged(updated);
    widget.onSelect?.call(null);
    Haptics.fire(HapticStrength.light);
    widget.onCommit?.call();
  }

  /// 拖动后的位置：横向钳在相邻点之间（保持升序且至少 minGapSec），
  /// 纵向吸附到 stepFactor 档位。
  WeightCurvePoint _movedPoint(int index, Offset local, Size size) {
    final current = _points[index];
    var sec = WeightCurveGeometry.secForX(local.dx, size);
    sec = (sec / WeightCurveEditor.stepSec).round() * WeightCurveEditor.stepSec;
    final lower = index > 0
        ? _points[index - 1].sec + WeightCurve.minGapSec
        : WeightCurve.minSec;
    final upper = index < _points.length - 1
        ? _points[index + 1].sec - WeightCurve.minGapSec
        : WeightCurve.maxSec;
    sec = sec.clamp(lower, math.max(lower, upper)).toDouble();

    var factor = WeightCurveGeometry.factorForY(local.dy, size);
    factor = (factor / WeightCurveEditor.stepFactor).round() *
        WeightCurveEditor.stepFactor;
    factor = factor
        .clamp(WeightCurve.minFactor, WeightCurve.maxFactor)
        .toDouble();
    // 避免浮点累加出现 0.7500000001 这种值。
    factor = double.parse(factor.toStringAsFixed(2));
    return current.copyWith(sec: sec, factor: factor);
  }

  int? _hitIndex(Size size, Offset local) {
    var best = -1;
    var bestDistance = _hitRadius;
    for (var i = 0; i < _points.length; i++) {
      final p = WeightCurveGeometry.offsetFor(point: _points[i], size: size);
      final d = (p - local).distance;
      if (d <= bestDistance) {
        bestDistance = d;
        best = i;
      }
    }
    return best < 0 ? null : best;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SizedBox(
      height: widget.height,
      width: double.infinity,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final size = Size(constraints.maxWidth, widget.height);
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (d) => _onTapDown(size, d.localPosition),
            onPanStart: (d) => _onPanStart(size, d.localPosition),
            onPanUpdate: (d) => _onPanUpdate(size, d.localPosition),
            onPanEnd: (_) => _onPanEnd(),
            onPanCancel: () {
              _dragging = null;
              _willDelete = false;
              setState(() {});
            },
            child: CustomPaint(
              size: size,
              painter: WeightCurvePainter(
                points: _points,
                selectedIndex: widget.selectedIndex,
                enabled: widget.enabled,
                accent: cs.primary,
                grid: cs.outlineVariant,
                text: cs.onSurfaceVariant,
                background: cs.surfaceContainerHighest.withValues(alpha: 0.28),
                deleting: _willDelete,
              ),
            ),
          );
        },
      ),
    );
  }
}

/// 曲线几何：手势、绘制、单测共用同一套坐标换算（纯函数）。
///
/// 横轴线性映射 `[minSec, maxSec]`，纵轴线性映射 `[minFactor, maxFactor]`。
class WeightCurveGeometry {
  static const double leftPad = 40;
  static const double rightPad = 14;
  static const double topPad = 12;
  static const double bottomPad = 26;

  static Rect plotRect(Size size) => Rect.fromLTRB(
        leftPad,
        topPad,
        math.max(leftPad + 1, size.width - rightPad),
        math.max(topPad + 1, size.height - bottomPad),
      );

  static bool inPlot(Size size, Offset local) =>
      plotRect(size).inflate(4).contains(local);

  static double xForSec(double sec, Size size) {
    final plot = plotRect(size);
    final t = ((sec - WeightCurve.minSec) /
            (WeightCurve.maxSec - WeightCurve.minSec))
        .clamp(0.0, 1.0);
    return plot.left + t * plot.width;
  }

  static double secForX(double x, Size size) {
    final plot = plotRect(size);
    final t = ((x - plot.left) / plot.width).clamp(0.0, 1.0);
    return WeightCurve.minSec +
        t * (WeightCurve.maxSec - WeightCurve.minSec);
  }

  static double yForFactor(double factor, Size size) {
    final plot = plotRect(size);
    final t = ((WeightCurve.maxFactor - factor) /
            (WeightCurve.maxFactor - WeightCurve.minFactor))
        .clamp(0.0, 1.0);
    return plot.top + t * plot.height;
  }

  static double factorForY(double y, Size size) {
    final plot = plotRect(size);
    final t = ((y - plot.top) / plot.height).clamp(0.0, 1.0);
    return WeightCurve.maxFactor -
        t * (WeightCurve.maxFactor - WeightCurve.minFactor);
  }

  static Offset offsetFor({required WeightCurvePoint point, required Size size}) =>
      Offset(xForSec(point.sec, size), yForFactor(point.factor, size));
}

/// 曲线画笔：网格 + 阶梯插值折线 + 面渐变 + 控制点。
class WeightCurvePainter extends CustomPainter {
  WeightCurvePainter({
    required this.points,
    required this.selectedIndex,
    required this.enabled,
    required this.accent,
    required this.grid,
    required this.text,
    required this.background,
    this.deleting = false,
  });

  final List<WeightCurvePoint> points;
  final int? selectedIndex;
  final bool enabled;
  final Color accent;
  final Color grid;
  final Color text;
  final Color background;

  /// 正在把节点拖出图外（松手即删）：该节点画成删除色。
  final bool deleting;

  /// 关闭态统一降到 38%（与 `SettingsTile` 的禁用透明度同口径）。
  static const double _disabledAlpha = 0.38;

  @override
  void paint(Canvas canvas, Size size) {
    final plot = WeightCurveGeometry.plotRect(size);
    final dim = enabled ? 1.0 : _disabledAlpha;
    final accentColor = accent.withValues(alpha: dim);
    final gridColor = grid.withValues(alpha: 0.7 * dim);
    final textColor = text.withValues(alpha: dim);

    canvas.drawRRect(
      RRect.fromRectAndRadius(plot, const Radius.circular(kRadius12)),
      Paint()..color = background.withValues(alpha: 0.28 * dim),
    );

    _drawGrid(canvas, size, plot, gridColor);
    _drawCurve(canvas, size, plot, accentColor, dim);
    _drawLabels(canvas, size, plot, textColor);

    if (!enabled) _drawDisabledOverlay(canvas, plot, textColor);
  }

  void _drawGrid(Canvas canvas, Size size, Rect plot, Color color) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1;
    // 纵轴 0.5 / 0.75 / 1.0 / 1.25 / 1.5，1.0 为中性线加重。
    for (final f in const [0.5, 0.75, 1.0, 1.25, 1.5]) {
      final y = WeightCurveGeometry.yForFactor(f, size);
      canvas.drawLine(
        Offset(plot.left, y),
        Offset(plot.right, y),
        Paint()
          ..color = color
          ..strokeWidth = f == 1.0 ? 1.4 : 1,
      );
    }
    // 横轴刻度：1 / 5 / 10 / 30 / 60 分钟（与标签一致）。
    for (final sec in _xTicks) {
      final x = WeightCurveGeometry.xForSec(sec, size);
      canvas.drawLine(Offset(x, plot.top), Offset(x, plot.bottom), paint);
    }
  }

  static const List<double> _xTicks = [60, 300, 600, 1800, 3600];

  void _drawCurve(
      Canvas canvas, Size size, Rect plot, Color accentColor, double dim) {
    if (points.isEmpty) return;
    final pts = [
      for (final p in points)
        WeightCurveGeometry.offsetFor(point: p, size: size),
    ];

    // 曲线本体：左端外推为常数（从绘图区左缘平拉到首点），段间直连，
    // 右端外推为常数（从末点平拉到右缘）。
    final line = Path()
      ..moveTo(plot.left, pts.first.dy)
      ..lineTo(pts.first.dx, pts.first.dy);
    for (var i = 1; i < pts.length; i++) {
      line.lineTo(pts[i].dx, pts[i].dy);
    }
    line.lineTo(plot.right, pts.last.dy);

    final fill = Path.from(line)
      ..lineTo(plot.right, plot.bottom)
      ..lineTo(plot.left, plot.bottom)
      ..close();
    canvas.drawPath(
      fill,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            accentColor.withValues(alpha: 0.26 * dim),
            accentColor.withValues(alpha: 0.02 * dim),
          ],
        ).createShader(plot),
    );
    canvas.drawPath(
      line,
      Paint()
        ..color = accentColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.2
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round,
    );

    for (var i = 0; i < pts.length; i++) {
      final isSelected = selectedIndex == i;
      final isDeleting = deleting && isSelected;
      final color = isDeleting
          ? const Color(0xFFE53935).withValues(alpha: dim)
          : accentColor;
      canvas.drawCircle(pts[i], isSelected ? 7 : 5, Paint()..color = color);
      canvas.drawCircle(
        pts[i],
        isSelected ? 3.2 : 2.2,
        Paint()..color = Colors.white.withValues(alpha: dim),
      );
    }
  }

  void _drawLabels(Canvas canvas, Size size, Rect plot, Color color) {
    for (final entry in const [
      (1.5, '×1.5'),
      (1.0, '×1.0'),
      (0.5, '×0.5'),
    ]) {
      final y = WeightCurveGeometry.yForFactor(entry.$1, size);
      _text(canvas, entry.$2, Offset(plot.left - 6, y),
          color: color, alignRight: true, anchorMiddle: true);
    }
    for (final entry in const [
      (60.0, '1 分'),
      (300.0, '5 分'),
      (600.0, '10 分'),
      (1800.0, '30 分'),
      (3600.0, '1 时'),
    ]) {
      final x = WeightCurveGeometry.xForSec(entry.$1, size);
      _text(canvas, entry.$2, Offset(x, plot.bottom + 7),
          color: color, anchorMiddle: true);
    }
  }

  void _drawDisabledOverlay(Canvas canvas, Rect plot, Color color) {
    _text(
      canvas,
      '已关闭，曲线不生效',
      plot.center,
      color: color,
      anchorMiddle: true,
      fontSize: 12,
    );
  }

  void _text(
    Canvas canvas,
    String value,
    Offset offset, {
    required Color color,
    bool alignRight = false,
    bool anchorMiddle = false,
    double fontSize = 10,
  }) {
    final painter = TextPainter(
      text: TextSpan(
        text: value,
        style: TextStyle(fontSize: fontSize, color: color),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    var dx = offset.dx;
    if (alignRight) dx -= painter.width;
    if (anchorMiddle) dx -= painter.width / 2;
    var dy = offset.dy;
    if (anchorMiddle) dy -= painter.height / 2;
    painter.paint(canvas, Offset(dx, dy));
  }

  @override
  bool shouldRepaint(covariant WeightCurvePainter oldDelegate) =>
      !listEquals(points, oldDelegate.points) ||
      selectedIndex != oldDelegate.selectedIndex ||
      enabled != oldDelegate.enabled ||
      deleting != oldDelegate.deleting ||
      accent != oldDelegate.accent;
}
