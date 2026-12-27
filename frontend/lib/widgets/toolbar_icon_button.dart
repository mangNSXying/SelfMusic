import 'package:flutter/material.dart';

import '../services/haptics.dart';
import '../theme/app_metrics.dart';
import 'app_icons.dart';

/// 工具条图标按钮（[ToolbarIconButton] / [ToolbarPopupMenuButton]）共用的
/// 几何规格：36×36 正圆、图标 20、命中区紧贴按钮。
///
/// min/max/fixed 三者必须同时锁死：只给 `fixedSize` 会被 M3 默认
/// `minimumSize(40)` 顶成 40×40；旧式 `constraints` + `VisualDensity.compact`
/// 则会把 Material/InkWell 压到 28×28。两种偏差都会让悬停圆斑和相邻按钮
/// 对不齐。
final ButtonStyle _toolbarIconButtonStyle = IconButton.styleFrom(
  fixedSize: const Size.square(kToolbarButtonSize),
  minimumSize: const Size.square(kToolbarButtonSize),
  maximumSize: const Size.square(kToolbarButtonSize),
  iconSize: kToolbarIconSize,
  padding: EdgeInsets.zero,
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  shape: const StadiumBorder(),
);

/// 内容页工具条统一图标按钮：固定 [kToolbarButtonSize] 见方、图标
/// [kToolbarIconSize]，tooltip 必填。
///
/// 用于计数栏右侧的排序/分类/视图、队列页动作、弹层关闭等。AppBar 的
/// 页面级动作仍用原生 [IconButton]（48 命中区），两者不要混用。
class ToolbarIconButton extends StatelessWidget {
  final IconData? icon;
  final AppIconData? appIcon;
  final String tooltip;
  final VoidCallback? onPressed;

  /// 激活态/破坏性操作用色；为空时跟随主题默认（onSurfaceVariant）。
  final Color? color;

  const ToolbarIconButton({
    super.key,
    this.icon,
    this.appIcon,
    required this.tooltip,
    required this.onPressed,
    this.color,
  }) : assert(icon != null || appIcon != null);

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: appIcon != null
          ? AppIcon(icon: appIcon!, size: kToolbarIconSize)
          : Icon(icon, size: kToolbarIconSize),
      tooltip: tooltip,
      onPressed: onPressed == null
          ? null
          : () {
              Haptics.fire(HapticStrength.light);
              onPressed!();
            },
      color: color,
      style: _toolbarIconButtonStyle,
    );
  }
}

/// 工具条里的弹出菜单按钮：视觉规格与 [ToolbarIconButton] 一致。
class ToolbarPopupMenuButton<T> extends StatelessWidget {
  final IconData? icon;
  final AppIconData? appIcon;
  final String tooltip;
  final List<PopupMenuEntry<T>> Function(BuildContext) itemBuilder;
  final ValueChanged<T>? onSelected;
  final Color? color;

  const ToolbarPopupMenuButton({
    super.key,
    this.icon,
    this.appIcon,
    required this.tooltip,
    required this.itemBuilder,
    this.onSelected,
    this.color,
    this.menuColor,
    this.menuShape,
    this.menuPosition,
  }) : assert(icon != null || appIcon != null);

  /// 菜单底色/圆角；为空时用 [PopupMenuButton] 的主题默认值。
  final Color? menuColor;
  final ShapeBorder? menuShape;

  /// 菜单相对按钮的弹出方向；为空时用 [PopupMenuButton] 的默认（覆盖按钮）。
  final PopupMenuPosition? menuPosition;

  @override
  Widget build(BuildContext context) {
    // PopupMenuButton 未显式给 iconColor 时会回退到外层 IconTheme.color
    //（默认 black87），图标与悬停圆斑都会比 ToolbarIconButton 的 M3 默认
    // onSurfaceVariant 更深。显式给同一个前景色，让两边的圆斑着色一致。
    final effectiveColor =
        color ?? Theme.of(context).colorScheme.onSurfaceVariant;
    return PopupMenuButton<T>(
      icon: appIcon != null
          ? AppIcon(
              icon: appIcon!,
              size: kToolbarIconSize,
              color: effectiveColor,
            )
          : Icon(icon, size: kToolbarIconSize, color: effectiveColor),
      iconColor: effectiveColor,
      tooltip: tooltip,
      iconSize: kToolbarIconSize,
      padding: EdgeInsets.zero,
      style: _toolbarIconButtonStyle,
      onOpened: () => Haptics.fire(HapticStrength.light),
      onSelected: onSelected == null
          ? null
          : (v) {
              Haptics.fire(HapticStrength.light);
              onSelected!(v);
            },
      itemBuilder: itemBuilder,
      color: menuColor,
      shape: menuShape,
      position: menuPosition,
    );
  }
}
