import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../utils/motion.dart';

/// 可折叠顶栏的内容滚动作用域。
///
/// 内容不足一屏时默认滚动视图不接受拖动（[ScrollPhysics.shouldAcceptUserOffset]
/// 在无滚动余量且位于 0 位时返回 false），顶栏因此永远收不起来。这里让**纵向**
/// 滚动视图始终接受拖动，短内容也能产生 overscroll 通知，供 AppShell 的顶栏
/// 收起判定使用。
///
/// 只包在会启用顶栏收起的内容容器上（六个分组基座、歌单/源内/专辑/歌手详情、
/// 歌曲统计子页）。设置页与其它工具页不套用。横向滚动保持默认物理，避免短横向
/// 列表抢走分组/子页横滑手势。
class CollapsibleScroll extends StatelessWidget {
  final Widget child;

  const CollapsibleScroll({super.key, required this.child});

  @override
  Widget build(BuildContext context) => ScrollConfiguration(
        behavior: const _CollapsibleScrollBehavior(),
        child: child,
      );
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

/// 顶栏折叠状态的下发作用域：让页内固定头（如歌曲统计页签栏）与顶栏
/// 共用同一份收起状态，不再各自监听滚动算一遍。
class TopCollapseScope extends InheritedWidget {
  final ValueListenable<bool> collapsed;

  const TopCollapseScope({
    super.key,
    required this.collapsed,
    required super.child,
  });

  /// 当前是否处于可折叠内容页；无外壳/宽屏不提供时返回 null。
  static ValueListenable<bool>? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<TopCollapseScope>()?.collapsed;

  @override
  bool updateShouldNotify(TopCollapseScope oldWidget) =>
      !identical(collapsed, oldWidget.collapsed);
}

/// 在「原高 ↔ 0」之间收缩（顶部对齐裁切），时长/曲线与全 App 页面动效一致。
///
/// 子树保持挂载：搜索框/页签栏等状态在收起再展开后不丢。
class CollapsedReveal extends StatelessWidget {
  final bool hidden;
  final Widget child;

  const CollapsedReveal({super.key, required this.hidden, required this.child});

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: hidden ? 1 : 0),
      duration: kPageMotion,
      curve: kPageMotionCurve,
      child: child,
      builder: (c, t, body) => ClipRect(
        child: Align(
          alignment: Alignment.topCenter,
          heightFactor: 1 - t,
          child: body,
        ),
      ),
    );
  }
}
