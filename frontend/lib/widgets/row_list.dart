import 'package:flutter/material.dart';

import '../layout/screen_metrics.dart'
    show contentBottomInsetOf, isWideWindow;
import '../theme/app_metrics.dart';
import '../theme/app_spacing.dart';
import '../theme/app_surfaces.dart';

/// 内容列表行高（72 高度 ListTile + 1px 分隔线）。
///
/// 全 App 内容列表（歌曲/喜欢/专辑/歌手/源浏览/歌单/播放源/队列）统一走
/// [RowList] 与这两个常量，避免行高/分隔线缩进在各页各写一份。
const double kRowHeight = 72;

/// 列表顶栏总高度：计数头（`CountHeader`）与多选栏（`SelectionBar`）共用，
/// 保证进出多选模式时内容区不跳动。
///
/// 48 = 上下各 6 内边距 + 36 工具条按钮/文字行，给排序/分类/视图图标留出
/// 统一命中区（旧值 44 会把 36 图标压成 32）。
const double kListHeaderHeight = 48;

/// 计数栏/多选栏当前高度：随窗口缩放，与工具条按钮同步。
double listHeaderHeightOf(BuildContext context) =>
    kListHeaderHeight * appUiScaleOf(context);

/// 行间分隔线高度（计入 [kRowExtent]）。
const double kRowSeparatorHeight = 1;

/// itemExtent：固定行高 + 分隔线，供 Sliver 虚拟化与深位置定位使用。
const double kRowExtent = kRowHeight + kRowSeparatorHeight;

/// 分隔线缩进（与行内 leading 对齐：44 封面 + 左右内边距）。
const double kRowDividerIndent = 72;

/// 行分隔线：弱一档的 `dividerSubtle`，只在扫视时起横向定位作用。
///
/// 三个列表外壳共用这一处，避免同一条线在三处各写一个色阶。
///
/// [endIndent] 不给时默认与 [indent] 相同——行线前后两段都留白，读起来是
/// "两行之间的一段"而不是"从某处一直划到屏幕边缘"。此前只有 `indent`，
/// 右端顶到列表边缘，视觉上像没画完。
Widget rowSeparator(BuildContext context,
        {double? indent, double? endIndent}) =>
    Divider(
      height: kRowSeparatorHeight,
      thickness: kRowSeparatorHeight,
      indent: indent,
      endIndent: endIndent ?? indent,
      color: surfacesOf(context).dividerSubtle,
    );

/// 内容的统一左缘（列表行封面、卡片封面、计数头图标共用同一个基准）。
///
/// 行贴到滚动区边缘时，行内的 hover/选中高亮四角会被裁掉，也读不出
/// "这是一块"的边界——所以宽屏要把行从边缘推进来一层。
///
/// **宽屏 32 / 窄屏 16**：宽屏多出来的 16 就是列表行的内缩层。窄屏不留这层
/// （否则行内容离边缘太远、可用宽也被白白吃掉），只保留 `ListTile` 自身的 16。
///
/// 列表与卡片必须用同一个值：此前列表是「内缩 16 + ListTile 16」= 32，
/// 而卡片网格只有自己的 `sidePadding` 16，切换视图时内容会横向跳 16px。
double contentInsetLeft(BuildContext context) =>
    isWideWindow(MediaQuery.sizeOf(context))
        ? kSpace16 + kSpace16
        : kSpace16;

/// 内容相对边缘的额外内缩（= [contentInsetLeft] 减去自身 16 的内边距）。
///
/// 宽屏 16、窄屏 0；`RowList` 的分隔线缩进同步按它扣减。
///
/// 两种页面共用同一档：
/// - **列表行**：`RowList` 把它加到滚动区两侧，行内的 hover/选中高亮因此不贴
///   滚动区边缘；
/// - **整页内容**（设置页、歌曲信息、关于软件、设置子页）：页面自身只有 16
///   内边距时，最左侧的文字正好压在侧栏/右队列那条 16 宽的接缝阴影里，观感
///   像「页面被阴影压住」；让出这一档后内容左缘落在 32，与列表行同一基线。
double rowListInsetOf(BuildContext context) =>
    contentInsetLeft(context) - kSpace16;

/// [rowListInsetOf] 的 `EdgeInsets` 形式（供 `padding:` 直接用）。
EdgeInsets rowListPaddingOf(BuildContext context) =>
    EdgeInsets.symmetric(horizontal: rowListInsetOf(context));

