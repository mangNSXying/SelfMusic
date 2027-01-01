import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../control/control_context.dart';
import '../control/playback_control_provider.dart';
import '../providers/direct_source_manager.dart';
import '../providers/navigation_provider.dart';
import '../providers/player_provider.dart';
import '../services/haptics.dart';
import '../widgets/count_header.dart';
import '../widgets/current_song_focus.dart';
import '../widgets/locate_current_button.dart';
import 'screen_metrics.dart';
import '../widgets/draggable_sheet.dart';
import '../widgets/row_list.dart';
import '../widgets/song_list.dart';
import '../widgets/queue_position.dart';
import '../widgets/queue_song_tile.dart';
import '../widgets/song_row_view.dart';
import '../widgets/song_display.dart';
import '../theme/app_spacing.dart';
import '../theme/app_surfaces.dart';

/// 宽屏右侧常驻面板宽度（[AppShell] 横排传入；窄屏走统一拖拽式窗口，不用宽）。
///
/// 历史坑（2026-09-30 平板真机）：宽屏分支曾以 width=null 塞进 Row——
/// Row 的非 flex 子项拿到**无界宽度**，面板头部 Row 里的 Spacer(flex)
/// 直接抛 unbounded 布局异常，整棵子树布局失败 → 面板空白。
/// 宽屏必须传有界宽度（回归测试 test/queue_panel_wide_test.dart）。
const double kQueuePanelWidth = 360;

/// 切换播放队列面板：窄屏打开统一拖拽式窗口，宽屏/横屏切换右侧常驻面板。
///
/// 顶栏队列按钮已移除，统一由迷你播放栏进入；AppShell 与迷你栏共用此入口。
/// 宽屏判定与 AppShell.isWide 一致（queue_panel 不导入 app_shell 避免循环依赖）。
void toggleQueuePanel(BuildContext context) {
  final nav = context.read<NavigationProvider>();
  final wide = isWideWindow(MediaQuery.sizeOf(context));
  if (!wide) {
    // 窄屏：统一拖拽式窗口（点击启动）。窗口在栈上时入口不可点，不会重复
    // 推入（AppSheetLauncher 另有 isShowing 兜底）。
    unawaited(openQueueSheet(context));
    return;
  }
  nav.toggleQueue();
}

/// 窄屏播放队列：统一拖拽式窗口（点击启动，标准展开动画）。
///
/// 走 [AppSheetLauncher] 的悬浮层（[AppSheetHost] 宿主）而非 modal 路由：
/// 路由 push 会取消迷你条上滑跟手的那根手指（见 [AppSheetLauncher]）。
/// 开合镜像到 [NavigationProvider.queueOpen]（迷你条高亮、返回层级用），
/// 遮罩/关闭/返回统一经 scope 收起并同步回关闭。
Future<void> openQueueSheet(BuildContext context) {
  final nav = context.read<NavigationProvider>();
  final launcher = context.read<AppSheetLauncher>();
  if (launcher.isShowing) return Future.value();
  void onNav() {
    if (!nav.queueOpen && launcher.isShowing) launcher.close();
  }

  nav.addListener(onNav);
  return launcher.openTap<void>(
    builder: (c, scrollCtrl) => _QueueSheetContent(scrollCtrl: scrollCtrl),
    onOpen: nav.openQueue,
    onClose: () {
      nav.removeListener(onNav);
      nav.closeQueue();
    },
  );
}

