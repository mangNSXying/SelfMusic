import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../services/haptics.dart';
import '../utils/motion.dart';
import 'count_header.dart';
import 'row_list.dart';
import '../theme/app_spacing.dart';

/// 统一拖拽式窗口的尺寸配置（`DraggableScrollableSheet` 同名参数透传）。
class AppSheetConfig {
  final double initialChildSize;
  final double minChildSize;
  final double maxChildSize;
  final bool snap;
  final List<double>? snapSizes;

  /// 宽屏限宽（为空则铺满可用宽度）；路由版与悬浮层版共用。
  final double? maxWidth;

  const AppSheetConfig({
    this.initialChildSize = 0.7,
    this.minChildSize = 0.25,
    this.maxChildSize = 1.0,
    this.snap = false,
    this.snapSizes,
    this.maxWidth,
  });
}

/// 滑动启动时「手指行程 → 悬浮层展示进度」的换算因子：上移 `0.7` 屏高度
/// 即拉满（与窗口静息高度 [AppSheetConfig.initialChildSize] 对齐）。
const double kAppSheetSwipeTravelFactor = 0.7;

/// 统一拖拽式窗口（点击启动）：底部模态路由 + `DraggableScrollableSheet`。
///
/// 适用于不需要「触发手指跟手」的入口（歌手/专辑歌曲弹层）。需要迷你条上滑
/// 跟手的队列窗口走 [AppSheetLauncher] 的悬浮层——路由 `push` 会触发
/// `NavigatorState._cancelActivePointers()`，把触发跟手的那根手指一并取消，
/// 跟手无法继续（见 [AppSheetLauncher] 注释）。
///
/// 窗口语义（与队列悬浮层一致）：头部与列表共用同一个 scroll controller——
/// 列表处按下滚动列表（列表滚到顶部后继续下拖才收起窗口）；头部
/// （[AppSheetTitleBar]）整块可抓，按下即直接改窗口高度（不先滚列表）。
/// 顶部安全区由路由 `useSafeArea` 消费，内容**不要**再套
/// `SafeArea(top: true)`（否则多出一整块状态栏空白）。关闭通道经
/// [AppSheetScope] 注入（标题栏关闭按钮见 [AppSheetTitleBar]）。
Future<T?> showAppDraggableSheet<T>(
  BuildContext context, {
  required Widget Function(BuildContext context, ScrollController scrollCtrl)
      builder,
  AppSheetConfig config = const AppSheetConfig(),
  double? maxWidth,
}) {
  final effectiveMaxWidth = maxWidth ?? config.maxWidth;
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    constraints: effectiveMaxWidth == null
        ? null
        : BoxConstraints(maxWidth: effectiveMaxWidth),
    // 与悬浮层（[AppSheetLauncher]）同一动效口径：框架默认 250/200ms +
    // legacyDecelerate 会让路由版弹层比队列窗口更快更「钝」，三者手感不一致。
    sheetAnimationStyle: const AnimationStyle(
      duration: kPageMotion,
      reverseDuration: kPageMotion,
      curve: kPageMotionCurve,
      reverseCurve: kPageMotionCurve,
    ),
    builder: (c) => _AppSheetRouteBody(builder: builder, config: config),
  );
}

/// 路由版窗口主体：持有窗口尺寸控制器（标题栏拖拽调高，见 [AppSheetTitleBar]）。
/// 控制器生命周期 = 路由子树（含退出动画）：随主体 dispose 释放，晚于
/// `DraggableScrollableSheet` 卸载时的 detach（子树先卸载）。
class _AppSheetRouteBody extends StatefulWidget {
  const _AppSheetRouteBody({required this.builder, required this.config});

  final Widget Function(BuildContext context, ScrollController scrollCtrl)
      builder;
  final AppSheetConfig config;

  @override
  State<_AppSheetRouteBody> createState() => _AppSheetRouteBodyState();
}

