import 'package:flutter/material.dart';

import '../layout/screen_metrics.dart' show contentBottomInsetOf;
import '../theme/app_spacing.dart';
import '../theme/app_theme.dart';
import 'row_list.dart' show rowListInsetOf;
import 'settings_section_header.dart';

/// 设置页容器：六个分区共用同一张滚动页，纵向节奏只在这里定。
///
/// 单个分区不再自己滚动（见 [SettingsSectionBody]）：连续滚动的设置页需要
/// 只有一个 `Scrollable`，否则跨分区的滚动同步、`ensureVisible` 定位都会各说
/// 各话。
class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key, required this.children, this.controller});

  final List<Widget> children;

  /// 由页面本体（`SettingsScreen`）持有，用于分区定位与「当前看到哪一段」。
  final ScrollController? controller;

  @override
  Widget build(BuildContext context) {
    // 左右让开侧栏/队列的接缝阴影（见 [rowListInsetOf]）：分区的底色带因此
    // 只比内容宽一档，行文字仍落在 32 的内容基线上。
    final side = rowListInsetOf(context);
    return SingleChildScrollView(
      controller: controller,
      // 上下不对称是有意的：页面顶部紧接标题栏，底部需要与滚动区留白。
      // `settings_layout_test` 断言了这个组合。
      // 底部再让出悬浮迷你条的占高，最后一项才能滚到条上方。
      padding: EdgeInsets.fromLTRB(
          side, kSpace12, side, kSpace16 + contentBottomInsetOf(context)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: children,
      ),
    );
  }
}

/// 分区内容：只提供纵向排列，滚动由 [SettingsPage] 统一负责。
class SettingsSectionBody extends StatelessWidget {
  const SettingsSectionBody({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: children,
    );
  }
}

/// 整页里的一个分区：分区页头 + 内容。
///
/// [headerKey] 挂在页头上，供 [SettingsPage] 的持有者量出「这一段现在在哪」，
/// 从而同步顶栏标题与侧栏高亮、以及响应侧栏的定位点击。
class SettingsSectionBlock extends StatelessWidget {
  const SettingsSectionBlock({
    super.key,
    required this.item,
    required this.child,
    this.headerKey,
    this.showGap = true,
  });

  final SettingsItem item;
  final Widget child;
  final Key? headerKey;

  /// 分区之间留一段空白（第一个分区不留：页顶已有 12 的内边距）。
  ///
  /// 这里**不再画分隔线**：组内分组用的是 24 高的 `SettingsGroupDivider`，
  /// 分区之间若也用同一条线，"跨段"和"换组"就同形了。分区边界交给页头的
  /// 满宽底色带（见 [SettingsSectionTitle]）来读。
  final bool showGap;

  @override
  Widget build(BuildContext context) {
    return Column(
      // 满宽：页头底色带要横向铺满，不能被 Column 按内容宽度收窄。
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showGap) const SizedBox(height: kSectionGap),
        KeyedSubtree(key: headerKey, child: SettingsSectionTitle(item)),
        child,
      ],
    );
  }
}

/// 设置子组标题：比组标题低一级，仍用主色。
class SettingsSubgroupHeader extends StatelessWidget {
  const SettingsSubgroupHeader(this.title, {super.key});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        kSpace16,
        kSpace8,
        kSpace16,
        kSpace4,
      ),
      child: Text(
        title,
        style: Theme.of(context).textTheme.labelMedium?.copyWith(
              color: Theme.of(context).colorScheme.primary,
              fontWeight: FontWeight.w600,
            ),
      ),
    );
  }
}

/// 组级说明：只用于组标题下方，不替代行内 description。
class SettingsGroupNote extends StatelessWidget {
  const SettingsGroupNote(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(kSpace16, 0, kSpace16, kSpace8),
      child: Text(
        text,
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context)
                  .colorScheme
                  .onSurface
                  .withValues(alpha: 0.6),
            ),
      ),
    );
  }
}

/// 组间分隔：固定高度，页面内不再手写不同高度的 Divider。
class SettingsGroupDivider extends StatelessWidget {
  const SettingsGroupDivider({super.key});

  @override
  Widget build(BuildContext context) => const Divider(height: kSectionGap);
}

/// 控件区：单选组、滑条、色块、均衡器等内联控件的统一左右留白。
class SettingsControlBlock extends StatelessWidget {
  const SettingsControlBlock({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.symmetric(
      horizontal: kSpace16,
      vertical: kSpace8,
    ),
  });

  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return Padding(padding: padding, child: child);
  }
}
