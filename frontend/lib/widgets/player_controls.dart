import 'package:flutter/material.dart';

import '../control/control_context.dart';
import '../control/playback_executor.dart';
import '../providers/player_provider.dart';
import '../services/haptics.dart';
import '../utils/duration_format.dart';
import 'app_icons.dart';
import 'app_toast.dart';
import 'pressable.dart';
import '../theme/app_metrics.dart';
import '../theme/app_spacing.dart';

/// 播放模式：单击循环切换，非「顺序播放」时高亮。
class ModeButton extends StatelessWidget {
  final PlayerProvider player;
  final ColorScheme cs;
  final double scale;

  /// 命中区与内边距；迷你条传 44 / EdgeInsets.zero，播放页保持默认。
  final double buttonSize;
  final EdgeInsetsGeometry padding;
  final Color? inactiveColor;

  const ModeButton({
    super.key,
    required this.player,
    required this.cs,
    this.scale = 1.0,
    this.buttonSize = 48,
    this.padding = const EdgeInsets.all(kSpace8),
    this.inactiveColor,
  });

  @override
  Widget build(BuildContext context) {
    final controlState = selectPlaybackControl<(bool, String)>(
      context,
      (c) => (c.isControllerView, c.displayPlayModeName),
      fallback: (false, ''),
    );
    final control = readPlaybackControl(context);
    final controllerView = controlState.$1;
    final m = controllerView
        ? playModeFromName(controlState.$2)
        : player.mode;
    final active = m != PlayMode.sequence;
    return IconButton(
      iconSize: 22 * scale,
      color: active
          ? cs.primary
          : (inactiveColor ?? cs.onSurface.withValues(alpha: 0.7)),
      constraints:
          BoxConstraints.tightFor(width: buttonSize, height: buttonSize),
      style: IconButton.styleFrom(
        fixedSize: Size(buttonSize, buttonSize),
        padding: padding,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      padding: padding,
      tooltip: '播放模式：${_label(m)}（点击切换）',
      icon: AppIcon(icon: _icon(m)),
      onPressed: () {
        Haptics.fire(HapticStrength.light);
        final next = PlayMode.values[(m.index + 1) % PlayMode.values.length];
        if (controllerView) {
          control!.requestPlayMode(next.name).catchError((Object e) {
            AppToast.show('切换播放模式失败：$e', isError: true);
          });
        } else if (control != null) {
          control.requestPlayMode(next.name);
        } else {
          player.setMode(next);
        }
        AppToast.show('播放模式：${_label(next)}', isError: false);
      },
    );
  }

  static AppIconData _icon(PlayMode m) => switch (m) {
        PlayMode.sequence => AppIconData.playlistPlay,
        PlayMode.loopList => AppIconData.repeat,
        PlayMode.loopOne => AppIconData.repeatOne,
        PlayMode.weighted => AppIconData.shuffle,
      };

  static String _label(PlayMode m) => switch (m) {
        PlayMode.sequence => '顺序播放',
        PlayMode.loopList => '列表循环',
        PlayMode.loopOne => '单曲循环',
        PlayMode.weighted => '随机播放',
      };
}

/// 进度条（v5 设计稿：细进度 + 下方时间标签）。
///
/// [inlineTime] 为迷你条紧凑用法：时间在轨道两端上方、轨道铺满宽度，
/// 隐藏断网提示；[compact] 与播放页共用同一 Slider，只套紧凑主题
/// （5px 轨 / 10 thumb / overlay 0），供固定高度横屏条使用。
class PlayerSeek extends StatefulWidget {
  final PlayerProvider player;
  final ColorScheme cs;

  /// 进度条下方是否显示时间（横屏三列页隐藏，把空间留给封面）。
  final bool showTime;

  /// 时间是否内联：位于轨道两端上方；迷你条使用。
  final bool inlineTime;

  /// inlineTime 时进度区的固定高度；迷你条按 48 - play 传入。
  final double inlineHeight;

  /// 时间行与轨道之间的固定安全距离；字体变化只向上长，不压轨道。
  final double inlineTimeGap;

  /// 紧凑轨道/滑块/高度；播放页使用默认值。
  final bool compact;

  /// 进度条/时间字号缩放。
  final double scale;

  const PlayerSeek({
    super.key,
    required this.player,
    required this.cs,
    this.showTime = true,
    this.inlineTime = false,
    this.inlineHeight = 16,
    this.inlineTimeGap = 6,
    this.compact = false,
    this.scale = 1.0,
  });

  @override
  State<PlayerSeek> createState() => _PlayerSeekState();
}

/// 播放/暂停主键（竖屏控制行与横屏竖向控制共用）。
class PlayPauseButton extends StatelessWidget {
  final PlayerProvider player;
  final ColorScheme cs;
  final double size;

  /// 按压缩放外的内边距；迷你条固定高度时传 EdgeInsets.zero。
  final EdgeInsetsGeometry padding;

  const PlayPauseButton({
    super.key,
    required this.player,
    required this.cs,
    required this.size,
    this.padding = const EdgeInsets.all(kSpace8),
  });

