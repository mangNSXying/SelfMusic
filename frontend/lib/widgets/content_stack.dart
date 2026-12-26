import 'package:flutter/material.dart';

import '../data/local/app_settings.dart';
import '../providers/navigation_provider.dart';
import '../utils/motion.dart';
import 'page_transition.dart';

/// 内容区栈：常驻基座（六分组 Pager）+ 内容路由层（设置/歌单/源内/详情/歌曲信息）。
///
/// - [base] 常驻：打开/返回详情都不卸载底层分组页（滚动位置、筛选、选择状态
///   原样保留）；内容页只是叠在它上面的一层；
/// - 内容页懒构建：只有真正进入栈的层才构建，出栈动画结束后立即销毁；
/// - 被盖住的层 `Offstage` + `TickerMode(false)`：不绘制、不跑动画、不进语义树；
/// - 进/出沿用全局「页面切换」设置（[pageTransition]），静止时只保留最上层；
/// - **同层换页**（歌曲信息换页签、歌曲信息 ↔ 关于软件）同样按设置过渡：旧页
///   留在新页下面当衬底，动画结束才销毁；
/// - 设置分区同层替换时用固定 Key，交给页面内部的切换器做分区动画。
class ContentStack extends StatefulWidget {
  const ContentStack({
    super.key,
    required this.base,
    required this.routes,
    required this.builder,
    required this.transition,
    required this.baseKey,
  });

  /// 底层常驻页（分组 Pager）。
  final Widget base;

  /// 内容栈（底 → 顶），由 [NavigationProvider.contentRoutes] 驱动。
  final List<ContentRoute> routes;

  /// 按路由构建内容页（懒构建；每层只在自己的 State 里缓存数据）。
  final Widget Function(BuildContext context, ContentRoute route) builder;

  /// 全局页面切换动画档位。
  final PlayerTransition transition;

  /// 底层页标识（分组 + 分栏/整页）：变化说明用户切走了分组/呈现形态，
  /// 内容层直接消失（不播退场动画），避免残留到新区域。
  final String baseKey;

  @override
  State<ContentStack> createState() => _ContentStackState();
}

