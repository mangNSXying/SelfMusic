import 'package:flutter/material.dart';

import '../theme/app_spacing.dart';
import '../theme/app_surfaces.dart';

/// 浮起的面：圆角 + hairline 描边 + 统一阴影。
///
/// 全 App 的「一块面板」都走这里，而不是各自手写 `Card`/`BoxDecoration`：
/// - 描边与阴影都来自 [AppSurfaces]，换主题色/亮暗时自动跟着变；
/// - [AppPanelTone.raised] 默认带阴影，用于真正浮起的东西（卡片、提示块）；
/// - [AppPanelTone.flat] 不出阴影，用于嵌在面板里的小块（代码块、说明块），
///   避免阴影层层叠加后糊成一片。
///
/// 行级元素（列表行、表格行）**不要**用它：滚动列表里每行一个 blur 会明显
/// 掉帧，行与行的关系交给行线。
class AppPanel extends StatelessWidget {
  final Widget child;

  /// 圆角，默认 [kRadius16]（大卡/弹窗内容块）；小块传 [kRadius12]。
  final double radius;

  final AppPanelTone tone;

  /// 面板自带的填充色；默认用 [AppPanelTone] 对应的表面色。
  final Color? color;

  /// 是否画 hairline 描边。默认画——本主题的口径是「浅线 + 浅阴影并存」。
  final bool bordered;

  const AppPanel({
    super.key,
    required this.child,
    this.radius = kRadius16,
    this.tone = AppPanelTone.raised,
    this.color,
    this.bordered = true,
  });

  @override
  Widget build(BuildContext context) {
    final surfaces = surfacesOf(context);
    final fill = color ??
        (tone == AppPanelTone.raised
            ? surfaces.raised
            : Theme.of(context).colorScheme.surface);

    return DecoratedBox(
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(radius),
        border: bordered ? Border.all(color: surfaces.hairline) : null,
        boxShadow: tone == AppPanelTone.raised ? surfaces.shadowSoft : null,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: child,
      ),
    );
  }
}

enum AppPanelTone {
  /// 浮起：带阴影与描边。卡片、提示块、统计卡。
  raised,

  /// 平贴：只有描边（可选填充），不投影。嵌在浮起面里的内部分块。
  flat,
}
