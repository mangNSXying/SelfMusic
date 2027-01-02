import 'dart:async';

import 'package:flutter/material.dart';

import '../control/control_context.dart';
import '../control/playback_control_provider.dart';
import '../providers/player_provider.dart';
import '../theme/app_spacing.dart';
import 'app_icons.dart';

export 'app_icons.dart' show appVolumeWaveCount;

/// 应用内音量图标：统一矢量图标集中的 `volume`，声波格数随 [volume] 变化。
///
/// [filled] 为 true 时喇叭实心填充（高亮态），声波/静音 × 仍保持描边。
class AppVolumeIcon extends StatelessWidget {
  const AppVolumeIcon({
    super.key,
    required this.volume,
    this.size,
    this.color,
    this.filled = false,
  });

  final int volume;
  final double? size;
  final Color? color;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    return AppIcon(
      icon: filled ? AppIconData.volumeFilled : AppIconData.volume,
      volume: volume,
      size: size,
      color: color,
    );
  }
}

Future<void> showAppVolumeSheet(
  BuildContext context,
  PlayerProvider player,
) {
  return showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    builder: (_) => _AppVolumeSheet(player: player),
  );
}

class AppVolumeButton extends StatelessWidget {
  const AppVolumeButton({
    super.key,
    required this.player,
    this.scale = 1.0,
    this.iconSize = 22,
    this.buttonSize = 48,
    this.padding = const EdgeInsets.all(kSpace8),
    this.inactiveColor,
  });

  final PlayerProvider player;
  final double scale;
  final double iconSize;

  /// 命中区与内边距；迷你条传 44 / EdgeInsets.zero，播放页保持默认。
  final double buttonSize;
  final EdgeInsetsGeometry padding;
  final Color? inactiveColor;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: player,
      builder: (context, _) {
        final volume = player.appVolume;
        final highlighted = volume == 0 || volume >= 100;
        return IconButton(
          iconSize: iconSize * scale,
          constraints:
              BoxConstraints.tightFor(width: buttonSize, height: buttonSize),
          style: IconButton.styleFrom(
            fixedSize: Size(buttonSize, buttonSize),
            padding: padding,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          padding: padding,
          tooltip: volume == 0 ? '取消静音' : '音量 $volume%',
          // 静音（0%）与满音量（100%）作为两个边界状态都走主色高亮 + 实心喇叭。
          color: highlighted
              ? cs.primary
              : (inactiveColor ?? cs.onSurface.withValues(alpha: 0.55)),
          icon: AppVolumeIcon(volume: volume, filled: highlighted),
          onPressed: () => showAppVolumeSheet(context, player),
        );
      },
    );
  }
}

/// 遥控控制端的远程音量按钮：外观与 [AppVolumeButton] 一致，但读取并调节目标端音量。
class RemoteVolumeButton extends StatelessWidget {
  const RemoteVolumeButton({
    super.key,
    this.scale = 1.0,
    this.iconSize = 22,
    this.buttonSize = 48,
    this.padding = const EdgeInsets.all(kSpace8),
    this.inactiveColor,
  });

  final double scale;
  final double iconSize;
  final double buttonSize;
  final EdgeInsetsGeometry padding;
  final Color? inactiveColor;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final state = selectPlaybackControl<(bool, int?, bool)>(
      context,
      (c) => (c.isRemoteController, c.remoteTargetVolume, c.reconnecting),
      fallback: (false, null, false),
    );
    if (!state.$1) return const SizedBox.shrink();
    final volume = state.$2 ?? 100;
    final enabled = !state.$3;
    final highlighted = volume == 0 || volume >= 100;
    return IconButton(
      iconSize: iconSize * scale,
      constraints:
          BoxConstraints.tightFor(width: buttonSize, height: buttonSize),
      style: IconButton.styleFrom(
        fixedSize: Size(buttonSize, buttonSize),
        padding: padding,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      padding: padding,
      tooltip: volume == 0 ? '取消静音' : '远程音量 $volume%',
      color: highlighted
          ? cs.primary
          : (inactiveColor ?? cs.onSurface.withValues(alpha: 0.55)),
      icon: AppVolumeIcon(volume: volume, filled: highlighted),
      onPressed: enabled ? () => showRemoteVolumeSheet(context) : null,
    );
  }
}

Future<void> showRemoteVolumeSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    builder: (_) => const _RemoteVolumeSheet(),
  );
}

/// 远程音量滑块：用于目标设备卡片内联与远程音量面板；拖动结束才发送命令。
class RemoteVolumeSlider extends StatefulWidget {
  const RemoteVolumeSlider({
    super.key,
    this.sliderKey,
    this.showIconButton = false,
    this.showPercent = false,
    this.enabled = true,
  });

