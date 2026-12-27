import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/player_provider.dart';
import '../theme/app_spacing.dart';
import 'app_icons.dart';

/// 播放模式选择（stage2.md §3）：顺序 / 列表循环 / 单曲循环 / 随机播放。
class PlayModeSelector extends StatelessWidget {
  const PlayModeSelector({super.key});

  @override
  Widget build(BuildContext context) {
    final player = context.watch<PlayerProvider>();
    final scheme = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final m in PlayMode.values)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: kSpace4),
            child: IconButton(
              iconSize: 22,
              icon: AppIcon(icon: _iconOf(m)),
              tooltip: _labelOf(m),
              color: player.mode == m ? scheme.primary : null,
              onPressed: () => player.setMode(m),
            ),
          ),
      ],
    );
  }

  static AppIconData _iconOf(PlayMode m) => switch (m) {
        PlayMode.sequence => AppIconData.playlistPlay,
        PlayMode.loopList => AppIconData.repeat,
        PlayMode.loopOne => AppIconData.repeatOne,
        PlayMode.weighted => AppIconData.shuffle,
      };

  static String _labelOf(PlayMode m) => switch (m) {
        PlayMode.sequence => '顺序播放',
        PlayMode.loopList => '列表循环',
        PlayMode.loopOne => '单曲循环',
        PlayMode.weighted => '随机播放',
      };
}
