import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/services/traffic_stats.dart';
import 'package:selfmusic/utils/perf_log.dart';

void main() {
  setUp(() {
    TrafficStats.instance.reset();
    TrafficStats.instance.setPersistence(null);
  });

  test('add 按分类累计字节与操作次数', () {
    TrafficStats.instance.add(TrafficScene.stream, 1000,
        sourceKey: 'webdav:nas', songKey: 'webdav:nas|a/b.flac');
    TrafficStats.instance.add(TrafficScene.cache, 500, sourceKey: 'webdav:nas');
    expect(TrafficStats.instance.exactBytes(TrafficCategory.play), 1500);
    expect(TrafficStats.instance.totalBytes(TrafficCategory.play), 1500);
    expect(TrafficStats.instance.opsOf(TrafficCategory.play), 2);
  });

  test('WebDAV 直连估算计入 estimated 与总计', () async {
    final rows = <Map<String, dynamic>>[];
    TrafficStats.instance.setPersistence((list) async => rows.addAll(list));
    TrafficStats.instance.add(TrafficScene.stream, 1000,
        sourceKey: 'webdav:nas', songKey: 'webdav:nas|a/b.flac');
    TrafficStats.instance.add(TrafficScene.stream, 500,
        estimated: true,
        sourceKey: 'webdav:nas',
        songKey: 'webdav:nas|a/b.flac');
    expect(TrafficStats.instance.exactBytes(TrafficCategory.play), 1000);
    expect(TrafficStats.instance.estimatedBytes(TrafficCategory.play), 500);
    expect(TrafficStats.instance.totalBytes(TrafficCategory.play), 1500);
    await TrafficStats.instance.flush(reason: 'test');
    final row = rows.firstWhere((r) => r['scene'] == TrafficScene.stream.name);
    expect(row['exact_bytes'], 1000);
    expect(row['estimated_bytes'], 500);
    expect(row['ops'], 2);
  });

  test('非正数不计入', () {
    TrafficStats.instance.add(TrafficScene.pull, 0);
    TrafficStats.instance.add(TrafficScene.pull, -10);
    expect(TrafficStats.instance.totalBytes(TrafficCategory.sync), 0);
  });

  test('countTrafficStream 只统计被消费的 chunk，并带场景/来源/歌曲', () async {
    final controller = StreamController<List<int>>();
    final counted = countTrafficStream(
        controller.stream, TrafficScene.cover,
        sourceKey: 'smb:nas', songKey: 'smb:nas|dir/a.flac');
    final sub = counted.listen((_) {});
    controller.add([1, 2, 3]);
    controller.add([4, 5]);
    await pumpEventQueue();
    expect(TrafficStats.instance.exactBytes(TrafficCategory.meta), 5);
    await sub.cancel();
    await controller.close();
  });

  test('classifyApiPath 按路径归类二级场景', () {
    expect(classifyApiPath('/api/v1/sync/pull'), TrafficScene.pull);
    expect(classifyApiPath('/api/v1/sync/push'), TrafficScene.push);
    expect(classifyApiPath('/api/v1/sync/stream'), TrafficScene.sse);
    expect(classifyApiPath('/api/v1/playstates/latest'), TrafficScene.latest);
    expect(classifyApiPath('/api/v1/embed/jobs'), TrafficScene.embedJob);
    expect(classifyApiPath('/api/v1/auth/refresh'), TrafficScene.auth);
    expect(classifyApiPath('/api/v1/admin/config'), TrafficScene.admin);
  });

  test('flush 输出增量日志、清零待输出计数，并落库增量行', () async {
    final logs = <String>[];
    final prev = perfLogSink;
    perfLogSink = logs.add;
    addTearDown(() => perfLogSink = prev);

    final rows = <Map<String, dynamic>>[];
    TrafficStats.instance.setPersistence((list) async => rows.addAll(list));

    TrafficStats.instance.add(TrafficScene.stream, 123,
        sourceKey: 'webdav:nas', songKey: 'webdav:nas|a/b.flac');
    TrafficStats.instance.add(TrafficScene.stream, 200,
        sourceKey: 'webdav:nas', songKey: 'webdav:nas|a/b.flac');
    TrafficStats.instance.add(TrafficScene.preload, 500,
        sourceKey: 'server');
    TrafficStats.instance.add(TrafficScene.pull, 64, sourceKey: 'server');
    await TrafficStats.instance.flush(reason: 'test');

    expect(logs, hasLength(2));
    expect(logs.first, contains('traffic.play'));
    expect(logs.first, contains('bytes=823 ops=3'));
    expect(logs.last, contains('traffic.sync'));
    expect(rows, hasLength(3));
    final streamRow = rows.firstWhere(
        (r) => r['scene'] == TrafficScene.stream.name);
    expect(streamRow['exact_bytes'], 323);
    expect(streamRow['source_key'], 'webdav:nas');
    expect(streamRow['song_key'], 'webdav:nas|a/b.flac');
    expect(streamRow['direction'], 'down');
    expect(streamRow['category'], 'play');
    final preloadRow = rows.firstWhere(
        (r) => r['scene'] == TrafficScene.preload.name);
    expect(preloadRow['exact_bytes'], 500);

    // 累计总数保留，待输出已清空：再次 flush 不产生新行/新日志。
    expect(TrafficStats.instance.totalBytes(TrafficCategory.play), 823);
    await TrafficStats.instance.flush(reason: 'test');
    expect(logs, hasLength(2));
    expect(rows, hasLength(3));
  });

  test('上行请求与下行响应分开记录', () async {
    final rows = <Map<String, dynamic>>[];
    TrafficStats.instance.setPersistence((list) async => rows.addAll(list));
    TrafficStats.instance.add(TrafficScene.push, 100,
        direction: TrafficDirection.up, sourceKey: 'server');
    TrafficStats.instance.add(TrafficScene.push, 20, sourceKey: 'server');
    await TrafficStats.instance.flush(reason: 'test');
    expect(rows, hasLength(2));
    expect(rows[0]['direction'], 'up');
    expect(rows[1]['direction'], 'down');
  });
}