class _AppSheetRouteBodyState extends State<_AppSheetRouteBody> {
  final DraggableScrollableController _sheet = DraggableScrollableController();

  /// 本弹层的 Modal 路由（关闭前据此确认仍在栈顶，见 [_close]）。
  ModalRoute<dynamic>? _route;

  /// 已触发关闭：下限通知、标题栏下甩、关闭按钮可能在同一段手势里先后到达。
  /// 关闭只放行一次——多余的那次 `Navigator.pop` 会落到下面的页面；首页被
  /// 弹掉后只剩空 Navigator（整屏变黑，历史反馈）。
  bool _dismissing = false;

  @override
  void dispose() {
    _sheet.dispose();
    super.dispose();
  }

  /// 下限关闭：拖到 `minChildSize` 即收起（与悬浮层 [_SheetOverlay] 同一口径）。
  /// 框架的 `shouldCloseOnMinExtent` 已关掉，关闭通道只保留本组件这一条。
  bool _onSheetExtent(DraggableScrollableNotification n) {
    if (!_dismissing && n.extent <= n.minExtent + 1e-3) _close();
    return false;
  }

  /// 关闭本弹层路由（幂等）：只在本路由仍是栈顶时 pop。已经进入下限/下甩
  /// 关闭的退场动画时静默忽略，避免重复 pop 弹掉底层页面。
  void _close() {
    if (_dismissing || !mounted) return;
    final route = _route;
    if (route == null || !route.isCurrent) return;
    setState(() => _dismissing = true);
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final config = widget.config;
    _route = ModalRoute.of(context);
    return NotificationListener<DraggableScrollableNotification>(
      onNotification: _onSheetExtent,
      child: DraggableScrollableSheet(
        controller: _sheet,
        expand: false,
        initialChildSize: config.initialChildSize,
        minChildSize: config.minChildSize,
        maxChildSize: config.maxChildSize,
        snap: config.snap,
        snapSizes: config.snapSizes,
        // 下限关闭由本组件统一发起（[_onSheetExtent]），不让框架再 pop 一次。
        shouldCloseOnMinExtent: false,
        // 路由版关闭通道：pop 本弹层路由（悬浮层版由 [AppSheetLauncher] 注入）。
        builder: (c, scrollCtrl) => AppSheetScope(
          close: _close,
          controller: _sheet,
          minSize: config.minChildSize,
          dismissing: _dismissing,
          child: widget.builder(c, scrollCtrl),
        ),
      ),
    );
  }
}

/// 供统一窗口内容调用「关闭窗口」（[closeOf]）与「标题栏拖拽调高」
/// （[controllerOf]）的祖先（路由/悬浮层通用）。
///
/// 路由版（[showAppDraggableSheet]）注入的关闭走 `Navigator.pop`；悬浮层
/// （[AppSheetLauncher]）注入其收起回调——悬浮层没有路由可 pop，误 pop 会
/// 关掉底层页面。统一标题栏的关闭按钮经 [AppSheetScope.closeOf] 工作。
class AppSheetScope extends InheritedWidget {
  const AppSheetScope({
    super.key,
    required this.close,
    this.controller,
    this.minSize,
    this.dismissing = false,
    required super.child,
  });

  final VoidCallback close;

  /// 窗口尺寸控制器（`DraggableScrollableSheet` 挂的那个）；未挂时为 null，
  /// 标题栏退化为普通内容（拖动交回窗口自身的滚动语义）。
  final DraggableScrollableController? controller;

  /// 窗口最小尺寸（`AppSheetConfig.minChildSize`）：标题栏下甩的弹道落点
  /// 据此判断是否已越过下限、直接收起。
  final double? minSize;

  /// 下限关闭已触发：标题栏拖拽通道随之失效，避免关闭动画与还按在把手上的
  /// 手指互相打架。
  final bool dismissing;

