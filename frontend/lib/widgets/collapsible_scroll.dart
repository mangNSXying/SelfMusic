import 'package:flutter/material.dart';

/// 顶栏/页签栏从展开到完全收起需要滚动的距离。
///
/// 内容页顶栏（搜索行 64 + 分组页签 40）与歌曲统计页（工具顶栏 64 +
/// 页签栏 41）都约等于这个高度，按 1:1 的位移把滚动量映射成折叠进度。
const double kTopCollapseTravel = 104.0;

/// 可折叠顶栏的内容滚动作用域。
///
/// 内容不足一屏时默认滚动视图不接受拖动（[ScrollPhysics.shouldAcceptUserOffset]
/// 在无滚动余量且位于 0 位时返回 false），顶栏因此永远收不起来。这里让**纵向**
/// 滚动视图始终接受拖动，短内容也能产生 overscroll 通知，供 [TopCollapseController]
/// 连续驱动折叠进度。
///
/// 只包在会启用顶栏收起的内容容器上（六个分组基座、歌单/源内/专辑/歌手详情、
/// 歌曲统计子页）。设置页与其它工具页不套用，因此不会误触发折叠。
/// 横向滚动保持默认物理，避免短横向列表抢走分组/子页横滑手势。
class CollapsibleScroll extends StatelessWidget {
  final Widget child;

  const CollapsibleScroll({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    final controller = TopCollapseScope.maybeOf(context);
    final scoped = ScrollConfiguration(
      behavior: const _CollapsibleScrollBehavior(),
      child: child,
    );
    if (controller == null) return scoped;
    return NotificationListener<ScrollNotification>(
      onNotification: controller.handleNotification,
      child: scoped,
    );
  }
}

class _CollapsibleScrollBehavior extends ScrollBehavior {
  const _CollapsibleScrollBehavior();

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) =>
      _VerticalAlwaysScrollable(parent: super.getScrollPhysics(context));
}

/// 仅纵向永远接受拖动的物理；无滚动余量的纵向列表也能被拖动。
class _VerticalAlwaysScrollable extends ScrollPhysics {
  const _VerticalAlwaysScrollable({super.parent});

  @override
  _VerticalAlwaysScrollable applyTo(ScrollPhysics? ancestor) =>
      _VerticalAlwaysScrollable(parent: buildParent(ancestor));

  @override
  bool shouldAcceptUserOffset(ScrollMetrics position) =>
      position.axis == Axis.vertical || super.shouldAcceptUserOffset(position);
}

/// 顶栏折叠进度（0 = 完全展开，1 = 完全收起）。
///
/// 只接受用户拖拽发起的纵向滚动：拖动时按实际滚动位移连续跟手，松手后若有
/// 惯性继续跟随；滚动停止时按剩余距离吸附到最近端。程序性滚动（如滚回顶部）、
/// 横向滑动、嵌套的次级纵向滚动都不参与。
class TopCollapseController extends ValueNotifier<double> {
  TopCollapseController({required TickerProvider vsync}) : super(0) {
    _snap = AnimationController(vsync: vsync);
    _snap.addListener(_onSnapTick);
    _snap.addStatusListener((status) {
      if (!_snapping) return;
      if (status == AnimationStatus.completed ||
          status == AnimationStatus.dismissed) {
        _snapping = false;
        final target = _snapTo;
        if (value != target) value = target;
      }
    });
  }

  late final AnimationController _snap;
  double _snapFrom = 0;
  double _snapTo = 0;
  bool _snapping = false;
  bool _userScrolling = false;
  bool _enabled = true;

  bool get enabled => _enabled;

  /// 宽屏禁用并复位；窄屏启用。由 AppShell 按判屏结果同步。
  void setEnabled(bool enabled) {
    if (_enabled == enabled) return;
    _enabled = enabled;
    if (!enabled) reset();
  }

  /// 切换页面/分组时回到展开态，避免旧页面的折叠状态带进新页面。
  void reset() {
    _stopSnap();
    _userScrolling = false;
    if (value != 0) value = 0;
  }

  void _stopSnap() {
    _snapping = false;
    _snap.stop();
  }

  void _onSnapTick() {
    if (!_snapping) return;
    final t = Curves.easeOutCubic.transform(_snap.value);
    value = _snapFrom + (_snapTo - _snapFrom) * t;
  }

  /// 挂到 [NotificationListener.onNotification] 上（始终返回 false，不拦截冒泡）。
  bool handleNotification(ScrollNotification n) {
    if (!_enabled) return false;
    if (n.metrics.axis != Axis.vertical) return false;
    // 允许页面主列表（在横向 PageView 内时 depth 为 1）；更深的嵌套纵向
    // 滚动区（表格/内嵌面板）不驱动顶栏折叠。
    if (n.depth > 1) return false;

    if (n is ScrollStartNotification) {
      _stopSnap();
      _userScrolling = n.dragDetails != null;
      return false;
    }
    if (n is ScrollUpdateNotification) {
      if (n.dragDetails != null) _userScrolling = true;
      if (_userScrolling) _applyDelta(n.scrollDelta ?? 0);
      return false;
    }
    if (n is OverscrollNotification) {
      if (n.dragDetails != null) _userScrolling = true;
      if (_userScrolling) _applyDelta(n.overscroll);
      return false;
    }
    if (n is ScrollEndNotification) {
      if (_userScrolling) {
        _userScrolling = false;
        _snapToNearest();
      }
      return false;
    }
    return false;
  }

  void _applyDelta(double delta) {
    if (delta == 0) return;
    final next = (value + delta / kTopCollapseTravel).clamp(0.0, 1.0);
    if (next != value) value = next;
  }

  /// 松手/惯性结束后吸附到最近端；时长随剩余距离缩短，不是固定时长切换。
  void _snapToNearest() {
    if (value <= 0 || value >= 1) return;
    final target = value >= 0.5 ? 1.0 : 0.0;
    final distance = (target - value).abs();
    if (distance < 0.001) {
      value = target;
      return;
    }
    _stopSnap();
    _snap.value = 0;
    _snapFrom = value;
    _snapTo = target;
    _snapping = true;
    _snap.duration = Duration(milliseconds: (60 + 140 * distance).round());
    _snap.forward();
  }

  @override
  void dispose() {
    _snapping = false;
    _snap.dispose();
    super.dispose();
  }
}

/// 顶栏折叠状态的下发作用域：让页内固定头（如歌曲统计页签栏）与顶栏
/// 共用同一份连续折叠进度，内容滚动区通过它上报通知。
class TopCollapseScope extends InheritedWidget {
  final TopCollapseController controller;

  const TopCollapseScope({
    super.key,
    required this.controller,
    required super.child,
  });

  /// 当前是否处于带折叠底座的外壳；无外壳/独立测试时返回 null。
  static TopCollapseController? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<TopCollapseScope>()
      ?.controller;

  @override
  bool updateShouldNotify(TopCollapseScope oldWidget) =>
      !identical(controller, oldWidget.controller);
}

/// 按连续进度裁切固定头的显示高度（1 = 完全展开，0 = 完全收起）。
///
/// 子树保持挂载：搜索框/页签栏等状态在收起再展开后不丢。
class CollapsedReveal extends StatelessWidget {
  /// 展开比例：0 = 完全收起，1 = 完整展示。
  final double progress;
  final Widget child;

  const CollapsedReveal({
    super.key,
    required this.progress,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return ClipRect(
      child: Align(
        alignment: Alignment.topCenter,
        heightFactor: progress.clamp(0.0, 1.0),
        child: child,
      ),
    );
  }
}
