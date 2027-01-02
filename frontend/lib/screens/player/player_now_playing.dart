import 'dart:async';

import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'package:provider/provider.dart';

import '../../control/control_context.dart';
import '../../layout/player_metrics.dart';
import '../../models/song.dart';
import '../../platform/desktop_lyrics/lyrics_controller.dart';
import '../../platform/desktop_lyrics/lyrics_toggle.dart';
import '../../providers/player_provider.dart';
import '../../providers/direct_source_manager.dart';
import '../../services/haptics.dart';
import '../../theme/app_metrics.dart';
import '../../widgets/add_to_playlist.dart';
import '../../widgets/app_icons.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/app_volume_control.dart';
import '../../widgets/lyrics_content_fab.dart';
import '../../widgets/lyrics_view.dart';
import '../../widgets/player_controls.dart';
import '../../widgets/player_info_bar.dart';
import '../../widgets/playback_standby_notice.dart';
import '../../widgets/pressable.dart';
import '../../widgets/sleep_timer_dialog.dart';
import '../../widgets/song_display.dart';
import 'player_cover.dart';
import 'player_credits.dart';
import '../../theme/app_spacing.dart';

/// 播放页控件静置隐藏标记（改进.txt UI3）：下行控件据此淡出并停止响应。
/// 用 InheritedWidget 避免把状态穿过 NowPlaying/横屏两套玩家组件层层下传。
class PlayerControlsHidden extends InheritedWidget {
  final bool hidden;
  const PlayerControlsHidden({required this.hidden, required super.child});

  static bool isHidden(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<PlayerControlsHidden>()
          ?.hidden ??
      false;

  @override
  bool updateShouldNotify(PlayerControlsHidden old) => hidden != old.hidden;
}

/// 歌词页（竖屏三页布局的整页歌词）：LRC 同步滚动歌词（右滑/按钮返回
/// 播放页）。高亮行略偏上（0.42），与横屏两页布局的内嵌歌词列（居中）区分。
class LyricsPage extends StatelessWidget {
  const LyricsPage();

  @override
  Widget build(BuildContext context) {
    final player = context.watch<PlayerProvider>();
    final direct = context.watch<DirectSourceManager>();
    final cs = Theme.of(context).colorScheme;
    final state = selectPlaybackControl<(bool, Object?)>(
      context,
      (c) => (c.isControllerView, c.displaySongKey),
      fallback: (false, null),
    );
    final controllerView = state.$1;
    final s = controllerView
        ? readPlaybackControl(context)?.displaySong
        : player.current;
    final lyricsSource = selectPlaybackControl<LyricsViewSource?>(
      context,
      (c) => c.isControllerView ? c.displayLyricsSource : null,
      fallback: null,
    );
    final size = MediaQuery.sizeOf(context);
    final m = PlayerMetrics.portrait(size);
    final scale = m.uiScale;
    final maxWidth = math.min(size.width, math.max(480.0, 720.0 * scale));
    final showCover = direct.settings.lyricsShowCover;

    return Stack(
      children: [
        Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxWidth),
            child: LayoutBuilder(
              builder: (context, constraints) {
                // 封面尺寸同时受宽、高与缩放口径约束，矮屏不挤压歌词区。
                final coverSize = math.min(
                  math.min(constraints.maxWidth * 0.42,
                      constraints.maxHeight * 0.24),
                  180.0 * scale,
                );
                return Column(
                  children: [
                    if (s != null)
                      Padding(
                        padding: EdgeInsets.fromLTRB(kSpace24 * scale,
                            (showCover ? 16 : 28) * scale, kSpace24 * scale, 0),
                        child: Column(
                          children: [
                            if (showCover) ...[
                              CoverArt(
                                coverPath: s.coverPath,
                                song: s,
                                cs: cs,
                                size: coverSize,
                                scale: scale,
                              ),
                              SizedBox(height: kSpace12 * scale),
                            ],
                            TitleBlock(
                                player: player,
                                direct: direct,
                                compact: true,
                                scale: scale),
                          ],
                        ),
                      ),
                    SizedBox(height: kSpace8 * scale),
                    Expanded(
                      child: s == null
                          ? Center(
                              child: Text('暂无歌曲',
                                  style: TextStyle(
                                      fontSize: kSpace16 * scale,
                                      color:
                                          cs.onSurface.withValues(alpha: 0.5))),
                            )
                          : LyricsView(
                              player: player,
                              source: lyricsSource,
                              scale: scale,
                              align: 0.42),
                    ),
                    SizedBox(height: kSpace8 * scale),
                  ],
                );
              },
            ),
          ),
        ),
        // 歌词展示内容切换（仅原文 / +译文 / +译文+罗马音）。
        // 不放进 EdgeFade 等遮罩子树，也不覆盖歌词区手势：IconButton 的
        // tap 与 ListView 纵向 drag、PageView 横向 drag 互不抢占。
        Positioned(
          right: lyricsContentFabOffset(scale).dx,
          bottom: lyricsContentFabOffset(scale).dy,
          child: LyricsContentFab(
            scale: scale,
            hasTranslation: lyricsSource?.hasTranslation,
            hasRomaji: lyricsSource?.hasRomaji,
          ),
        ),
      ],
    );
  }
}