  /// 关闭当前统一窗口（无匹配 scope 时静默忽略）。
  static void closeOf(BuildContext context) {
    context.getInheritedWidgetOfExactType<AppSheetScope>()?.close();
  }

  /// 取窗口尺寸控制器（无匹配 scope / 未挂时返回 null）。
  static DraggableScrollableController? controllerOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AppSheetScope>()?.controller;

  /// 取窗口最小尺寸（无匹配 scope 时返回 null）。
  static double? minSizeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AppSheetScope>()?.minSize;

  /// 是否已进入下限关闭（无匹配 scope 时为 false）。
  static bool dismissingOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AppSheetScope>()?.dismissing ??
      false;

  @override
  bool updateShouldNotify(AppSheetScope oldWidget) =>
      close != oldWidget.close ||
      controller != oldWidget.controller ||
      minSize != oldWidget.minSize ||
      dismissing != oldWidget.dismissing;
}

/// 统一窗口的置顶标题栏（`SliverPersistentHeader` 固定）。
///
/// 仍位于窗口同一个 scrollable 内（经 [showAppDraggableSheet] / 悬浮层下发的
/// scroll controller），因此「滚动时标题常驻顶部」与「任一处按下可拖拽窗口」
/// 兼得。`height` 为固定高度：`SliverPersistentHeader` 无内在高度，需由调用方
/// 按内容给出（内容超出会溢出）。
class AppSheetHeader extends StatelessWidget {
  const AppSheetHeader({
    super.key,
    required this.height,
    required this.child,
    this.color,
  });

  final double height;
  final Widget child;

  /// 表头底色；为空时取 `colorScheme.surface`。
  ///
  /// 弹层形态下窗口本身就是 surface，用默认值即与窗口同色；宽屏整页的背景
  /// 是 `scaffoldBackgroundColor`（与 surface 差约 4% 强调色），必须显式传它，
  /// 否则整条表头会变成一块横贯全宽的强调色带。
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return SliverPersistentHeader(
      pinned: true,
      delegate: _AppSheetHeaderDelegate(
        height: height,
        color: color ?? Theme.of(context).colorScheme.surface,
        child: child,
      ),
    );
  }
}

class _AppSheetHeaderDelegate extends SliverPersistentHeaderDelegate {
  _AppSheetHeaderDelegate({
    required this.height,
    required this.color,
    required this.child,
  });

  final double height;
  final Color color;
  final Widget child;

  @override
  double get minExtent => height;
  @override
  double get maxExtent => height;

  @override
  Widget build(
      BuildContext context, double shrinkOffset, bool overlapsContent) {
    // 不透明底色（与窗口同色）：列表滚到标题栏下方时不会透出。
    return Material(color: color, child: child);
  }

  @override
  bool shouldRebuild(covariant _AppSheetHeaderDelegate old) =>
      old.height != height || old.color != color || old.child != child;
}

/// 统一窗口的置顶标题栏：拖拽把手 + 标题行（关闭按钮）+ 歌曲数（[CountHeader]）
/// + 分隔线。
///
/// 与 [AppSheetHeader] 搭配：高度由 [heightOf] 按主题字号现算（对字体缩放稳健），
/// 长标题单行省略号，钉死后不溢出/不抖动。专辑 / 歌手 / 队列三个弹层共用，
/// 保证头部同构；关闭按钮经 [AppSheetScope.closeOf] 收起窗口（路由/悬浮层由
/// 各自启动器注入 scope）。
///
/// 宽屏详情页复用同一标题栏：无 [AppSheetScope]（无尺寸控制器）时自动不画
/// 拖拽把手、[heightOf] 同步少去把手占位；用 [leading] 换成返回箭头并关掉
/// [showClose] 即可，其余（标题/计数/分隔线）与弹层一致。
class AppSheetTitleBar extends StatelessWidget {
  const AppSheetTitleBar({
    super.key,
    required this.title,
    this.count,
    this.unit = '首',
    this.countLabel,
    this.leading,
    this.showClose = true,
    this.trailing,
    this.scrollCtrl,
  });

