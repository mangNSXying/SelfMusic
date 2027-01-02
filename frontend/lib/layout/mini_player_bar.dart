import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../control/control_context.dart';
import '../data/local/app_settings.dart';
import '../models/song.dart';
import '../providers/direct_source_manager.dart';
import '../providers/navigation_provider.dart';
import '../providers/player_provider.dart';
import '../services/haptics.dart';
import '../theme/app_theme.dart';
import '../utils/cover_thumb.dart';
import '../widgets/app_icons.dart';
import '../widgets/song_display.dart';
import '../widgets/app_volume_control.dart';
import '../widgets/draggable_sheet.dart';
import '../widgets/playback_boundary_glow.dart';
import '../widgets/playback_state_capsule.dart';
import '../widgets/playback_standby_notice.dart';
import '../widgets/player_controls.dart';
import '../widgets/player_sheet_anim.dart';
import '../widgets/pressable.dart';
import 'queue_panel.dart';
import 'screen_metrics.dart';
import '../theme/app_spacing.dart';
import '../theme/app_surfaces.dart';

/// 迷你条高度始终固定为 72：三列与回退同高，不随内容/进度行变化。
/// 三列内容列 48，上下各留 12 安全区。
const double kMiniPlayerBarHeight = 72;

/// 悬浮卡片相对内容区左右/底部的留白。
///
/// 卡片必须与边缘脱开：贴边时四角会被裁掉，阴影也没有落点，读不出"浮起"。
/// 底部留白计入条高之外（条总高 = [kMiniPlayerBarHeight] + 此处 + 上边距），
/// 实际底部还要叠加设备底部安全区（见 [miniBarBottomMarginOf]）。
/// 内容列的内部几何（48 内容列、上下 12）完全不变。
const double kMiniCardMargin = kSpace8;

/// 卡片顶边与内容区的间距只留一点点：顶部阴影本来就要压在内容上。
const double kMiniCardMarginTop = kSpace4;

/// 迷你条浮在内容之上时的基准占高（不含设备底部安全区）。
///
/// 条本体不再占布局高度（内容延伸到底），滚动内容要在底部留出这一档，
/// 最后一项才能滚到条上方。= 上留白 + 条高 + 下留白。
/// 实际占高随设备底部安全区变化，取 [miniBarOverlayHeightOf]。
const double kMiniBarOverlayHeight =
    kMiniPlayerBarHeight + kMiniCardMarginTop + kMiniCardMargin;

/// 迷你条卡片到底边的留白：卡片留白 + 设备底部安全区。
///
/// 与 `SafeArea` 同口径取 [MediaQuery.paddingOf]：平时是 home indicator /
/// 手势导航条的安全区（手机圆角区域随它一起避开）；键盘弹起时归零——
/// `Scaffold` 已把 body 缩到键盘上方，避免键盘上方再多空出一段。
double miniBarBottomMarginOf(BuildContext context) =>
    kMiniCardMargin + MediaQuery.paddingOf(context).bottom;

/// 迷你条浮在内容之上时的实际占高（基准 + 设备底部安全区）。
double miniBarOverlayHeightOf(BuildContext context) =>
    kMiniBarOverlayHeight + MediaQuery.paddingOf(context).bottom;

/// 迷你条上沿装饰：圆角卡片 + 上沿 hairline + 朝上的阴影。
///
/// 空态 / 单行回退 / 宽屏三列三种形态共用一份，不再各抄一条 `Border(top)`。
/// 浅线 + 浅阴影并存：线负责读得出边界，阴影负责把它从内容区托起来。
BoxDecoration miniBarEdgeDecoration(BuildContext context) {
  final surfaces = surfacesOf(context);
  return BoxDecoration(
    color: Theme.of(context).colorScheme.surface,
    borderRadius: BorderRadius.circular(kRadius16),
    border: Border.all(color: surfaces.hairline),
    boxShadow: [surfaces.shadowUpward],
  );
}