/// 窄屏播放队列：统一拖拽式窗口（滑动启动）①拖拽开始——插入进度 0 的悬浮层，
/// 后续由宿主逐帧拉起、松手定稿（见 [AppSheetLauncher]）。
/// 返回 false 表示窗口已在展示，宿主应忽略本次手势。
bool beginQueueSheetSwipe(BuildContext context) {
  final nav = context.read<NavigationProvider>();
  final launcher = context.read<AppSheetLauncher>();
  void onNav() {
    if (!nav.queueOpen && launcher.isShowing) launcher.close();
  }

  nav.addListener(onNav);
  final started = launcher.beginSwipe<void>(
    builder: (c, scrollCtrl) => _QueueSheetContent(scrollCtrl: scrollCtrl),
    onOpen: nav.openQueue,
    onClose: () {
      nav.removeListener(onNav);
      nav.closeQueue();
    },
  );
  if (!started) nav.removeListener(onNav);
  return started;
}

/// 窄屏队列窗口内容：头部走统一的 [AppSheetTitleBar]（拖拽把手 + 标题 + 关闭），
/// 与队列列表共用窗口的 scroll controller——任意位置按下都可拖拽/滚动窗口
/// （与歌手/专辑弹层同构）。
///
/// 注意：顶部不再套 `SafeArea(top: true)`——统一窗口（悬浮层/路由）的外层已
/// 消费顶部安全区（悬浮层顶部区域让开状态栏，内容从窗口顶边开始）；自建悬浮层
/// 时代这里多出一整块状态栏空白（历史 bug）。底部手势条仍需自行让开。
class _QueueSheetContent extends StatefulWidget {
  const _QueueSheetContent({required this.scrollCtrl});

  final ScrollController scrollCtrl;

  @override
  State<_QueueSheetContent> createState() => _QueueSheetContentState();
}

class _QueueSheetContentState extends State<_QueueSheetContent> {
  /// 统一的定位调度（首帧布局未就绪时保留 pending、就绪后补跳）。
  late final CurrentSongFocusController _focus;

  /// 行级视图缓存（与整页 [QueuePage] 同口径）：行数据只随队列/元数据版本
  /// 失效，滚动与开合动画不再逐行重算标题/收藏态。
  final SongRowCache _rows = SongRowCache();

  @override
  void initState() {
    super.initState();
    _focus = CurrentSongFocusController(
      scroll: widget.scrollCtrl,
      isActive: () => mounted,
      rowIndexOfCurrent: () {
        final player = context.read<PlayerProvider>();
        final queue = player.queue;
        if (queue.isEmpty) return -1;
        return player.currentIndex.clamp(0, queue.length - 1);
      },
      // 标题栏在滚动区内：行顶边加上标题栏高度，再让出同一高度。
      rowTopOf: (row) => AppSheetTitleBar.heightOf(context) + row * kRowExtent,
      coveredTopOf: () => AppSheetTitleBar.heightOf(context),
    );
    // 打开即定位到当前播放歌曲（首帧布局完成后再滚动）。
    _focus.request();
  }

  void _jumpToCurrent() => _focus.request();

