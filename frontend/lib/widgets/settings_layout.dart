import 'package:flutter/material.dart';

import '../theme/app_spacing.dart';
import 'section_title.dart';

/// 设置分区页容器：统一纵向节奏，横向留给组头/行/控件各自处理。
class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      // 上下不对称是有意的：页面顶部紧接标题栏，底部需要与滚动区留白。
      // `settings_layout_test` 断言了这个组合。
      padding: const EdgeInsets.only(top: kSpace12, bottom: kSpace16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: children,
      ),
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