/// 列表行的排版密度：固定行高必须按 `ListTile` 的**标准**口径排。
///
/// `ListTile` 的内部排版吃 `visualDensity`，而主题不设值时取平台默认——桌面端
/// 是 `VisualDensity.compact`（垂直 -2，`baseSizeAdjustment.dy` 为 -4）。它会
/// 把两行行的基线按 68 布局、副标题再单独上移 4px。我们的行高却是固定的
/// [kRowHeight] = 72，于是内容整体被顶到偏上（实测图标 -4px、文本块 -1.5px），
/// 选中/当前行的圆角底色看上去上下不居中（见 `screenshot`/图标中心）。
///
/// 行高既然是 72，就按 72 排：压成 [VisualDensity.standard]，并用
/// `minTileHeight` 把目标高度也钉在行高上——否则单行行（只有 title）会按标准
/// 的 56 排，在 72 的行里反而偏上 8px。
///
/// 只作用于这三个列表外壳：侧栏/弹窗里的紧凑行仍走平台默认密度。
Widget _rowLayout({required double? minHeight, required Widget child}) =>
    ListTileTheme.merge(
      visualDensity: VisualDensity.standard,
      minTileHeight: minHeight,
      child: child,
    );

/// 固定行高列表外壳：统一 `itemExtent`、末行不带分隔线、可选下拉刷新。
///
/// [itemBuilder] 只负责行本体，分隔线与行高由外壳统一提供。
///
/// **为什么必须固定 itemExtent**：没有它时 Sliver 为定位深处目标需从第 0 行
/// 逐行排到目标行——千首歌单一帧构建 700+ 行与封面，进入必卡（实测 712 项 vs
/// 16 项，见 `playlists_view` 歌单详情注释与 `playlists_view_test` 回归用例）。
class RowList extends StatelessWidget {
  final int count;

  /// 行本体（不含分隔线）。
  final Widget Function(BuildContext context, int index) itemBuilder;

  final ScrollController? controller;

  /// 非空时自动包一层下拉刷新。
  final RefreshCallback? onRefresh;

  /// 行高，默认 [kRowHeight]；分隔线缩进默认 [kRowDividerIndent]。
  final double rowHeight;
  final double dividerIndent;

  /// 行内容的左右内缩；null = 按宽窄屏自动取 [rowListPaddingOf]。
  ///
  /// 分隔线缩进会扣掉同样的量，保证线与行内容仍然对齐。
  final EdgeInsetsGeometry? inset;

  const RowList({
    super.key,
    required this.count,
    required this.itemBuilder,
    this.controller,
    this.onRefresh,
    this.rowHeight = kRowHeight,
    this.dividerIndent = kRowDividerIndent,
    this.inset,
  });

  @override
  Widget build(BuildContext context) {
    final last = count - 1;
    final inset = this.inset ?? rowListPaddingOf(context);
    final pad = inset.horizontal / 2;
    final bottomInset = contentBottomInsetOf(context);
    final list = ListView.builder(
      controller: controller,
      // 迷你条浮在底部：滚动内容要在末尾让出一档，最后一项才能滚到条上方。
      padding: bottomInset > 0 ? EdgeInsets.only(bottom: bottomInset) : null,
      itemExtent: rowHeight + kRowSeparatorHeight,
      itemCount: count,
      itemBuilder: (c, i) => Column(
        children: [
          SizedBox(
            height: rowHeight,
            child: Padding(padding: inset, child: itemBuilder(c, i)),
          ),
          if (i != last) rowSeparator(c, indent: dividerIndent - pad),
        ],
      ),
    );
    final themed = _rowLayout(minHeight: rowHeight, child: list);
    if (onRefresh == null) return themed;
    return RefreshIndicator(onRefresh: onRefresh!, child: themed);
  }
}

/// 可变行高列表外壳：行高由 [rowHeightOf] 决定，分隔线可选。
///
/// 仅用于「同一列表里混排不同高度」的场景（源页递归树的块表头 32 + 歌曲 72）。
/// 仍走 `ListView.builder` 懒构建；滚动定位由调用方按同一套行高自行累加，
/// 不依赖固定 `itemExtent`。
class VariableRowList extends StatelessWidget {
  final int count;
  final Widget Function(BuildContext context, int index) itemBuilder;

