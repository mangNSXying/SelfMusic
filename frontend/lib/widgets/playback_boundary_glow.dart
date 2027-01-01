import 'package:flutter/material.dart';

import '../control/control_context.dart';
import '../theme/app_spacing.dart';

/// 播放页边界光晕：非本机状态（遥控中/被控中/齐播中）时叠加在整页四边。
/// 纯视觉层（IgnorePointer），不参与布局、不拦截任何点击和手势。
class PlaybackBoundaryOverlay extends StatelessWidget {
  final Widget child;
  final BorderRadius borderRadius;

  const PlaybackBoundaryOverlay({
    super.key,
    required this.child,
    this.borderRadius = BorderRadius.zero,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = selectPlaybackControl<bool>(
      context,
      (c) => c.showNonLocalChrome,
      fallback: false,
    );
    if (!enabled) return child;
    final cs = Theme.of(context).colorScheme;
    final glow = cs.primary;
    return Stack(
      children: [
        Positioned.fill(child: child),
        Positioned.fill(
          child: IgnorePointer(
            child: _StateGlowLayer(color: glow, borderRadius: borderRadius),
          ),
        ),
      ],
    );
  }
}

class _StateGlowLayer extends StatelessWidget {
  final Color color;
  final BorderRadius borderRadius;
  const _StateGlowLayer({required this.color, required this.borderRadius});

  @override
  Widget build(BuildContext context) {
    final a15 = color.withValues(alpha: 0.15);
    final a60 = color.withValues(alpha: 0.60);
    final transparent = color.withValues(alpha: 0.0);
    return ClipRRect(
      borderRadius: borderRadius,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Positioned(
            left: 0,
            right: 0,
            top: 0,
            height: 46,
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [a15, transparent],
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: 46,
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.bottomCenter,
                  end: Alignment.topCenter,
                  colors: [a15, transparent],
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: 46,
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.centerLeft,
                  end: Alignment.centerRight,
                  colors: [a15, transparent],
                ),
              ),
            ),
          ),
          Positioned(
            right: 0,
            top: 0,
            bottom: 0,
            width: 46,
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.centerRight,
                  end: Alignment.centerLeft,
                  colors: [a15, transparent],
                ),
              ),
            ),
          ),
          DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: borderRadius,
              border: Border.all(color: a60, width: 1.5),
            ),
          ),
        ],
      ),
    );
  }
}

/// 迷你条卡片装饰：本地播放保持原样；非本机状态追加主题强调色描边 + 外发光。
BoxDecoration miniBarEdgeDecorationWithGlow(
  BuildContext context, {
  required BoxDecoration base,
}) {
  final nonLocal = selectPlaybackControl<bool>(
    context,
    (c) => c.showNonLocalChrome,
    fallback: false,
  );
  if (!nonLocal) return base;
  final cs = Theme.of(context).colorScheme;
  final existing = base.boxShadow ?? const <BoxShadow>[];
  return base.copyWith(
    border: Border.all(color: cs.primary.withValues(alpha: 0.62), width: 1),
    boxShadow: [
      BoxShadow(
        color: cs.primary.withValues(alpha: 0.24),
        blurRadius: 22,
        spreadRadius: 1,
      ),
      BoxShadow(
        color: cs.primary.withValues(alpha: 0.10),
        blurRadius: 2,
        spreadRadius: 1,
      ),
      ...existing,
    ],
  );
}

/// 供状态胶囊/面板使用的小圆点。
class LiveDot extends StatelessWidget {
  final Color color;
  final double size;
  const LiveDot({super.key, required this.color, this.size = 6});
  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      );
}

/// 面板/卡片角落的小型强调色圆角容器。
BoxDecoration controlAccentSoftDecoration(ColorScheme cs,
        {double radius = kRadius12}) =>
    BoxDecoration(
      color: cs.primaryContainer.withValues(alpha: 0.62),
      borderRadius: BorderRadius.circular(radius),
      border: Border.all(color: cs.primary.withValues(alpha: 0.20)),
    );
