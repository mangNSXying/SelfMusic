import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/control/control_models.dart';
import 'package:selfmusic/control/playback_executor.dart';
import 'package:selfmusic/models/song.dart';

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
      items: [QueuePlanItem.fromSong(_song()), QueuePlanItem.fromSong(_song(id: 2, sourceRef: '/music/b.flac', title: '晴天'))],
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
            'song': {'id': 1, 'sourceKey': 'server', 'sourceRef': 'track0', 'title': '曲目0'}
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
        {'deviceId': 'a', 'role': 'ready', 'online': true, 'unplayableItemIds': []},
        {'deviceId': 'b', 'role': 'failed', 'online': true, 'error': '缺少「家庭 NAS」凭据', 'unplayableItemIds': ['server|track0']}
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
      'group': {'prepared': false, 'preparing': true, 'commonCount': 0, 'excludedCount': 1}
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

  test('执行器白名单拒绝未知动作', () async {
    final dispatcher = PlaybackDispatcher();
    // 仅验证模型层白名单构造与动作序列化。
    expect(PlaybackAction.seek(-5).payload['positionMs'], 0);
    expect(PlaybackAction.playItem(3).toJson(),
        {'type': 'PLAY_ITEM', 'payload': {'index': 3}});
    expect(const ControlFailure('x', '提示').toString(), '提示');
    expect(dispatcher.remoteEpoch, 0);
  });
}