  @override
  Widget build(BuildContext context) {
    final queueState = watchControlQueue(context);
    if (queueState.controllerView) {
      final control = readPlaybackControl(context);
      if (control != null) return _controllerQueueView(context, control);
    }
    // 订阅收窄：只在队列长度 / 当前曲变化时重建；播放暂停、音量、睡眠定时
    // 等 PlayerProvider 通知不再重建整张队列。
    final queueLength =
        context.select<PlayerProvider, int>((p) => p.queueLength);
    final currentIndex =
        context.select<PlayerProvider, int>((p) => p.currentIndex);
    final player = context.read<PlayerProvider>();
    final direct = context.watch<DirectSourceManager>();
    final queue = player.queue;
    final wide = MediaQuery.sizeOf(context).width >= kSongTileWideInfoWidth;
    _rows.begin(
      (
        queueLength,
        // 当前曲变化也令缓存失效：融合队列可能整段重算、行内容在同长度下
        // 换人，单靠长度无法发现（切歌本来就不频繁，清一次成本可接受）。
        currentIndex,
        direct.metaVersion,
        direct.favoriteVersion,
        direct.settingsVersion,
        direct.sourcesRevision,
        direct.settings.songTitleFormat,
        wide,
      ),
      queueLength,
      display: watchSongDisplay(context, direct.settings),
      onWarm: () {
        // 仅预热当前曲附近窗口，避免每次队列重建/收藏版本变化后预热整队 1291 首。
        if (queue.isEmpty) return;
        var start = currentIndex - 40;
        if (start < 0) start = 0;
        if (start >= queue.length) start = queue.length - 1;
        final end = start + 120 > queue.length ? queue.length : start + 120;
        direct.weight.warmMetaOf(queue.sublist(start, end));
      },
    );
    // 统一窗口外层已提供 Material 祖先（悬浮层 Material），SongTile 可直接使用。
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (_) {
        _focus.onMetricsAvailable();
        return false;
      },
      child: CustomScrollView(
        controller: widget.scrollCtrl,
        slivers: [
          // 置顶标题栏：与专辑/歌手弹层同一组件（[AppSheetTitleBar]），滚动队列
          // 时标题与关闭按钮始终可见（仍在同一 scrollable，头部同样可拖拽窗口）。
          AppSheetHeader(
            height: AppSheetTitleBar.heightOf(context),
            child: AppSheetTitleBar(
              title: '播放队列',
              count: queue.length,
              countLabel: queuePositionLabel(currentIndex, queue.length),
              scrollCtrl: widget.scrollCtrl,
              trailing: LocateCurrentButton(
                onPressed: queue.isEmpty ? null : _jumpToCurrent,
              ),
            ),
          ),
          if (queue.isEmpty)
            const SliverFillRemaining(
              hasScrollBody: false,
              child: Center(child: Text('队列为空')),
            )
          else
            SliverRowList(
              count: queueLength,
              itemBuilder: (c, i) {
                final s = queue[i];
                // 下标判高亮：同首复本仅新播行亮。
                return QueueSongTile(
                  song: s,
                  index: i,
                  playing: i == currentIndex,
                  cache: _rows,
                  direct: direct,
                  wide: wide,
                  onEnsureMeta: () {
                    if (!direct.weight.hasMetaCached(s)) {
                      direct.weight.ensureMetaOf([s]);
                    }
                  },
                  onPlay: () => player.playAt(i),
                );
              },
            ),
          // 底部系统手势条：悬浮层顶部已让开状态栏，底部需自行让开。
          SliverToBoxAdapter(
            child: SizedBox(height: MediaQuery.paddingOf(context).bottom),
          ),
        ],
      ),
    );
  }

  /// 控制端队列：展示当前会话队列；不可读取时给只读占位，绝不展示本机旧队列。
  Widget _controllerQueueView(
      BuildContext context, PlaybackControlProvider control) {
    final direct = context.watch<DirectSourceManager>();
    final queue = control.displayQueue;
    final index = control.displayIndex;
    final readable = control.displayQueueReadable;
    final wide = MediaQuery.sizeOf(context).width >= kSongTileWideInfoWidth;
    final targetName = control.isGroup ? '共享队列' : control.activeTargetName;
    String placeholder;
    if (!readable) {
      placeholder = control.isGroup
          ? '共享队列当前无法读取'
          : '队列在$targetName上，当前无法在此展示';
    } else if (queue.isEmpty) {
      placeholder = '队列为空';
    } else {
      placeholder = '';
    }
    return CustomScrollView(
      controller: widget.scrollCtrl,
      slivers: [
        AppSheetHeader(
          height: AppSheetTitleBar.heightOf(context),
          child: AppSheetTitleBar(
            title: '播放队列',
            count: queue.length,
            countLabel: readable && queue.isNotEmpty
                ? queuePositionLabel(index, queue.length)
                : targetName,
            scrollCtrl: widget.scrollCtrl,
            trailing: LocateCurrentButton(onPressed: widget.scrollCtrl.hasClients ? _jumpToCurrent : null),
          ),
        ),
        if (placeholder.isNotEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: Center(child: Text(placeholder)),
          )
        else
          SliverRowList(
            count: queue.length,
            itemBuilder: (c, i) {
              final s = queue[i];
              return QueueSongTile(
                song: s,
                index: i,
                playing: i == index,
                cache: _rows,
                direct: direct,
                wide: wide,
                onEnsureMeta: () {},
                onPlay: () => control.playQueueIndex(i),
              );
            },
          ),
        SliverToBoxAdapter(
          child: SizedBox(height: MediaQuery.paddingOf(context).bottom),
        ),
      ],
    );
  }
}

