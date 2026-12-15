/// 判屏口径（窄屏 / 横屏 / 大横屏）+ 内容页分栏几何的统一出口。
///
/// **为什么不用窗口宽直接判**：内容区可用宽度 = 窗口宽 − 侧边栏 260 − 队列面板
/// 360，而这两个槽各有 300ms 伸缩动画。用动画中的实时宽度判定，会在阈值附近
/// 让"分栏/整页"两种形态来回跳。所以由 `AppShell` 用**目标宽度**算好，经
/// [ScreenMetrics] 下发；内容页只认这里，不再各自 `MediaQuery.sizeOf` 拼口径。
///
/// 后续若要收敛成 `ScreenJudge`（窄屏/横屏/大横屏统一判断），改这一个文件即可。
library;

import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../data/local/app_settings.dart';
import '../providers/direct_source_manager.dart';
import '../providers/navigation_provider.dart';
import '../theme/app_theme.dart';

/// 两栏可用的最低内容区宽度（左栏 280 + 右栏 360）。
const double kSplitMinContentWidth = 640;

/// 宽屏侧栏槽宽（[AppShell] 的伸缩动画与 [Sidebar] 自身共用这一个值）。
///
/// 放在这里而不是 `app_shell.dart`：侧栏是它的使用方，若反过来从
/// `app_shell` 取会形成循环依赖。
const double kSidebarWidth = 260;

/// 左栏宽度下限（列表行 44 封面 + 标题 + 副标题的最小可用宽度）。
const double kSplitListMinWidth = 280;

/// 左栏宽度上限（再宽就浪费详情区；列表行不需要更宽）。
const double kSplitListMaxWidth = 360;

/// 左栏占内容区宽度的比例（在大屏上让详情区占大头）。
const double kSplitListWidthRatio = 0.34;

/// 右栏内部换详情的过渡时长：只有一栏在动，比整页 300ms（`kPageMotion`）更短。
const Duration kDetailPaneMotion = Duration(milliseconds: 180);

/// 左栏宽度：内容区的 [kSplitListWidthRatio]，钳在上下限之间。
double splitListWidth(double contentWidth) =>
    (contentWidth * kSplitListWidthRatio)
        .clamp(kSplitListMinWidth, kSplitListMaxWidth)
        .toDouble();

/// 宽屏判定唯一口径：宽 ≥900，或横屏（宽 > 高）。
///
/// AppShell、Sidebar、队列面板、歌曲信息页共用，避免各处各写一份。
bool isWideWindow(Size size) => size.width >= 900 || size.width > size.height;

/// 判屏口径。
///
/// - [isWide]：与 `AppShell.isWide` 同口径（宽 ≥900 或任意横屏）；
/// - [isLandscape]：横屏；
/// - [isLargeLandscape]：宽屏且内容区够放两栏 = "大横屏"；
/// - [listPaneWidth]：分栏时左栏宽度。
class ScreenMetrics extends InheritedWidget {
  const ScreenMetrics({
    super.key,
    required this.windowSize,
    required this.contentWidth,
    this.bottomInset = 0,
    required super.child,
  });

  /// 窗口尺寸（含状态栏/导航栏占位）。
  final Size windowSize;

  /// 内容区可用宽度（已扣掉侧边栏与队列面板的**目标**宽度）。
  ///
  /// **离散目标值**：一次开合只跳一次，是判屏/分栏/表格阈值的唯一口径。
  /// 连续几何（卡片卡宽补间等）一律用当前 `constraints`，两者不要混用——
  /// 拿它逐帧驱动卡片列数正是「开关队列时卡片疯狂变大小」的历史根因。
  final double contentWidth;

  /// 内容区底部被悬浮迷你条盖住的高度（由 `AppShell` 下发）。
  ///
  /// 内容延伸到底之后，滚动内容要在底部让出这一档，最后一项才能滚到条上方；
  /// 浮在底部的按钮（如右下角新建按钮）也要据此上移。未挂 ScreenMetrics
  /// （弹层、独立页面、单测）时为 0。
  final double bottomInset;

  bool get isWide => isWideWindow(windowSize);