  final Key? sliderKey;
  final bool showIconButton;
  final bool showPercent;
  final bool enabled;

  @override
  State<RemoteVolumeSlider> createState() => _RemoteVolumeSliderState();
}

class _RemoteVolumeSliderState extends State<RemoteVolumeSlider> {
  double? _dragValue;
  Timer? _releaseTimer;

  @override
  void dispose() {
    _releaseTimer?.cancel();
    super.dispose();
  }

  void _sendEnd(PlaybackControlProvider control, double value) {
    _releaseTimer?.cancel();
    unawaited(control.setRemoteVolume(value.round()));
    _releaseTimer = Timer(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _dragValue = null);
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final state = selectPlaybackControl<(bool, int?, bool)>(
      context,
      (c) => (c.isRemoteController, c.remoteTargetVolume, c.reconnecting),
      fallback: (false, null, false),
    );
    if (!state.$1) return const SizedBox.shrink();
    final control = readPlaybackControl(context);
    final reported = state.$2 ?? 100;
    final value = (_dragValue ?? reported.toDouble()).round().clamp(0, 100);
    final enabled = widget.enabled && !state.$3 && control != null;
    return Row(
      children: [
        if (widget.showIconButton)
          IconButton(
            tooltip: value == 0 ? '取消静音' : '静音',
            visualDensity: VisualDensity.compact,
            icon: AppVolumeIcon(volume: value),
            onPressed: enabled
                ? () {
                    _releaseTimer?.cancel();
                    setState(() => _dragValue = null);
                    unawaited(control.toggleRemoteVolumeMute());
                  }
                : null,
          ),
        Expanded(
          child: Slider(
            key: widget.sliderKey,
            value: value.toDouble(),
            min: 0,
            max: 100,
            divisions: 100,
            label: '$value%',
            onChanged: enabled
                ? (v) => setState(() => _dragValue = v)
                : null,
            onChangeEnd: enabled
                ? (v) {
                    final c = readPlaybackControl(context);
                    if (c != null) _sendEnd(c, v);
                  }
                : null,
          ),
        ),
        if (widget.showPercent)
          SizedBox(
            width: 42,
            child: Text(
              '$value%',
              textAlign: TextAlign.right,
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: cs.onSurfaceVariant),
            ),
          ),
      ],
    );
  }
}

class _RemoteVolumeSheet extends StatelessWidget {
  const _RemoteVolumeSheet();

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final state = selectPlaybackControl<(String, bool)>(
      context,
      (c) => (c.activeTargetName, c.reconnecting),
      fallback: ('', false),
    );
    final targetName = state.$1;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        kSpace16,
        20,
        16 + MediaQuery.viewPaddingOf(context).bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text('远程音量', style: textTheme.titleMedium),
              const Spacer(),
              Text(
                '0–100%',
                style: textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
            ],
          ),
          const SizedBox(height: kSpace8),
          RemoteVolumeSlider(
            sliderKey: const ValueKey('remote-volume-slider'),
            showIconButton: true,
            showPercent: true,
            enabled: !state.$2,
          ),
          Text(
            targetName.isEmpty
                ? '调节目标设备的应用音量；不影响本机'
                : '调节「$targetName」的应用音量；不影响本机',
            style: textTheme.bodySmall?.copyWith(
              color: cs.onSurface.withValues(alpha: 0.6),
            ),
          ),
        ],
      ),
    );
  }
}

class _AppVolumeSheet extends StatelessWidget {
  const _AppVolumeSheet({required this.player});

  final PlayerProvider player;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return ListenableBuilder(
      listenable: player,
      builder: (context, _) {
        final volume = player.appVolume;
        return Padding(
          padding: EdgeInsets.fromLTRB(
            20,
            kSpace16,
            20,
            16 + MediaQuery.viewPaddingOf(context).bottom,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Text('应用音量', style: textTheme.titleMedium),
                  const Spacer(),
                  Text(
                    '$volume%',
                    style: textTheme.titleMedium?.copyWith(color: cs.primary),
                  ),
                ],
              ),
              const SizedBox(height: kSpace8),
              Row(
                children: [
                  IconButton(
                    tooltip: volume == 0 ? '取消静音' : '静音',
                    icon: AppVolumeIcon(volume: volume),
                    onPressed: player.toggleAppVolumeMute,
                  ),
                  Expanded(
                    child: Slider(
                      value: volume.toDouble(),
                      min: 0,
                      max: 100,
                      divisions: 100,
                      label: '$volume%',
                      onChanged: (v) => player.setAppVolume(v.round()),
                    ),
                  ),
                ],
              ),
              Text(
                '独立于系统音量；0% 静音但播放继续',
                style: textTheme.bodySmall?.copyWith(
                  color: cs.onSurface.withValues(alpha: 0.6),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
