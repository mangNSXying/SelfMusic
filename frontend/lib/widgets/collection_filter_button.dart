import 'package:flutter/material.dart';

import '../models/collection_filter.dart';
import '../theme/app_spacing.dart';
import 'toolbar_icon_button.dart';
import 'wheel_picker_dialog.dart';

/// 专辑/歌手页的筛选入口（计数栏右侧，样式与排序按钮一致）。
///
/// 菜单每个指标最多保留一个区间，多个指标 **同时满足**；点已激活的指标可
/// 编辑区间或「清除此项」，底部「清除筛选」清空全部条件。
class CollectionFilterButton extends StatelessWidget {
  final CollectionFilter? value;
  final ValueChanged<CollectionFilter?> onChanged;

  const CollectionFilterButton({
    super.key,
    required this.value,
    required this.onChanged,
  });

  Future<void> _selected(BuildContext context, _FilterAction action) async {
    final metric = action.metric;
    if (metric == null) {
      onChanged(null);
      return;
    }
    final current = value?.rangeFor(metric);
    final picked = await showCollectionFilterRangeDialog(
      context,
      metric: metric,
      initial: current,
    );
    if (picked == null) return; // 取消
    final range = picked.range;
    if (range == null || range.isFullDomain) {
      onChanged(value?.without(metric));
      return;
    }
    onChanged(value == null
        ? CollectionFilter.fromRanges([range])
        : value!.withRange(range));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final active = value != null;
    return ToolbarPopupMenuButton<_FilterAction>(
      icon: Icons.filter_alt_outlined,
      tooltip: active ? '筛选：${value!.summaryLabel}' : '筛选',
      color: active ? cs.primary : null,
      menuColor: cs.surfaceContainerHigh,
      menuShape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(kRadius12)),
      ),
      menuPosition: PopupMenuPosition.under,
      onSelected: (action) => _selected(context, action),
      itemBuilder: (context) => [
        for (final metric in orderedFilterMetrics)
          PopupMenuItem<_FilterAction>(
            value: _FilterAction.of(metric),
            height: 46,
            child: _FilterMetricTile(
              label: CollectionFilterSpec.of(metric).label,
              range: value?.rangeFor(metric)?.rangeLabel,
            ),
          ),
        if (active) const PopupMenuDivider(),
        if (active)
          const PopupMenuItem<_FilterAction>(
            value: _FilterAction.clear,
            height: 46,
            child: Text('清除筛选'),
          ),
      ],
    );
  }
}

/// 菜单动作：指标 + 清除（[PopupMenuButton] 不把 null 当选中项，
/// 清除必须用非空枚举值）。
enum _FilterAction {
  weight,
  playTime,
  playCount,
  duration,
  avgProgress,
  progress,
  startCount,
  skipRate,
  completeRate,
  pointRate,
  netCompleteRate,
  clear;

  CollectionFilterMetric? get metric => switch (this) {
        _FilterAction.weight => CollectionFilterMetric.weight,
        _FilterAction.playTime => CollectionFilterMetric.playTime,
        _FilterAction.playCount => CollectionFilterMetric.playCount,
        _FilterAction.duration => CollectionFilterMetric.duration,
        _FilterAction.avgProgress => CollectionFilterMetric.avgProgress,
        _FilterAction.progress => CollectionFilterMetric.progress,
        _FilterAction.startCount => CollectionFilterMetric.startCount,
        _FilterAction.skipRate => CollectionFilterMetric.skipRate,
        _FilterAction.completeRate => CollectionFilterMetric.completeRate,
        _FilterAction.pointRate => CollectionFilterMetric.pointRate,
        _FilterAction.netCompleteRate => CollectionFilterMetric.netCompleteRate,
        _FilterAction.clear => null,
      };

  static _FilterAction of(CollectionFilterMetric metric) =>
      _FilterAction.values.byName(metric.name);
}

class _FilterMetricTile extends StatelessWidget {
  final String label;
  final String? range;

  const _FilterMetricTile({required this.label, this.range});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final active = range != null;
    return Row(
      children: [
        Expanded(
          child: Text(
            label,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: active ? cs.primary : cs.onSurface,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                ),
          ),
        ),
        if (range != null)
          Text(
            range!,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: cs.primary,
                  fontWeight: FontWeight.w600,
                ),
          ),
      ],
    );
  }
}

/// 指标范围弹窗：两列滚轮，中央选中值即输入框。
///
/// 返回 null 表示取消；记录里的 `range == null` 表示「清除此项」（或选满
/// 整个区间，等价于移除该条件）。
Future<({CollectionFilterRange? range})?> showCollectionFilterRangeDialog(
  BuildContext context, {
  required CollectionFilterMetric metric,
  CollectionFilterRange? initial,
}) async {
  final spec = CollectionFilterSpec.of(metric);
  final labels = [for (final v in spec.values) spec.display(v)];
  final current = initial?.metric == metric ? initial : null;
  final minIdx = current == null ? 0 : spec.nearestIndex(current.min);
  final maxIdx =
      current == null ? spec.values.length - 1 : spec.nearestIndex(current.max);
  WheelColumnInput input() => WheelColumnInput(
        values: spec.values,
        format: spec.display,
        decimals: spec.decimals,
      );

  final picked = await showWheelPickerDialog<({CollectionFilterRange? range})>(
    context: context,
    title: spec.title,
    hint: '中间数字可直接输入',
    columns: [
      WheelColumn(title: '最小', labels: labels, input: input()),
      WheelColumn(title: '最大', labels: labels, input: input()),
    ],
    initialIndices: [minIdx, maxIdx],
    normalizeIndices: (column, indices) {
      final next = List<int>.of(indices);
      if (column == 0 && next[0] > next[1]) next[1] = next[0];
      if (column == 1 && next[1] < next[0]) next[0] = next[1];
      return next;
    },
    leadingActions: current == null
        ? const []
        : [
            TextButton(
              onPressed: () => Navigator.of(context).pop((range: null)),
              child: const Text('清除此项'),
            ),
          ],
    resultOf: (indices) => (
      range: CollectionFilterRange(
        metric: metric,
        min: spec.values[indices[0]],
        max: spec.values[indices[1]],
      ),
    ),
  );
  if (picked == null) return null;
  final range = picked.range;
  if (range == null || range.isFullDomain) return (range: null);
  return (range: range);
}
