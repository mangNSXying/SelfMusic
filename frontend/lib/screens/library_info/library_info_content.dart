import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:provider/provider.dart';

import '../../data/local/app_settings.dart';
import '../../layout/screen_metrics.dart';
import '../../providers/direct_source_manager.dart';
import '../../providers/navigation_provider.dart';
import '../../services/haptics.dart';
import '../../utils/motion.dart';
import '../../widgets/collapsible_scroll.dart';
import '../../widgets/page_transition.dart';
import 'artist_detail_screen.dart';
import 'format_detail_screen.dart';
import 'library_info_overview.dart';
import 'library_info_tabs.dart';
import 'meta_detail_screen.dart';
import 'play_detail_screen.dart';
import 'traffic_detail_screen.dart';

/// 歌曲统计工具页（L2 内容栈）：页签 + 总览 / 5 个明细页。
///
/// 「表格/卡片」「冻结首列」两个开关固定挂在页签栏右侧：本组件是各子页的
/// 共同父级，开关放这里才能做到切页签、切形态都不换位置。
///
/// 切页签照内容页的做法：**页签栏不动，只有内容区按方向进出**（进/退方向由
/// 页签序号差决定），档位取全局「切换动画」：
/// - 滑动档：跟手 PageView（原生跟手 + 位置/速度吸附），横滑与页签点击
///   走同一个控制器；跨多页切换沿用内容页的退场快照，不高速扫过中间页；
/// - 淡入/缩放/关闭档：单页 + 按设置的过渡（横滑松手触发切换）。
///
/// 窄屏下页签栏与工具顶栏共用 AppShell 的折叠信号，纵向滚动时同步收起/展开。
class LibraryInfoContent extends StatefulWidget {
  const LibraryInfoContent({super.key, required this.page});

  final LibraryInfoPage page;

  @override
  State<LibraryInfoContent> createState() => _LibraryInfoContentState();
}

