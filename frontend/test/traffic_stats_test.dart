import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/services/traffic_stats.dart';
import 'package:selfmusic/utils/perf_log.dart';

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

  test('play 二级明细累计、flush 输出增量与累计', () {
    final logs = <String>[];
    final prev = perfLogSink;
    perfLogSink = logs.add;
    addTearDown(() => perfLogSink = prev);

    TrafficStats.instance.add(TrafficCategory.play, 1000,
        detail: TrafficDetail.stream);
    TrafficStats.instance.add(TrafficCategory.play, 300,
        detail: TrafficDetail.cache);
    TrafficStats.instance.add(TrafficCategory.play, 500,
        estimated: true, detail: TrafficDetail.transcodeEst);
    expect(TrafficStats.instance.detailExactBytes(
        TrafficCategory.play, TrafficDetail.stream), 1000);
    expect(TrafficStats.instance.detailExactBytes(
        TrafficCategory.play, TrafficDetail.cache), 300);
    expect(TrafficStats.instance.detailEstimatedBytes(
        TrafficCategory.play, TrafficDetail.transcodeEst), 500);

    TrafficStats.instance.flush(reason: 'test');
    expect(logs, hasLength(1));
    expect(logs.single, contains('traffic.play'));
    expect(logs.single, contains('bytes=1300 est=500'));
    expect(logs.single, contains('detail=stream:1000,cache:300'));
    expect(logs.single, contains('detailEst=transcode_est:500'));
    expect(logs.single, contains('detailTotal=stream:1000,cache:300'));
    expect(logs.single, contains('detailEstTotal=transcode_est:500'));

    // 第二次只加 stream：增量 detail 只列本次，累计 detailTotal 保留旧项。
    TrafficStats.instance.add(TrafficCategory.play, 200,
        detail: TrafficDetail.stream);
    TrafficStats.instance.flush(reason: 'test');
    expect(logs, hasLength(2));
    expect(logs.last, contains('detail=stream:200'));
    expect(logs.last, isNot(contains('detail=cache')));
    expect(logs.last, contains('detailTotal=stream:1200,cache:300'));
  });
}
