import 'package:flutter/material.dart';

import '../theme/app_metrics.dart';
import 'column_grid.dart';

/// 设置组内的多列容器：列宽口径固定为 [kSettingsColumnMinWidth] /
/// [kSettingsColumnMaxWidth]，其余规则（列数算法、封顶居中、孤列跨满）
/// 全部见 [ColumnGrid]。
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