  /// 行本体高度（不含分隔线）。
  final double Function(int index) rowHeightOf;

  /// 该行后是否画分隔线；默认末行不画。
  final bool Function(int index)? showDividerOf;

  /// 分隔线缩进；默认 [kRowDividerIndent]。
  final double Function(int index)? dividerIndentOf;

  final ScrollController? controller;
  final RefreshCallback? onRefresh;

  /// 行内容的左右内缩；null = 按宽窄屏自动取 [rowListPaddingOf]。
  ///
  /// 分隔线缩进同步扣减。
  final EdgeInsetsGeometry? inset;

  const VariableRowList({
    super.key,
    required this.count,
    required this.itemBuilder,
    required this.rowHeightOf,
    this.showDividerOf,
    this.dividerIndentOf,
    this.controller,
    this.onRefresh,
    this.inset,
  });

  @override
  Widget build(BuildContext context) {
    final last = count - 1;
    final inset = this.inset ?? rowListPaddingOf(context);
    final pad = inset.horizontal / 2;
    bool divider(int i) => showDividerOf?.call(i) ?? i != last;
    final bottomInset = contentBottomInsetOf(context);
    final list = ListView.builder(
      controller: controller,
      // 迷你条浮在底部：滚动内容要在末尾让出一档，最后一项才能滚到条上方。
      padding: bottomInset > 0 ? EdgeInsets.only(bottom: bottomInset) : null,
      itemCount: count,
      itemExtentBuilder: (i, _) =>
          rowHeightOf(i) + (divider(i) ? kRowSeparatorHeight : 0),
      itemBuilder: (c, i) => Column(
        children: [
          SizedBox(
            height: rowHeightOf(i),
            child: Padding(padding: inset, child: itemBuilder(c, i)),
          ),
          if (divider(i))
            rowSeparator(c,
                indent: (dividerIndentOf?.call(i) ?? kRowDividerIndent) - pad),
        ],
      ),
    );
    final themed = _rowLayout(minHeight: null, child: list);
    if (onRefresh == null) return themed;
    return RefreshIndicator(onRefresh: onRefresh!, child: themed);
  }
}

/// [RowList] 的 Sliver 版：作为 `CustomScrollView.slivers` 的成员使用，
/// 行高/分隔线口径与 [RowList] 完全一致。
///
/// 用于「头部与列表必须共用同一条滚动轴」的场景（如歌手弹层：标题/专辑/详情
/// 在上，歌曲列表在下）。这样整块内容只挂一个 Scrollable，并把它交给
/// `DraggableScrollableSheet` 的 controller：在任意位置按下都能拖拽弹层，且
/// 头部展开（如「详情」）只是内容变长，不会再挤压列表高度（此前列表被挤出
/// 可视区后弹层就再无拖拽入口）。
class SliverRowList extends StatelessWidget {
  final int count;

  /// 行本体（不含分隔线）。
  final Widget Function(BuildContext context, int index) itemBuilder;

  /// 行高，默认 [kRowHeight]；分隔线缩进默认 [kRowDividerIndent]。
  final double rowHeight;
  final double dividerIndent;

  /// 行内容的左右内缩；null = 按宽窄屏自动取 [rowListPaddingOf]。
  ///
  /// 分隔线缩进同步扣减。
  final EdgeInsetsGeometry? inset;

  const SliverRowList({
    super.key,
    required this.count,
    required this.itemBuilder,
    this.rowHeight = kRowHeight,
    this.dividerIndent = kRowDividerIndent,
    this.inset,
  });

  @override
  Widget build(BuildContext context) {
    final last = count - 1;
    final inset = this.inset ?? rowListPaddingOf(context);
    final pad = inset.horizontal / 2;
    return _rowLayout(
      minHeight: rowHeight,
      child: SliverFixedExtentList(
        itemExtent: rowHeight + kRowSeparatorHeight,
        delegate: SliverChildBuilderDelegate(
          (c, i) => Column(
            children: [
              SizedBox(
                height: rowHeight,
                child: Padding(padding: inset, child: itemBuilder(c, i)),
              ),
              if (i != last) rowSeparator(c, indent: dividerIndent - pad),
            ],
          ),
          childCount: count,
        ),
      ),
    );
  }
}
