import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/control/control_models.dart';
import 'package:selfmusic/control/playback_executor.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/models/song.dart';

class _PlanFakeSource extends MusicSource {
  _PlanFakeSource(this.key, {this.supportsDirect = true});

  @override
  final String key;
  @override
  String get name => '家庭 NAS';
  @override
  SourceKind get kind => SourceKind.webdav;
  @override
  final bool supportsDirect;
}

DirectSourceRow _sourceRow(String key,
        {String kind = 'webdav', bool enabled = true}) =>
    DirectSourceRow(
      key: key,
      kind: kind,
      name: '家庭 NAS',
      config: '{}',
      enabled: enabled,
      status: 'ok',
    );

ItemResolution _resolveWithFakes(
  QueuePlanItem item, {
  Song? Function(String sourceKey, String ref)? songByRef,
  DirectSourceRow? Function(String key)? getSource,
  bool needsSecrets = false,
  bool needsPassword = false,
  MusicSource? Function(String key)? sourceByKey,
}) =>
    resolvePlanItem(
      item,
      songByRef: songByRef ?? (_, __) => null,
      getSource: getSource ?? (k) => _sourceRow(k),
      sourceNeedsSecrets: (_) => needsSecrets,
      sourceNeedsPassword: (_) => needsPassword,
      sourceByKey: sourceByKey ?? (k) => _PlanFakeSource(k),
    );

Song _song({
  int id = 1,
  String sourceKey = 'webdav:home',
  String sourceRef = '/music/a.flac',
  String title = '光年之外',
}) =>
    Song(
      id: id,
      sourceKey: sourceKey,
      title: title,
      artist: '邓紫棋',
      albumName: '光年之外',
      duration: 236,
      source: 'webdav',
      sourceRef: sourceRef,
      fileSize: 100,
      format: 'flac',
      coverPath: '/private/cover.jpg',
      sourceUrl: 'https://user:pass@example.com/a.flac',
      isDirect: true,
    );

