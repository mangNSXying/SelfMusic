import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../services/haptics.dart';
import '../theme/app_spacing.dart';
import '../utils/duration_format.dart';
import '../utils/weight_curve.dart';

/// 时长增益曲线编辑器：线性时长轴 + 线性倍率轴，控制点可自由拖动。
///
/// 与 `EqCurveEditor`（对数频率轴 + 固定频段）刻意分开：这里横轴是**线性时长**、
/// 节点横坐标是**曲线形状的一部分**（可拖），两者几何完全不同，共用会互相绑死。
/// 视觉语言保持一致（网格、1.0 加重线、accent 曲线 + 圆形节点、面渐变）。
///
/// 手势：
/// - 按在控制点上 → 立刻赢下手势竞技场（见 [_NodePanGestureRecognizer]），
///   因此**先上下拖也不会滚动外层窗口**；
/// - 拖动 → 节点跟手：横轴吸附 [stepSec]、纵轴吸附 [stepFactor]，横向钳在
///   相邻点之间；贴到横向边界时 [HapticStrength.press] 反馈；
/// - 继续拖出绘图区超过 [deleteOvershoot] → 进入待删除态
///   （[HapticStrength.confirm] 反馈），松手即删除；
/// - 点空白 → 新增节点并选中（已达上限时回调 [onLimitReached]）。
class WeightCurveEditor extends StatefulWidget {
  const WeightCurveEditor({
    super.key,
    required this.points,
    required this.enabled,
    required this.onChanged,
    this.maxSec = WeightCurve.defaultMaxSec,
    this.selectedIndex,
    this.onSelect,
    this.onCommit,
    this.onLimitReached,
    this.height = 220,
  });

  final List<WeightCurvePoint> points;

  /// 曲线开关；关闭时整体灰化且不可交互（图内仍画出形状，便于回看）。
  final bool enabled;

  /// 绘制与手势的横轴上限（秒）。
  final double maxSec;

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

  /// 拖出绘图区多远才触发删除（逻辑像素）：留余量，避免刚到边界就误删。
  static const double deleteOvershoot = 48;

  @override
  State<WeightCurveEditor> createState() => _WeightCurveEditorState();
}

class _WeightCurveEditorState extends State<WeightCurveEditor> {
  Size _size = Size.zero;
  int? _dragging;
  bool _willDelete = false;

  /// 上一次的贴边状态：只在跨档时震一次，避免持续拖动抖成连震。
  bool _atEdge = false;

  /// 命中半径：手指比鼠标粗。
  static const double _hitRadius = 22;

  List<WeightCurvePoint> get _points => widget.points;

  // ---------- 命中与点选 ----------

  int? _hitIndex(Offset local) {
    var best = -1;
    var bestDistance = _hitRadius;
    for (var i = 0; i < _points.length; i++) {
      final p = WeightCurveGeometry.offsetFor(
        point: _points[i],
        size: _size,
        maxSec: widget.maxSec,
      );
      final d = (p - local).distance;
      if (d <= bestDistance) {
        bestDistance = d;
        best = i;
      }
    }
    return best < 0 ? null : best;
  }

  /// 手势竞技场询问「这一按是否落在控制点上」：是则独占本次手势。
  bool _canDragAt(Offset local) => widget.enabled && _hitIndex(local) != null;

  void _handleTap(Offset local) {
    if (!widget.enabled) return;
    final hit = _hitIndex(local);
    if (hit != null) {
      Haptics.fire(HapticStrength.selection);
      widget.onSelect?.call(hit);
      return;
    }
    if (!WeightCurveGeometry.inPlot(_size, local)) return;
    if (_points.length >= WeightCurve.maxPoints) {
      widget.onLimitReached?.call();
      return;
    }
    final point = WeightCurvePoint(
      sec: WeightCurveGeometry.secForX(local.dx, _size, maxSec: widget.maxSec),
      factor: WeightCurveGeometry.factorForY(local.dy, _size),
    );
    final next =
        WeightCurve.normalizePoints([..._points, point], maxSec: widget.maxSec);
    final index = next.indexOf(point);
    widget.onChanged(next);
    widget.onSelect?.call(index < 0 ? null : index);
    Haptics.fire(HapticStrength.light);
    widget.onCommit?.call();
  }