  final String title;

  /// 为空时不显示计数行（协同播放等无计数语义的弹层）。
  final int? count;
  final String unit;

  /// 计数行文案覆盖（如队列窗口的「第 500 / 1000 首」）；为空时按
  /// [count]/[unit] 显示「共 N 首歌曲」。
  final String? countLabel;

  /// 计数行行尾控件（如「定位当前曲」）；为空时右侧留常规内边距。
  final Widget? trailing;

  /// 窗口内容共用的滚动控制器：双击计数行回到列表顶部。
  final ScrollController? scrollCtrl;

  /// 标题行最左侧的附加控件（宽屏详情页放返回箭头；弹层为 null）。
  final Widget? leading;

  /// 是否显示右侧关闭按钮（宽屏详情页用返回箭头，置 false）。
  final bool showClose;

  /// 标题栏总高：8+4（拖拽把手，仅弹层）+ 8 上边距 + 标题行（关闭按钮不小于
  /// 最小点按尺寸）+ 4 下边距 + 计数头（`count` 为空时不占）+ 分隔线。
  static double heightOf(BuildContext context, {bool showCount = true}) =>
      (AppSheetScope.controllerOf(context) == null ? 0 : 8 + 4) +
      8 +
      math.max(kMinInteractiveDimension, _lineHeight(context)) +
      4 +
      (showCount ? kListHeaderHeight : 0) +
      kRowSeparatorHeight;

