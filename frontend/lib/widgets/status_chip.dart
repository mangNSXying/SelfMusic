import 'package:flutter/material.dart';

import '../theme/app_spacing.dart';

/// 状态芯片：浅色底 + 胶囊圆角 + 小号加粗文案。
///
/// 全站唯一实现——原先 `SourceFallbackPanel._MiniChip` 与
/// `ConnectionTestRow._statusChip` 是逐像素相同的两份拷贝（8/3 内边距、
/// 同色 10% 透明底、radius 20、labelSmall w600），改一处就会漂移。
///
/// 三处差异由参数表达，且**都不改变既有布局**：
/// - [icon] 为空时**不套 Row**，直接 `Container > Text`——原 `_MiniChip`
///   就是这个结构，引入 RenderFlex 会改变文字基线。
/// - [maxWidth] 为空时**不施加任何约束**。
/// - 单行省略**只在有图标时**生效：原 `_MiniChip` 的长文案会换行，
///   无条件加 `maxLines: 1` 会把它截断。
class StatusChip extends StatelessWidget {
  const StatusChip({
    super.key,
    required this.text,
    required this.foreground,
    this.background,
    this.icon,
    this.maxWidth,
  });

  final String text;

  /// 文字与图标的颜色。
  final Color foreground;

  /// 底色；为空时按 [foreground] 10% 透明度生成。
  ///
  /// 「测试中」态传 `surfaceContainerHighest`（不带 alpha），不能走默认值。
  final Color? background;

  final IconData? icon;

  /// 宽度上限；仅非空时施加约束并单行省略。
  final double? maxWidth;

  @override
  Widget build(BuildContext context) {
    final bg = background ?? foreground.withValues(alpha: 0.10);
    final style = Theme.of(context).textTheme.labelSmall?.copyWith(
          color: foreground,
          fontWeight: FontWeight.w600,
        );

    final child = icon == null
        ? Text(text, style: style)
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 12, color: foreground),
              const SizedBox(width: kSpace4),
              Flexible(
                child: Text(
                  text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: style,
                ),
              ),
            ],
          );

    return Container(
      constraints:
          maxWidth == null ? null : BoxConstraints(maxWidth: maxWidth!),
      padding: kChipInset,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(kRadiusPill),
      ),
      child: child,
    );
  }
}
