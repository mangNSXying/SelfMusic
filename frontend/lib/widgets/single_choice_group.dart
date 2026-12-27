import 'package:flutter/material.dart';

import '../services/haptics.dart';
import '../theme/app_metrics.dart';
import '../theme/app_spacing.dart';
import 'app_icons.dart';

/// 单选组中的一个选项。
class SingleChoiceOption<T> {
  final T value;
  final String label;
  final IconData? icon;
  final AppIconData? appIcon;

  const SingleChoiceOption({
    required this.value,
    required this.label,
    this.icon,
    this.appIcon,
  });
}

/// 自适应换行的单选按钮组：选项按内容宽度排列，窄屏自动换行，
/// 不使用横向滚动，也不强制拉满整行。
///
/// 视觉上与全局按钮体系一致：12px 圆角、40px 最小高度。选中态用
/// `primaryContainer` 底 + `primary` 边框，弱于实心主操作按钮。
class SingleChoiceGroup<T> extends StatelessWidget {
  final List<SingleChoiceOption<T>> options;

  /// 当前选中值；传 null 表示「全部未选中」
  /// （EQ 手调后不匹配任何预设时用这个状态）。
  final T? value;
  final ValueChanged<T>? onChanged;

  const SingleChoiceGroup({
    super.key,
    required this.options,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    // Align 撑满可用宽度，Wrap 自身保持内容宽度；选项始终从左侧开始，
    // 不因父级 Column 的居中对齐而整组居中。
    return Align(
      alignment: Alignment.centerLeft,
      child: Wrap(
        spacing: kSpace8,
        runSpacing: kSpace8,
        children: [
          for (final option in options)
            _SingleChoiceButton<T>(
              key: ValueKey(option.value),
              option: option,
              selected: option.value == value,
              onTap: onChanged == null
                  ? null
                  : () {
                      Haptics.fire(HapticStrength.selection);
                      onChanged!(option.value);
                    },
            ),
        ],
      ),
    );
  }
}

class _SingleChoiceButton<T> extends StatelessWidget {
  final SingleChoiceOption<T> option;
  final bool selected;
  final VoidCallback? onTap;

  const _SingleChoiceButton({
    super.key,
    required this.option,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final disabled = onTap == null;
    final fg = disabled
        ? selected
            ? cs.onPrimaryContainer.withValues(alpha: 0.55)
            : cs.onSurface.withValues(alpha: 0.38)
        : selected
            ? cs.onPrimaryContainer
            : cs.onSurfaceVariant;
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(kButtonRadius),
      side: BorderSide(
        color: selected
            ? cs.primary.withValues(alpha: disabled ? 0.4 : 1)
            : disabled
                ? cs.outlineVariant.withValues(alpha: 0.5)
                : cs.outlineVariant,
      ),
    );

    return Semantics(
      selected: selected,
      inMutuallyExclusiveGroup: true,
      child: Material(
        color: selected
            ? cs.primaryContainer.withValues(alpha: disabled ? 0.42 : 1)
            : disabled
                ? cs.onSurface.withValues(alpha: 0.05)
                : cs.surfaceContainerHighest,
        shape: shape,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          customBorder: shape,
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: kButtonHeight),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                  horizontal: kSpace12, vertical: kSpace8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (option.appIcon != null) ...[
                    AppIcon(icon: option.appIcon!, size: 18, color: fg),
                    const SizedBox(width: kSpace8),
                  ] else if (option.icon != null) ...[
                    Icon(option.icon, size: 18, color: fg),
                    const SizedBox(width: kSpace8),
                  ],
                  Text(
                    option.label,
                    style: TextStyle(
                      color: fg,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
