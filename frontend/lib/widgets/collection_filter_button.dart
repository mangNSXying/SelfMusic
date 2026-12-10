import 'package:flutter/material.dart';

import '../models/collection_filter.dart';
import '../theme/app_spacing.dart';
import 'toolbar_icon_button.dart';
import 'wheel_picker_dialog.dart';

/// 专辑/歌手页的筛选入口（计数栏右侧，样式与排序按钮一致）。
///
/// 弹窗按指标列出「中位权重 / 播放时长 / 播放次数 / 时长」；点指标打开
/// 双列滚轮，中央选中值可直接输入（见 [showCollectionFilterRangeDialog]）。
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
    final picked = await showCollectionFilterRangeDialog(
      context,
      metric: metric,
      initial: value?.metric == metric ? value : null,
    );
    if (picked == null) return; // 取消
    onChanged(picked.filter);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final active = value != null;
    return ToolbarPopupMenuButton<_FilterAction>(
      icon: Icons.filter_alt_outlined,
      tooltip: active ? '筛选：${value!.spec.label} ${value!.rangeLabel}' : '筛选',
      color: active ? cs.primary : null,
      menuColor: cs.surfaceContainerHigh,
      menuShape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(kRadius12)),
      ),
      menuPosition: PopupMenuPosition.under,
      onSelected: (action) => _selected(context, action),
      itemBuilder: (context) => [
        for (final metric in CollectionFilterMetric.values)
          PopupMenuItem<_FilterAction>(
            value: _FilterAction.of(metric),
            height: 46,
            child: _FilterMetricTile(
              label: CollectionFilterSpec.of(metric).label,
              range: active && value!.metric == metric ? value!.rangeLabel : null,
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

/// 菜单动作：四个指标 + 清除（[PopupMenuButton] 不把 null 当选中项，
/// 清除必须用非空枚举值）。
enum _FilterAction {
  weight,
  playTime,
  playCount,
  duration,
  clear;

  CollectionFilterMetric? get metric => switch (this) {
        _FilterAction.weight => CollectionFilterMetric.weight,
        _FilterAction.playTime => CollectionFilterMetric.playTime,
        _FilterAction.playCount => CollectionFilterMetric.playCount,
        _FilterAction.duration => CollectionFilterMetric.duration,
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

/// 指标范围弹窗：两列滚轮，中央选中值即输入框；返回 null 表示取消。
///
/// 记录里的 `filter == null` 表示选满整个区间（等价于清除筛选）。
Future<({CollectionFilter? filter})?> showCollectionFilterRangeDialog(
  BuildContext context, {
  required CollectionFilterMetric metric,
  CollectionFilter? initial,
}) async {
  final spec = CollectionFilterSpec.of(metric);
  final labels = [for (final v in spec.values) spec.format(v)];
  final current = initial?.metric == metric ? initial : null;
  final minIdx = current == null ? 0 : spec.nearestIndex(current.min);
  final maxIdx =
      current == null ? spec.values.length - 1 : spec.nearestIndex(current.max);
  WheelColumnInput input() => WheelColumnInput(
        values: spec.values,
        format: spec.format,
        decimals: spec.decimals,
        unit: spec.unit,
      );

  final picked = await showWheelPickerDialog<(num, num)>(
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
    resultOf: (indices) =>
        (spec.values[indices[0]], spec.values[indices[1]]),
  );
  if (picked == null) return null;
  final full =
      picked.$1 == spec.values.first && picked.$2 == spec.values.last;
  return (
    filter: full
        ? null
        : CollectionFilter(metric: metric, min: picked.$1, max: picked.$2),
  );
}