  bool get isLandscape => windowSize.width > windowSize.height;

  /// 大横屏：内容区宽度够放「左列表 + 右详情」两栏。
  bool get isLargeLandscape => isWide && contentWidth >= kSplitMinContentWidth;

  /// 是否支持内容页分栏（列表 / 详情）。
  bool get supportsSplit => isLargeLandscape;

  /// 分栏时左栏宽度。
  double get listPaneWidth => splitListWidth(contentWidth);

  /// build 期取口径：**建立依赖**，窗口/侧栏/队列变化时内容页随之重建。
  static ScreenMetrics? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ScreenMetrics>();

  /// 取判屏口径（含兜底）。
  ///
  /// [depend] = true（默认）建立依赖：谁在 build 里读它，谁就在"内容区宽度
  /// 跨阈值"时重建（分栏形态即时切换）。点击回调里需要读时传 false——回调中
  /// 建立依赖没有意义，还会把一次性依赖挂到行级组件上。
  ///
  /// 未挂 [ScreenMetrics]（单测/嵌入方直接挂页面）时按窗口宽兜底
  /// （视作没有侧栏/队列），与生产路径同一套阈值。
  static ScreenMetrics of(BuildContext context, {bool depend = true}) {
    final inherited = depend
        ? context.dependOnInheritedWidgetOfExactType<ScreenMetrics>()
        : context.getInheritedWidgetOfExactType<ScreenMetrics>();
    if (inherited != null) return inherited;
    final size = MediaQuery.maybeSizeOf(context) ?? Size.zero;
    return ScreenMetrics(
      windowSize: size,
      contentWidth: size.width,
      child: const SizedBox.shrink(),
    );
  }

  @override
  bool updateShouldNotify(ScreenMetrics oldWidget) =>
      oldWidget.windowSize != windowSize ||
      oldWidget.contentWidth != contentWidth ||
      oldWidget.bottomInset != bottomInset;
}

/// 内容区底部被悬浮迷你条盖住的高度（未挂 [ScreenMetrics] 时为 0）。
double contentBottomInsetOf(BuildContext context) =>
    ScreenMetrics.maybeOf(context)?.bottomInset ?? 0;

/// 当前分组是否以「左列表 / 右详情」分栏呈现。
///
/// 三个条件同时满足：
/// 1. 大横屏（判屏口径见 [ScreenMetrics]）；
/// 2. 该分组有"列表 → 详情"语义（歌单 / 播放源 / 专辑 / 歌手）；
/// 3. 该分组的展示形式是**列表**——卡片在 280~360 的左栏只能放一列，
///    分栏毫无意义（卡片模式仍走原来的整页叠层）。
///
/// 详情入口（各页的行点击）与返回（详情页返回箭头 / 系统返回）都读它，
/// 用来决定"搜索词是否保留"：分栏时搜索框就是左栏的过滤器，不能被详情打断。
///
/// [section] 供分组页显式传入**自身所属分组**：分组页在 PageView 离屏缓存
/// 期间仍会因后台通知重建，若按全局当前分组判定，会把自己渲染成单列并丢掉
/// 右栏订阅，切回来不重建就一直停留在单列（点击也因此无反应）。
bool splitDetailActive(BuildContext context, {NavSection? section}) {
  // 点击回调也会调它：不建立依赖（依赖由 build 期读 listPaneWidth 建立）。
  if (!ScreenMetrics.of(context, depend: false).supportsSplit) return false;
  final nav = context.read<NavigationProvider>();
  final settings = context.read<DirectSourceManager>().settings;
  return switch (section ?? nav.section) {
    NavSection.playlists =>
      settings.viewModePlaylists == CollectionViewMode.list,
    NavSection.albums => settings.viewModeAlbums == CollectionViewMode.list,
    NavSection.artists => settings.viewModeArtists == CollectionViewMode.list,
    // 播放源：源列表（左）+ 源内浏览（右）。默认卡片模式仍走整页替换。
    NavSection.sources => settings.viewModeSources == CollectionViewMode.list,
    NavSection.liked || NavSection.songs => false,
  };
}