/// 播放队列面板：纯队列展示（当前歌曲与控制在播放页/迷你条操作）。
/// 打开时自动定位到当前播放歌曲并以强调色显示。
///
/// 仅宽屏右侧常驻面板使用（窄屏走统一拖拽式窗口 [_QueueSheetContent]）。
class QueuePanel extends StatefulWidget {
  final VoidCallback onClose;

  /// 面板宽度（宽屏侧板传入 [kQueuePanelWidth]，见文件头历史坑）。
  final double? width;

  /// 是否处于展开态。宽屏侧板**常驻挂载**（[AnimatedContainer] 0↔360），
  /// State 只创建一次：必须靠这个字段识别 0→1 翻转，才能每次展开都定位当前曲
  ///（否则 initState 只在启动空面板时跑一次，展开恒停在队首）。
  final bool open;

  const QueuePanel(
      {super.key, required this.onClose, this.width, this.open = true});

  @override
  State<QueuePanel> createState() => _QueuePanelState();
}

class _QueuePanelState extends State<QueuePanel> {
  final ScrollController _scroll = ScrollController();

  /// 统一的定位调度（常驻挂载，展开/首帧就绪后补跳）。
  late final CurrentSongFocusController _focus;

  /// 上一帧队列是否非空：队列晚到这里才就绪时补一次定位。
  bool _hadQueue = false;

  @override
  void initState() {
    super.initState();
    _focus = CurrentSongFocusController(
      scroll: _scroll,
      isActive: () => mounted,
      rowIndexOfCurrent: () => _currentIndex(context.read<PlayerProvider>()),
      rowTopOf: (row) => row * kRowExtent,
    );
    _hadQueue = widget.open && context.read<PlayerProvider>().queue.isNotEmpty;
    if (widget.open) _focus.request();
  }

