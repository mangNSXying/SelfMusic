import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/cache_manager.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/local/schema.dart';
import 'package:selfmusic/data/local/traffic_store.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/data/sources/webdav_direct_source.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/direct_task_queue.dart';
import 'package:selfmusic/services/traffic_stats.dart';
import 'package:selfmusic/utils/network_info.dart';
import 'package:selfmusic/utils/off_thread.dart';
import 'package:selfmusic/utils/song_key.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

class _Paths extends PathProviderPlatform {
  final String path;
  _Paths(this.path);
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getApplicationCachePath() async => path;
}

class _Manager extends DirectSourceManager {
  final LocalIndex db;
  final MusicSource source;
  _Manager(this.db, this.source) {
    settings = AppSettings(db);
    cache = CacheManager(db, settings);
  }
  @override
  LocalIndex get index => db;
  @override
  MusicSource? sourceByKey(String key) => key == source.key ? source : null;
}

void main() {
  final stats = TrafficStats.instance;
  final a = songKeyOf('webdav:NAS', 'a|1.flac');
  final b = songKeyOf('smb:library', 'b.flac');
  late Directory temp;
  late LocalIndex index;
  final oldPaths = PathProviderPlatform.instance;

  setUpAll(() {
    open.overrideFor(OperatingSystem.linux, () {
      try {
        return DynamicLibrary.open('libsqlite3.so');
      } on ArgumentError {
        return DynamicLibrary.open('libsqlite3.so.0');
      }
    });
  });
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('sm_traffic');
    PathProviderPlatform.instance = _Paths(temp.path);
    index = LocalIndex();
    await index.open();
    stats.reset();
    stats.setPersistence(index.trafficUpsert,
        detectNetwork: () async => NetworkKind.cellular);
  });
  tearDown(() async {
    stats.reset();
    stats.setPersistence(null);
    forceOffThreadIsolateInTests = false;
    PathProviderPlatform.instance = oldPaths;
    await index.closeAndWait();
    await temp.delete(recursive: true);
  });

  test('调度器实际预载 WebDAV 下一首，换歌后仍记在发起播放上', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final received = Completer<void>();
    final release = Completer<void>();
    server.listen((request) async {
      received.complete();
      await release.future;
      request.response.add([1, 2, 3, 4]);
      await request.response.close();
    });
    final src = WebdavDirectSource(
        name: 'NAS', baseUrl: 'http://127.0.0.1:${server.port}', index: index);
    final manager = _Manager(index, src);
    addTearDown(manager.dispose);
    Song track(int id) => Song.direct(
        id: id,
        sourceKey: src.key,
        title: 'Song $id',
        source: 'webdav',
        sourceRef: '$id.flac',
        fileSize: 4);
    final first = track(1), next = track(2);
    final play = TrafficContext.root('play',
        songKey: first.uid, trigger: TrafficTrigger.user);
    play.run(() => manager.onTrackPlaying(src, first, next: next));
    await received.future.timeout(const Duration(seconds: 4));
    TrafficContext.root('play', songKey: track(3).uid).run(() {
      manager.onTrackPlaying(src, track(3));
    });
    release.complete();
    await manager.tasks.idle();
    await stats.flush();
    final result = await index.trafficQuery(TrafficQuery(filters: {
      TrafficDimension.rootId: {play.id},
      TrafficDimension.song: {next.uid},
      TrafficDimension.triggerSong: {first.uid},
      TrafficDimension.trigger: {'automatic'},
      TrafficDimension.purpose: {'preload'},
      TrafficDimension.protocol: {'webdav'},
    }));
    expect(result.single.bytes, 4);
    expect(result.single.ops, 1);
    expect((await index.trafficQuery(const TrafficQuery())).single.bytes, 4);
  });

  test('清空与在途采样并发时，旧增量不回写；网络探测失败保留未知分组', () async {
    final pending = Completer<NetworkKind>();
    stats.setPersistence(index.trafficUpsert,
        detectNetwork: () => pending.future);
    stats.add(TrafficScene.stream, 17);
    final write = stats.flush();
    stats.reset();
    await index.trafficClear();
    pending.complete(NetworkKind.wifi);
    await write;
    stats.setPersistence(index.trafficUpsert,
        detectNetwork: () async => throw StateError('unavailable'));
    stats.add(TrafficScene.stream, 5);
    await stats.flush();
    final result = await index
        .trafficQuery(const TrafficQuery(groupBy: [TrafficDimension.network]));
    expect(result.single.dimensions[TrafficDimension.network], 'unknown');
    expect(result.single.bytes, 5);
  });

  test('播放 A → 预载 B：不同队列上下文、交叉筛选顺序及分组均守恒', () async {
    final play =
        TrafficContext.root('play', songKey: a, trigger: TrafficTrigger.user);
    final next =
        play.child('preload', songKey: b, purpose: TrafficPurpose.preload);
    final queue = DirectTaskQueue();
    play.run(() =>
        queue.submit(DirectTaskPriority.currentMeta, key: 'a', body: () async {
          stats.add(TrafficScene.stream, 90,
              sourceKey: 'webdav:NAS', estimated: true);
        }));
    next.run(() =>
        queue.submit(DirectTaskPriority.nextAudio, key: 'b', body: () async {
          await countTrafficStream(
                  Stream.fromIterable([
                    [1, 2, 3],
                    [4, 5]
                  ]),
                  TrafficScene.preload,
                  sourceKey: 'server',
                  route: TrafficRoute.transcode)
              .drain<void>();
          next.child('nextMeta').run(() =>
              stats.add(TrafficScene.cover, 12, sourceKey: 'smb:library'));
        }));
    await queue.idle();
    stats.add(TrafficScene.pull, 30,
        sourceKey: 'server', network: NetworkKind.wifi);
    await stats.flush();
    final filters = {
      TrafficDimension.triggerSong: {a},
      TrafficDimension.song: {b},
      TrafficDimension.trigger: {'automatic'},
      TrafficDimension.network: {'cellular'},
      TrafficDimension.librarySource: {'smb:library'},
      TrafficDimension.purpose: {'preload'},
      TrafficDimension.direction: {'down'},
    };
    forceOffThreadIsolateInTests = true;
    final byResource = await index.trafficQuery(TrafficQuery(
        filters: filters,
        groupBy: const [TrafficDimension.resource, TrafficDimension.route]));
    forceOffThreadIsolateInTests = false;
    expect(byResource.map((g) => g.bytes), [12, 5]);
    expect(byResource.last.dimensions[TrafficDimension.route], 'transcode');
    expect(byResource.last.ops, 1);
    expect(
        (await index.trafficQuery(TrafficQuery(
                filters: Map.fromEntries(filters.entries.toList().reversed))))
            .single
            .bytes,
        17);
    expect(index.trafficActions(play.id).length, 3);
    expect(
        (await index.trafficQuery(TrafficQuery(filters: {
          TrafficDimension.rootId: {play.id},
        })))
            .single
            .bytes,
        107);
    for (final d in TrafficDimension.values) {
      final groups = await index.trafficQuery(TrafficQuery(groupBy: [d]));
      expect(groups.fold<int>(0, (sum, g) => sum + g.bytes), 137,
          reason: d.name);
      expect(groups.fold<int>(0, (sum, g) => sum + g.ops), 4, reason: d.name);
    }
    expect(index.trafficSongScenes(a).single.bytes, 90);
    expect(
        (await index.trafficQuery(const TrafficQuery(filters: {
          TrafficDimension.song: {"' OR 1=1 --"},
        }))),
        isEmpty);
  });

  test('同一传输跨日、网络切换、并发 flush 与最终取消，操作只算一次', () async {
    final t = TrafficTransfer(TrafficScene.stream,
        sourceKey: 'webdav:NAS', songKey: a);
    t.add(25, at: DateTime(2026, 1, 1, 23, 59, 59), network: NetworkKind.wifi);
    final first = stats.flush();
    t.add(10, at: DateTime(2026, 1, 2), network: NetworkKind.wifi);
    t.add(5, at: DateTime(2026, 1, 2), network: NetworkKind.cellular);
    final second = stats.flush();
    t.finish(TrafficStatus.cancelled);
    await Future.wait([first, second, stats.flush()]);
    final groups = await index.trafficQuery(const TrafficQuery(groupBy: [
      TrafficDimension.day,
      TrafficDimension.network
    ], filters: {
      TrafficDimension.status: {'cancelled'}
    }));
    expect(groups.map((g) => g.bytes), [25, 10, 5]);
    expect(groups.map((g) => g.ops), [1, 0, 0]);
    await index.trafficTrimBefore('2025-12-01', detailCutoff: '2026-01-02');
    await index.trafficTrimBefore('2025-12-01', detailCutoff: '2026-01-02');
    expect((await index.trafficQuery(const TrafficQuery())).single.bytes, 40);
    expect(
        (await index.trafficQuery(const TrafficQuery(detailsOnly: true)))
            .single
            .bytes,
        15);
    expect(index.trafficActions(t.context.id), hasLength(1));
    await index.trafficTrimBefore('2026-01-02', detailCutoff: '2026-01-03');
    expect((await index.trafficQuery(const TrafficQuery())).single.bytes, 15);
    expect(index.trafficActions(t.context.id), isEmpty);
    await index.trafficClear();
    expect(await index.trafficQuery(const TrafficQuery()), isEmpty);
    expect(index.trafficDailyRows(), isEmpty);
  });

  test('旧日桶幂等迁移，保留字节和次数，不猜测缺失维度', () {
    final db = sqlite3.openInMemory();
    addTearDown(db.dispose);
    db.execute('''CREATE TABLE traffic_daily(day,category,scene,direction,
      source_key,song_key,exact_bytes,estimated_bytes,ops)''');
    db.execute(
        "INSERT INTO traffic_daily VALUES('2026-01-01','play','stream','down','webdav:NAS',?,100,80,3)",
        [a]);
    applySchema(db);
    applySchema(db);
    final groups = queryTraffic(
        db, const TrafficQuery(groupBy: [TrafficDimension.measurement]));
    expect(groups.map((g) => g.bytes), [100, 80]);
    expect(groups.first.dimensions[TrafficDimension.measurement], 'legacy');
    expect(queryTraffic(db, const TrafficQuery()).single.ops, 3);
    expect(queryTraffic(db, const TrafficQuery(detailsOnly: true)), isEmpty);
  });

  test('Dio 请求场景优先，声明长度、推算、实测、不可计量分开，失败可见', () async {
    final dio = Dio();
    dio.interceptors.add(TrafficDioInterceptor(
        scene: TrafficScene.onlineLyric, sourceKey: 'online', provider: 'qq'));
    dio.interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
      handler.resolve(
          Response(
              requestOptions: options,
              statusCode: 200,
              data: [1, 2, 3],
              headers: Headers.fromMap({
                'content-length': ['3']
              })),
          true);
    }));
    await TrafficContext.root('onlineMeta', songKey: a).run(() =>
        dio.post<dynamic>('https://example.invalid/',
            data: {'a': 1},
            options:
                Options(extra: {'trafficScene': TrafficScene.onlineCover})));
    stats.add(TrafficScene.stream, 0,
        sourceKey: 'server', measurement: TrafficMeasurement.unknown);
    final stream = StreamController<List<int>>();
    final done =
        countTrafficStream(stream.stream, TrafficScene.cache, songKey: b)
            .drain<void>();
    stream.add([1, 2]);
    stream.addError(StateError('disconnected'));
    await expectLater(done, throwsStateError);
    await stream.close();
    await stats.flush();
    final groups = await index.trafficQuery(
        const TrafficQuery(groupBy: [TrafficDimension.measurement]));
    expect(groups.map((g) => g.bytes), [7, 3, 2, 0]);
    expect(groups.map((g) => g.dimensions[TrafficDimension.measurement]),
        ['estimated', 'declared', 'observed', 'unknown']);
    expect(
        (await index.trafficQuery(TrafficQuery(filters: {
          TrafficDimension.provider: {'qq'},
          TrafficDimension.song: {a},
          TrafficDimension.resource: {'cover'},
          TrafficDimension.scene: {'onlineCover'},
        }, groupBy: const [
          TrafficDimension.transferId
        ])))
            .single
            .bytes,
        10);
    expect(
        (await index.trafficQuery(const TrafficQuery(filters: {
          TrafficDimension.status: {'failed'},
        })))
            .single
            .bytes,
        2);
  });
}