  @override
  Widget build(BuildContext context) {
    final controlState = selectPlaybackControl<(bool, bool?)>(
      context,
      (c) => (
        c.isControllerView,
        c.isControllerView ? c.displayPlaying : null,
      ),
      fallback: (false, null),
    );
    return ListenableBuilder(
      listenable: player,
      builder: (c, _) {
        // 控制端显示会话播放态；本地/被控端显示本机 PlayerProvider 目标态。
        final playing = controlState.$1
            ? (controlState.$2 ?? false)
            : player.playing;
        return Pressable(
          onPressed: player.toggle,
          tooltip: playing ? '暂停' : '播放',
          pressedScale: 0.85,
          padding: padding,
          child: AppIcon(
            icon: playing ? AppIconData.pauseCircle : AppIconData.playCircle,
            size: size,
            color: cs.primary,
          ),
        );
      },
    );
  }
}

class _PlayerSeekState extends State<PlayerSeek> {
  /// 拖动中的 thumb 位置（毫秒）：拖动过程只更新本地，松手才 seek 一次。
  double? _dragValue;

  @override
  Widget build(BuildContext context) {
    final state = selectPlaybackControl<
        ({
          bool controllerView,
          Duration position,
          Duration duration,
          bool reconnecting,
        })>(
      context,
      (c) {
        if (!c.isControllerView) {
          return (
            controllerView: false,
            position: Duration.zero,
            duration: Duration.zero,
            reconnecting: false,
          );
        }
        return (
          controllerView: true,
          position: c.displayPosition,
          duration: c.displayDuration ?? Duration.zero,
          reconnecting: c.reconnecting,
        );
      },
      fallback: (
        controllerView: false,
        position: Duration.zero,
        duration: Duration.zero,
        reconnecting: false,
      ),
    );
    if (state.controllerView) {
      final control = readPlaybackControl(context);
      if (control == null) return const SizedBox.shrink();
      return ListenableBuilder(
        listenable: control.remotePosition,
        builder: (c, _) {
          final pos = control.displayPosition;
          final dur = control.displayDuration ?? Duration.zero;
          return _seekUi(context, pos, dur,
              interactive: !control.reconnecting);
        },
      );
    }
    return StreamBuilder<Duration>(
      stream: widget.player.positionTickerStream,
      builder: (c, _) {
        final pos = widget.player.position;
        final dur = widget.player.duration ?? Duration.zero;
        return _seekUi(context, pos, dur,
            interactive: true, showReconnecting: widget.player.reconnecting);
      },
    );
  }

  Widget _seekUi(
    BuildContext context,
    Duration pos,
    Duration dur, {
    required bool interactive,
    bool showReconnecting = false,
  }) {
    final max = dur.inMilliseconds.toDouble();
    final cur = pos.inMilliseconds
        .toDouble()
        .clamp(0, max == 0 ? 1 : max)
        .toDouble();
    final shown =
        _dragValue?.clamp(0, max == 0 ? 1 : max).toDouble() ?? cur;

    final slider = SliderTheme(
      data: SliderTheme.of(context).copyWith(
        trackHeight: widget.compact ? 5 : 4 * widget.scale,
        thumbShape: RoundSliderThumbShape(
            enabledThumbRadius: widget.compact ? 5 : 6 * widget.scale),
        overlayShape: RoundSliderOverlayShape(
            overlayRadius: widget.compact ? 0 : 14 * widget.scale),
        activeTrackColor: widget.cs.primary,
        inactiveTrackColor: widget.cs.onSurface.withValues(alpha: 0.12),
        thumbColor: widget.cs.primary,
      ),
      child: Slider(
        min: 0,
        max: max == 0 ? 1 : max,
        value: shown,
        onChanged: interactive ? (v) => setState(() => _dragValue = v) : null,
        onChangeEnd: interactive
            ? (v) {
                Haptics.fire(HapticStrength.light);
                setState(() => _dragValue = null);
                widget.player.seek(Duration(milliseconds: v.toInt()));
              }
            : null,
      ),
    );

    if (widget.inlineTime) {
      final timeStyle = scaleTextStyle(
        Theme.of(context).textTheme.bodyMedium?.copyWith(
              fontFamily: 'monospace',
              fontFeatures: const [FontFeature.tabularFigures()],
              color: widget.cs.onSurface.withValues(alpha: 0.62),
            ),
        widget.scale,
      );
      return SizedBox(
        height: widget.inlineHeight,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: slider,
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: widget.inlineHeight + widget.inlineTimeGap,
              child: Row(
                children: [
                  Text(
                    formatClock(Duration(milliseconds: shown.toInt())),
                    maxLines: 1,
                    style: timeStyle,
                  ),
                  const Spacer(),
                  Text(
                    formatClock(dur),
                    maxLines: 1,
                    style: timeStyle,
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!widget.compact && showReconnecting)
          Padding(
            padding: EdgeInsets.only(bottom: 6 * widget.scale),
            child: Text(
              '网络已断开，恢复后自动继续播放…',
              textAlign: TextAlign.center,
              style: scaleTextStyle(
                Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: widget.cs.onSurface.withValues(alpha: 0.6),
                    ),
                widget.scale,
              ),
            ),
          ),
        slider,
        if (widget.showTime)
          Padding(
            padding: EdgeInsets.symmetric(horizontal: 8 * widget.scale),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                    formatClock(Duration(milliseconds: shown.toInt())),
                    style: scaleTextStyle(
                      Theme.of(context).textTheme.bodyMedium?.copyWith(
                            fontFamily: 'monospace',
                            fontFeatures: const [
                              FontFeature.tabularFigures()
                            ],
                          ),
                      widget.scale,
                    )),
                Text(formatClock(dur),
                    style: scaleTextStyle(
                      Theme.of(context).textTheme.bodyMedium?.copyWith(
                            fontFamily: 'monospace',
                            fontFeatures: const [
                              FontFeature.tabularFigures()
                            ],
                          ),
                      widget.scale,
                    )),
              ],
            ),
          ),
      ],
    );
  }
}