/// 三列左封面列与中播控列统一的垂直占高：两边都是 48，
/// 条高 72 时上下各 12，不靠内容反向撑高。
const double kMiniWideContentHeight = 48;

/// 迷你条封面：按内容列 48；三列与回退共用，不再回退变小。
const double kMiniBarCoverSize = 48;

/// 宽屏三列迷你条的最低可用宽度：1:2:1 下右列至少放得下
/// 3 个 44 命中区 + 2 个 2px 间距（28 内边距 + 4 × 136 = 572）。
/// 低于此值回退现有 72 条（手机横屏队列展开时约 224）。
const double kMiniWideMinWidth = 572;

/// 右列三枚工具统一：44 命中、22 图标、2 间距。
const double kMiniToolButtonSize = 44;
const double kMiniToolIconSize = 22;
const double kMiniToolGap = 2;

/// 宽屏三列播控尺寸：随中列宽度自适应，仍略小于回退态 42。
/// play 38~39（整圆随 size 缩放）、切歌按钮命中 34~38（自绘切歌键内部已留
/// 光学边距，摆放再收一档，图标取 0.64 倍）、
/// 左右间隔 12~22。中列总高锁 48：进度区只占 48 - play（9~10），时间
/// 上移到播控行下缘；条高 72、上下 12 安全区不变。
@visibleForTesting
({double play, double skip, double gap}) miniTransportMetrics(
    double centerWidth) {
  final w = centerWidth.clamp(0.0, 560.0);
  return (
    play: (w * 0.095).clamp(38.0, 39.0).toDouble(),
    skip: (w * 0.085).clamp(34.0, 38.0).toDouble(),
    gap: (w * 0.055).clamp(12.0, 22.0).toDouble(),
  );
}

/// 回退态播控：正常宽度用 42 播放键 + 46 命中切歌；条宽 <300 的极窄
/// 情况（手机横屏队列展开约 224）才收紧到 34/30/30，封面仍保持 48。
/// 切歌图标相对 play 圆再收小一档（28 / 20），队列图标与切歌图标同尺寸
/// 并随档位一起收缩，避免窄屏时队列反而更大。
@visibleForTesting
({
  double play,
  double skipIcon,
  double skipHit,
  double queueIcon,
  double queueHit,
  double horizontalPadding,
  EdgeInsetsGeometry playPadding,
}) compactTransportMetrics(double barWidth) {
  if (barWidth < 300) {
    return (
      play: 34,
      skipIcon: 20,
      skipHit: 30,
      queueIcon: 20,
      queueHit: 30,
      horizontalPadding: 10,
      playPadding: EdgeInsets.zero,
    );
  }
  return (
    play: 42,
    skipIcon: 28,
    skipHit: 46,
    queueIcon: 28,
    queueHit: 48,
    horizontalPadding: 14,
    playPadding: const EdgeInsets.all(kSpace8),
  );
}

/// 队列按钮区上滑判定：向上速度或累计上移距离足够即视为「上滑打开播放队列」。
/// 与整条迷你条的上滑（打开播放页）阈值一致（velocity < -700）。
@visibleForTesting
bool isQueueUpSwipe(double? primaryVelocity, double startY, double lastY) =>
    (primaryVelocity ?? 0) < -700 || startY - lastY > 40;

/// 底部“正在播放”迷你条：点击进入全屏播放页；提供播放控制。
///
/// 宽度够且窗口为宽屏时走三列：左当前曲 / 中播控 + 进度 / 右模式·音量·队列；
/// 竖屏、窄窗或队列挤压到 [kMiniWideMinWidth] 以下时回退现有 72 高单行。
/// 两种形态都是固定高度，内容不反向撑高播放条。
class MiniPlayerBar extends StatefulWidget {
  const MiniPlayerBar({super.key});

  @override
  State<MiniPlayerBar> createState() => _MiniPlayerBarState();
}