/// 未在播放时的首页空态。
class PlayerEmptyState extends StatelessWidget {
  final double coverSize;
  final double scale;

  const PlayerEmptyState({required this.coverSize, this.scale = 1.0});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: coverSize,
          height: coverSize,
          decoration: BoxDecoration(
            color: cs.primary.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(kSpace24 * scale),
          ),
          child: AppIcon(
            icon: AppIconData.musicNoteFilled,
            size: coverSize * 0.5,
            color: cs.primary.withValues(alpha: 0.55),
            padding: coverSize * 0.03,
          ),
        ),
        SizedBox(height: 32 * scale),
        Text('未在播放',
            style: scaleTextStyle(
                Theme.of(context).textTheme.headlineMedium, scale)),
        SizedBox(height: kSpace8 * scale),
        Text(
          '从左侧导航选择歌曲开始播放',
          style: TextStyle(
            fontSize: kSpace16 * scale,
            color: cs.onSurface.withValues(alpha: 0.6),
          ),
        ),
      ],
    );
  }
}

/// v5 设计稿主体：封面 / 歌曲信息 / 工具行 / 进度 / 主控制行。
class NowPlaying extends StatelessWidget {
  final PlayerProvider player;
  final DirectSourceManager direct;
  final ColorScheme cs;
  final double coverSize;
  final double scale;

  const NowPlaying({
    required this.player,
    required this.direct,
    required this.cs,
    required this.coverSize,
    this.scale = 1.0,
  });

  @override
  Widget build(BuildContext context) {
    final state = selectPlaybackControl<(bool, Object?, bool)>(
      context,
      (c) => (c.isControllerView, c.displaySongKey, c.isStandby),
      fallback: (false, null, false),
    );
    final s = state.$1
        ? readPlaybackControl(context)?.displaySong
        : player.current;
    if (s == null) return const SizedBox.shrink();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Center(
          child: Cover(
              coverPath: s.coverPath,
              song: s,
              cs: cs,
              size: coverSize,
              scale: scale),
        ),
        SizedBox(height: 20 * scale),
        TitleBlock(player: player, direct: direct, scale: scale),
        SizedBox(height: kSpace8 * scale),
        MetaLine(player: player, direct: direct, cs: cs, song: s, scale: scale),
        ToolRow(player: player, direct: direct, cs: cs, song: s, scale: scale),
        PlayerSeek(player: player, cs: cs, scale: scale),
        SizedBox(height: kSpace8 * scale),
        if (state.$3)
          PlaybackStandbyNotice(scale: scale)
        else
          ControlRow(player: player, cs: cs, scale: scale),
      ],
    );
  }
}