  @override
  void didUpdateWidget(QueuePanel old) {
    super.didUpdateWidget(old);
    // 常驻挂载：展开这一刻补定位（首帧布局完成后再滚动）。
    if (widget.open && !old.open) _focus.request();
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _jumpToCurrent() => _focus.request();

  int _currentIndex(PlayerProvider player) {
    // 下标定位（同上）：空队 -1，否则钳在队内。
    if (player.queue.isEmpty) return -1;
    return player.currentIndex.clamp(0, player.queue.length - 1);
  }

  Widget _buildControllerPanel(
      BuildContext context, PlaybackControlProvider control) {
    final queue = control.displayQueue;
    final index = control.displayIndex;
    final readable = control.displayQueueReadable;
    String placeholder = '';
    if (!readable) {
      placeholder = control.isGroup
          ? '共享队列当前无法读取'
          : '队列在${control.activeTargetName}上，当前无法在此展示';
    } else if (queue.isEmpty) {
      placeholder = '队列为空';
    }
    return Container(
      width: widget.width,
      color: surfacesOf(context).raised,
      child: Material(
        color: Colors.transparent,
        child: SafeArea(
          top: true,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                    kSpace16, kSpace12, kSpace4, kSpace4),
                child: Row(
                  children: [
                    Text('播放队列',
                        style: Theme.of(context)
                            .textTheme
                            .titleMedium
                            ?.copyWith(fontWeight: FontWeight.bold)),
                    const Spacer(),
                    IconButton(
                        icon: const Icon(Icons.close),
                        tooltip: '关闭',
                        onPressed: () {
                          Haptics.fire(HapticStrength.light);
                          widget.onClose();
                        }),
                  ],
                ),
              ),
              CountHeader(
                count: queue.length,
                label: readable && queue.isNotEmpty
                    ? queuePositionLabel(index, queue.length)
                    : (control.isGroup ? '共享队列' : control.activeTargetName),
                scrollCtrl: _scroll,
                trailing: LocateCurrentButton(
                  onPressed: queue.isEmpty ? null : _jumpToCurrent,
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: placeholder.isNotEmpty
                    ? Center(child: Text(placeholder))
                    : RowList(
                        controller: _scroll,
                        count: queue.length,
                        itemBuilder: (c, i) {
                          final s = queue[i];
                          return SongTile(
                            song: s,
                            source: null,
                            playing: i == index,
                            onPlay: () => control.playQueueIndex(i),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final queueState = watchControlQueue(context);
    if (queueState.controllerView) {
      final control = readPlaybackControl(context);
      if (control != null) return _buildControllerPanel(context, control);
    }
    final player = context.watch<PlayerProvider>();
    final queue = player.queue;
    // 队列晚到（面板常驻挂载时队列还在恢复）：补一次定位。
    if (queue.isNotEmpty != _hadQueue) {
      _hadQueue = queue.isNotEmpty;
      if (queue.isNotEmpty && widget.open) _focus.request();
    }

    // 右队列同样是**贴边面板**：无圆角、无描边，阴影与侧栏同一档
    // （[AppSurfaces.shadowSide]），只用来与内容区划界。阴影落在
    // [AppShell] 为内容区预留的内缩里；本 widget 外侧被槽位 ClipRect 裁掉。
    return Container(
      width: widget.width,
      color: surfacesOf(context).raised,
      // 面板自带 Material：宽屏侧板（Scaffold）能让 SongTile/ListTile
      // 找到 Material 祖先。Material 放在带色 Container 之内，避免
      // ListTile 断言「Material 与 ListTile 之间夹带背景色 ColoredBox」。
      child: Material(
        color: Colors.transparent,
        // 宽屏侧板形态整高直达屏幕顶（与内容列并排，TopBar 的 SafeArea
        // 管不到这里），顶部内容需自行让开状态栏；底色仍满高。
        child: SafeArea(
          top: true,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                    kSpace16, kSpace12, kSpace4, kSpace4),
                child: Row(
                  children: [
                    Text('播放队列',
                        style: Theme.of(context)
                            .textTheme
                            .titleMedium
                            ?.copyWith(fontWeight: FontWeight.bold)),
                    const Spacer(),
                    IconButton(
                        icon: const Icon(Icons.close),
                        tooltip: '关闭',
                        onPressed: () {
                          Haptics.fire(HapticStrength.light);
                          widget.onClose();
                        }),
                  ],
                ),
              ),
              // 计数栏：与窄屏窗口标题栏同一组件（[CountHeader]）。
              CountHeader(
                count: queue.length,
                label: queuePositionLabel(player.currentIndex, queue.length),
                scrollCtrl: _scroll,
                trailing: LocateCurrentButton(
                  onPressed: queue.isEmpty ? null : _jumpToCurrent,
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: NotificationListener<ScrollMetricsNotification>(
                  onNotification: (_) {
                    _focus.onMetricsAvailable();
                    return false;
                  },
                  child: queue.isEmpty
                      ? const Center(child: Text('队列为空'))
                      : RowList(
                          controller: _scroll,
                          count: queue.length,
                          itemBuilder: (c, i) {
                            final s = queue[i];
                            // 下标判高亮：同首复本仅新播行亮。
                            final isCurrent = i == player.currentIndex;
                            return SongTile(
                              song: s,
                              source: null,
                              playing: isCurrent,
                              onPlay: () => player.playAt(i),
                            );
                          },
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
