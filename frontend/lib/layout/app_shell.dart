import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/navigation_provider.dart';
import '../utils/interaction_gate.dart';
import '../utils/motion.dart';
import '../theme/app_surfaces.dart';
import '../widgets/collapsible_scroll.dart';
import '../widgets/draggable_sheet.dart';
import 'screen_metrics.dart';
import 'sidebar.dart';
import 'top_bar.dart';
import 'queue_panel.dart';
import 'mini_player_bar.dart';

/// 布局壳：桌面 = [侧边栏 | 顶栏+内容 | 队列面板]，窄屏 = 抽屉 + 顶栏。
///
/// 宽屏侧边栏/右队列面板伸缩与全场页面动效统一 300ms（[kPageMotion]）；
/// 窄屏抽屉走框架默认 246ms（无对外配置口，暂保持）。
class AppShell extends StatefulWidget {
  /// 主内容区。
  final Widget content;
  const AppShell({super.key, required this.content});

  /// 宽屏判定（UI10）：宽 ≥900，或横屏（宽>高）一律按桌面布局
  ///（常驻可收缩侧边栏 + 右队列槽 + 内容多列自适应）。
  /// 竖屏窄屏仍走抽屉。宽屏内容区整页详情也按同一口径分流。
  static bool isWide(BuildContext context) =>
      isWideWindow(MediaQuery.sizeOf(context));

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  bool _sidebarVisible = true;
  bool? _lastWide;
  NavigationProvider? _nav;
  int _seenSidebarToggle = 0;

  /// 交互门控（可能为 null：未接入门控的旧测试/调用方，走原路径）。
  InteractionGate? _gate;

  /// 窄屏统一窗口的开合进度（无 launcher 的旧测试为 null）。
  ValueListenable<double>? _sheetProgress;

  /// 宽屏队列面板的伸缩动画窗口（AnimatedContainer 同 300ms）。
  Timer? _queuePanelGateTimer;

  /// 上一次构建时的队列开合态（仅用于识别宽屏伸缩边沿）。
  bool _lastQueueOpen = false;

  /// 窄屏内容顶栏（搜索行 + 分组 Tab）的收起态，滚动方向驱动。
  final ValueNotifier<bool> _topCollapsed = ValueNotifier<bool>(false);

  /// 顶栏收起判定的单向滚动累计量（换向清零），口径同 CornerFabLayer。
  double _topTravel = 0;

  /// 当前是否窄屏：顶栏收起只在窄屏生效（宽屏纵向空间充足，不动）。
  bool _narrow = true;

