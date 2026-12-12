import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/app_metrics.dart';

/// 设置组内的多列容器：列数由可用宽度算出，不写死。
///
/// 只给「行」用：`SettingsTile` 的开关行与取值行都可以（列宽 ≥ 500 时
/// `SettingsValueText` 的 180 上限不会挤）。带滑块、色块、内联按钮的控件块
/// （`SettingsControlBlock`）仍保持整行宽。
///
/// **列间距为 0**：每个 `SettingsTile` 自带左右各 16 内边距，相邻两列之间天然
/// 是 32，列宽铺满时第一列标题仍落在 16 的基线上（与组标题/子组标题对齐），
/// 所以容器自己不加任何外边距。列宽被上限封顶、右侧有富余时，整组居中。
///
/// 列数口径（列数离散、列宽连续，与 `SquareCardGrid` 同一套思路）：
/// - 先取「每列不超过 [kSettingsColumnMaxWidth]」所需的最少列数；
/// - 列宽窄于 [kSettingsColumnMinWidth] 就减一列；
/// - 只剩一列时不再封顶（一行一列就等于整行宽，和改版前一致）。
///
/// **最后一行不足时的口径**（`Wrap` 做不到，所以这里自己排行列）：
/// - 只剩 1 项（奇数项 + 偶数列数的典型情况）→ 让它**跨满整行**，不留半行空；
/// - 剩 2 项及以上 → 保持列宽**靠左**排，列线与上面几行对齐，不做等分拉伸
///   （拉伸会让这一行的列宽变成 1.5 倍，与上一行错位）。
class SettingsColumns extends StatelessWidget {
  const SettingsColumns({super.key, required this.children});

  final List<Widget> children;

  /// 给定可用宽度与子项数量，算出列数。
  static int columnCountFor(double available, int count) {
    if (count <= 1 || available <= 0) return 1;
    var cols = math.max(1, (available / kSettingsColumnMaxWidth).ceil());
    while (cols > 1 && available / cols < kSettingsColumnMinWidth) {
      cols--;
    }
    return math.min(cols, count);
  }

  /// 给定可用宽度与子项数量，算出列宽。
  static double columnWidthFor(double available, int count) {
    final cols = columnCountFor(available, count);
    if (cols <= 1) return available;
    return math.min(kSettingsColumnMaxWidth, available / cols);
  }

  @override
  Widget build(BuildContext context) {
    if (children.isEmpty) return const SizedBox.shrink();
    if (children.length == 1) return children.single;
    return LayoutBuilder(
      builder: (context, constraints) {
        final available = constraints.maxWidth;
        final cols = columnCountFor(available, children.length);
        if (cols <= 1) {
          // 一行一列：别再套一层定宽盒子，直接纵向排满。
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: children,
          );
        }
        final colWidth = columnWidthFor(available, children.length);
        // 整块宽度 = 列数 × 列宽；列宽被封顶时它会窄于可用宽度，靠居中收边。
        final blockWidth = colWidth * cols;
        final rows = <Widget>[];
        for (var start = 0; start < children.length; start += cols) {
          final cells =
              children.sublist(start, math.min(start + cols, children.length));
          rows.add(_row(cells, colWidth, blockWidth));
        }
        return Align(
          alignment: Alignment.topCenter,
          child: SizedBox(
            width: blockWidth,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: rows,
            ),
          ),
        );
      },
    );
  }

  /// 一行：不足列数时按口径处理（孤列跨满、其余靠左）。
  static Widget _row(List<Widget> cells, double colWidth, double blockWidth) {
    if (cells.length == 1) {
      // 孤列：跨满整行（blockWidth = 整块宽度，也就等于这一行的满宽）。
      return SizedBox(width: blockWidth, child: cells.single);
    }
    // Row 默认 crossAxisAlignment.center：同一行里较矮的行按居中排，
    // 比顶对齐稳；宽度按列宽，短行自然贴左。
    return Row(
      children: [
        for (final cell in cells) SizedBox(width: colWidth, child: cell),
      ],
    );
  }
}