class _MiniPlayerBarState extends State<MiniPlayerBar> {
  double _dragStartY = 0;
  double _dragStartP = 1;

  /// 队列按钮区域的上滑手势（子手势在竞技场胜过外层整条上滑 → 打开队列而非播放页）。
  ///
  /// 窄屏滑动启动：统一拖拽式窗口经 [AppSheetLauncher] 逐帧跟手指升起
  /// （与窗口本体同一函数，见 [beginQueueSheetSwipe]），松手按速度/位移
  /// 吸附；宽屏无底部弹层，退回旧路径（阈值判定后切换右侧面板）。
  double? _queueDragStartY;
  double? _queueDragLastY;

  /// 本次上滑是否已推入跟手窗口（悬浮层已插入时为真）。
  bool _queueSwiping = false;

  void _onQueueDragStart(DragStartDetails d) {
    _queueDragStartY = d.globalPosition.dy;
    _queueDragLastY = d.globalPosition.dy;
    // 滑动启动①：推入进度 0 的统一窗口；窗口已在展示则忽略本次手势。
    _queueSwiping = beginQueueSheetSwipe(context);
  }

  void _onQueueDragUpdate(DragUpdateDetails d) {
    final start = _queueDragStartY;
    _queueDragLastY = d.globalPosition.dy;
    if (start == null || !_queueSwiping) return;
    final h = MediaQuery.sizeOf(context).height;
    if (h <= 0) return;
    // 滑动启动②：上移 0.7 屏即拉满（与窗口静息高度对齐）。
    context.read<AppSheetLauncher>().swipeTo(
        (start - d.globalPosition.dy) / (h * kAppSheetSwipeTravelFactor));
  }

  void _onQueueDragEnd(DragEndDetails d) {
    final start = _queueDragStartY;
    final last = _queueDragLastY;
    final swiping = _queueSwiping;
    _queueDragStartY = null;
    _queueDragLastY = null;
    _queueSwiping = false;
    if (start == null || last == null || !mounted) return;
    final nav = context.read<NavigationProvider>();
    final size = MediaQuery.sizeOf(context);
    final wide = isWideWindow(size);
    final launcher = context.read<AppSheetLauncher>();
    if (wide) {
      // 宽屏无底部弹层：上滑（速度或累计位移）切右侧常驻面板，与旧行为一致。
      if (isQueueUpSwipe(d.primaryVelocity, start, last)) {
        nav.toggleQueue();
      }
      return;
    }
    if (!swiping) return;
    // 滑动启动③：上滑足够（速度或已拉开四成）→ 播完剩余行程打开，
    // 否则倒播收起（行程连续不跳变）。
    final v = d.primaryVelocity ?? 0;
    launcher.endSwipe(open: v < -700 || launcher.swipeValue > 0.4);
  }

  /// 上滑跟手：播放页从底部随手指升起；松手按位移/速度吸附或落回。
  void _onDragStart(DragStartDetails d) {
    final sheet = context.read<PlayerSheetAnimator>();
    _dragStartY = d.globalPosition.dy;
    _dragStartP = sheet.value;
    sheet.dragStart();
  }

  void _onDragUpdate(DragUpdateDetails d) {
    final h = MediaQuery.of(context).size.height;
    if (h <= 0) return;
    context
        .read<PlayerSheetAnimator>()
        .dragTo(_dragStartP + (d.globalPosition.dy - _dragStartY) / h);
  }

  void _onDragEnd(DragEndDetails d) {
    final sheet = context.read<PlayerSheetAnimator>();
    final v = d.primaryVelocity ?? 0;
    final p = sheet.value;
    if (v < -700 || p < 0.6) {
      sheet.settle(0, onDone: () {
        if (!mounted) return;
        context.read<NavigationProvider>().openPlayer();
      });
    } else {
      sheet.settle(1);
    }
  }

