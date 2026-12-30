import 'package:flutter/material.dart';

import '../control/control_context.dart';
import '../theme/app_metrics.dart';
import '../theme/app_spacing.dart';
import 'playback_device_sheet.dart';

/// 标题栏状态胶囊：位于歌名所在的标题行，不在歌手栏；胶囊内无展开箭头。
///
/// 本地播放为中性样式；遥控中/被控中/齐播中为主题强调色 + 实时圆点。
/// 未配对或服务端不支持播控能力时完全不显示。
class PlaybackStateCapsule extends StatelessWidget {
  final bool compact;

  /// 迷你条里整条卡片负责进入播放页，胶囊只作展示不单独响应点击。
  final bool interactive;
  final double scale;

  const PlaybackStateCapsule({
    super.key,
    this.compact = false,
    this.interactive = true,
    this.scale = 1.0,
  });

  @override
  Widget build(BuildContext context) {
    final control = watchPlaybackControl(context);
    if (control == null || !control.showCapsule) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final nonLocal = control.showNonLocalChrome;
    final label = control.stateLabel;
    final height = (compact ? 18.0 : 25.0) * (compact ? 1.0 : scale);
    final hPad = compact ? kSpace8 : kSpace8 * scale;
    final dot = compact ? 5.0 : 6.0 * scale;
    final textStyle =
        scaleTextStyle(tt.labelSmall, compact ? 1.0 : scale)?.copyWith(
      fontWeight: nonLocal ? FontWeight.w700 : FontWeight.w600,
      color: nonLocal
          ? cs.onPrimaryContainer
          : cs.onSurface.withValues(alpha: 0.7),
    );

    final bg = nonLocal
        ? cs.primaryContainer.withValues(alpha: 0.88)
        : cs.onSurface.withValues(alpha: 0.055);
    final border = nonLocal
        ? cs.primary.withValues(alpha: 0.28)
        : cs.outlineVariant.withValues(alpha: 0.55);

    final content = Container(
      height: height,
      padding: EdgeInsets.symmetric(horizontal: hPad),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(kRadiusPill),
        border: Border.all(color: border, width: 1),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (nonLocal) ...[
            Container(
              width: dot,
              height: dot,
              decoration: BoxDecoration(
                color: cs.primary,
                shape: BoxShape.circle,
              ),
            ),
            SizedBox(width: kSpace4 * (compact ? 1.0 : scale)),
          ],
          Text(
            label,
            maxLines: 1,
            softWrap: false,
            style: textStyle,
          ),
        ],
      ),
    );

    if (!interactive) {
      return Semantics(label: label, child: content);
    }
    return Semantics(
      button: true,
      label: label,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(kRadiusPill),
          onTap: () => showPlaybackControlPanel(context),
          child: content,
        ),
      ),
    );
  }
}
