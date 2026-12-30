import 'package:flutter/material.dart';

import '../models/song.dart';
import '../providers/direct_source_manager.dart';
import '../providers/player_provider.dart';
import '../theme/app_metrics.dart';
import '../theme/app_spacing.dart';
import '../utils/player_info_fields.dart';
import 'app_toast.dart';
import 'status_chip.dart';

/// 播放页信息栏统一渲染组件：按配置顺序渲染字段令牌、分隔符、徽标与高亮。
///
/// 普通字段沿用 `bodySmall` + `monospace` + `onSurface` 60% 透明度并随
/// [scale] 缩放；线路、权重保留徽标样式与交互；音质仅在实际转码且开启
/// 响度均衡时使用主题强调色 + w600 高亮。整栏居中 [Wrap]，仅在实际可见
/// 字段之间插入 ` · `。
class PlayerInfoBar extends StatelessWidget {
  const PlayerInfoBar({
    super.key,
    required this.items,
    required this.data,
    required this.cs,
    this.scale = 1.0,
  });

  final List<String> items;
  final PlayerInfoBarContext data;
  final ColorScheme cs;
  final double scale;

  /// 由播放页/设置预览共用的上下文构造函数，保证两处取数口径一致。
  static PlayerInfoBarContext contextOf({
    required Song song,
    required DirectSourceManager direct,
    required PlayerProvider player,
  }) {
    final items = direct.settings.playerInfoBarItems;
    int? playSec;
    if (items.contains(PlayerInfoFields.idPlayCount) ||
        items.contains(PlayerInfoFields.idPlayTime)) {
      playSec = direct.weightOrNull?.playSecOf(song);
    }
    final hasCurrent = player.hasCurrent;
    return PlayerInfoBarContext(
      song: song,
      sourceName: direct.sourceByKey(song.sourceKey)?.name,
      hasFallbackLine: direct.fallbackCountOf(song.sourceKey) > 0,
      lineIndex: player.curLine,
      weightFactor: player.currentWeightFactor,
      playSec: playSec,
      queueIndex: hasCurrent ? player.currentIndex : null,
      queueLength: hasCurrent ? player.queueLength : null,
      transcode: player.playbackTranscode,
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = PlayerInfoFields.visibleTokens(items, data);
    final baseStyle = scaleTextStyle(
      Theme.of(context).textTheme.bodySmall?.copyWith(
            fontFamily: 'monospace',
            color: cs.onSurface.withValues(alpha: 0.6),
          ),
      scale,
    );
    final children = <Widget>[];
    for (var i = 0; i < tokens.length; i++) {
      if (i > 0) children.add(Text(' · ', style: baseStyle));
      final token = tokens[i];
      if (token.id == PlayerInfoFields.idLine) {
        children.add(_lineBadge(context, token));
      } else if (token.id == PlayerInfoFields.idWeight) {
        children.add(_weightBadge(context, token));
      } else {
        final style = token.highlight
            ? baseStyle?.copyWith(
                color: cs.primary,
                fontWeight: FontWeight.w600,
              )
            : baseStyle;
        children.add(Text(token.text, style: style));
      }
    }
    return Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      runSpacing: kSpace8 * scale,
      children: children,
    );
  }

  Widget _lineBadge(BuildContext context, PlayerInfoToken token) {
    final isPrimary = data.lineIndex == 0;
    final foreground =
        isPrimary ? cs.onSurface.withValues(alpha: 0.6) : cs.tertiary;
    return Tooltip(
      key: const ValueKey<String>('player-info-line'),
      message: '当前播放线路（主源失败会自动切到备用）',
      child: StatusChip(
        text: token.text,
        foreground: foreground,
        background: (isPrimary ? cs.surfaceContainerHighest : cs.tertiary)
            .withValues(alpha: isPrimary ? 0.7 : 0.16),
        icon: isPrimary ? Icons.check_circle_outline : Icons.swap_horiz,
        scale: scale,
        borderRadius: kRadius8 * scale,
        fontWeight: Theme.of(context).textTheme.labelSmall?.fontWeight,
      ),
    );
  }

  Widget _weightBadge(BuildContext context, PlayerInfoToken token) {
    final foreground = cs.onSurface.withValues(alpha: 0.6);
    return InkWell(
      key: const ValueKey<String>('player-info-weight'),
      borderRadius: BorderRadius.circular(kRadius8 * scale),
      onTap: () => AppToast.show('当前曲目的播放权重', isError: false),
      child: StatusChip(
        text: token.text,
        foreground: foreground,
        background: cs.surfaceContainerHighest.withValues(alpha: 0.7),
        icon: Icons.speed,
        scale: scale,
        borderRadius: kRadius8 * scale,
        fontWeight: Theme.of(context).textTheme.labelSmall?.fontWeight,
      ),
    );
  }
}
