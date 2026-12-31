import 'package:flutter/material.dart';

import '../models/song.dart';
import '../providers/direct_source_manager.dart';
import '../providers/player_provider.dart';
import '../theme/app_metrics.dart';
import '../theme/app_spacing.dart';
import '../utils/player_info_fields.dart';
import 'app_toast.dart';
import 'marquee_text.dart';

/// 播放页信息栏统一渲染组件：按配置顺序渲染字段令牌与分隔符。
///
/// 普通字段沿用 `bodySmall` + `monospace` + `onSurface` 60% 透明度并随
/// [scale] 缩放；音质仅在实际转码且开启响度均衡时使用主题强调色 + w600
/// 高亮。整栏保持单行：宽度足够时居中，超出时复用 [MarqueeText] 单向滚动；
/// 仅在实际可见字段之间插入 ` · `，任意字段点击可弹 toast。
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
    if (tokens.isEmpty) return const SizedBox.shrink();

    final plain = tokens.map((t) => t.text).join(' · ');
    final spans = <InlineSpan>[];
    final children = <Widget>[];
    for (var i = 0; i < tokens.length; i++) {
      if (i > 0) {
        spans.add(TextSpan(text: ' · ', style: baseStyle));
        children.add(Text(' · ', style: baseStyle));
      }
      final token = tokens[i];
      final style = _tokenStyle(token, baseStyle);
      spans.add(TextSpan(text: token.text, style: style));
      children.add(_tokenText(token, style));
    }
    return MarqueeText(
      plain,
      style: baseStyle,
      measureSpan: TextSpan(children: spans),
      alignment: Alignment.center,
      content: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: children,
      ),
    );
  }

  TextStyle? _tokenStyle(PlayerInfoToken token, TextStyle? baseStyle) =>
      token.highlight
          ? baseStyle?.copyWith(
              color: cs.primary,
              fontWeight: FontWeight.w600,
            )
          : baseStyle;

  Widget _tokenText(PlayerInfoToken token, TextStyle? style) {
    return InkWell(
      key: ValueKey<String>('player-info-token-${token.id}'),
      borderRadius: BorderRadius.circular(kRadius4),
      onTap: () => AppToast.show(token.toastMessage, isError: false),
      child: Text(token.text, style: style),
    );
  }
}
