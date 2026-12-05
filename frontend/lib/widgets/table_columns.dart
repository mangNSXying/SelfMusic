import 'package:flutter/material.dart';

/// 一列表格的定义（歌曲表 / 播放数据 / 元数据表共用）。
///
/// [defaultWeight] 是自适应布局下的相对权重；[minWeight] 是拖拽/缩放的
/// 下限，避免把手调成 0 宽；[rightPadding] 与行内单元格保持一致，
/// 表头与行才能逐列对齐。
@immutable
class TableColumnSpec {
  final String id;
  final String label;
  final double defaultWeight;
  final double minWeight;
  final TextAlign align;
  final double rightPadding;
  final bool sortable;

  /// 该列内容的可读下限（像素）。
  ///
  /// 仅在**可用宽度放不下所有列下限之和**时生效：此时表格转为横向滚动，
  /// 各列取 [minWidth] 排布。放得下时一律按 [defaultWeight] 的 flex 比例
  /// 铺满，不做像素定宽——所以正常宽度下不会出现「列宽写死」的现象。
  final double minWidth;

  const TableColumnSpec({
    required this.id,
    required this.label,
    required this.defaultWeight,
    this.minWeight = 24,
    this.align = TextAlign.left,
    this.rightPadding = 8,
    this.sortable = false,
    this.minWidth = 64,
  });
}

/// 各列可读下限之和：表格需要的最小总宽。超过它才启用横向滚动。
double tableMinWidth(List<TableColumnSpec> columns) =>
    columns.fold<double>(0, (sum, c) => sum + c.minWidth);

/// 默认列权重。
List<double> defaultTableWeights(List<TableColumnSpec> columns) =>
    [for (final c in columns) c.defaultWeight];

/// 读取持久化权重：列数不符/非法值回退默认；低于下限的钳到下限。
List<double> sanitizeTableWeights(
    List<TableColumnSpec> columns, List<double>? stored) {
  if (stored == null || stored.length != columns.length) {
    return defaultTableWeights(columns);
  }
  final out = <double>[];
  for (var i = 0; i < columns.length; i++) {
    final w = stored[i];
    if (!w.isFinite || w <= 0) return defaultTableWeights(columns);
    out.add(w < columns[i].minWeight ? columns[i].minWeight : w);
  }
  return out;
}

/// flex 只收整数：把权重放大 10 倍换取足够分辨率（1/10 权重 ≈ 亚像素级）。
int tableColumnFlex(double weight) => (weight * 10).round().clamp(1, 1 << 20);

/// 拖拽分隔线：把像素位移换算成权重，在相邻两列之间转移。
///
/// 返回新权重列表（总权重不变）；触到任一列下限时返回原列表（本次不动）。
List<double> resizeTableWeights({
  required List<TableColumnSpec> columns,
  required List<double> weights,
  required int dividerIndex,
  required double deltaPixels,
  required double contentWidth,
}) {
  if (dividerIndex < 0 ||
      dividerIndex >= columns.length - 1 ||
      contentWidth <= 0 ||
      weights.length != columns.length) {
    return weights;
  }
  final total = weights.fold<double>(0, (a, b) => a + b);
  if (total <= 0) return weights;
  final delta = deltaPixels / contentWidth * total;
  var left = weights[dividerIndex] + delta;
  var right = weights[dividerIndex + 1] - delta;
  final minLeft = columns[dividerIndex].minWeight;
  final minRight = columns[dividerIndex + 1].minWeight;
  if (left < minLeft) {
    right -= minLeft - left;
    left = minLeft;
  }
  if (right < minRight) {
    left -= minRight - right;
    right = minRight;
  }
  if (left < minLeft || right < minRight) return weights;
  final next = List<double>.of(weights);
  next[dividerIndex] = left;
  next[dividerIndex + 1] = right;
  return next;
}

/// 列几何：行与表头必须共用同一份 `buildCells`，宽度才不会漂移。
///
/// 两种排布：
/// - 常规（[widths] 为 null）：按 [weights] 的 flex 比例铺满可用宽度；
/// - 挤压（[widths] 给定）：按固定像素排布，用于横向滚动状态。
@immutable
class TableColumnLayout {
  const TableColumnLayout(this.columns, this.weights, {this.widths})
      : assert(columns.length == weights.length);

  final List<TableColumnSpec> columns;
  final List<double> weights;

  /// 固定像素列宽（横向滚动时使用）；null = 按权重自适应。
  final List<double>? widths;

  /// 该布局的总宽（仅固定像素模式有意义）。
  double get totalWidth =>
      widths?.fold<double>(0, (a, b) => a + b) ?? 0;

  Widget buildCells(List<Widget> cells) {
    assert(cells.length == columns.length);
    final fixed = widths;
    if (fixed != null && fixed.length == cells.length) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          for (var i = 0; i < cells.length; i++)
            SizedBox(
              width: fixed[i],
              child: columns[i].rightPadding == 0
                  ? cells[i]
                  : Padding(
                      padding: EdgeInsets.only(right: columns[i].rightPadding),
                      child: cells[i],
                    ),
            ),
        ],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        for (var i = 0; i < columns.length; i++)
          Expanded(
            flex: tableColumnFlex(weights[i]),
            child: columns[i].rightPadding == 0
                ? cells[i]
                : Padding(
                    padding: EdgeInsets.only(right: columns[i].rightPadding),
                    child: cells[i],
                  ),
          ),
      ],
    );
  }
}