  static double _lineHeight(BuildContext context) {
    final text = TextPainter(
      text: TextSpan(text: '汉', style: _titleStyle(context)),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    return text.height;
  }

  static TextStyle _titleStyle(BuildContext context) =>
      Theme.of(context)
          .textTheme
          .titleLarge
          ?.copyWith(fontWeight: FontWeight.bold) ??
      const TextStyle(fontWeight: FontWeight.bold);

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 尺寸控制器（经 [AppSheetScope] 下发）：头部当抓手拖动时直接改窗口高度。
    // 无控制器 = 整页形态（宽屏详情页）：不画把手，也少去把手占位。
    final controller = AppSheetScope.controllerOf(context);
    final canDrag = controller != null && !AppSheetScope.dismissingOf(context);
    final dragController = canDrag ? controller : null;
    // 用 [heightOf] 固定总高：钉住的 head 声明高度须与子树实际高度严格一致，
    // 否则 SliverPersistentHeader 会因 layoutExtent/paintExtent 不等而断言。
    final showCount = count != null;
    return SizedBox(
      height: heightOf(context, showCount: showCount),
      child: GestureDetector(
        // 头部整块可抓（把手/标题/计数行）：按住拖动直接改窗口高度。框架的
        // DraggableScrollableSheet 只在列表滚到顶部（pixels == 0）时才把拖拽
        // 用于改高度，否则一律滚列表——队列窗口打开即定位当前曲、列表常不在
        // 顶部，拖头部会「纹丝不动」（回归 queue_sheet_gesture_test）。
        behavior: HitTestBehavior.opaque,
        onVerticalDragUpdate: dragController == null
            ? null
            : (DragUpdateDetails d) => _dragSize(dragController, d.delta.dy),
        // 松手补一段吸附/惯性：队列列表常不在顶部，撑满窗口只能拖头部；
        // 没有 fling 时用户必须拖满 0.4 屏，体感比路由版「从列表一甩到顶」
        // 费劲得多。上甩直达全高；下甩按与列表相同的滚动弹道续滑，越过下限
        // 即直接收起（路由/悬浮层共用）。
        onVerticalDragEnd: dragController == null
            ? null
            : (DragEndDetails d) => _settleSize(context, dragController, d),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 拖拽把手（视觉提示；整头都是拖拽/滚动入口）。
            if (controller != null)
              Padding(
                padding: const EdgeInsets.only(top: kSpace8),
                child: Container(
                  key: const ValueKey('app_sheet_handle'),
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: cs.outlineVariant,
                    borderRadius: BorderRadius.circular(kRadius4),
                  ),
                ),
              ),
            // 标题行：单行省略 + 关闭按钮（整页形态：返回箭头，无关闭按钮）。
            //
            // 高度钉到 [heightOf] 声明的值：`SliverPersistentHeader` 的盒子被
            // `Material` 整块涂满，若这里按子项自然高度（IconButton 受
            // `visualDensity` 影响，Windows 上是 40 而不是 48）就会矮 8px，
            // 表头的底色便越过自己的分隔线、多出一条压在内容上的色带。
            Padding(
              padding: EdgeInsets.fromLTRB(
                  leading == null ? 16 : 4, kSpace8, kSpace4, kSpace4),
              child: SizedBox(
                height: math.max(kMinInteractiveDimension, _lineHeight(context)),
                child: Row(
                  children: [
                    if (leading != null) leading!,
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: _titleStyle(context),
                      ),
                    ),
                    if (showClose)
                      IconButton(
                        icon: const Icon(Icons.close),
                        tooltip: '关闭',
                        onPressed: () {
                          Haptics.fire(HapticStrength.light);
                          AppSheetScope.closeOf(context);
                        },
                      ),
                  ],
                ),
              ),
            ),
            if (showCount)
              CountHeader(
                count: count!,
                unit: unit,
                label: countLabel,
                trailing: trailing,
                scrollCtrl: scrollCtrl,
              ),
            const Divider(height: kRowSeparatorHeight),
          ],
        ),
      ),
    );
  }

  /// 头部拖动一帧：窗口高度随手指走。像素换算经控制器（自带尺寸上下限钳制；
  /// 结果再按 [0,1] 钳制以满足 [DraggableScrollableController.jumpTo] 断言）。
  static void _dragSize(DraggableScrollableController controller, double dy) {
    if (!controller.isAttached) return;
    final next = controller.pixelsToSize(controller.pixels - dy);
    controller.jumpTo(next.clamp(0.0, 1.0));
  }

  /// 头部松手定稿：
  /// - 上甩补完整行程到全高；
  /// - 下甩按与列表同一套滚动弹道续滑（`ClampingScrollSimulation`，不再用
  ///   速度换算封顶 12%）；弹道落点越过 [AppSheetScope.minSize] 就直接收起，
  ///   与列表下拉到下限即关闭一致——下甩一次即可关窗，不必再补一次拖动。
  static void _settleSize(BuildContext context,
      DraggableScrollableController controller, DragEndDetails details) {
    if (!controller.isAttached) return;
    final v = details.primaryVelocity ?? 0;
    if (v < -700) {
      if (controller.size < 0.999) {
        controller.animateTo(1.0,
            duration: kPageMotion, curve: kPageMotionCurve);
      }
      return;
    }
    if (v > 700) {
      // 手指向下为正速度，滚动轴上的速度取反；落点按框架列表下甩的同一
      // 物理计算（x(t) 在时间超过总时长后返回终点）。
      final target = controller.pixelsToSize(
        ClampingScrollSimulation(
          position: controller.sizeToPixels(controller.size),
          velocity: -v,
        ).x(1e6),
      );
      final minSize = AppSheetScope.minSizeOf(context) ?? 0.0;
      if (target <= minSize + 0.001) {
        AppSheetScope.closeOf(context);
        return;
      }
      if (target < controller.size - 0.002) {
        controller.animateTo(target,
            duration: kPageMotion, curve: kPageMotionCurve);
      }
    }
  }
}

