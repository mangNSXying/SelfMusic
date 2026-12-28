import 'package:flutter/material.dart';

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