  /// 定向滚动累计超过该像素才切换顶栏显隐，滤掉触摸抖动与回弹。
  static const double _topCollapseThreshold = 8;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _gate = InteractionGate.maybeOf(context);
    // 窄屏队列窗口的门控只跟随开合/跟手过渡：窗口静止打开期间不再压住
    // 后台数据通知（否则收藏/元数据要等 2s 兜底才刷新）。
    final progress = context.read<AppSheetLauncher?>()?.progress;
    if (!identical(_sheetProgress, progress)) {
      _sheetProgress?.removeListener(_onSheetProgress);
      _sheetProgress = progress;
      _sheetProgress?.addListener(_onSheetProgress);
    }
    final nav = context.read<NavigationProvider>();
    if (!identical(_nav, nav)) {
      _nav?.removeListener(_onNavChanged);
      _nav = nav;
      _seenSidebarToggle = nav.sidebarToggleTick;
      nav.addListener(_onNavChanged);
    }
  }

  @override
  void dispose() {
    _nav?.removeListener(_onNavChanged);
    _sheetProgress?.removeListener(_onSheetProgress);
    _queuePanelGateTimer?.cancel();
    _topCollapsed.dispose();
    super.dispose();
  }

  /// 悬浮层进度 → 门控：仅跟手/开合动画期间视为交互中。
  void _onSheetProgress() {
    final gate = _gate;
    final p = _sheetProgress?.value;
    if (gate == null || p == null) return;
    gate.setQueuePanelOpen(p > 0.001 && p < 0.999);
  }

  void _onNavChanged() {
    final nav = _nav;
    if (nav == null || !mounted) return;
    final tick = nav.sidebarToggleTick;
    if (tick == _seenSidebarToggle) return;
    _seenSidebarToggle = tick;
    _toggleSidebar();
  }

  void _toggleSidebar() {
    if (!AppShell.isWide(context)) {
      final scaffold = _scaffoldKey.currentState;
      if (scaffold == null) return;
      if (scaffold.isDrawerOpen) {
        scaffold.closeDrawer();
      } else {
        scaffold.openDrawer();
      }
    } else {
      setState(() => _sidebarVisible = !_sidebarVisible);
    }
  }

  /// 内容区滚动信号 → 交互门控：滚动期间聚合并去重后台数据通知（R-2）。
  ///
  /// 用 NotificationListener 统一接管所有后代 Scrollable 的滚动通知
  /// （列表/网格/Pager 均会冒泡到此层），无需逐页接线。
  bool _onScrollNotification(ScrollNotification n) {
    final gate = _gate;
    if (gate != null) {
      if (n is ScrollStartNotification) {
        gate.beginScroll();
      } else if (n is ScrollEndNotification) {
        gate.endScroll();
      }
    }
    _trackTopCollapse(n);
    return false; // 不拦截，继续向上冒泡。
  }

  /// 窄屏顶栏跟随浏览方向收起/展开。
  ///
  /// 判定口径与 [CornerFabLayer] 一致：只认纵向滚动、换向清零累计、
  /// 走满阈值才切换、停手保持。到顶继续下拉必展开——列表已在 0 位时
  /// 没有向上的滚动量，否则顶栏会一直收着无法唤回。
  ///
  /// 内容不足一屏时没有 `ScrollUpdate`，拖动只产生 [OverscrollNotification]：
  /// 同样按 overscroll 的正负累计（>0 向上拖 = 收起，<0 下拉 = 展开），
  /// 让短内容也能折叠顶栏。短内容的列表由 `CollapsibleScroll` 提供
  /// 「纵向始终可拖动」，否则连 overscroll 都不会发出。
  void _trackTopCollapse(ScrollNotification n) {
    if (!_narrow || n.metrics.axis != Axis.vertical) return;
    if (n is ScrollStartNotification) {
      _topTravel = 0;
      return;
    }
    if (n is OverscrollNotification) {
      _accumulateTopTravel(n.overscroll);
      return;
    }
    if (n is! ScrollUpdateNotification) return;
    if (n.metrics.pixels <= 0) {
      _setTopCollapsed(false);
      return;
    }
    _accumulateTopTravel(n.scrollDelta ?? 0);
  }

  /// 单向累计 `delta`：换向清零，走满阈值切换显隐，停手保持。
  void _accumulateTopTravel(double delta) {
    if (delta == 0) return;
    if ((delta > 0) != (_topTravel > 0)) _topTravel = 0;
    _topTravel += delta;
    if (_topTravel > _topCollapseThreshold) {
      _setTopCollapsed(true);
    } else if (_topTravel < -_topCollapseThreshold) {
      _setTopCollapsed(false);
    }
  }

  void _setTopCollapsed(bool value) {
    if (_topCollapsed.value == value) return;
    _topCollapsed.value = value;
  }

  @override
  Widget build(BuildContext context) {
    final wide = AppShell.isWide(context);
    final size = MediaQuery.sizeOf(context);
    // 横竖屏跨断点时侧栏宽度直接归位，不走 260↔0 的挤压动画：
    // 中间宽度会把 contentColumn 挤到不足最小宽度（迷你条横向溢出）。
    final crossingWide = _lastWide != null && _lastWide != wide;
    _lastWide = wide;
    _narrow = !wide;
    // 宽屏不参与顶栏收起：跨断点回宽屏后复位（postFrame 避开 build 期通知）。
    if (wide && _topCollapsed.value) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _setTopCollapsed(false);
      });
    }
    final slotMotion = crossingWide ? Duration.zero : kPageMotion;
    // 订阅收窄（T005）：布局壳只关注队列面板开合；区段/搜索/播放页等变更
    // 不再牵连整壳重建。
    final nav = context.read<NavigationProvider>();
    final queueOpen =
        context.select<NavigationProvider, bool>((n) => n.queueOpen);
    // 宽屏队列面板伸缩期间才算「交互中」；窄屏由 AppSheetLauncher.progress
    // 驱动（见 [_onSheetProgress]），窗口静止打开时不阻塞数据通知。
    if (wide && _gate != null && queueOpen != _lastQueueOpen) {
      _lastQueueOpen = queueOpen;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _gate?.setQueuePanelOpen(true);
        _queuePanelGateTimer?.cancel();
        _queuePanelGateTimer = Timer(kPageMotion, () {
          if (mounted) _gate?.setQueuePanelOpen(false);
        });
      });
    } else if (!wide) {
      _lastQueueOpen = queueOpen;
    }

    // 判屏口径：内容区宽度按**目标宽度**算（侧栏/队列各有 300ms 伸缩动画，
    // 用动画中的实时宽度会让分栏在阈值附近来回抖，见 [ScreenMetrics]）。
    final contentWidth = (size.width -
            (wide && _sidebarVisible ? kSidebarWidth : 0.0) -
            (wide && queueOpen ? kQueuePanelWidth : 0.0))
        .clamp(0.0, double.infinity);

    // 侧栏/队列是贴边面板，与内容区的分界由内容列**边缘**的一层阴影表达。
    //
    // 为什么阴影不画在面板上：面板槽位有 `ClipRect`（300ms 伸缩动画防溢出），
    // 画在盒外的部分会被裁成硬边；内容列没有这层裁剪。
    // 为什么也不画在内容列的 `BoxDecoration` 上：内容是不透明 Material，会直接
    // 盖掉自己的背景阴影，且右侧面板后绘制会盖掉右边界。
    // 所以用叠在内容列之上的两条边缘细线承载阴影：左右同档（数值相同、
    // 方向相反），绘制顺序也一致，不会"一边重一边轻"。
    final surfaces = surfacesOf(context);
    final showLeftEdge = wide && _sidebarVisible;
    final showRightEdge = wide && queueOpen;

    final contentColumn = Stack(
      fit: StackFit.expand,
      children: [
        Positioned.fill(
          child: Column(
            children: [
              // 图层隔离：顶栏/迷你条高频重建（滑动跟手、播放进度）不脏内容页，
              // 内容页横滑/列表滚动各自独立栅格化，降低掉帧。
              RepaintBoundary(
                child: TopBar(
                  onSidebarToggle: _toggleSidebar,
                  collapsed: _topCollapsed,
                ),
              ),
              Expanded(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    // 内容延伸到底：迷你条浮在内容之上，不再占布局高度。
                    // 顶栏已用 SafeArea 消费过状态栏；内容区不能再叠加一次系统安全区。
                    // Flutter 的 ListView/GridView 在 padding==null 时会把 MediaQuery.padding
                    //（状态栏+手势条）自动加为滚动内边距——这正是 UI4「列表均多一条空白」的根因。
                    MediaQuery.removePadding(
                      context: context,
                      removeTop: true,
                      removeBottom: true,
                      // 内容区滚动通知统一冒泡到门控（不影响原层级与栅格化隔离）。
                      child: RepaintBoundary(
                        child: NotificationListener<ScrollNotification>(
                          onNotification: _onScrollNotification,
                          // 判屏口径下发给内容页：窄屏/横屏/大横屏的唯一出口。
                          child: TopCollapseScope(
                            collapsed: _topCollapsed,
                            child: ScreenMetrics(
                              windowSize: size,
                              contentWidth: contentWidth,
                              // 悬浮迷你条的占高含设备底部安全区（动态）；内容末尾
                              // 留白、底部按钮上移都从这里取。
                              bottomInset: miniBarOverlayHeightOf(context),
                              child: widget.content,
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: const RepaintBoundary(child: MiniPlayerBar()),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        if (showLeftEdge)
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: surfaces.edgeWidth,
            child: IgnorePointer(
              child:
                  DecoratedBox(decoration: surfaces.edgeScrim(atRight: false)),
            ),
          ),
        if (showRightEdge)
          Positioned(
            right: 0,
            top: 0,
            bottom: 0,
            width: surfaces.edgeWidth,
            child: IgnorePointer(
              child:
                  DecoratedBox(decoration: surfaces.edgeScrim(atRight: true)),
            ),
          ),
      ],
    );

    // 窄/宽共用同一棵 Row 骨架：仅侧栏/队列槽的宽度与子项切换，
    // Expanded(contentColumn) 的位置不变。这样手机横竖屏切换时
    // AppContent 不会被整棵重挂载（此前窄屏 Stack ↔ 宽屏 Row 会重建内容页）。
    final shell = Row(
      children: [
        AnimatedContainer(
          duration: slotMotion,
          curve: kPageMotionCurve,
          width: wide && _sidebarVisible ? kSidebarWidth : 0,
          child: ClipRect(
            child: OverflowBox(
              maxWidth: kSidebarWidth,
              alignment: Alignment.centerLeft,
              child: IgnorePointer(
                ignoring: !wide || !_sidebarVisible,
                child: wide
                    // 侧栏自己留 [kSpace8] 内缩，阴影落在缩进里不会被 ClipRect 裁掉。
                    ? const SizedBox(width: kSidebarWidth, child: Sidebar())
                    : const SizedBox.shrink(),
              ),
            ),
          ),
        ),
        Expanded(child: contentColumn),
        // 宽屏右队列伸缩：宽 360↔0，同 300ms。
        // 宽屏必须有界宽度：Row 非 flex 子项是无界宽度，width=null
        // 会让面板内部 Spacer/Expanded 抛 unbounded 布局异常（整面板
        // 空白）。窄屏底部弹层不受影响（Sheet 有界）。内层固定
        // kQueuePanelWidth 满足有界要求，外层负责伸缩。
        AnimatedContainer(
          duration: slotMotion,
          curve: kPageMotionCurve,
          width: wide && queueOpen ? kQueuePanelWidth : 0,
          child: ClipRect(
            child: OverflowBox(
              maxWidth: kQueuePanelWidth,
              alignment: Alignment.centerRight,
              child: IgnorePointer(
                ignoring: !wide || !queueOpen,
                child: wide
                    ? SizedBox(
                        width: kQueuePanelWidth,
                        child: QueuePanel(
                            onClose: nav.closeQueue,
                            width: kQueuePanelWidth,
                            open: queueOpen),
                      )
                    : const SizedBox.shrink(),
              ),
            ),
          ),
        ),
      ],
    );

    // 窄屏抽屉仍由 Drawer 承载；切到宽屏只摘掉 drawer 属性，不动 body 结构。
    return _withSheetHost(Scaffold(
      key: _scaffoldKey,
      drawer: wide ? null : const Sidebar(),
      body: shell,
    ));
  }

  /// 叠加统一拖拽式窗口宿主（[AppSheetHost]）。
  ///
  /// 挂载点固定在 Scaffold 之外（不被 `MediaQuery.removePadding` 裁剪、悬浮层
  /// 继承真实安全区）；窗口本身画在首页路由条目之上、后续 push 的菜单/弹窗
  /// 路由之下（历史 bug：裸 OverlayEntry 会被导航历史重排压到路由之上，
  /// 见 [AppSheetLauncher]）。
  Widget _withSheetHost(Widget scaffold) {
    return Stack(
      children: [scaffold, const AppSheetHost()],
    );
  }
}