/// 标题块（歌名跑马灯 + 歌手/专辑入口）：竖屏/横屏共用，[compact] 切紧凑字号；
/// [dense] 为横屏三列布局的更小字号（参照 ui-playpage-wide.html 15/11px）。
class TitleBlock extends StatelessWidget {
  final PlayerProvider player;
  final DirectSourceManager direct;
  final bool compact;
  final bool dense;
  final double scale;
  const TitleBlock(
      {required this.player,
      required this.direct,
      this.compact = false,
      this.dense = false,
      this.scale = 1.0});

  @override
  Widget build(BuildContext context) {
    final state = selectPlaybackControl<(bool, Object?)>(
      context,
      (c) => (c.isControllerView, c.displaySongKey),
      fallback: (false, null),
    );
    final s = state.$1
        ? readPlaybackControl(context)?.displaySong
        : player.current;
    if (s == null) return const SizedBox.shrink();
    final tt = Theme.of(context).textTheme;
    final titleStyle = scaleTextStyle(
        dense
            ? tt.titleMedium?.copyWith(fontWeight: FontWeight.w700)
            : (compact ? tt.titleLarge : tt.headlineSmall)
                ?.copyWith(fontWeight: FontWeight.w700),
        scale);
    final artistStyle = scaleTextStyle(
        dense ? tt.bodySmall : (compact ? tt.titleSmall : tt.titleMedium),
        scale);
    final credits = SongCredits(s, watchSongDisplay(context, direct.settings));
    void open(SongTextPart part) => openCredit(context, s, part);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        PlayerCreditLine(
          parts: credits.title(direct.settings.songTitleFormat),
          onOpen: open,
          onOpenInfo: () => unawaited(openPlayerSongInfo(context, s)),
          style: titleStyle,
        ),
        SizedBox(height: (dense ? 2 : (compact ? 4 : 6)) * scale),
        PlayerCreditLine(
          parts: credits.subtitle,
          onOpen: open,
          style: artistStyle,
        ),
      ],
    );
  }
}

/// 元信息行（字段自选与顺序由 [PlayerInfoBar] 统一渲染）：竖屏/横屏共用。
class MetaLine extends StatelessWidget {
  final PlayerProvider player;
  final DirectSourceManager direct;
  final ColorScheme cs;
  final Song song;
  final double scale;
  const MetaLine(
      {required this.player,
      required this.direct,
      required this.cs,
      required this.song,
      this.scale = 1.0});

  @override
  Widget build(BuildContext context) {
    return PlayerInfoBar(
      items: direct.settings.playerInfoBarItems,
      data: PlayerInfoBar.contextOf(song: song, direct: direct, player: player),
      cs: cs,
      scale: scale,
    );
  }
}

/// 工具行（喜欢/不喜欢/编辑歌单/缓存/音量）：竖屏/横屏共用。
///
/// 每个按钮都按 [kPlayerSecondaryButtonSize] × scale 的命中区与
/// [kPlayerSecondaryIconSize] × scale 的图标落地，同一行不再混着固定 48
/// 与隐式「图标 + 内边距」两种命中区（4K 下曾出现 48/60 并存）。
///
/// 宽度与 [ControlRow] 同构：由内容定宽（`mainAxisSize.min` + 按钮之间
/// [kPlayerToolGap] × scale 的固定间距），不铺满容器。旧实现先定一条
/// 420×scale 的带子再 `spaceEvenly` 摊开，带宽比主控制行宽约 1/3，大屏下
/// 次级入口反而抢了播控行的视觉重心。
class ToolRow extends StatelessWidget {
  final PlayerProvider player;
  final DirectSourceManager direct;
  final ColorScheme cs;
  final Song song;
  final double scale;
  const ToolRow(
      {required this.player,
      required this.direct,
      required this.cs,
      required this.song,
      this.scale = 1.0});

