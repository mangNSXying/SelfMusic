import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/models/collection_filter.dart';
import 'package:selfmusic/models/play_stat_metric.dart';
import 'package:selfmusic/utils/collection_sort.dart';

void main() {
  test('播放指标统一顺序：筛选指标与排序字段都直接派生自 PlayStatMetric', () {
    final names = [for (final m in PlayStatMetric.values) m.name];
    expect([for (final m in orderedFilterMetrics) m.name], names);
    expect(playStatSortFieldsAsc,
        [for (final m in PlayStatMetric.values) m.sortAsc]);

    // 统一顺序固定为：时长 → 权重 → 开播次数 → 播放次数 → 播放时长 →
    // 跳过率 → 完播率 → 净完播率 → 平均进度 → 中位进度 → 点播率。
    expect(
      [for (final m in PlayStatMetric.values) m.label],
      [
        '时长',
        '权重',
        '开播次数',
        '播放次数',
        '播放时长',
        '跳过率',
        '完播率',
        '净完播率',
        '平均进度',
        '中位进度',
        '点播率',
      ],
    );
  });
}
