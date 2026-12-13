import 'package:flutter/material.dart';

import '../theme/app_metrics.dart';
import 'column_grid.dart';

/// 设置组内的多列容器：列宽口径固定为 [kSettingsColumnMinWidth] /
/// [kSettingsColumnMaxWidth]，其余规则（列数算法、铺满整行、孤列跨满）
/// 全部见 [ColumnGrid]。
///
/// 两个容易被误读的点：
/// - 列宽不是「夹在 500–660 之间」，而是**可用宽度 / 列数**：给定列数后把余量
///   摊进每一列，整行总是铺满（早期版本封顶后居中，会在两侧留白）；
/// - 660 只用来决定列数，不限制列宽。
///
/// 只给「行」用：`SettingsTile` 的开关行与取值行都可以（列宽 ≥ 500 时
/// `SettingsValueText` 的 180 上限不会挤）。带滑块、色块、内联按钮的控件块
/// （`SettingsControlBlock`）仍保持整行宽。
class SettingsColumns extends StatelessWidget {
  const SettingsColumns({super.key, required this.children});

  final List<Widget> children;

  /// 给定可用宽度与子项数量，算出列数。
  static int columnCountFor(double available, int count) =>
      ColumnGrid.columnCountFor(
        available,
        count,
        minColumnWidth: kSettingsColumnMinWidth,
        maxColumnWidth: kSettingsColumnMaxWidth,
      );

  /// 给定可用宽度与子项数量，算出列宽。
  static double columnWidthFor(double available, int count) =>
      ColumnGrid.columnWidthFor(
        available,
        count,
        minColumnWidth: kSettingsColumnMinWidth,
        maxColumnWidth: kSettingsColumnMaxWidth,
      );

  @override
  Widget build(BuildContext context) {
    return ColumnGrid(
      minColumnWidth: kSettingsColumnMinWidth,
      maxColumnWidth: kSettingsColumnMaxWidth,
      children: children,
    );
  }
}