/// 统一拖拽式窗口（跟手启动）的宿主启动器（Root 持有，全 App 单例，经 Provider 下发）。
///
/// 悬浮层基于 [OverlayPortal]、宿主为 [AppSheetHost]（挂在 [AppShell] 首页路由
/// 内），既非 modal 路由也非裸 `OverlayEntry`：
/// - 不 push 路由：`Navigator.push` 会同步取消进行中的手势指针，迷你条上滑
///   跟手第一帧即被打断（历史回归）。悬浮层由 [swipeTo] 逐帧写入展示进度
///   （0=隐藏 → 1=展开），点击启动则播放展开动画。
/// - 不用裸 `OverlayEntry`：每次导航历史变更 `OverlayState.rearrange` 会把非
///   路由悬浮层排到全部路由条目之上，窗口内三点菜单（导航器路由）反被窗口
///   盖住（历史 bug，回归测试 queue_sheet_menu_test.dart）。[OverlayPortal] 的
///   悬浮层固定画在宿主 OverlayEntry（首页路由）之上、随后 push 的路由之下，
///   菜单/对话框正常浮在窗口上，且不 push 路由，跟手不受影响。
class AppSheetLauncher {
  AppSheetLauncher({required TickerProvider vsync})
      : _progress = AnimationController(
          vsync: vsync,
          duration: kPageMotion,
        );

  final AnimationController _progress;

  /// 悬浮层显示控制（[AppSheetHost] 挂到 `OverlayPortal` 上）。
  final OverlayPortalController _portal =
      OverlayPortalController(debugLabel: 'AppSheetLauncher');

  /// 本次窗口内容与尺寸配置；显示期间 [AppSheetHost] 重建悬浮层时读取。
  Widget Function(BuildContext context, ScrollController scrollCtrl)? _builder;
  AppSheetConfig _config = const AppSheetConfig();

  /// 当前/最近一次展示窗口的标识（用于区分协同播放等可双向切换的弹层）。
  Object? _sheetId;

  VoidCallback? _onClosed;

  /// 窗口悬浮层是否已展示（含展开动画 / 跟手进行中）。
  bool get isShowing => _portal.isShowing;

  /// 指定标识的窗口是否正在展示。
  bool isShowingId(Object id) => isShowing && _sheetId == id;

  /// 开合/跟手进行中的展示进度（0=隐藏 → 1=展开）。
  ///
  /// 供交互门控区分「过渡中」与「已静止打开」：窗口静止打开时不应压住
  /// 后台数据通知（历史问题：队列窗口开着期间收藏图标延迟 2s 才刷新）。
  ValueListenable<double> get progress => _progress;

  /// 跟手进行中的展示进度（0=隐藏 → 1=展开），供宿主松手吸附判定。
  double get swipeValue => _progress.value;

  /// 挂上窗口内容并显示悬浮层（宿主未挂载时先记录意图，随宿主挂载补显）。
  void _show({
    required Widget Function(BuildContext context, ScrollController scrollCtrl)
        builder,
    required AppSheetConfig config,
    Object? sheetId,
  }) {
    _builder = builder;
    _config = config;
    _sheetId = sheetId;
    _portal.show();
  }

  /// 悬浮层内容构建（作为 [AppSheetHost] 的 `overlayChildBuilder`）。
  Widget _buildOverlay(BuildContext context) {
    final builder = _builder;
    if (builder == null) return const SizedBox.shrink();
    return _SheetOverlay(launcher: this, builder: builder, config: _config);
  }

  /// 点击启动：显示悬浮层并播放展开动画。窗口已在展示则忽略。
  Future<T?> openTap<T>({
    required Widget Function(BuildContext context, ScrollController scrollCtrl)
        builder,
    AppSheetConfig config = const AppSheetConfig(),
    Object? sheetId,
    VoidCallback? onOpen,
    VoidCallback? onClose,
  }) {
    if (isShowing) return Future.value(null);
    _onClosed = onClose;
    _progress.value = 0;
    _show(builder: builder, config: config, sheetId: sheetId);
    onOpen?.call();
    _progress.animateTo(1.0, curve: kPageMotionCurve);
    return Future.value(null);
  }