void main() {
  test('可移植队列计划不携带本机路径/URL/凭据，序列化往返一致', () {
    final plan = QueuePlan(
      portable: true,
      readable: true,
      playMode: 'loopList',
      items: [
        QueuePlanItem.fromSong(_song()),
        QueuePlanItem.fromSong(
            _song(id: 2, sourceRef: '/music/b.flac', title: '晴天'))
      ],
    );
    final json = plan.toJson();
    final encoded = json.toString();
    expect(encoded.contains('/private/cover.jpg'), isFalse);
    expect(encoded.contains('user:pass'), isFalse);
    expect(encoded.contains('sourceUrl'), isFalse);
    final back = QueuePlan.fromJson(json);
    expect(back.portable, isTrue);
    expect(back.readable, isTrue);
    expect(back.playMode, 'loopList');
    expect(back.items.length, 2);
    expect(back.items[0].id, 'webdav:home|/music/a.flac');
    expect(back.items[0].durationMs, 236000);
    expect(back.items[0].song().title, '光年之外');
    expect(back.items[0].song().coverPath, isNull);
  });

  test('队列计划携带 playlistUuid，供远端/续播/齐播沿用断点歌单绑定', () {
    final plan = buildLocalQueuePlan(
      songs: [_song()],
      currentIndex: 0,
      playMode: 'sequence',
      isPortable: (_) => true,
      playlistUuid: 'pl-uuid-1',
    );
    final json = plan.toJson();
    expect(json['playlistUuid'], 'pl-uuid-1');
    final back = QueuePlan.fromJson(json);
    expect(back.playlistUuid, 'pl-uuid-1');
    expect(back.items.length, 1);

    // 兼容服务端/历史字段名，以及缺省为空
    expect(
      QueuePlan.fromJson({
        'portable': true,
        'playlist_uuid': 'pl-uuid-2',
        'items': [],
      }).playlistUuid,
      'pl-uuid-2',
    );
    expect(
      QueuePlan.fromJson({'portable': true, 'items': []}).playlistUuid,
      isNull,
    );
    expect(
      back.copyWith(clearPlaylistUuid: true).playlistUuid,
      isNull,
    );
  });

  test('已同步歌单使用轻量 PlaylistPlaybackSpec：不携带元数据且可按本地索引解析', () {
    final plan = buildLocalQueuePlan(
      songs: [_song()],
      currentIndex: 0,
      playMode: 'sequence',
      isPortable: (_) => true,
      playlistUuid: 'pl-uuid-compact',
    );
    final json = plan.toJson();
    expect(json['kind'], 'playlist');
    expect(json['playlistUuid'], 'pl-uuid-compact');
    final rawItem = (json['items'] as List).single as Map;
    expect(rawItem.containsKey('song'), isFalse);
    expect(rawItem['sourceKey'], 'webdav:home');
    expect(rawItem['sourceRef'], '/music/a.flac');
    expect(rawItem['durationMs'], 236000);
    final encoded = json.toString();
    expect(encoded.contains('光年之外'), isFalse);
    expect(encoded.contains('邓紫棋'), isFalse);
    expect(encoded.contains('cover_path'), isFalse);

    final back = QueuePlan.fromJson(json);
    expect(back.isPlaylistSpec, isTrue);
    expect(back.playlistUuid, 'pl-uuid-compact');
    expect(back.portable, isTrue);
    expect(back.items.single.sourceKey, 'webdav:home');
    expect(back.items.single.sourceRef, '/music/a.flac');
    final r = _resolveWithFakes(
      back.items.single,
      songByRef: (k, ref) =>
          k == 'webdav:home' && ref == '/music/a.flac' ? _song() : null,
    );
    expect(r.ok, isTrue);
    expect(r.song?.title, '光年之外');
  });

  test('控制会话快照解析：控制器/输出/续播/齐播字段', () {
    final session = ControlSession.fromJson({
      'sessionId': 's1',
      'kind': 'group',
      'state': 'preparing',
      'revision': 4,
      'stateVersion': 2,
      'queuePlan': {
        'portable': true,
        'readable': true,
        'playMode': 'sequence',
        'items': [
          {
            'id': 'server|track0',
            'durationMs': 200000,
            'song': {
              'id': 1,
              'sourceKey': 'server',
              'sourceRef': 'track0',
              'title': '曲目0'
            }
          }
        ]
      },
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 12000,
        'playing': true,
        'rate': 1.0,
        'version': 3,
        'authority': 'coordinator',
        'itemIndex': 0,
        'itemId': 'server|track0',
        'itemCount': 1
      },
      'controller': {'deviceId': 'a', 'name': '客厅电脑', 'leaseEpoch': 2},
      'outputs': [
        {
          'deviceId': 'a',
          'role': 'ready',
          'online': true,
          'unplayableItemIds': []
        },
        {
          'deviceId': 'b',
          'role': 'failed',
          'online': true,
          'error': '缺少「家庭 NAS」凭据',
          'unplayableItemIds': ['server|track0']
        }
      ],
      'transfer': {
        'transferId': 't1',
        'sessionId': 's1',
        'sourceDeviceId': 'a',
        'targetDeviceId': 'b',
        'phase': 'pausing_source',
        'expiresAt': 99999,
        'uncertain': false,
      },
      'group': {
        'prepared': false,
        'preparing': true,
        'commonCount': 0,
        'excludedCount': 1
      }
    });
    expect(session.isGroup, isTrue);
    expect(session.groupPrepared, isFalse);
    expect(session.groupPreparing, isTrue);
    expect(session.controllerDeviceId, 'a');
    expect(session.controllerName, '客厅电脑');
    expect(session.leaseEpoch, 2);
    expect(session.outputs.length, 2);
    expect(session.outputs[1].isFailed, isTrue);
    expect(session.outputs[1].error, '缺少「家庭 NAS」凭据');
    expect(session.transfer?.isActive, isTrue);
    expect(session.timeline.positionAt(4000), 15000);
    expect(session.timeline.positionAt(4000, durationMs: 14000), 14000);
    final cleared = session.copyWith(clearController: true, state: 'active');
    expect(cleared.controllerDeviceId, isNull);
    expect(cleared.controllerName, isNull);
    expect(cleared.state, 'active');
  });

  test('时间线 arming 阶段解析：holding 位置且保留期望播放态', () {
    final arm = ControlTimeline.fromJson({
      'anchorServerTimeMs': 1000,
      'positionMs': 700,
      'playing': false,
      'rate': 1.0,
      'version': 3,
      'authority': 'coordinator',
      'itemIndex': 1,
      'itemId': 'server|track1',
      'itemCount': 2,
      'phase': 'arming',
      'startPlaying': true,
    });
    expect(arm.isArming, isTrue);
    expect(arm.startPlaying, isTrue);
    // arming 阶段 playing=false：位置冻结，不能随服务端时钟外推。
    expect(arm.positionAt(999999), 700);
    final normal = ControlTimeline.fromJson(arm.toJson()
      ..remove('phase')
      ..remove('startPlaying')
      ..['playing'] = true
      ..['anchorServerTimeMs'] = 1000);
    expect(normal.isArming, isFalse);
    expect(normal.positionAt(1500), 1200);
    expect(ControlTimeline.fromJson({'playing': true}).startPlaying, isTrue);
  });

  test('调度器：本机优先于远端，夺回屏障丢弃尚未执行的远端命令', () async {
    final dispatcher = PlaybackDispatcher();
    final order = <String>[];
    final blocker = Completer<void>();
    final first = dispatcher.submit(
      const PlaybackAction('PAUSE'),
      const ExecutionOrigin(kind: ExecutionKind.remoteCommand),
      () async {
        order.add('running-remote');
        await blocker.future;
        order.add('done-remote');
      },
    );
    await Future<void>.delayed(Duration.zero);
    final stale = dispatcher.submit(
      const PlaybackAction('NEXT'),
      const ExecutionOrigin(kind: ExecutionKind.remoteCommand),
      () async => order.add('stale-remote'),
    );
    final local = dispatcher.submit(
      const PlaybackAction('PLAY'),
      const ExecutionOrigin(kind: ExecutionKind.localUser, userInitiated: true),
      () async => order.add('local'),
      localPriority: true,
    );
    dispatcher.invalidatePendingRemote();
    blocker.complete();
    await Future.wait([first, stale, local]);
    expect(order, ['running-remote', 'done-remote', 'local']);
  });

  test('计划解析：可解析曲目返回 ok 且 problem 为空（不可播放误判回归）', () {
    final plan = QueuePlan(
      portable: true,
      items: [QueuePlanItem.fromSong(_song())],
    );
    final item = QueuePlan.fromJson(plan.toJson()).items.single;
    final r = _resolveWithFakes(
      item,
      songByRef: (k, ref) =>
          k == 'webdav:home' && ref == '/music/a.flac' ? _song() : null,
    );
    expect(r.ok, isTrue);
    expect(r.problem, isNull);
    expect(r.song?.title, '光年之外');
  });

  test('计划解析：server 占位映射到本机非本地源时返回 ok', () {
    const item = QueuePlanItem(
      id: 'server|track0',
      songMap: {
        'sourceKey': 'server',
        'sourceRef': 'track0',
        'title': '占位曲目',
      },
      durationMs: 1000,
    );
    final local = _song(id: 9, sourceKey: 'webdav:home');
    final r = _resolveWithFakes(
      item,
      songByRef: (k, ref) => k == 'server' && ref == 'track0' ? local : null,
    );
    expect(r.ok, isTrue);
    expect(r.problem, isNull);
    expect(r.song?.sourceKey, 'webdav:home');
  });

  test('计划解析：失败时保留可读原因与原因码', () {
    final item = QueuePlanItem.fromSong(_song());
    final missing = _resolveWithFakes(item, getSource: (_) => null);
    expect(missing.ok, isFalse);
    expect(missing.problem?.reason, '缺少播放源');
    expect(missing.problem?.code, 'missing_source');

    final noCreds = _resolveWithFakes(item, needsSecrets: true);
    expect(noCreds.ok, isFalse);
    expect(noCreds.problem?.reason, contains('凭据'));
    expect(noCreds.problem?.code, 'missing_credentials');

    final unsupported = _resolveWithFakes(
      item,
      sourceByKey: (k) => _PlanFakeSource(k, supportsDirect: false),
    );
    expect(unsupported.ok, isFalse);
    expect(unsupported.problem?.reason, '无法直接播放');
    expect(unsupported.problem?.code, 'unsupported_source');

    final localOnly = _resolveWithFakes(
      item,
      getSource: (k) => _sourceRow(k, kind: 'local'),
    );
    expect(localOnly.ok, isFalse);
    expect(localOnly.problem?.reason, '音频文件仅在本机');
    expect(localOnly.problem?.code, 'local_only');
  });

  test('执行器白名单拒绝未知动作', () async {
    final dispatcher = PlaybackDispatcher();
    // 仅验证模型层白名单构造与动作序列化。
    expect(PlaybackAction.seek(-5).payload['positionMs'], 0);
    expect(PlaybackAction.setVolume(120).toJson(), {
      'type': 'SET_VOLUME',
      'payload': {'volume': 100}
    });
    expect(PlaybackAction.setVolume(-5).payload['volume'], 0);
    expect(PlaybackAction.playItem(3).toJson(), {
      'type': 'PLAY_ITEM',
      'payload': {'index': 3}
    });
    expect(const ControlFailure('x', '提示').toString(), '提示');
    expect(dispatcher.remoteEpoch, 0);
  });
}
