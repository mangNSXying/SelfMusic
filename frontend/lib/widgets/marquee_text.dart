import 'package:flutter/material.dart';

/// 单行文本，超长时自动横向滚动（marquee）替代折行/省略：
/// - 不超长：按普通单行文本渲染；
/// - 超长：向左单向滚动到末尾，短暂停顿后回到开头循环；点击可暂停/继续；
/// - 始终单行，避免长标题/长歌词折行挤占纵向空间。
class MarqueeText extends StatefulWidget {
  final String text;
  final TextStyle? style;
  final TextAlign textAlign;

  /// 交互分段使用真实子控件；随文字一起平移，命中区不会停在原位。
  final Widget? content;
  final InlineSpan? measureSpan;

  /// 单程滚动时长（超长文本按长度自适应放大）。
  final Duration baseDuration;

  /// 短文本（无需滚动）时的对齐方式；为空时保持原组件尺寸不变。
  final AlignmentGeometry? alignment;

  const MarqueeText(
    this.text, {
    super.key,
    this.style,
    this.content,
    this.measureSpan,
    this.textAlign = TextAlign.center,
    this.baseDuration = const Duration(milliseconds: 6000),
    this.alignment,
  });

  @override
  State<MarqueeText> createState() => _MarqueeTextState();
}

class _MarqueeTextState extends State<MarqueeText>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  bool _running = true;
  bool _pressed = false;

  /// 一个滚动周期里实际行进的时间占比（后半段为末尾停顿）。
  double _travelFraction = 1.0;

  static const Duration _endHold = Duration(milliseconds: 500);

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: widget.baseDuration);
  }

  @override
  void didUpdateWidget(covariant MarqueeText old) {
    super.didUpdateWidget(old);
    if (widget.text != old.text) {
      _pressed = false;
      _running = true;
      _ctrl
        ..stop()
        ..reset();
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _startIfNeeded(double overflow) {
    if (overflow > 0.5 && _running && !_pressed && !_ctrl.isAnimating) {
      final ratio = (overflow + _gap) / 200;
      final travel = widget.baseDuration * ratio.clamp(1.0, 4.0);
      final cycle = travel + _endHold;
      _travelFraction = travel.inMicroseconds / cycle.inMicroseconds;
      _ctrl.duration = cycle;
      _ctrl.repeat(reverse: false);
    }
  }

  double get _gap => 28.0;

  @override
  Widget build(BuildContext context) {
    // R-4 按需运行：宿主处于 TickerMode 关闭态（路由不可见/被覆盖/后台）时
    // 停表，避免无限 repeat 使引擎无法进入空闲、与滚动/过渡叠加时每帧成本翻倍。
    final tickerEnabled = TickerMode.valuesOf(context).enabled;
    return LayoutBuilder(builder: (context, constraints) {
      final tp = TextPainter(
        text: widget.measureSpan ??
            TextSpan(text: widget.text, style: widget.style),
        textDirection: TextDirection.ltr,
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: 1,
      )..layout();
      final maxW = constraints.maxWidth;
      final overflow = tp.width - maxW;
      final height = tp.height;
      tp.dispose();

      if (overflow <= 0.5) {
        _ctrl
          ..stop()
          ..value = 0;
        final shortChild = widget.content ??
            Text(
              widget.text,
              style: widget.style,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: widget.textAlign,
            );
        final alignment = widget.alignment;
        return alignment == null
            ? shortChild
            : Align(alignment: alignment, child: shortChild);
      }

      if (tickerEnabled) {
        _startIfNeeded(overflow);
      } else {
        _ctrl.stop();
      }

      return Listener(
          onPointerDown: (_) {
            _pressed = true;
            _ctrl.stop();
          },
          onPointerUp: (_) => setState(() => _pressed = false),
          onPointerCancel: (_) => setState(() => _pressed = false),
          child: ClipRect(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: () {
                setState(() {
                  _running = !_running;
                  if (_running) {
                    _startIfNeeded(overflow);
                  } else {
                    _ctrl.stop();
                  }
                });
              },
              child: AnimatedBuilder(
                animation: _ctrl,
                child: widget.content ??
                    Text(widget.text,
                        style: widget.style, maxLines: 1, softWrap: false),
                builder: (context, child) {
                  final progress = _travelFraction <= 0
                      ? 0.0
                      : (_ctrl.value / _travelFraction).clamp(0.0, 1.0);
                  final shift = -(overflow + _gap) * progress;
                  return SizedBox(
                    height: height,
                    child: Stack(
                      children: [
                        Positioned(
                          left: 0,
                          top: 0,
                          child: Transform.translate(
                            offset: Offset(shift, 0),
                            child: child,
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ));
    });
  }
}