  /// 滑动启动①：显示进度 0 的悬浮层，交由宿主手指驱动。
  /// 返回 false 表示窗口已在展示，宿主应忽略本次手势。
  bool beginSwipe<T>({
    required Widget Function(BuildContext context, ScrollController scrollCtrl)
        builder,
    AppSheetConfig config = const AppSheetConfig(),
    Object? sheetId,
    VoidCallback? onOpen,
    VoidCallback? onClose,
  }) {
    if (isShowing) return false;
    _onClosed = onClose;
    _progress.value = 0;
    _show(builder: builder, config: config, sheetId: sheetId);
    onOpen?.call();
    return true;
  }

  /// 滑动启动②：逐帧写入展示进度（0=隐藏 → 1=展开）。
  void swipeTo(double shown) {
    if (!isShowing) return;
    _progress.value = shown.clamp(0.0, 1.0);
  }

  /// 滑动启动③：松手定稿。`open` 为真播完剩余行程；为假倒播收起。
  void endSwipe({required bool open}) {
    if (!isShowing) return;
    if (open) {
      _progress.animateTo(1.0, curve: kPageMotionCurve);
    } else {
      close();
    }
  }

  /// 收起并隐藏悬浮层（遮罩 / 关闭按钮 / 返回意图共用，幂等）。
  void close() {
    if (!isShowing) return;
    if (_progress.value <= 0.001) {
      _remove();
      return;
    }
    _progress.animateTo(0.0, curve: kPageMotionCurve).whenComplete(_remove);
  }

  void _remove() {
    // 宿主已卸载时控制器处于未挂载态，hide() 反而会断言（仅在展示时收起）。
    if (_portal.isShowing) _portal.hide();
    _builder = null;
    _sheetId = null;
    final cb = _onClosed;
    _onClosed = null;
    cb?.call();
  }

  void dispose() {
    if (_portal.isShowing) _portal.hide();
    _builder = null;
    _sheetId = null;
    _progress.dispose();
  }
}

/// [AppSheetLauncher] 的悬浮层宿主：挂在 [AppShell]（首页路由）内、Scaffold 之外。
///
/// `OverlayPortal` 需要 [Overlay] 祖先（根导航器自带）。宿主放在 Scaffold 之外，
/// 让悬浮层继承到未被 `MediaQuery.removePadding` 裁剪的真实安全区（窗口顶部
/// 让开状态栏，历史 bug）。悬浮层只画在宿主所在 OverlayEntry（首页路由条目）
/// 之上、随后 push 的路由（菜单/对话框）之下（详见 [AppSheetLauncher]）。
///
/// 未接入 Provider 的调用方（AppShell 裸渲染的旧测试）降级为占位空盒。
class AppSheetHost extends StatelessWidget {
  const AppSheetHost({super.key});

  @override
  Widget build(BuildContext context) {
    // 可空查找：没有 AppSheetLauncher 时返回 null（而非抛异常）。
    final launcher = context.read<AppSheetLauncher?>();
    if (launcher == null) return const SizedBox.shrink();
    return OverlayPortal(
      controller: launcher._portal,
      overlayChildBuilder: launcher._buildOverlay,
      child: const SizedBox.shrink(),
    );
  }
}

/// 悬浮层内容：遮罩 + 底部统一窗口（`DraggableScrollableSheet`），整体按
/// [_progress] 位移。顶部让开状态栏（顶部区域透明，触摸穿透到遮罩）。
/// 持有窗口尺寸控制器（标题栏拖拽调高，见 [AppSheetTitleBar]）：生命周期 =
/// 悬浮层子树，随移除卸载而释放（晚于 `DraggableScrollableSheet` 的 detach）。
class _SheetOverlay extends StatefulWidget {
  const _SheetOverlay({
    required this.launcher,
    required this.builder,
    required this.config,
  });