  // ---------- 拖动 ----------

  void _onDragStart(Offset local) {
    final hit = _hitIndex(local);
    if (hit == null) return;
    _dragging = hit;
    _willDelete = false;
    _atEdge = false;
    widget.onSelect?.call(hit);
    setState(() {});
  }

  void _onDragUpdate(Offset local) {
    final i = _dragging;
    if (i == null || i >= _points.length) return;
    final plot = WeightCurveGeometry.plotRect(_size);

    // 横向：吸附 5 秒，并钳在相邻点之间（保持升序与最小间隔）。
    final rawSec =
        WeightCurveGeometry.secForX(local.dx, _size, maxSec: widget.maxSec);
    final snapped = ((rawSec / WeightCurveEditor.stepSec).round() *
            WeightCurveEditor.stepSec)
        .toDouble();
    final lower = i > 0 ? _points[i - 1].sec + WeightCurve.minGapSec : 0.0;
    final upper = i < _points.length - 1
        ? _points[i + 1].sec - WeightCurve.minGapSec
        : widget.maxSec;
    final clampedSec = snapped.clamp(lower, math.max(lower, upper)).toDouble();

    // 纵向：吸附 0.05 档。
    var factor = WeightCurveGeometry.factorForY(local.dy, _size);
    factor = (factor / WeightCurveEditor.stepFactor).round() *
        WeightCurveEditor.stepFactor;
    factor = factor
        .clamp(WeightCurve.minFactor, WeightCurve.maxFactor)
        .toDouble();
    factor = double.parse(factor.toStringAsFixed(2));

    // 贴到横向边界（吸附值越过钳制位置）→ press 反馈，跨档只震一次。
    final atEdge = (snapped - clampedSec).abs() > 0.001;
    if (atEdge && !_atEdge) Haptics.fire(HapticStrength.press);
    _atEdge = atEdge;

    // 拖出绘图区超过 deleteOvershoot → confirm 反馈并进入待删除态。
    final overshoot = math.max(
      math.max(plot.left - local.dx, local.dx - plot.right),
      math.max(plot.top - local.dy, local.dy - plot.bottom),
    );
    final willDelete = overshoot > WeightCurveEditor.deleteOvershoot;
    if (willDelete && !_willDelete) Haptics.fire(HapticStrength.confirm);
    _willDelete = willDelete;

    final updated = [..._points];
    updated[i] = _points[i].copyWith(sec: clampedSec, factor: factor);
    widget.onChanged(
        WeightCurve.normalizePoints(updated, maxSec: widget.maxSec));
    setState(() {});
  }

  void _onDragEnd() {
    final i = _dragging;
    final deleting = _willDelete;
    _dragging = null;
    _willDelete = false;
    _atEdge = false;
    if (i != null && deleting) {
      _deleteAt(i);
    } else {
      Haptics.fire(HapticStrength.light);
      widget.onCommit?.call();
    }
    if (mounted) setState(() {});
  }

  void _onDragCancel() {
    _dragging = null;
    _willDelete = false;
    _atEdge = false;
    if (mounted) setState(() {});
  }