  @override
  Widget build(BuildContext context) {
    final player = context.watch<PlayerProvider>();
    final controlState = selectPlaybackControl<
        ({
          bool controllerView,
          bool remoteController,
          bool standby,
          bool standbyUncertain,
          String? standbyError,
          String standbyStatusText,
          Object? songKey,
        })>(
      context,
      (c) => (
        controllerView: c.isControllerView,
        remoteController: c.isRemoteController,
        standby: c.isStandby,
        standbyUncertain: c.isStandby && c.standbyUncertain,
        standbyError: c.isStandby ? c.standbyError : null,
        standbyStatusText: c.isStandby ? c.standbyStatusText : '',
        songKey: c.displaySongKey,
      ),
      fallback: (
        controllerView: false,
        remoteController: false,
        standby: false,
        standbyUncertain: false,
        standbyError: null,
        standbyStatusText: '',
        songKey: null,
      ),
    );
    final controllerView = controlState.controllerView;
    // 订阅收窄（T007）：迷你条只关注队列面板开合（按钮高亮）；播放页可见性、
    // 区段、搜索等变更不再重建迷你条。
    final nav = context.read<NavigationProvider>();
    final queueOpen =
        context.select<NavigationProvider, bool>((n) => n.queueOpen);
    final settings = context.watch<DirectSourceManager>().settings;
    final cs = Theme.of(context).colorScheme;
    final wideWindow = isWideWindow(MediaQuery.sizeOf(context));

    // 续播源端待机：整条替换为显式待机态，只保留「继续本机播放」，防止误触播控。
    if (controlState.standby) {
      final control = readPlaybackControl(context);
      if (control == null) return const SizedBox.shrink();
      return Padding(
        padding: EdgeInsets.fromLTRB(kMiniCardMargin, kMiniCardMarginTop,
            kMiniCardMargin, miniBarBottomMarginOf(context)),
        child: PlaybackStandbyMiniBar(
          control: control,
          decoration: miniBarEdgeDecorationWithGlow(context,
              base: miniBarEdgeDecoration(context)),
          onOpenPlayer: () {
            Haptics.fire(HapticStrength.light);
            if (!nav.playerView) nav.openPlayer();
          },
        ),
      );
    }

    // 队列为空（初次进入）时显示占位条：点按进入播放源页添加歌曲，
    // 保证内容页底部始终有迷你条（改进 B6-U9）。
    if (!controllerView && player.queue.isEmpty) {
      return _buildEmpty(context, nav, cs);
    }
    final control = readPlaybackControl(context);
    final song = controllerView
        ? control?.displaySong
        : (player.current ?? player.queue.first);
    if (song == null) return const SizedBox.shrink();

    // 迷你条叠在内容之上：**卡片外留白不接手势**（Padding 在 GestureDetector
    // 外面），否则底部几像素的留白会挡住下面内容列表的点击/滚动。
    return Padding(
      // 卡片与内容区脱开：左右/底部留白，四角与阴影才看得见。
      // 底部叠加设备底部安全区，避免卡片压在手机圆角/手势条上。
      padding: EdgeInsets.fromLTRB(kMiniCardMargin, kMiniCardMarginTop,
          kMiniCardMargin, miniBarBottomMarginOf(context)),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        // 上滑跟手进入播放页（点按左侧信息同样进入）。
        onVerticalDragStart: _onDragStart,
        onVerticalDragUpdate: _onDragUpdate,
        onVerticalDragEnd: _onDragEnd,
        child: Material(
          // 底色与圆角都由内层 [miniBarEdgeDecoration] 画（悬浮卡片）。
          // 这里必须透明：否则这层方形填充会把内层的圆角盖掉。
          color: Colors.transparent,
          child: LayoutBuilder(
            builder: (context, constraints) {
              // 固定高度 + 实际宽度：队列/侧栏 300ms 伸缩期间按真实可用宽
              // 切三列/回退，不把宽布局硬塞进动画中的窄列。
              final wide =
                  wideWindow && constraints.maxWidth >= kMiniWideMinWidth;
              return wide
                  ? _buildWide(
                      context,
                      player,
                      nav,
                      song,
                      settings.songTitleFormat,
                      cs,
                      queueOpen,
                      controllerView,
                      controlState.remoteController)
                  : _buildCompact(
                      context,
                      player,
                      nav,
                      song,
                      settings.songTitleFormat,
                      cs,
                      queueOpen,
                      constraints.maxWidth);
            },
          ),
        ),
      ),
    );
  }

  Widget _buildEmpty(
      BuildContext context, NavigationProvider nav, ColorScheme cs) {
    return Padding(
      // 与有队列时同一套卡片留白：切到空态卡片不会突然贴边。
      padding: EdgeInsets.fromLTRB(kMiniCardMargin, kMiniCardMarginTop,
          kMiniCardMargin, miniBarBottomMarginOf(context)),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: () {
            Haptics.fire(HapticStrength.light);
            nav.select(NavSection.sources);
          },
          child: Container(
            height: kMiniPlayerBarHeight,
            padding: const EdgeInsets.symmetric(horizontal: kSpace16),
            decoration: miniBarEdgeDecoration(context),
            child: Row(
              children: [
                _coverPlaceholder(cs, kMiniBarCoverSize),
                const SizedBox(width: kSpace12),
                Expanded(
                  child: Text(
                    '还没有播放队列，去播放源页添加歌曲',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context)
                        .textTheme
                        .bodyMedium
                        ?.copyWith(color: cs.onSurface.withValues(alpha: 0.6)),
                  ),
                ),
                Icon(Icons.chevron_right,
                    color: cs.onSurface.withValues(alpha: 0.4)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 回退单行迷你条：固定 72 高，封面与三列同为 48，上下各 12。
  ///
  /// 正常宽度用 42 播放键 / 46 命中切歌；<300 的极窄回退才收小播控，
  /// 但保留上一首与封面尺寸，不因回退改变左列大小。
  Widget _buildCompact(
      BuildContext context,
      PlayerProvider player,
      NavigationProvider nav,
      Song song,
      SongTitleFormat titleFormat,
      ColorScheme cs,
      bool queueOpen,
      double barWidth) {
    final t = compactTransportMetrics(barWidth);
    return InkWell(
      onTap: () {
        Haptics.fire(HapticStrength.light);
        if (!nav.playerView) nav.openPlayer();
      },
      child: Container(
        height: kMiniPlayerBarHeight,
        padding: EdgeInsets.symmetric(horizontal: t.horizontalPadding),
        decoration: miniBarEdgeDecorationWithGlow(context,
            base: miniBarEdgeDecoration(context)),
        child: Row(
          children: [
            Expanded(
              child:
                  _trackInfo(context, song, titleFormat, cs, kMiniBarCoverSize),
            ),
            _skipButton(player.prev, '上一首', AppIconData.skipPrevious,
                t.skipIcon, t.skipHit, cs),
            PlayPauseButton(
              player: player,
              cs: cs,
              size: t.play,
              padding: t.playPadding,
            ),
            _skipButton(player.next, '下一首', AppIconData.skipNext, t.skipIcon,
                t.skipHit, cs),
            _queueButton(context, queueOpen, cs,
                iconSize: t.queueIcon,
                buttonSize: t.queueHit,
                iconPadding: t.queueIcon * 0.02),
          ],
        ),
      ),
    );
  }

  /// 横屏三列：左当前曲 / 中播控 + 进度 / 右模式·音量·队列。
  ///
  /// 列宽 1:2:1，中列封顶 560；条高 72，左封面列与中列
  /// 同占 48。中列播控整圆 38~39，进度区只占 48 - play（9~10），时间上移
  /// 到播控行下缘；回退态正常 42，仅 <300 极窄时收紧。
  Widget _buildWide(
      BuildContext context,
      PlayerProvider player,
      NavigationProvider nav,
      Song song,
      SongTitleFormat titleFormat,
      ColorScheme cs,
      bool queueOpen,
      bool controllerView,
      bool remoteController) {
    final toolColor = cs.onSurface.withValues(alpha: 0.62);
    return Container(
      height: kMiniPlayerBarHeight,
      padding: const EdgeInsets.symmetric(horizontal: kSpace16),
      decoration: miniBarEdgeDecorationWithGlow(context,
          base: miniBarEdgeDecoration(context)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            flex: 1,
            child: Align(
              alignment: Alignment.centerLeft,
              child: _trackInfo(
                context,
                song,
                titleFormat,
                cs,
                kMiniBarCoverSize,
                onTap: () {
                  if (!nav.playerView) nav.openPlayer();
                },
              ),
            ),
          ),
          Expanded(
            flex: 2,
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final m = miniTransportMetrics(constraints.maxWidth);
                    return SizedBox(
                      height: kMiniWideContentHeight,
                      child: Column(
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              _skipButton(
                                  player.prev,
                                  '上一首',
                                  AppIconData.skipPrevious,
                                  m.skip * 0.64,
                                  m.skip,
                                  cs),
                              SizedBox(width: m.gap),
                              PlayPauseButton(
                                player: player,
                                cs: cs,
                                size: m.play,
                                padding: EdgeInsets.zero,
                              ),
                              SizedBox(width: m.gap),
                              _skipButton(
                                  player.next,
                                  '下一首',
                                  AppIconData.skipNext,
                                  m.skip * 0.64,
                                  m.skip,
                                  cs),
                            ],
                          ),
                          PlayerSeek(
                            player: player,
                            cs: cs,
                            compact: true,
                            inlineTime: true,
                            showTime: false,
                            scale: 0.75,
                            inlineHeight: kMiniWideContentHeight - m.play,
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
          Expanded(
            flex: 1,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                _toolSlot(ModeButton(
                  player: player,
                  cs: cs,
                  buttonSize: kMiniToolButtonSize,
                  padding: EdgeInsets.zero,
                  inactiveColor: toolColor,
                )),
                if (!controllerView) ...[
                  const SizedBox(width: kMiniToolGap),
                  _toolSlot(AppVolumeButton(
                    player: player,
                    buttonSize: kMiniToolButtonSize,
                    padding: EdgeInsets.zero,
                    inactiveColor: toolColor,
                  )),
                ] else if (remoteController) ...[
                  const SizedBox(width: kMiniToolGap),
                  _toolSlot(RemoteVolumeButton(
                    buttonSize: kMiniToolButtonSize,
                    padding: EdgeInsets.zero,
                    inactiveColor: toolColor,
                  )),
                ],
                const SizedBox(width: kMiniToolGap),
                _queueButton(
                  context,
                  queueOpen,
                  cs,
                  iconSize: kMiniToolIconSize,
                  buttonSize: kMiniToolButtonSize,
                  inactiveColor: toolColor,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _toolSlot(Widget child) => SizedBox.square(
        dimension: kMiniToolButtonSize,
        child: child,
      );

  Widget _skipButton(VoidCallback onPressed, String tooltip, AppIconData icon,
      double iconSize, double hitSize, ColorScheme cs) {
    return Pressable(
      onPressed: onPressed,
      tooltip: tooltip,
      padding: EdgeInsets.zero,
      child: SizedBox(
        width: hitSize,
        height: hitSize,
        child: Center(
          child: AppIcon(
            icon: icon,
            size: iconSize,
            color: cs.onSurface.withValues(alpha: 0.78),
          ),
        ),
      ),
    );
  }

  Widget _queueButton(BuildContext context, bool queueOpen, ColorScheme cs,
      {double iconSize = 28,
      double buttonSize = 48,
      Color? inactiveColor,
      double iconPadding = 0}) {
    return GestureDetector(
      // 队列按钮区上滑打开队列（子手势先命中即胜出，不触发外层播放页上滑）。
      behavior: HitTestBehavior.translucent,
      onVerticalDragStart: _onQueueDragStart,
      onVerticalDragUpdate: _onQueueDragUpdate,
      onVerticalDragEnd: _onQueueDragEnd,
      child: IconButton(
        icon: AppIcon(
          icon:
              queueOpen ? AppIconData.queueMusicFilled : AppIconData.queueMusic,
          size: iconSize,
          padding: iconPadding,
        ),
        iconSize: iconSize,
        constraints:
            BoxConstraints.tightFor(width: buttonSize, height: buttonSize),
        style: IconButton.styleFrom(
          fixedSize: Size(buttonSize, buttonSize),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        padding: EdgeInsets.zero,
        color: queueOpen
            ? cs.primary
            : (inactiveColor ?? cs.onSurface.withValues(alpha: 0.62)),
        tooltip: '播放队列',
        onPressed: () {
          Haptics.fire(HapticStrength.light);
          toggleQueuePanel(context);
        },
      ),
    );
  }

  /// 左列信息（封面 + 标题/歌手）：三列与回退共用；[onTap] 为空时由
  /// 回退整条 InkWell 接管点击，非空时三列只让左列点击进播放页。
  Widget _trackInfo(BuildContext context, Song song,
      SongTitleFormat titleFormat, ColorScheme cs, double coverSize,
      {VoidCallback? onTap}) {
    final row = Row(
      children: [
        _cover(context, song, cs, coverSize),
        const SizedBox(width: kSpace12),
        Expanded(child: _trackText(context, song, titleFormat, cs)),
      ],
    );
    if (onTap == null) return row;
    return InkWell(
      onTap: () {
        Haptics.fire(HapticStrength.light);
        onTap();
      },
      borderRadius: BorderRadius.circular(kRadius8),
      child: row,
    );
  }

  Widget _trackText(BuildContext context, Song song,
      SongTitleFormat titleFormat, ColorScheme cs) {
    final credits = SongCredits(
        song,
        watchSongDisplay(
            context, context.read<DirectSourceManager>().settings));
    final subtitle = credits.subtitle;
    final nonLocal = selectPlaybackControl<bool>(
      context,
      (c) => c.showNonLocalChrome,
      fallback: false,
    );
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Flexible(
              child: Text(
                credits.title(titleFormat).plain,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context)
                    .textTheme
                    .bodyLarge
                    ?.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
            if (nonLocal) ...[
              const SizedBox(width: kSpace4),
              const PlaybackStateCapsule(compact: true),
            ],
          ],
        ),
        const SizedBox(height: kSpace4),
        songSubtitle(context, subtitle.plain, subtitle,
            Theme.of(context).textTheme.bodyMedium),
      ],
    );
  }

  Widget _cover(BuildContext context, Song song, ColorScheme cs, double size) {
    if (song.coverPath == null) return _coverPlaceholder(cs, size);
    final px = (size * MediaQuery.devicePixelRatioOf(context)).round();
    return ClipRRect(
      borderRadius: BorderRadius.circular(size * 0.22),
      child: SizedBox(
        width: size,
        height: size,
        child: Image.file(
          File(coverDisplayPath(song.coverPath!)),
          fit: BoxFit.cover,
          cacheWidth: px,
          cacheHeight: px,
          errorBuilder: (_, __, ___) => _coverPlaceholder(cs, size),
        ),
      ),
    );
  }

  Widget _coverPlaceholder(ColorScheme cs, double size) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(size * 0.22),
      child: SizedBox(
        width: size,
        height: size,
        child: Container(
          color: cs.primary.withValues(alpha: 0.12),
          child: AppIcon(
            icon: AppIconData.musicNoteFilled,
            color: cs.primary,
            size: size * 0.5,
            padding: size * 0.03,
          ),
        ),
      ),
    );
  }
}
