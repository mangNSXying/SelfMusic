import 'package:flutter/material.dart';

import '../control/control_context.dart';
import '../control/playback_control_provider.dart';
import '../theme/app_spacing.dart';
import '../theme/app_surfaces.dart';

/// 续播源端待机态：播放页主控区替代普通控制按钮，只保留显式「继续在本机播放」。
/// 状态提示同时服务播放页与迷你条，避免用户不打开设备面板就不知道本机已待机。
class PlaybackStandbyNotice extends StatelessWidget {
  const PlaybackStandbyNotice({super.key, this.scale = 1.0});

  final double scale;

  @override
  Widget build(BuildContext context) {
    final state = selectPlaybackControl<
        ({bool standby, bool uncertain, String? reason, String text})>(
      context,
      (c) => (
        standby: c.isStandby,
        uncertain: c.isStandby && c.standbyUncertain,
        reason: c.isStandby ? c.standbyError : null,
        text: c.isStandby ? c.standbyStatusText : '',
      ),
      fallback: (standby: false, uncertain: false, reason: null, text: ''),
    );
    if (!state.standby) return const SizedBox.shrink();
    final control = readPlaybackControl(context);
    final cs = Theme.of(context).colorScheme;
    final surfaces = surfacesOf(context);
    final uncertain = state.uncertain;
    final reason = state.reason;
    final statusText = state.text;
    return Container(
      padding: EdgeInsets.symmetric(
          horizontal: kSpace16 * scale, vertical: kSpace12 * scale),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(kRadius16 * scale),
        border: Border.all(
            color:
                uncertain ? cs.error.withValues(alpha: 0.45) : surfaces.hairline),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              if (uncertain)
                Icon(Icons.error_outline, size: 20 * scale, color: cs.error)
              else
                SizedBox(
                  width: 18 * scale,
                  height: 18 * scale,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: cs.primary,
                  ),
                ),
              SizedBox(width: kSpace12 * scale),
              Expanded(
                child: Text(
                  statusText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        fontSize: 15 * scale,
                        color: uncertain ? cs.error : cs.onSurface,
                      ),
                ),
              ),
            ],
          ),
          if (reason != null && reason.isNotEmpty) ...[
            SizedBox(height: kSpace4 * scale),
            Text(
              reason,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: cs.onSurface.withValues(alpha: 0.6),
                  ),
            ),
          ],
          SizedBox(height: kSpace12 * scale),
          SizedBox(
            height: 40 * scale,
            child: OutlinedButton(
              onPressed: control?.resumeStandbyLocally,
              style: OutlinedButton.styleFrom(
                padding: EdgeInsets.symmetric(horizontal: kSpace16 * scale),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(kRadius12 * scale),
                ),
              ),
              child: const Text('继续在本机播放'),
            ),
          ),
        ],
      ),
    );
  }
}

/// 迷你条专用待机条：固定 72 高，替代普通播控，只留显式本机恢复入口。
class PlaybackStandbyMiniBar extends StatelessWidget {
  const PlaybackStandbyMiniBar({
    super.key,
    required this.control,
    required this.onOpenPlayer,
    required this.decoration,
  });

  final PlaybackControlProvider control;
  final VoidCallback onOpenPlayer;
  final BoxDecoration decoration;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final uncertain = control.standbyUncertain;
    final reason = control.standbyError;
    final label = (reason != null && reason.isNotEmpty)
        ? '${control.standbyStatusText} · $reason'
        : control.standbyStatusText;
    return Container(
      height: 72,
      padding: const EdgeInsets.only(left: kSpace16, right: kSpace8),
      decoration: decoration,
      child: Row(
        children: [
          Expanded(
            child: InkWell(
              borderRadius: BorderRadius.circular(kRadius12),
              onTap: onOpenPlayer,
              child: Row(
                children: [
                  if (uncertain)
                    Icon(Icons.error_outline, size: 20, color: cs.error)
                  else
                    SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: cs.primary,
                      ),
                    ),
                  const SizedBox(width: kSpace12),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                            color: uncertain ? cs.error : cs.onSurface,
                          ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: kSpace8),
          OutlinedButton(
            onPressed: control.resumeStandbyLocally,
            style: OutlinedButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: kSpace12),
              minimumSize: const Size(0, 36),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(kRadius12),
              ),
            ),
            child: const Text('继续本机播放', maxLines: 1),
          ),
        ],
      ),
    );
  }
}
