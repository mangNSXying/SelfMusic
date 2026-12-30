import 'package:flutter/material.dart';

import '../services/haptics.dart';
import '../theme/app_metrics.dart';
import '../theme/app_spacing.dart';
import 'app_icons.dart';

/// 列表行、设置行、单选行右侧的紧凑图标按钮。
///
/// 右侧动作不是页面主操作，统一收窄到 [kRowActionButtonSize] 见方、图标
/// [kRowActionIconSize]，避免多个动作并排时挤占标题/副标题宽度。页面级
/// AppBar 动作仍用原生 [IconButton]（48 命中区），不要混用。
class RowActionIconButton extends StatelessWidget {
  final IconData? icon;
  final AppIconData? appIcon;
  final String tooltip;
  final VoidCallback? onPressed;
  final Color? color;

  /// 图标尺寸；为空时使用 [kRowActionIconSize]。
  final double? iconSize;

  /// 统一矢量图标的光学内边距（Material 图标不使用）。
  final double iconPadding;

  const RowActionIconButton({
    super.key,
    this.icon,
    this.appIcon,
    required this.tooltip,
    required this.onPressed,
    this.color,
    this.iconSize,
    this.iconPadding = 0,
  }) : assert(icon != null || appIcon != null);

  @override
  Widget build(BuildContext context) {
    final resolvedIconSize = iconSize ?? kRowActionIconSize;
    return IconButton(
      icon: appIcon != null
          ? AppIcon(
              icon: appIcon!,
              size: resolvedIconSize,
              padding: iconPadding,
            )
          : Icon(icon, size: resolvedIconSize),
      tooltip: tooltip,
      onPressed: onPressed == null
          ? null
          : () {
              Haptics.fire(HapticStrength.light);
              onPressed!();
            },
      color: color,
      padding: EdgeInsets.zero,
      splashRadius: kRowActionButtonSize / 2,
      constraints: const BoxConstraints.tightFor(
        width: kRowActionButtonSize,
        height: kRowActionButtonSize,
      ),
      style: IconButton.styleFrom(
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    );
  }
}

/// 列表行、设置行右侧的紧凑文字按钮（如「设置」「选择」「接续到这里」）。
///
/// 标准按钮高度 40 会把副标题行撑高；这里压到
/// [kRowActionTextButtonHeight]，文字沿用主题 [TextTheme.labelLarge]，
/// 跟随全局字体与字号缩放，不再写死字号。
class RowActionTextButton extends StatelessWidget {
  final String label;
  final VoidCallback? onPressed;
  final Color? color;

  const RowActionTextButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final textStyle = Theme.of(context)
        .textTheme
        .labelLarge
        ?.copyWith(fontWeight: FontWeight.w500);
    return TextButton(
      onPressed: onPressed == null
          ? null
          : () {
              Haptics.fire(HapticStrength.light);
              onPressed!();
            },
      style: TextButton.styleFrom(
        minimumSize: const Size(0, kRowActionTextButtonHeight),
        padding: const EdgeInsets.symmetric(horizontal: kSpace8),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        foregroundColor: color,
        textStyle: textStyle,
      ),
      child: Text(label),
    );
  }
}