class _ContentStackState extends State<ContentStack>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: kPageMotion,
    value: 1,
  );
  late final CurvedAnimation _curved =
      CurvedAnimation(parent: _ctrl, curve: kPageMotionCurve);

  /// 正在退场的层（已从栈里移除；退场动画结束后销毁）。
  ContentRoute? _exiting;
  int? _exitingIndex;

  /// 退场层画在**栈顶之上**（出栈：顶层往外走）还是**之下**（同层换页：
  /// 新页盖在旧页上面滑入/淡入，旧页当衬底）。
  bool _exitingAbove = true;

  bool _flying = false;

  static const Offset _offset = Offset(1, 0);
  static const Key _baseKey = ValueKey<String>('content-stack-base');

  /// 同层换页里**页面自己负责过渡**的两种：设置分区（同层替换，靠页内分区
  /// 切换器）与歌曲信息页签（页签栏不动，只切内容区）。它们给固定 Key，
  /// 内容栈就当「没换页」，不播整页动画。
  Key _layerKey(ContentRoute route, int index) => switch (route) {
        SettingsRoute() => ValueKey<String>('content-settings-$index'),
        LibraryInfoRoute() => const ValueKey<String>('content-info'),
        _ => ObjectKey(route),
      };

  @override
  void initState() {
    super.initState();
    _ctrl.addStatusListener(_onStatus);
  }

  @override
  void dispose() {
    _curved.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  void _onStatus(AnimationStatus status) {
    if (!_flying) return;
    if (status != AnimationStatus.completed &&
        status != AnimationStatus.dismissed) {
      return;
    }
    setState(() {
      _flying = false;
      _exiting = null;
      _exitingIndex = null;
      _exitingAbove = true;
    });
  }

  @override
  void didUpdateWidget(ContentStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldLen = oldWidget.routes.length;
    final newLen = widget.routes.length;
    if (newLen == oldLen &&
        widget.baseKey == oldWidget.baseKey &&
        !_topReplaced(oldWidget, newLen)) {
      return;
    }

    // 单步进出**和同层换页**才做动画；区域切换/连点/设置分区替换直接定格。
    final pushed = newLen == oldLen + 1;
    final popped = newLen == oldLen - 1;
    final replaced = _topReplaced(oldWidget, newLen);
    final canAnimate = !_flying &&
        widget.baseKey == oldWidget.baseKey &&
        widget.transition != PlayerTransition.none &&
        (pushed || popped || replaced);
    _ctrl.stop();
    if (!canAnimate) {
      _flying = false;
      _exiting = null;
      _exitingIndex = null;
      _exitingAbove = true;
      _ctrl.value = 1;
      return;
    }
    if (popped) {
      _exiting = oldWidget.routes.last;
      _exitingIndex = oldLen - 1;
      _exitingAbove = true;
      // 先把播放头归位，再置 `_flying`：`forward(from:)` / `reverse(from:)` 会
      // 先改 value，那一瞬的状态变化会被 `_onStatus` 当成「动画结束」，把刚设好
      // 的退场层立刻清掉（同层换页因此完全不动）。
      _ctrl.value = 1;
      _flying = true;
      _ctrl.reverse();
    } else {
      // 进栈与同层换页都是「新页进场」：换页时旧页留在下面当衬底。
      _exiting = replaced ? oldWidget.routes.last : null;
      _exitingIndex = replaced ? oldLen - 1 : null;
      _exitingAbove = false;
      _ctrl.value = 0;
      _flying = true;
      _ctrl.forward();
    }
  }

  /// 长度不变，但栈顶这一层的身份变了（页面换了）。
  ///
  /// 设置分区之间算「没换」：它们用固定 Key 同层替换，动画由页内负责。
  bool _topReplaced(ContentStack oldWidget, int len) {
    if (len == 0 || len != oldWidget.routes.length) return false;
    return _layerKey(widget.routes.last, len - 1) !=
        _layerKey(oldWidget.routes.last, len - 1);
  }

  Widget _layer(BuildContext context, ContentRoute route) {
    return Material(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: widget.builder(context, route),
    );
  }

  @override
  Widget build(BuildContext context) {
    final exiting = _exiting;
    final entries = <(Key, Widget)>[(_baseKey, widget.base)];
    for (var i = 0; i < widget.routes.length; i++) {
      // 同层换页：旧页垫在新页下面，新页滑入/淡入时它还在原处。
      if (!_exitingAbove &&
          exiting != null &&
          i == widget.routes.length - 1) {
        entries.add((
          _layerKey(exiting, _exitingIndex ?? i),
          _layer(context, exiting),
        ));
      }
      entries.add((
        _layerKey(widget.routes[i], i),
        _layer(context, widget.routes[i]),
      ));
    }
    // 出栈：退场层在最上面（顶层往外走，把下层露出来）。
    if (_exitingAbove && exiting != null) {
      entries.add((
        _layerKey(exiting, _exitingIndex ?? widget.routes.length),
        _layer(context, exiting),
      ));
    }
    final top = entries.length - 1;
    final children = <Widget>[];
    for (var i = 0; i < entries.length; i++) {
      final (key, page) = entries[i];
      Widget layer = page;
      // 路由层的动画包装结构必须全程一致：入场/退场动画结束时只切
      // animation（_curved ↔ 恒等完成态），不能增删包装 widget，
      // 否则 Flutter 会销毁并重建整棵路由子树，页面 State 丢失、异步
      // 数据加载被丢弃后重来。base 层永不参与动画，保持原样。
      if (i > 0) {
        final Animation<double> anim =
            (_flying && i == top) ? _curved : kAlwaysCompleteAnimation;
        layer = AnimatedBuilder(
          animation: anim,
          child: layer,
          builder: (context, child) => pageTransition(
            widget.transition,
            child!,
            anim,
            slideOffset: _offset,
          ),
        );
      }
      final visible = _flying || i == top;
      children.add(Positioned.fill(
        key: key,
        child: Offstage(
          offstage: !visible,
          child: TickerMode(enabled: visible, child: layer),
        ),
      ));
    }
    // `ClipRect` 是必需的：`Stack` 的 `clipBehavior` 只在**布局**阶段发现溢出
    // （`_hasVisualOverflow`）时才真的裁剪，而进出栈/同层换页靠 `SlideTransition`
    // 在**绘制**阶段平移，布局尺寸并未超出——所以外层 Stack 一律不裁。没有这一层，
    // 页面往左平移就会画到侧栏上（往右也一样，只是右侧队列面板后绘制把它盖住了，
    // 看起来"只有侧栏被覆盖"）。歌曲信息页内换页签的横滑同样靠它兜底。
    return ClipRect(
      child: IgnorePointer(
        ignoring: _flying,
        child: Stack(fit: StackFit.expand, children: children),
      ),
    );
  }
}
