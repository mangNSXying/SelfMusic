import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/services/traffic_stats.dart';

void main() {
  setUp(() => TrafficStats.instance.reset());

  test('add 累计精确/估算字节并分别统计', () {
    TrafficStats.instance.add(TrafficCategory.play, 1000);
    TrafficStats.instance.add(TrafficCategory.play, 500, estimated: true);
    expect(TrafficStats.instance.exactBytes(TrafficCategory.play), 1000);
    expect(TrafficStats.instance.estimatedBytes(TrafficCategory.play), 500);
    expect(TrafficStats.instance.totalBytes(TrafficCategory.play), 1500);
  });

  test('非正数不计入', () {
    TrafficStats.instance.add(TrafficCategory.sync, 0);
    TrafficStats.instance.add(TrafficCategory.sync, -10);
    expect(TrafficStats.instance.totalBytes(TrafficCategory.sync), 0);
  });

  test('countTrafficStream 只统计被消费的 chunk', () async {
    final controller = StreamController<List<int>>();
    final counted =
        countTrafficStream(controller.stream, TrafficCategory.meta);
    final sub = counted.listen((_) {});
    controller.add([1, 2, 3]);
    controller.add([4, 5]);
    await pumpEventQueue();
    expect(TrafficStats.instance.exactBytes(TrafficCategory.meta), 5);
    await sub.cancel();
    await controller.close();
  });

  test('classifyApiPath 按路径归类', () {
    expect(classifyApiPath('/api/v1/sync/pull'), TrafficCategory.sync);
    expect(classifyApiPath('/api/v1/sync/push'), TrafficCategory.sync);
    expect(classifyApiPath('/api/v1/playstates/latest'), TrafficCategory.sync);
    expect(classifyApiPath('/api/v1/embed/jobs'), TrafficCategory.embed);
    expect(classifyApiPath('/api/v1/admin/config'), TrafficCategory.other);
  });

  test('flush 只输出有增量的分类并清零待输出计数', () {
    TrafficStats.instance.add(TrafficCategory.sync, 123);
    TrafficStats.instance.flush(reason: 'test');
    // 累计总数保留，待输出清零：再次 flush 不产生新行也不丢总数。
    expect(TrafficStats.instance.totalBytes(TrafficCategory.sync), 123);
    TrafficStats.instance.flush(reason: 'test');
    expect(TrafficStats.instance.totalBytes(TrafficCategory.sync), 123);
  });
}