  Future<void> _cache(BuildContext context, Song s) async {
    final src = direct.sourceByKey(s.sourceKey);
    if (src == null || !s.isDirect) {
      AppToast.show('仅直连歌曲可缓存', isError: false);
      return;
    }
    try {
      await direct.cacheSong(src, s);
      if (context.mounted) {
        Haptics.fire(HapticStrength.press);
        AppToast.show('已缓存，可离线播放', isError: false);
      }
    } catch (e) {
      AppToast.error(e, '缓存失败');
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = song;
    final controllerView = selectPlaybackControl<bool>(
      context,
      (c) => c.isControllerView,
      fallback: false,
    );
    final remoteController = selectPlaybackControl<bool>(
      context,
      (c) => c.isRemoteController,
      fallback: false,
    );
    final localSong = !controllerView ||
        direct.index.songByRef(s.sourceKey, s.sourceRef) != null;
    const missingLocalTip = '当前曲目不在本机曲库中';
    final localColor = cs.onSurface.withValues(alpha: 0.55);
    final favorite = direct.weight.isFavorite(s);
    final disliked = direct.weight.isDisliked(s);
    final cached = direct.isUserCached(s);
    final icon = kPlayerSecondaryIconSize * scale;
    final buttons = <Widget>[
      _toolButton(
        context,
        icon: favorite ? AppIconData.heartFilled : AppIconData.heart,
        iconSize: icon,
        color: localSong
            ? (favorite ? Colors.pink : localColor)
            : cs.onSurface.withValues(alpha: 0.3),
        tooltip: localSong ? (favorite ? '取消喜欢' : '喜欢') : missingLocalTip,
        onPressed: localSong
            ? () {
                Haptics.fire(HapticStrength.press);
                direct.setFavorite(s, !favorite);
                if (favorite) {
                  context
                      .read<PlayerProvider>()
                      .onAnchorSongRemoved(
                          PlayerProvider.anchorForLiked(), s);
                }
                AppToast.show(!favorite ? '已加入喜欢' : '已取消喜欢',
                    isError: false);
              }
            : null,
      ),
      _toolButton(
        context,
        icon: disliked ? AppIconData.thumbDownFilled : AppIconData.thumbDown,
        iconSize: icon,
        color: localSong
            ? (disliked ? Colors.orange : localColor)
            : cs.onSurface.withValues(alpha: 0.3),
        tooltip: localSong
            ? (disliked ? '取消不喜欢' : '不喜欢（权重降到 0.1）')
            : missingLocalTip,
        onPressed: localSong
            ? () {
                Haptics.fire(HapticStrength.light);
                direct.setDisliked(s, !disliked);
                AppToast.show(
                    !disliked ? '已标记不喜欢，权重降到 0.1' : '已取消不喜欢',
                    isError: false);
              }
            : null,
      ),
      _toolButton(
        context,
        icon: AppIconData.playlistCheck,
        iconSize: icon,
        color: localSong ? localColor : cs.onSurface.withValues(alpha: 0.3),
        tooltip: localSong ? '编辑歌单' : missingLocalTip,
        onPressed: localSong
            ? () {
                Haptics.fire(HapticStrength.light);
                showEditPlaylistsSheet(context, s);
              }
            : null,
      ),
      _toolButton(
        context,
        icon: AppIconData.download,
        iconSize: icon,
        color: localSong
            ? (cached ? cs.primary : localColor)
            : cs.onSurface.withValues(alpha: 0.3),
        tooltip: localSong
            ? (cached ? '已缓存（可离线播放）' : '缓存歌曲')
            : missingLocalTip,
        onPressed: localSong
            ? () {
                // 开始缓存是普通动作；完成后的 press 在 _cache 成功分支里给。
                Haptics.fire(HapticStrength.light);
                _cache(context, s);
              }
            : null,
      ),
      // 遥控控制端调目标端应用音量；本机/齐播时调本机应用音量。
      if (remoteController)
        RemoteVolumeButton(
          scale: scale,
          iconSize: kPlayerSecondaryIconSize,
          buttonSize: kPlayerSecondaryButtonSize * scale,
          padding: EdgeInsets.zero,
        )
      else
        AppVolumeButton(
          player: player,
          scale: scale,
          iconSize: kPlayerSecondaryIconSize,
          buttonSize: kPlayerSecondaryButtonSize * scale,
          padding: EdgeInsets.zero,
        ),
      // 桌面歌词开关（仅具备能力的平台显示）。Controller 是 ChangeNotifier，
      // 但没进 Provider 树（全局单例），这里用 ListenableBuilder 只重建这一个
      // 按钮，避免整行工具条跟着重建。
      if (DesktopLyricsController.instance.isSupported)
        ListenableBuilder(
          listenable: DesktopLyricsController.instance,
          builder: (context, _) {
            final lyrics = DesktopLyricsController.instance;
            final state = desktopLyricsButtonState(lyrics);
            final iconData = desktopLyricsButtonIcon(state);
            final tooltip = switch (state) {
              DesktopLyricsButtonState.hidden => '显示桌面歌词',
              DesktopLyricsButtonState.visible => '锁定桌面歌词（点击穿透）',
              DesktopLyricsButtonState.locked => '隐藏桌面歌词（当前已锁定）',
            };
            final controllerDisabled = controllerView;
            return _toolButton(
              context,
              icon: iconData,
              iconSize: icon,
              color: controllerDisabled
                  ? cs.onSurface.withValues(alpha: 0.28)
                  : (state == DesktopLyricsButtonState.hidden
                      ? cs.onSurface.withValues(alpha: 0.55)
                      : cs.primary),
              tooltip: controllerDisabled
                  ? '桌面歌词跟随本机播放，遥控/齐播中不可用'
                  : tooltip,
              onPressed: controllerDisabled
                  ? null
                  : () {
                      Haptics.fire(HapticStrength.light);
                      // 播放页三态循环：隐藏 → 显示 → 锁定 → 隐藏。
                      cycleDesktopLyrics();
                    },
            );
          },
        ),
    ];
    final gap = kPlayerToolGap * scale;
    return Padding(
      padding: EdgeInsets.symmetric(vertical: kSpace12 * scale),
      // 与主控制行同构：内容定宽、居中，宽度随按钮与间距自然得出
      // （[kPlayerToolRowWidth] × scale），窗口再宽也不外扩。
      // 放不下时（手机横屏左列等）等比收缩，同 [ControlRow]。
      child: Center(
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < buttons.length; i++) ...[
                if (i > 0) SizedBox(width: gap),
                buttons[i],
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 工具按钮统一形态：固定命中区 + 居中图标，与 [ModeButton] /
  /// [AppVolumeButton] 的「48×scale 命中区、22×scale 图标」口径一致。
  ///
  /// 图标走统一矢量图标集 [AppIcon]（墨迹归一到同一视觉框、同一描边），
  /// [IconButton] 通过 IconTheme 下发 iconSize / color。
  Widget _toolButton(
    BuildContext context, {
    required AppIconData icon,
    required double iconSize,
    required Color color,
    required String tooltip,
    required VoidCallback? onPressed,
  }) {
    return IconButton(
      iconSize: iconSize,
      tooltip: tooltip,
      color: color,
      padding: EdgeInsets.zero,
      constraints: BoxConstraints.tightFor(
        width: kPlayerSecondaryButtonSize * scale,
        height: kPlayerSecondaryButtonSize * scale,
      ),
      style: IconButton.styleFrom(
        fixedSize: Size(
          kPlayerSecondaryButtonSize * scale,
          kPlayerSecondaryButtonSize * scale,
        ),
        padding: EdgeInsets.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      icon: AppIcon(icon: icon),
      onPressed: onPressed,
    );
  }
}

/// 主控制区（定时 - 上一首 - 播放 - 下一首 - 播放模式）：竖屏/横屏共用。
///
/// 五枚控件统一口径：次级键（定时 / 模式）[kPlayerSecondaryButtonSize] ×
/// scale 命中区，切歌键 [kPlayerSkipButtonSize] × scale 命中区，播放键
/// [kPlayerPrimaryButtonSize] × scale。旧实现里定时/模式是固定 48，切歌键
/// 则是「图标 + 默认内边距」推出来的不定值，4K 下同一行出现 48/60 两种
/// 命中区，视觉上按键大小不一。
class ControlRow extends StatelessWidget {
  final PlayerProvider player;
  final ColorScheme cs;
  final double scale;
  const ControlRow({required this.player, required this.cs, this.scale = 1.0});

  @override
  Widget build(BuildContext context) {
    final secondary = kPlayerSecondaryButtonSize * scale;
    final skip = kPlayerSkipButtonSize * scale;
    final skipIcon = kPlayerSkipIconSize * scale;
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        SleepButton(player: player, cs: cs, scale: scale),
        SizedBox(width: kSpace8 * scale),
        Pressable(
          onPressed: player.prev,
          tooltip: '上一首',
          padding: EdgeInsets.zero,
          child: SizedBox(
            width: skip,
            height: skip,
            child: Center(
              child: AppIcon(icon: AppIconData.skipPrevious, size: skipIcon),
            ),
          ),
        ),
        PlayPauseButton(
          player: player,
          cs: cs,
          size: kPlayerPrimaryButtonSize * scale,
          // 内边距同样随 scale：本行宽度才能严格正比于 scale，
          // 与工具行的宽度比值在所有档位保持恒定。
          padding: EdgeInsets.all(kPlayerPrimaryButtonPadding * scale),
        ),
        Pressable(
          onPressed: player.next,
          tooltip: '下一首',
          padding: EdgeInsets.zero,
          child: SizedBox(
            width: skip,
            height: skip,
            child: Center(
              child: AppIcon(icon: AppIconData.skipNext, size: skipIcon),
            ),
          ),
        ),
        SizedBox(width: kSpace8 * scale),
        ModeButton(
            player: player,
            cs: cs,
            scale: scale,
            buttonSize: secondary,
            padding: EdgeInsets.zero),
      ],
    );
    // 极窄竖屏（如 360 宽、内容区 312）整行比内容区宽 2px：只在这种情况下
    // 等比收缩，正常宽度零影响。
    return Center(
      child: FittedBox(fit: BoxFit.scaleDown, child: row),
    );
  }
}

/// 桌面歌词工具按钮各状态对应的统一矢量图标（锁定态用实心锁高亮）。
AppIconData desktopLyricsButtonIcon(DesktopLyricsButtonState state) =>
    switch (state) {
      DesktopLyricsButtonState.hidden => AppIconData.lyrics,
      DesktopLyricsButtonState.visible => AppIconData.lyricsFilled,
      DesktopLyricsButtonState.locked => AppIconData.lockFilled,
    };

/// 睡眠定时按钮：激活时高亮（实心月牙），点击弹出四种模式对话框。
class SleepButton extends StatelessWidget {
  final PlayerProvider player;
  final ColorScheme cs;
  final double scale;

  const SleepButton({required this.player, required this.cs, this.scale = 1.0});

  @override
  Widget build(BuildContext context) {
    final controllerView = selectPlaybackControl<bool>(
      context,
      (c) => c.isControllerView,
      fallback: false,
    );
    final active = player.sleepTimerActive;
    final summary = player.sleepSummaryText;
    final size = kPlayerSecondaryButtonSize * scale;
    return IconButton(
      key: const ValueKey('sleepButton'),
      iconSize: kPlayerSecondaryIconSize * scale,
      color: active ? cs.primary : cs.onSurface.withValues(alpha: 0.7),
      padding: EdgeInsets.zero,
      constraints: BoxConstraints.tightFor(width: size, height: size),
      style: IconButton.styleFrom(
        fixedSize: Size(size, size),
        padding: EdgeInsets.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      tooltip: controllerView
          ? '睡眠定时仅对本站播放生效，遥控/齐播中不可用'
          : '睡眠定时${active && summary != null ? '：$summary' : ''}',
      icon: AppIcon(
        icon: active ? AppIconData.sleepFilled : AppIconData.sleep,
      ),
      onPressed: controllerView
          ? null
          : () {
              Haptics.fire(HapticStrength.light);
              showSleepTimerDialog(context);
            },
    );
  }
}