class _LibraryInfoContentState extends State<LibraryInfoContent>
    with SingleTickerProviderStateMixin {
  /// 非滑动档切页方向：+1 = 往后翻（新页从右侧进），-1 = 往回翻。
  int _dir = 1;

  late final PageController _ctrl;
  final ValueNotifier<double> _pageOffset = ValueNotifier(0);

  late int _applied;
  bool _programmatic = false;
  bool _dragging = false;
  bool _slideActive = false;

  /// 非相邻页切换的入场动画（不穿中间页）：整页从目标方向滑入。
  late final AnimationController _enterCtrl;
  late final CurvedAnimation _enterCurve;
  int _enterDir = 1;

  /// 跨多页切换的退场快照。
  ui.Image? _exitSnapshot;
  final GlobalKey _viewportKey = GlobalKey();
  int _farGen = 0;

  @override
  void initState() {
    super.initState();
    _applied = widget.page.index;
    _pageOffset.value = _applied.toDouble();
    _ctrl = PageController(initialPage: _applied);
    _ctrl.addListener(_syncOffset);
    _enterCtrl =
        AnimationController(vsync: this, duration: kPageMotion, value: 1);
    _enterCurve = CurvedAnimation(parent: _enterCtrl, curve: kPageMotionCurve);
    _enterCtrl.addStatusListener((s) {
      if (s == AnimationStatus.completed) {
        _clearExitSnapshot(notify: true);
      }
    });
  }

  @override
  void didUpdateWidget(LibraryInfoContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.page != oldWidget.page) {
      _dir = widget.page.index > oldWidget.page.index ? 1 : -1;
    }
  }

  @override
  void dispose() {
    _exitSnapshot?.dispose();
    _ctrl.removeListener(_syncOffset);
    _ctrl.dispose();
    _pageOffset.dispose();
    _enterCurve.dispose();
    _enterCtrl.dispose();
    super.dispose();
  }

  Widget _bodyOf(LibraryInfoPage page) => switch (page) {
        LibraryInfoPage.overview => const LibraryInfoScreen(),
        LibraryInfoPage.meta => const MetaDetailScreen(),
        LibraryInfoPage.artists => const ArtistDetailScreen(),
        LibraryInfoPage.formats => const FormatDetailScreen(),
        LibraryInfoPage.play => const PlayDetailScreen(),
        LibraryInfoPage.traffic => const TrafficDetailScreen(),
      };

  /// 控制器页码（含拖拽小数）同步给页签栏，跟手高亮。
  void _syncOffset() {
    if (!_ctrl.hasClients) return;
    _pageOffset.value = _ctrl.page ?? _applied.toDouble();
  }

  void _onPageChanged(int i) {
    // 只有手指拖拽落页才震；页签点击已在触发处反馈，避免重复。
    if (!_programmatic) Haptics.fire(HapticStrength.selection);
    _applied = i;
    _programmatic = false;
    final nav = context.read<NavigationProvider>();
    final page = LibraryInfoPage.values[i];
    if (nav.libraryInfoPage != page) nav.openLibraryInfo(page);
  }

  /// 手指是否正在拖动 PageView（松手后的吸附/惯性不算）。
  bool _onPagerScroll(ScrollNotification n) {
    if (n.depth != 0) return false;
    if (n is ScrollStartNotification) {
      _dragging = n.dragDetails != null;
    } else if (n is ScrollUpdateNotification) {
      if (n.dragDetails == null) _dragging = false;
    } else if (n is ScrollEndNotification) {
      _dragging = false;
      final target = widget.page.index;
      if (target != _applied) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_dragging) setState(() {});
        });
      }
    }
    return false;
  }

  void _clearExitSnapshot({bool notify = false}) {
    _farGen++;
    final shot = _exitSnapshot;
    if (shot == null) return;
    if (notify) {
      setState(() => _exitSnapshot = null);
    } else {
      _exitSnapshot = null;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => shot.dispose());
  }

  Future<ui.Image>? _startViewportCapture() {
    try {
      final boundary = _viewportKey.currentContext?.findRenderObject();
      if (boundary is! RenderRepaintBoundary || boundary.debugNeedsPaint) {
        return null;
      }
      final size = boundary.size;
      final byArea =
          size.isEmpty ? 1.0 : math.sqrt(6.0e6 / (size.width * size.height));
      final ratio = math.min(
          MediaQuery.devicePixelRatioOf(context), math.min(2.0, byArea));
      return boundary.toImage(pixelRatio: ratio);
    } catch (_) {
      return null;
    }
  }

  void _scheduleFarTransition([int attempt = 0]) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!_ctrl.hasClients) {
        if (attempt < 4) _scheduleFarTransition(attempt + 1);
        return;
      }
      final to = widget.page.index;
      final gen = ++_farGen;
      final pending = _startViewportCapture();
      _enterCtrl.forward(from: 0);
      _ctrl.jumpToPage(to);
      if (pending == null) return;
      pending.then((shot) {
        if (!mounted || gen != _farGen || !_enterCtrl.isAnimating) {
          shot.dispose();
          return;
        }
        setState(() => _exitSnapshot = shot);
      }, onError: (Object _) {});
    });
  }

  /// 非滑动档横滑：方向手势触发相邻子页切换。
  void _switchBy(int delta) {
    final next = widget.page.index + delta;
    if (next < 0 || next >= LibraryInfoPage.values.length) return;
    Haptics.fire(HapticStrength.selection);
    context
        .read<NavigationProvider>()
        .openLibraryInfo(LibraryInfoPage.values[next]);
  }

  @override
  Widget build(BuildContext context) {
    // 窄屏一律卡片，开关无意义，直接不显示。
    final wide = ScreenMetrics.of(context).isWide;
    final transition =
        context.watch<DirectSourceManager>().settings.playerTransition;
    final slide = transition == PlayerTransition.slide;
    final target = widget.page.index;

    final tabBar = LibraryInfoTabBar(
      current: widget.page,
      showViewControls: wide,
      pageOffset: slide ? _pageOffset : null,
      onSelect: (p) => context.read<NavigationProvider>().openLibraryInfo(p),
    );
    // 窄屏下与工具顶栏共用同一份滚动折叠状态；宽屏 AppShell 不会置位。
    final collapse = TopCollapseScope.maybeOf(context);
    final header = collapse == null
        ? tabBar
        : ValueListenableBuilder<double>(
            valueListenable: collapse,
            child: tabBar,
            builder: (context, progress, child) =>
                CollapsedReveal(progress: 1 - progress, child: child!),
          );

    final Widget body;
    if (!slide) {
      _slideActive = false;
      _programmatic = false;
      _applied = target;
      _enterCtrl.stop();
      _clearExitSnapshot();
      _enterCtrl.value = 1;
      if (_pageOffset.value != target.toDouble()) {
        final t = target.toDouble();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _pageOffset.value != t) _pageOffset.value = t;
        });
      }
      final page = KeyedSubtree(
        key: ValueKey<LibraryInfoPage>(widget.page),
        child: _bodyOf(widget.page),
      );
      final Widget inner;
      if (transition == PlayerTransition.none) {
        inner = page;
      } else {
        inner = AnimatedSwitcher(
          duration: kPageMotion,
          switchInCurve: kPageMotionCurve,
          switchOutCurve: Curves.easeInCubic,
          // 两页都要拿满内容区（新页常驻的 Expanded/ListView 在松约束下
          // 会报 unbounded flex），所以自己给一层紧约束的 Stack。
          layoutBuilder: (current, previous) => Stack(
            fit: StackFit.expand,
            children: [
              // 退场页只是残影：不接输入，避免 300ms 内误点到正在离开的页。
              for (final old in previous) IgnorePointer(child: old),
              if (current != null) current,
            ],
          ),
          transitionBuilder: _transitionOf(transition),
          child: page,
        );
      }
      body = _LibraryInfoSwipe(
        onPrevious: () => _switchBy(-1),
        onNext: () => _switchBy(1),
        child: inner,
      );
    } else {
      // 从非滑动档切回：控制器可能停在旧页，首帧对齐到当前子页。
      if (!_slideActive) {
        _slideActive = true;
        _applied = target;
        _programmatic = false;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _ctrl.hasClients && _ctrl.page?.round() != target) {
            _ctrl.jumpToPage(target);
          }
        });
      }

      if (target != _applied) {
        // 手指拖拽中跳过，避免拽手指（松手后由 [_onPagerScroll] 补对齐）；
        // 程序飞行中可重定向。
        if (!_dragging || _programmatic) {
          _enterCtrl.stop();
          _clearExitSnapshot();
          _enterCtrl.value = 1;
          final current =
              _ctrl.hasClients ? (_ctrl.page?.round() ?? _applied) : _applied;
          _programmatic = true;
          _applied = target;
          if (_ctrl.hasClients && (target - current).abs() > 1) {
            _enterDir = target > current ? 1 : -1;
            _scheduleFarTransition();
          } else if (_ctrl.hasClients) {
            _ctrl.animateToPage(target,
                duration: kPageMotion, curve: kPageMotionCurve);
          } else {
            _scheduleFarTransition();
          }
        }
      } else if (_slideActive &&
          !_enterCtrl.isAnimating &&
          _ctrl.hasClients &&
          !_ctrl.position.isScrollingNotifier.value &&
          (_ctrl.page?.round() ?? target) != target) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _ctrl.hasClients && _ctrl.page?.round() != target) {
            _ctrl.jumpToPage(target);
          }
        });
      }

      final pageView = SlideTransition(
        position: _enterCurve.drive(Tween<Offset>(
            begin: Offset(_enterDir.toDouble(), 0), end: Offset.zero)),
        child: RepaintBoundary(
          key: _viewportKey,
          child: NotificationListener<ScrollNotification>(
            onNotification: _onPagerScroll,
            child: PageView(
              controller: _ctrl,
              onPageChanged: _onPageChanged,
              children: [
                for (final page in LibraryInfoPage.values)
                  RepaintBoundary(
                    child: KeyedSubtree(
                      key: ValueKey<LibraryInfoPage>(page),
                      child: _bodyOf(page),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
      final shot = _exitSnapshot;
      if (shot == null) {
        body = pageView;
      } else {
        body = Stack(
          fit: StackFit.expand,
          children: [
            pageView,
            IgnorePointer(
              child: SlideTransition(
                position: _enterCurve.drive(Tween<Offset>(
                    begin: Offset.zero, end: Offset(-_enterDir.toDouble(), 0))),
                child: ExcludeSemantics(
                  child: RawImage(
                    image: shot,
                    fit: BoxFit.fill,
                    filterQuality: FilterQuality.low,
                  ),
                ),
              ),
            ),
          ],
        );
      }
    }

    return Column(
      children: [
        header,
        const Divider(height: 1),
        Expanded(child: body),
      ],
    );
  }

  Widget Function(Widget, Animation<double>) _transitionOf(
      PlayerTransition transition) {
    final backdrop = Theme.of(context).scaffoldBackgroundColor;
    return (child, anim) {
      // 进场页从 `_dir` 侧滑入，退场页往反向滑出：AnimatedSwitcher 给退场页的
      // 动画是反向的（1→0），所以两支都按 anim 求值即可。
      final incoming =
          (child.key as ValueKey<LibraryInfoPage>?)?.value == widget.page;
      final dir = _dir.toDouble();
      return pageTransition(
        transition,
        child,
        anim,
        slideOffset: Offset(incoming ? dir : -dir, 0),
        backdrop: backdrop,
      );
    };
  }
}

/// 非滑动档的横滑切换手势（参照内容页 [SectionSwipe]）：
/// 左滑进入下一页，右滑返回上一页，到边界不循环。
class _LibraryInfoSwipe extends StatelessWidget {
  final VoidCallback onPrevious;
  final VoidCallback onNext;
  final Widget child;

  const _LibraryInfoSwipe({
    required this.onPrevious,
    required this.onNext,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragEnd: (d) {
        final v = d.primaryVelocity ?? 0;
        if (v.abs() < 250) return;
        if (v < 0) {
          onNext();
        } else {
          onPrevious();
        }
      },
      child: child,
    );
  }
}