  void _deleteAt(int index) {
    if (_points.length <= 1 || index >= _points.length) return;
    final updated = [..._points]..removeAt(index);
    widget.onChanged(updated);
    widget.onSelect?.call(null);
    widget.onCommit?.call();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SizedBox(
      height: widget.height,
      width: double.infinity,
      child: LayoutBuilder(
        builder: (context, constraints) {
          _size = Size(constraints.maxWidth, widget.height);
          return RawGestureDetector(
            behavior: HitTestBehavior.opaque,
            gestures: {
              TapGestureRecognizer:
                  GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
                () => TapGestureRecognizer(debugOwner: this),
                (r) => r.onTapUp = (d) => _handleTap(d.localPosition),
              ),
              _NodePanGestureRecognizer:
                  GestureRecognizerFactoryWithHandlers<
                      _NodePanGestureRecognizer>(
                () => _NodePanGestureRecognizer(
                  hitTest: _canDragAt,
                  debugOwner: this,
                ),
                (r) {
                  r.dragStartBehavior = DragStartBehavior.down;
                  r.onStart = (d) => _onDragStart(d.localPosition);
                  r.onUpdate = (d) => _onDragUpdate(d.localPosition);
                  r.onEnd = (_) => _onDragEnd();
                  r.onCancel = _onDragCancel;
                },
              ),
            },
            child: CustomPaint(
              size: _size,
              painter: WeightCurvePainter(
                points: _points,
                selectedIndex: widget.selectedIndex,
                enabled: widget.enabled,
                maxSec: widget.maxSec,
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

/// 拖动识别器：**按在控制点上就立刻赢下竞技场**，之后无论往哪个方向拖都归
/// 曲线图处理。
///
/// 这正是「先上下拖会滚动窗口」的根因修复：默认 `PanGestureRecognizer` 要等
/// 位移超过 `touchSlop` 才参与竞技，外层 `SingleChildScrollView` 的竖向拖动
/// 识别器常常先一步接受，手势被抢走。这里在 [addAllowedPointer] 里对「命中
/// 控制点」的按下直接 `resolve(accepted)`——竞技场一旦被接受就结束，滚动识别器
/// 不会再拿到这次手势；没命中控制点时保持不 resolve，点击/滚动照旧交给父级。
class _NodePanGestureRecognizer extends PanGestureRecognizer {
  _NodePanGestureRecognizer({required this.hitTest, super.debugOwner});

  final bool Function(Offset local) hitTest;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    if (hitTest(event.localPosition)) {
      resolve(GestureDisposition.accepted);
    }
  }
}

/// 曲线几何：手势、绘制、单测共用同一套坐标换算（纯函数）。
///
/// 横轴线性映射 `[0, maxSec]`，纵轴线性映射 `[minFactor, maxFactor]`。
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

  static double xForSec(double sec, Size size,
      {double maxSec = WeightCurve.defaultMaxSec}) {
    final plot = plotRect(size);
    final t = (sec / maxSec).clamp(0.0, 1.0);
    return plot.left + t * plot.width;
  }

  static double secForX(double x, Size size,
      {double maxSec = WeightCurve.defaultMaxSec}) {
    final plot = plotRect(size);
    final t = ((x - plot.left) / plot.width).clamp(0.0, 1.0);
    return t * maxSec;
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

  static Offset offsetFor({
    required WeightCurvePoint point,
    required Size size,
    double maxSec = WeightCurve.defaultMaxSec,
  }) =>
      Offset(
        xForSec(point.sec, size, maxSec: maxSec),
        yForFactor(point.factor, size),
      );

  /// 横轴刻度值：从 0 到 [maxSec] **等距**排布（线性轴，不是对数）。
  ///
  /// 间隔取「整齐」时长（见 [tickStepSec]），保证刻度均匀且数值好读。
  static List<double> ticks(double maxSec, {int target = 5}) {
    final step = tickStepSec(maxSec, target: target);
    final out = <double>[];
    for (var v = step; v < maxSec - 0.001; v += step) {
      out.add(v);
    }
    return out;
  }

  /// 刻度间隔：优先选能整除 [maxSec] 的整齐值，无法整除时退到最接近
  /// `maxSec / target` 的候选。
  static double tickStepSec(double maxSec, {int target = 5}) {
    const candidates = <double>[
      30, 60, 120, 300, 600, 900, 1200, 1800, 2700, 3600, 5400, 7200,
    ];
    final ideal = maxSec / target;
    double? exactBest;
    var exactDelta = double.infinity;
    var nearest = candidates.last;
    var nearDelta = double.infinity;
    for (final c in candidates) {
      final ratio = maxSec / c;
      final divides =
          (ratio - ratio.roundToDouble()).abs() < 1e-9 && ratio.round() >= 2;
      if (divides && (c - ideal).abs() < exactDelta) {
        exactDelta = (c - ideal).abs();
        exactBest = c;
      }
      final d = (c - ideal).abs();
      if (d < nearDelta) {
        nearDelta = d;
        nearest = c;
      }
    }
    return exactBest ?? nearest;
  }
}

/// 曲线画笔：网格 + 分段折线 + 面渐变 + 控制点。
class WeightCurvePainter extends CustomPainter {
  WeightCurvePainter({
    required this.points,
    required this.selectedIndex,
    required this.enabled,
    required this.maxSec,
    required this.accent,
    required this.grid,
    required this.text,
    required this.background,
    this.deleting = false,
  });

  final List<WeightCurvePoint> points;
  final int? selectedIndex;
  final bool enabled;
  final double maxSec;
  final Color accent;
  final Color grid;
  final Color text;
  final Color background;

  /// 正在把节点拖出图外（松手即删）：曲线与节点画成删除色。
  final bool deleting;

  /// 关闭态统一降到 38%（与 `SettingsTile` 的禁用透明度同口径）。
  static const double _disabledAlpha = 0.38;

  static const Color _deleteColor = Color(0xFFE53935);

  @override
  void paint(Canvas canvas, Size size) {
    final plot = WeightCurveGeometry.plotRect(size);
    final dim = enabled ? 1.0 : _disabledAlpha;
    final accentColor =
        (deleting ? _deleteColor : accent).withValues(alpha: dim);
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
    if (deleting) _drawDeleteHint(canvas, plot);
  }

  void _drawGrid(Canvas canvas, Size size, Rect plot, Color color) {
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
    // 横轴：等距刻度（线性轴，不是对数）。
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1;
    for (final sec in WeightCurveGeometry.ticks(maxSec)) {
      final x = WeightCurveGeometry.xForSec(sec, size, maxSec: maxSec);
      canvas.drawLine(Offset(x, plot.top), Offset(x, plot.bottom), paint);
    }
  }

  void _drawCurve(
      Canvas canvas, Size size, Rect plot, Color accentColor, double dim) {
    if (points.isEmpty) {
      // 空态：一条 ×1.0 的中性虚线，提示「当前不削弱」。
      final y = WeightCurveGeometry.yForFactor(WeightCurve.neutralFactor, size);
      _dashedLine(canvas, Offset(plot.left, y), Offset(plot.right, y),
          accentColor.withValues(alpha: 0.35 * dim));
      return;
    }
    final pts = [
      for (final p in points)
        WeightCurveGeometry.offsetFor(point: p, size: size, maxSec: maxSec),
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

    for (final p in pts) {
      canvas.drawCircle(p, 5, Paint()..color = accentColor);
      canvas.drawCircle(
        p,
        2.2,
        Paint()..color = Colors.white.withValues(alpha: dim),
      );
    }
    // 选中点叠在最后加大绘制，避免被其它点遮住。
    final sel = selectedIndex;
    if (sel != null && sel >= 0 && sel < pts.length) {
      canvas.drawCircle(pts[sel], 7, Paint()..color = accentColor);
      canvas.drawCircle(
        pts[sel],
        3.2,
        Paint()..color = Colors.white.withValues(alpha: dim),
      );
    }
  }

  void _dashedLine(Canvas canvas, Offset a, Offset b, Color color) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.6;
    const dash = 6.0;
    const gap = 5.0;
    var x = a.dx;
    while (x < b.dx) {
      final end = math.min(x + dash, b.dx);
      canvas.drawLine(Offset(x, a.dy), Offset(end, a.dy), paint);
      x = end + gap;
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
    for (final sec in WeightCurveGeometry.ticks(maxSec)) {
      final x = WeightCurveGeometry.xForSec(sec, size, maxSec: maxSec);
      _text(canvas, formatDuration(sec.round()), Offset(x, plot.bottom + 7),
          color: color, anchorMiddle: true);
    }
  }

  void _drawDisabledOverlay(Canvas canvas, Rect plot, Color color) {
    _text(canvas, '已关闭，曲线不生效', plot.center,
        color: color, anchorMiddle: true, fontSize: 12);
  }

  void _drawDeleteHint(Canvas canvas, Rect plot) {
    _text(canvas, '松手删除此点', Offset(plot.center.dx, plot.top + 12),
        color: _deleteColor, anchorMiddle: true, fontSize: 12);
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
      maxSec != oldDelegate.maxSec ||
      deleting != oldDelegate.deleting ||
      accent != oldDelegate.accent;
}
