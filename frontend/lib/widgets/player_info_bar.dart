import 'dart:async';

import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../layout/screen_metrics.dart';
import '../models/song.dart';
import '../providers/direct_source_manager.dart';
import '../providers/navigation_provider.dart';
import '../providers/player_provider.dart';
import '../screens/player/player_credits.dart';
import '../screens/settings/settings_focus.dart';
import '../services/haptics.dart';
import '../theme/app_metrics.dart';
import '../theme/app_spacing.dart';
import '../theme/app_theme.dart' show SettingsItem;
import '../utils/player_info_fields.dart';
import 'app_toast.dart';
import 'context_menu.dart';
import 'marquee_text.dart';
import 'source_line_menu.dart';

/// 信息栏字段的跳转动作；[tokenContext] 为被点击字段自身的 context，
/// 供线路菜单按字段位置弹出、以及使用方检查 mounted。
typedef _TokenAction = Future<void> Function(BuildContext tokenContext);

/// 播放页信息栏统一渲染组件：按配置顺序渲染字段令牌与分隔符。
///
/// 普通字段沿用 `bodySmall` + `monospace` + `onSurface` 60% 透明度并随
/// [scale] 缩放；音质仅在实际转码且开启响度均衡时使用主题强调色 + w600
/// 高亮。整栏保持单行：宽度足够时居中，超出时复用 [MarqueeText] 单向滚动；
/// 仅在实际可见字段之间插入 ` · `。
///
/// 交互：单击一律弹原有 toast；[enableActions] 为 true 时可跳转字段
/// （播放源 / 音质 / 线路 / 专辑 / 队列位置）支持双击或长按打开对应页面或
/// 菜单。双击判定沿用歌曲信息窗路径栏的手动计时：单击立即响应，第二次点击
/// 落在 [kDoubleTapTimeout] 内则执行跳转，避免单击 toast 等待系统双击判定。
class PlayerInfoBar extends StatelessWidget {
  const PlayerInfoBar({
    super.key,
    required this.items,
    required this.data,
    required this.cs,
    this.scale = 1.0,
    this.enableActions = true,
  });

  final List<String> items;
  final PlayerInfoBarContext data;
  final ColorScheme cs;
  final double scale;

  /// 是否启用双击/长按跳转；设置页预览等场景关闭，仅保留单击 toast。
  final bool enableActions;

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

    final direct = enableActions ? context.read<DirectSourceManager?>() : null;
    final nav = enableActions ? context.read<NavigationProvider?>() : null;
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
      children.add(_InfoToken(
        key: ValueKey<String>('player-info-token-${token.id}'),
        token: token,
        style: style,
        onActivate: enableActions
            ? _actionFor(context, token, direct: direct, nav: nav)
            : null,
      ));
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

  /// 可跳转字段的点击动作；无可跳目标时返回 null（该字段只保留单击 toast）。
  _TokenAction? _actionFor(
    BuildContext context,
    PlayerInfoToken token, {
    required DirectSourceManager? direct,
    required NavigationProvider? nav,
  }) {
    final song = data.song;
    switch (token.id) {
      case PlayerInfoFields.idSourceName:
        // 源名取不到配置时会回落成源类型文案，此时没有可打开的源详情。
        if (direct == null || nav == null) return null;
        if (direct.sourceByKey(song.sourceKey) == null) return null;
        return (ctx) async {
          final n = ctx.read<NavigationProvider?>();
          if (n == null) return;
          // 普通内容栈打开，不做播放页临时覆盖层；返回回原内容页。
          n.enterSource(song.sourceKey, keepSearch: splitDetailActive(ctx));
        };
      case PlayerInfoFields.idQuality:
        if (nav == null) return null;
        return (ctx) async {
          final focus = SettingsFocusScope.read(ctx);
          focus?.request(settingsAnchorId(SettingsItem.network, '音质'));
          nav.openSettings(SettingsItem.network,
              scrollToSection: focus == null);
        };
      case PlayerInfoFields.idLine:
        if (direct == null) return null;
        return (ctx) async {
          final items = buildSourceLineMenuItems(
            direct,
            song.sourceKey,
            leadingDivider: false,
          );
          if (items.isEmpty) return;
          final box = ctx.findRenderObject() as RenderBox?;
          final origin = box == null
              ? Offset.zero
              : box.localToGlobal(box.size.bottomLeft(Offset.zero));
          final picked = await showContextMenuAt<String>(
            ctx,
            origin,
            items: items,
          );
          if (picked == null || !ctx.mounted) return;
          await applySourceLineSelection(ctx, song.sourceKey, picked);
        };
      case PlayerInfoFields.idAlbum:
        if (direct == null || nav == null) return null;
        final album = playerCredits(context, song).album;
        if (album == null || !album.interactive) return null;
        return (ctx) async {
          if (!ctx.mounted) return;
          await openCredit(ctx, song, album, fromPlayer: true);
        };
      case PlayerInfoFields.idQueuePosition:
        if (nav == null) return null;
        return (_) async {
          nav.openQueue();
        };
      default:
        return null;
    }
  }
}

/// 单个信息栏字段：单击即弹 toast；有 [onActivate] 时双击或长按执行跳转。
///
/// 双击采用手动计时（同歌曲信息窗路径栏）：第一次点击立即执行单击动作，
/// 在 [kDoubleTapTimeout] 内第二次点击改为执行双击动作；不注册
/// `onDoubleTap`，避免单击 toast 被系统双击判定拖慢。
class _InfoToken extends StatefulWidget {
  const _InfoToken({
    super.key,
    required this.token,
    required this.style,
    this.onActivate,
  });

  final PlayerInfoToken token;
  final TextStyle? style;
  final _TokenAction? onActivate;

  @override
  State<_InfoToken> createState() => _InfoTokenState();
}

class _InfoTokenState extends State<_InfoToken> {
  Timer? _doubleTapTimer;

  void _cancelDoubleTap() {
    _doubleTapTimer?.cancel();
    _doubleTapTimer = null;
  }

  @override
  void didUpdateWidget(covariant _InfoToken oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 歌曲切换后字段值/提示变了，旧的第二次点击不应落到新目标上。
    if (oldWidget.token.id != widget.token.id ||
        oldWidget.token.text != widget.token.text ||
        oldWidget.token.toastMessage != widget.token.toastMessage) {
      _cancelDoubleTap();
    }
  }

  @override
  void dispose() {
    _doubleTapTimer?.cancel();
    super.dispose();
  }

  void _handleTap() {
    final activate = widget.onActivate;
    if (activate == null) {
      _showToast();
      return;
    }
    if (_doubleTapTimer?.isActive ?? false) {
      _cancelDoubleTap();
      unawaited(activate(context));
      return;
    }
    _showToast();
    _doubleTapTimer = Timer(kDoubleTapTimeout, () {
      _doubleTapTimer = null;
    });
  }

  void _handleLongPress() {
    final activate = widget.onActivate;
    if (activate == null) return;
    _cancelDoubleTap();
    Haptics.fire(HapticStrength.confirm);
    unawaited(activate(context));
  }

  void _showToast() =>
      AppToast.show(widget.token.toastMessage, isError: false);

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(kRadius4),
      onTap: _handleTap,
      onLongPress: widget.onActivate == null ? null : _handleLongPress,
      child: Text(widget.token.text, style: widget.style),
    );
  }
}
