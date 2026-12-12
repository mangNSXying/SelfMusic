import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 多列块的对齐口径。
enum ColumnGridAlign {
  /// 列宽被上限封顶后整块居中（设置页：整页只有这一块内容，居中收边更好看）。
  center,

  /// 靠左，与页面其它内容共用左基线（详情页：同一页里有多组，左缘必须一致）。
  start,
}

/// 「行」的多列容器：列数由可用宽度算出，不写死。
///
/// 两处在用，口径不同：
/// - 设置页组内（`SettingsColumns`，列宽 500–660）：列数收被子项数、封顶后整组
///   居中、孤列跨满整行；
/// - 歌手详情页的组合/角色/成员（240–360）：列数**只看可用宽度**（同页多组共用
///   同一套列线）、靠左、孤列保持列宽（单项被拉成整行就退回「裸行」观感了）。
///
/// **列间距由子项自己承担**：设置行自带左右 16 内边距（相邻两列天然 32），
/// 详情卡片自带右/下 12 外边距，所以容器自己不加间距，第一列仍落在内容左缘。
class ColumnGrid extends StatelessWidget {
  const ColumnGrid({
    super.key,
    required this.children,
    required this.minColumnWidth,
    required this.maxColumnWidth,
    this.align = ColumnGridAlign.center,
    this.capColumnsToCount = true,
    this.stretchOrphan = true,
  });

  final List<Widget> children;
  final double minColumnWidth;
  final double maxColumnWidth;
  final ColumnGridAlign align;

  /// 列数是否收被子项数：`false` 时列线只由宽度决定，同页多组因此对齐。
  final bool capColumnsToCount;

  /// 最后一行只剩 1 项时是否跨满整行；`false` 时保持列宽靠左。
  final bool stretchOrphan;

  /// 给定可用宽度与子项数量，算出列数。
  static int columnCountFor(
    double available,
    int count, {
    required double minColumnWidth,
    required double maxColumnWidth,
  }) {
    if (count <= 1 || available <= 0) return 1;
    return math.min(
        _columnsFor(available, minColumnWidth, maxColumnWidth), count);
  }

  /// 给定可用宽度与子项数量，算出列宽。
  static double columnWidthFor(
    double available,
    int count, {
    required double minColumnWidth,
    required double maxColumnWidth,
  }) {
    final cols = columnCountFor(available, count,
        minColumnWidth: minColumnWidth, maxColumnWidth: maxColumnWidth);
    if (cols <= 1) return available;
    return math.min(maxColumnWidth, available / cols);
  }

  /// 只按宽度算列数：先取「每列不超过上限」所需的最少列数，窄于下限就减一列。
  static int _columnsFor(
      double available, double minColumnWidth, double maxColumnWidth) {
    if (available <= 0) return 1;
    var cols = math.max(1, (available / maxColumnWidth).ceil());
    while (cols > 1 && available / cols < minColumnWidth) {
      cols--;
    }
    return cols;
  }

  int _columns(double available) {
    final byWidth = _columnsFor(available, minColumnWidth, maxColumnWidth);
    return capColumnsToCount
        ? math.min(byWidth, math.max(1, children.length))
        : byWidth;
  }

  @override
  Widget build(BuildContext context) {
    if (children.isEmpty) return const SizedBox.shrink();
    if (children.length == 1 && capColumnsToCount) return children.single;
    return LayoutBuilder(
      builder: (context, constraints) {
        final available = constraints.maxWidth;
        final cols = _columns(available);
        if (cols <= 1) {
          // 一行一列：别再套一层定宽盒子，直接纵向排满。
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: children,
          );
        }
        final colWidth = math.min(maxColumnWidth, available / cols);
        // 整块宽度 = 列数 × 列宽；列宽被封顶时它会窄于可用宽度，按口径收边。
        final blockWidth = colWidth * cols;
        final rows = <Widget>[];
        for (var start = 0; start < children.length; start += cols) {
          final cells =
              children.sublist(start, math.min(start + cols, children.length));
          rows.add(_row(cells, colWidth, blockWidth));
        }
        final column = SizedBox(
          width: blockWidth,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: rows,
          ),
        );
        if (align == ColumnGridAlign.start) {
          return Align(alignment: Alignment.topLeft, child: column);
        }
        return Align(alignment: Alignment.topCenter, child: column);
      },
    );
  }

  /// 一行：不足列数时按口径处理（孤列跨满或保持列宽）。
  Widget _row(List<Widget> cells, double colWidth, double blockWidth) {
    if (cells.length == 1) {
      final width = stretchOrphan ? blockWidth : colWidth;
      return SizedBox(width: width, child: cells.single);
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