  final AppSheetLauncher launcher;
  final Widget Function(BuildContext, ScrollController) builder;
  final AppSheetConfig config;

  @override
  State<_SheetOverlay> createState() => _SheetOverlayState();
}

class _SheetOverlayState extends State<_SheetOverlay> {
  final DraggableScrollableController _sheet = DraggableScrollableController();

  /// 已触发下限关闭：拖到 `minChildSize` 即收起（对齐路由版
  /// `BottomSheet.extentChanged → onClosing`）。置位后忽略标题栏的后续拖拽，
  /// 避免关闭动画与还按在把手上的手指互相打架。
  bool _dismissing = false;

  @override
  void dispose() {
    _sheet.dispose();
    super.dispose();
  }

  bool _onSheetExtent(DraggableScrollableNotification n) {
    if (!_dismissing &&
        n.shouldCloseOnMinExtent &&
        n.extent <= n.minExtent + 1e-3) {
      setState(() => _dismissing = true);
      widget.launcher.close();
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final launcher = widget.launcher;
    final config = widget.config;
    final media = MediaQuery.of(context);
    final top = media.padding.top;
    final available = media.size.height - top;
    final surface = Theme.of(context).colorScheme.surface;

    // 窗口子树只构建一次：开合/跟手动画每帧只重算遮罩透明度与位移，
    // 不再重建 `_QueueSheetContent`（历史：每帧重建整个 sheet + 触发
    // `DraggableScrollableSheet.didUpdateWidget → _replaceExtent`）。
    final sheet = NotificationListener<DraggableScrollableNotification>(
      onNotification: _onSheetExtent,
      child: DraggableScrollableSheet(
        controller: _sheet,
        expand: false,
        initialChildSize: config.initialChildSize,
        minChildSize: config.minChildSize,
        maxChildSize: config.maxChildSize,
        snap: config.snap,
        snapSizes: config.snapSizes,
        builder: (c2, scrollCtrl) => Material(
          key: const ValueKey('app_sheet_surface'),
          color: surface,
          // 阴影走主题的 elevation（shadowColor 已在 dialogTheme /
          // bottomSheetTheme 对齐同一套暗部语言），这里不再单独调。
          elevation: 8,
          clipBehavior: Clip.antiAlias,
          shape: Theme.of(context).bottomSheetTheme.shape ??
              const RoundedRectangleBorder(
                borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
              ),
          child: AppSheetScope(
            close: launcher.close,
            controller: _sheet,
            minSize: config.minChildSize,
            dismissing: _dismissing,
            child: widget.builder(c2, scrollCtrl),
          ),
        ),
      ),
    );

    return AnimatedBuilder(
      animation: launcher._progress,
      child: sheet,
      builder: (c, child) {
        final p = launcher._progress.value;
        if (p <= 0.001) return const SizedBox.shrink();
        // 关闭/展开位移按窗口的**当前**高度算：窗口可能已被拖到 0.25 或 1.0，
        // 固定用 initialChildSize 会导致从全高关闭时末帧硬切断、从最小关闭时
        // 提前消失。
        final visibleSize = _sheet.isAttached
            ? _sheet.size
            : config.initialChildSize.clamp(0.0, 1.0);
        final sheetHeight = visibleSize * available;
        return Stack(
          children: [
            // 遮罩：点外部关闭。
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: launcher.close,
                child: ColoredBox(
                  color: Colors.black.withValues(alpha: 0.32 * p),
                ),
              ),
            ),
            Positioned(
              left: 0,
              right: 0,
              top: top,
              bottom: 0,
              child: IgnorePointer(
                ignoring: _dismissing,
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: config.maxWidth ?? double.infinity,
                    ),
                    child: Transform.translate(
                      offset: Offset(0, (1 - p) * sheetHeight),
                      child: child,
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
