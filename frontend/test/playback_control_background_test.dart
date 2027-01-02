import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/widgets.dart'
    show
        AppLifecycleState,
        BuildContext,
        Directionality,
        SizedBox,
        StatelessWidget,
        Text,
        TextDirection,
        VoidCallback,
        Widget;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/control/control_context.dart';
import 'package:selfmusic/control/control_models.dart';
import 'package:selfmusic/control/playback_ingress_gate.dart';
import 'package:selfmusic/control/playback_control_provider.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/services/api_client.dart';
import 'package:selfmusic/services/log_buffer.dart';
import 'package:selfmusic/services/secret_store.dart';
import 'package:selfmusic/services/server_settings.dart';
import 'package:sqlite3/open.dart';

DynamicLibrary _openOnLinux() {
  try {
    return DynamicLibrary.open('libsqlite3.so');
  } on ArgumentError {
    return DynamicLibrary.open('libsqlite3.so.0');
  }
}

class _FakePathProvider extends PathProviderPlatform {
  final String dir;
  _FakePathProvider(this.dir);
  @override
  Future<String> getApplicationSupportPath() async => dir;
  @override
  Future<String> getApplicationCachePath() async => dir;
}

class _MemStorage extends FlutterSecureStorage {
  final Map<String, String> store = {};
  @override
  Future<String?> read({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async =>
      store[key];
  @override
  Future<void> write({
    required String key,
    required String? value,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value == null || value.isEmpty) {
      store.remove(key);
    } else {
      store[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    store.remove(key);
  }
}

class _BgAdapter implements HttpClientAdapter {
  final requests = <String>[];

  static ResponseBody _json(Object body) => ResponseBody.fromString(
        jsonEncode(body),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    final method = options.method;
    requests.add('$method $path ${options.data ?? ''}');
    if (method == 'GET' && path.endsWith('/control/devices')) {
      return _json({
        'data': {'devices': [], 'serverTime': 1000}
      });
    }
    if (method == 'GET' && path.contains('/control/sessions/')) {
      return _json({
        'data': {'sessionId': 's1', 'kind': 'remote', 'state': 'active'}
      });
    }
    return _json({
      'data': {'ok': true, 'accepted': true, 'serverTime': 1000}
    });
  }

  @override
  void close({bool force = false}) {}
}

class _BgApi extends ApiClient {
  _BgApi(Dio dio, _MemStorage storage) : super(dio: dio, storage: storage);
  final controllers = <StreamController<Uint8List>>[];
  int openCount = 0;

  @override
  Future<Map<String, dynamic>?> fetchServerMeta() async => {
        'playbackControl': {
          'remoteControl': true,
          'handoff': true,
          'groupPlayback': true,
        },
        'serverTime': 1000,
      };

  @override
  Future<Response<ResponseBody>> openEventStream(String path) async {
    openCount++;
    final controller = StreamController<Uint8List>();
    controllers.add(controller);
    return Response<ResponseBody>(
      requestOptions: RequestOptions(path: path),
      statusCode: 200,
      data: ResponseBody(controller.stream, 200, headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      }),
    );
  }

  void emit(String event, Map<String, dynamic> data) {
    controllers.last.add(Uint8List.fromList(
        utf8.encode('event: $event\ndata: ${jsonEncode(data)}\n\n')));
  }
}

class _FakeServerSettings extends ServerSettings {
  _FakeServerSettings(this._baseUrl);
  final String _baseUrl;
  @override
  String get baseUrl => _baseUrl;
}

class _FakeSource extends MusicSource {
  @override
  String get key => 'webdav:bg';
  @override
  String get name => 'bg';
  @override
  SourceKind get kind => SourceKind.webdav;
  @override
  bool get supportsDirect => true;
  @override
  DirectStream? directStream(Song song) =>
      const DirectStream('https://example.com/a.mp3');
}

Song _localSong() => Song(
      id: 7,
      sourceKey: 'webdav:bg',
      title: '光年之外',
      artist: '邓紫棋',
      albumName: '光年之外',
      duration: 236,
      source: 'webdav',
      sourceRef: '/music/a.flac',
      fileSize: 10,
    );

class _Harness {
  late DirectSourceManager direct;
  late PlayerProvider player;
  late _BgApi api;
  late _BgAdapter adapter;
  late PlaybackControlProvider control;
}

Future<_Harness> _createHarness(WidgetTester tester,
    {Future<void> Function()? syncBaseline}) async {
  final h = _Harness();
  await tester.runAsync(() async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    final dir = await Directory.systemTemp.createTemp('selfmusic_bg_ctrl_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    h.direct = DirectSourceManager();
    h.direct.secrets = SecretStore(storage: _MemStorage());
    await h.direct.init();
    await h.direct.addWebdav(
      name: 'bg',
      baseUrl: 'https://example.com/dav',
      username: 'u',
      password: 'p',
    );
    final sourceKey = h.direct.index.listSources().single.key;
    await h.direct.index.upsertSongs([
      DirectSongRow(
        sourceKey: sourceKey,
        ref: '/music/a.flac',
        title: '光年之外',
        duration: 236,
        size: 10,
        mtime: 0,
      ),
      DirectSongRow(
        sourceKey: sourceKey,
        ref: '/music/b.flac',
        title: '晴天',
        duration: 236,
        size: 10,
        mtime: 0,
      ),
    ]);
    h.player = PlayerProvider();
    h.player.loadOverride = (s, src) async {};
    await h.player.playQueue([_localSong()],
        source: _FakeSource(), playlistUuid: 'pl-bg');
  });
  h.adapter = _BgAdapter();
  final dio = Dio(BaseOptions(baseUrl: 'https://example.test'));
  dio.httpClientAdapter = h.adapter;
  final storage = _MemStorage();
  h.api = _BgApi(dio, storage);
  await h.api.saveTokens(accessToken: 't', refreshToken: 'r', clientId: 'self');
  h.control = PlaybackControlProvider(
    api: h.api,
    serverSettings: _FakeServerSettings('https://example.test'),
    direct: h.direct,
    player: h.player,
    syncBaseline: syncBaseline,
  );
  return h;
}

Future<void> _disposeHarness(WidgetTester tester, _Harness h) async {
  h.control.dispose();
  h.player.dispose();
  h.direct.dispose();
  for (final c in h.api.controllers) {
    if (!c.isClosed) unawaited(c.close());
  }
  await tester.pump(const Duration(seconds: 3));
}

Future<void> _startAndReady(WidgetTester tester, _Harness h) async {
  h.control.start();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 30));
  expect(h.api.openCount, 1);
  // 本机队列绑定歌单后，生成的队列计划必须携带 playlistUuid，
  // 否则远端/续播装载后会因丢失歌单绑定而停止上报断点。
  expect(h.control.buildPlanForCurrentLocal().playlistUuid, 'pl-bg');
  h.api.emit('ready', {'serverTime': 1000});
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 30));
  expect(h.control.connected, isTrue);
}

QueuePlan _planWithPlaylist(String uuid, {bool withSecond = false}) =>
    buildLocalQueuePlan(
      songs: [
        _localSong(),
        if (withSecond)
          Song(
            id: 8,
            sourceKey: 'webdav:bg',
            title: '晴天',
            source: 'webdav',
            sourceRef: '/music/b.flac',
            fileSize: 10,
            duration: 236,
          ),
      ],
      currentIndex: 0,
      playMode: 'sequence',
      isPortable: (_) => true,
      playlistUuid: uuid,
    );

QueuePlan _unplayablePlan() => QueuePlan(
      portable: true,
      items: [
        QueuePlanItem(
          id: 'webdav:missing|/music/missing.flac',
          durationMs: 1000,
          songMap: {
            'sourceKey': 'webdav:missing',
            'sourceRef': '/music/missing.flac',
            'source': 'webdav',
            'title': '不可播',
          },
        ),
      ],
    );

Future<void> _flushEvents(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 40));
  // 事件处理里 await 的 Dio 假适配器与 unawaited 上报需要真实事件循环推进
  await tester
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 40));
}

void _testControlWidgets(
    String description, Future<void> Function(WidgetTester) body) {
  testWidgets(description, (tester) async {
    final originalDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      LogBuffer.instance.append('DEBUG', message ?? '');
    };
    try {
      await body(tester);
    } finally {
      debugPrint = originalDebugPrint;
    }
  });
}

class _ControlSubscriptionProbe extends StatelessWidget {
  const _ControlSubscriptionProbe({required this.onBuild});
  final VoidCallback onBuild;

  @override
  Widget build(BuildContext context) {
    onBuild();
    final state = selectPlaybackControl<(bool, bool)>(
      context,
      (c) => (c.isControllerView, c.isStandby),
      fallback: (false, false),
    );
    return Text('probe-${state.$1}-${state.$2}');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  _testControlWidgets('生命周期/心跳/断流/重连日志完整，回前台触发重连', (tester) async {
    final h = await _createHarness(tester);
    h.control.start();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    expect(h.api.openCount, 1);
    // 本机队列绑定歌单后，生成的队列计划必须携带 playlistUuid，
    // 否则远端/续播装载后会因丢失歌单绑定而停止上报断点。
    expect(h.control.buildPlanForCurrentLocal().playlistUuid, 'pl-bg');
    LogBuffer.instance.clear();
    h.api.emit('ready', {'serverTime': 1000});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    expect(LogBuffer.instance.recentLogs(), contains('stream ready'));

    h.api.emit('heartbeat', {'serverTime': 2000});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    var logs = LogBuffer.instance.recentLogs();
    expect(logs, contains('heartbeat n=1 serverTime=2000'));

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    logs = LogBuffer.instance.recentLogs();
    expect(logs, contains('lifecycle paused'));
    expect(logs, contains('lastHeartbeatAgoMs='));

    // 45s 无事件触发 idle_timeout，日志包含断流前最后事件与在线时长。
    await tester.pump(const Duration(seconds: 46));
    await tester.pump();
    logs = LogBuffer.instance.recentLogs();
    expect(logs, contains('control stream down: idle_timeout'));
    expect(logs, contains('lastEventAgoMs='));
    expect(logs, contains('connectedForMs='));

    final openedBefore = h.api.openCount;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(h.api.openCount, greaterThan(openedBefore));
    logs = LogBuffer.instance.recentLogs();
    expect(logs, contains('lifecycle resumed'));

    h.api.emit('ready', {'serverTime': 3000});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    logs = LogBuffer.instance.recentLogs();
    expect(logs, contains('reconnects='));
    expect(logs, contains('reconnectedAfterMs='));

    await _disposeHarness(tester, h);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  _testControlWidgets('被控端控制流断开超过6秒回本机保护并记录日志', (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);
    h.api.emit('session.attach', {
      'sessionId': 's1',
      'leaseEpoch': 4,
      'controller': {'deviceId': 'b', 'name': '客厅音箱', 'leaseEpoch': 4},
      'serverTime': 1000,
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    expect(h.control.mode, PlaybackControlMode.remoteTarget);

    LogBuffer.instance.clear();
    await tester.pump(const Duration(seconds: 46));
    await tester.pump();
    expect(LogBuffer.instance.recentLogs(),
        contains('control stream down: idle_timeout'));

    await tester.pump(const Duration(seconds: 7));
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    await tester.pump(const Duration(milliseconds: 80));
    expect(h.control.mode, PlaybackControlMode.local);
    expect(h.player.playing, isFalse,
        reason: '被控端自身控制流断开超过 6s 默认停播');
    expect(LogBuffer.instance.recentLogs(),
        contains('control stream lost >6s while target'));

    await _disposeHarness(tester, h);
  });

  _testControlWidgets('控制端控制流断开超过36秒清理遥控会话并记录日志', (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);
    h.api.emit('session.snapshot', {
      'sessionId': 's1',
      'kind': 'remote',
      'state': 'active',
      'revision': 2,
      'stateVersion': 5,
      'queuePlan': {'portable': false, 'readable': true, 'items': []},
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 0,
        'playing': true,
        'rate': 1.0,
        'version': 0,
        'authority': 'output',
        'itemIndex': 0,
        'itemId': '',
        'itemCount': 0,
      },
      'playback': {'playing': true, 'positionMs': 0},
      'outputs': [
        {'deviceId': 'b', 'role': 'active', 'online': true},
      ],
      'controller': {'deviceId': 'self', 'name': '我的电脑', 'leaseEpoch': 3},
      'transfer': null,
      'group': {},
      'serverTime': 1000,
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    expect(h.control.mode, PlaybackControlMode.remoteController);

    LogBuffer.instance.clear();
    await tester.pump(const Duration(seconds: 46));
    await tester.pump();
    expect(LogBuffer.instance.recentLogs(),
        contains('control stream down: idle_timeout'));
    await tester.pump(const Duration(seconds: 37));
    expect(h.control.mode, PlaybackControlMode.local);
    expect(LogBuffer.instance.recentLogs(),
        contains('control stream lost >36s while controlling'));

    await _disposeHarness(tester, h);
  });

  _testControlWidgets('控制流45秒无任何事件触发idle_timeout日志', (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);
    LogBuffer.instance.clear();

    await tester.pump(const Duration(seconds: 46));
    final logs = LogBuffer.instance.recentLogs();
    expect(logs, contains('control stream down: idle_timeout'));
    expect(logs, contains('lastEventAgoMs='));

    await _disposeHarness(tester, h);
  });

  _testControlWidgets('本机模式入口放行；遥控/齐播走会话命令；被控目标本机操作立即夺回', (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);
    expect(h.control.breakpointMirrorSuspended, isFalse);

    // 本机模式：入口门放行（返回 false，由 PlayerProvider 继续执行本地动作），
    // 不向任何控制会话发命令
    h.adapter.requests.clear();
    var localRan = false;
    final localHandled = await h.control.interceptPlaybackCall(
      const LocalIngressRequest('toggle'),
      () async {
        localRan = true;
      },
    );
    expect(localHandled, isFalse);
    expect(localRan, isFalse, reason: '入口门放行时不代跑本地动作，由 PlayerProvider 执行');
    expect(
      h.adapter.requests
          .any((r) => r.contains('/control/sessions/s1/commands')),
      isFalse,
    );

    // 遥控控制端：本机播放操作转为对目标设备的会话命令，本机不再本地切换
    h.api.emit('session.snapshot', {
      'sessionId': 's1',
      'kind': 'remote',
      'state': 'active',
      'revision': 2,
      'stateVersion': 5,
      'queuePlan': {'portable': false, 'readable': true, 'items': []},
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 0,
        'playing': true,
        'rate': 1.0,
        'version': 0,
        'authority': 'output',
        'itemIndex': 0,
        'itemId': '',
        'itemCount': 0,
      },
      'playback': {'playing': true, 'positionMs': 0},
      'outputs': [
        {'deviceId': 'b', 'role': 'active', 'online': true},
      ],
      'controller': {'deviceId': 'self', 'name': '我的电脑', 'leaseEpoch': 3},
      'transfer': null,
      'group': {},
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(h.control.mode, PlaybackControlMode.remoteController);
    expect(h.control.breakpointMirrorSuspended, isTrue);
    h.adapter.requests.clear();
    localRan = false;
    final ctrlHandled =
        await tester.runAsync(() => h.control.interceptPlaybackCall(
              const LocalIngressRequest('toggle'),
              () async {
                localRan = true;
              },
            ));
    await _flushEvents(tester);
    expect(ctrlHandled, isTrue);
    expect(localRan, isFalse, reason: '控制端播放键不得再操作本机 PlayerProvider');
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/sessions/s1/commands') &&
          r.contains('PAUSE')),
      isTrue,
      reason: '遥控端播放键必须向会话发 PAUSE 命令',
    );

    // 控制端播放模式/系统停止也必须走会话命令，不改本机状态
    h.adapter.requests.clear();
    await tester.runAsync(() => h.player.requestSetMode(PlayMode.loopList));
    await _flushEvents(tester);
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/sessions/s1/commands') &&
          r.contains('SET_PLAY_MODE') &&
          r.contains('loopList')),
      isTrue,
    );
    expect(h.player.mode, isNot(PlayMode.loopList),
        reason: '控制端改模式不能直接改本机 PlayerProvider 的播放模式');
    h.adapter.requests.clear();
    await tester.runAsync(() => h.player.stopFromNotifier());
    await _flushEvents(tester);
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/sessions/s1/commands') &&
          r.contains('STOP')),
      isTrue,
    );

    // 被控目标：本机操作立即退出被控并上报 local-takeover
    h.api.emit('session.attach', {
      'sessionId': 's1',
      'kind': 'remote',
      'state': 'active',
      'leaseEpoch': 4,
      'controller': {'deviceId': 'b', 'name': '客厅音箱', 'leaseEpoch': 4},
      'outputs': [
        {'deviceId': 'self', 'role': 'active', 'online': true},
      ],
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(h.control.mode, PlaybackControlMode.remoteTarget);
    expect(h.control.breakpointMirrorSuspended, isTrue);
    h.adapter.requests.clear();
    localRan = false;
    final targetHandled =
        await tester.runAsync(() => h.control.interceptPlaybackCall(
              const LocalIngressRequest('toggle'),
              () async {
                localRan = true;
              },
            ));
    await _flushEvents(tester);
    expect(targetHandled, isTrue);
    expect(localRan, isTrue, reason: '被控端本机操作夺回后必须执行本地动作');
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/sessions/s1/local-takeover') &&
          r.contains('local_user')),
      isTrue,
    );
    expect(h.control.mode, PlaybackControlMode.local);
    expect(h.control.breakpointMirrorSuspended, isFalse);

    // 被控目标：系统媒体「停止」也属于本机操作，必须立即夺回
    h.api.emit('session.attach', {
      'sessionId': 's1',
      'kind': 'remote',
      'state': 'active',
      'leaseEpoch': 5,
      'controller': {'deviceId': 'b', 'name': '客厅音箱', 'leaseEpoch': 5},
      'outputs': [
        {'deviceId': 'self', 'role': 'active', 'online': true},
      ],
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(h.control.mode, PlaybackControlMode.remoteTarget);
    h.adapter.requests.clear();
    await tester.runAsync(() => h.player.stopFromNotifier());
    await _flushEvents(tester);
    expect(h.control.mode, PlaybackControlMode.local);
    expect(h.player.playing, isFalse);
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/sessions/s1/local-takeover') &&
          r.contains('local_user')),
      isTrue,
    );

    await _disposeHarness(tester, h);
  });

  _testControlWidgets('续播事件：prepare 校验 ready、commit 装载共享队列保留 playlistUuid',
      (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);

    final plan = _planWithPlaylist('pl-handoff');
    h.adapter.requests.clear();
    h.api.emit('handoff.prepare', {
      'transferId': 't1',
      'sessionId': 's1',
      'queuePlan': plan.toJson(),
      'currentIndex': 0,
      'positionMs': 1000,
      'playing': true,
      'playMode': 'sequence',
      'expiresAt': 0,
    });
    await _flushEvents(tester);
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/transfers/t1/result') &&
          r.contains('ready') &&
          r.contains('ok')),
      isTrue,
    );

    // 不可播计划：ready 必须上报 failed
    h.adapter.requests.clear();
    h.api.emit('handoff.prepare', {
      'transferId': 't2',
      'sessionId': 's1',
      'queuePlan': _unplayablePlan().toJson(),
      'currentIndex': 0,
      'positionMs': 0,
      'playing': true,
      'playMode': 'sequence',
      'expiresAt': 0,
    });
    await _flushEvents(tester);
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/transfers/t2/result') &&
          r.contains('ready') &&
          r.contains('failed')),
      isTrue,
    );

    // commit：目标端装载共享队列（playQueue 必须收到 playlistUuid，不能清空断点归属）
    h.adapter.requests.clear();
    h.api.emit('handoff.commit', {
      'transferId': 't1',
      'sessionId': 's1',
      'commitToken': 'tok-1',
      'queuePlan': plan.toJson(),
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 0,
        'playing': false,
        'rate': 1.0,
        'version': 1,
        'authority': 'coordinator',
        'itemIndex': 0,
        'itemId': plan.items.first.id,
        'itemCount': 1,
      },
      'currentIndex': 0,
      'positionMs': 0,
      'startPlaying': false,
      'playMode': 'sequence',
    });
    await _flushEvents(tester);
    await tester.pump(const Duration(milliseconds: 100));
    expect(h.player.current?.sourceRef, '/music/a.flac');
    expect(h.player.syncPlaylistUuid, 'pl-handoff');
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/transfers/t1/result') &&
          r.contains('started') &&
          r.contains('ok')),
      isTrue,
    );
    // 续播与播控解耦：目标端起播后保持本机模式，不进入被控/遥控。
    expect(h.control.mode, PlaybackControlMode.local);
    expect(h.control.isControllerView, isFalse);
    expect(h.player.hasControlSessionContext, isFalse,
        reason: '续播目标端应在起播后合并会话上下文并回到本机上下文');

    await _disposeHarness(tester, h);
  });

  _testControlWidgets('续播暂停进入待机保护，本机手动继续且不自动恢复', (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);
    expect(h.player.playing, isTrue);

    h.adapter.requests.clear();
    h.api.emit('handoff.pause', {
      'transferId': 't9',
      'sessionId': 's1',
      'queuePlan': _planWithPlaylist('pl-handoff').toJson(),
      'currentIndex': 0,
      'positionMs': 0,
      'playing': true,
      'playMode': 'sequence',
    });
    await _flushEvents(tester);
    expect(h.player.playing, isFalse);
    expect(h.control.isStandby, isTrue);
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/transfers/t9/result') &&
          r.contains('source_paused') &&
          r.contains('ok')),
      isTrue,
    );

    // 待机保护不会因时间流逝自动恢复本机出声（D2）
    await tester.pump(const Duration(seconds: 2));
    expect(h.player.playing, isFalse);
    expect(h.control.isStandby, isTrue);

    // 本机用户明确“继续在本机播放”才恢复，并撤销待机会话
    h.adapter.requests.clear();
    await tester.runAsync(() => h.control.resumeStandbyLocally());
    await _flushEvents(tester);
    expect(h.player.playing, isTrue);
    expect(h.control.isStandby, isFalse);
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/sessions/s1/local-takeover') &&
          r.contains('standby_resume')),
      isTrue,
    );

    await _disposeHarness(tester, h);
  });

  _testControlWidgets('播放到设备：队列计划保留所属歌单 playlistUuid', (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);
    const target = ControlDevice(
      clientId: 'b',
      name: '客厅音箱',
      online: true,
      allowRemote: true,
      capabilities: {'remoteControl'},
    );
    h.adapter.requests.clear();
    await tester.runAsync(() => h.control.playSongsToDevice(
          target,
          songs: [_localSong()],
          index: 0,
          playlistUuid: 'pl-from-list',
        ));
    await _flushEvents(tester);
    final posts = h.adapter.requests
        .where((r) => r.startsWith('POST /api/v1/control/sessions '))
        .toList();
    expect(posts, isNotEmpty);
    expect(
      posts.any((r) =>
          r.contains('playlistUuid') &&
          r.contains('pl-from-list') &&
          r.contains('start_queue')),
      isTrue,
      reason: '播放到设备必须沿用歌单绑定，目标端断点才能继续同步',
    );

    await _disposeHarness(tester, h);
  });

  _testControlWidgets('齐播事件：prepare-result 可播性校验；timeline 装载保留 playlistUuid',
      (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);

    final plan = _planWithPlaylist('pl-group', withSecond: true);
    h.adapter.requests.clear();
    h.api.emit('group.prepare', {
      'sessionId': 'g1',
      'queuePlan': plan.toJson(),
      'currentIndex': 0,
      'positionMs': 0,
    });
    await _flushEvents(tester);
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith(
              'POST /api/v1/control/sessions/g1/group/prepare-result') &&
          r.contains('ready: true')),
      isTrue,
    );

    h.adapter.requests.clear();
    h.api.emit('group.prepare', {
      'sessionId': 'g2',
      'queuePlan': _unplayablePlan().toJson(),
      'currentIndex': 0,
      'positionMs': 0,
    });
    await _flushEvents(tester);
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith(
              'POST /api/v1/control/sessions/g2/group/prepare-result') &&
          r.contains('ready: false') &&
          r.contains('没有本机可播放的曲目')),
      isTrue,
    );

    // 齐播成员收到快照与共享时间线：装载计划队列并保留 playlistUuid
    h.api.emit('session.snapshot', {
      'sessionId': 'g3',
      'kind': 'group',
      'state': 'active',
      'revision': 1,
      'stateVersion': 1,
      'queuePlan': plan.toJson(),
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 0,
        'playing': false,
        'rate': 1.0,
        'version': 1,
        'authority': 'coordinator',
        'itemIndex': 0,
        'itemId': plan.items.first.id,
        'itemCount': 2,
      },
      'playback': {'playing': false, 'positionMs': 0},
      'outputs': [
        {'deviceId': 'self', 'role': 'active', 'online': true},
        {'deviceId': 'other', 'role': 'active', 'online': true},
      ],
      'controller': {'deviceId': 'other', 'name': '客厅电脑', 'leaseEpoch': 1},
      'transfer': null,
      'group': {'active': true, 'playMode': 'sequence'},
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(h.control.mode, PlaybackControlMode.group);
    h.api.emit('group.timeline', {
      'sessionId': 'g3',
      'queuePlan': plan.toJson(),
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 0,
        'playing': false,
        'rate': 1.0,
        'version': 2,
        'authority': 'coordinator',
        'itemIndex': 0,
        'itemId': plan.items.first.id,
        'itemCount': 2,
      },
    });
    await _flushEvents(tester);
    await tester.pump(const Duration(milliseconds: 100));
    expect(h.player.queue.length, 2);
    expect(h.player.current?.sourceRef, '/music/a.flac');
    expect(h.player.syncPlaylistUuid, 'pl-group');

    await _disposeHarness(tester, h);
  });

  _testControlWidgets('齐播 arming：暂停装载并回报 armed，收到正式锚点时间线后才起播', (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);
    final plan = _planWithPlaylist('pl-arm', withSecond: true);
    h.adapter.requests.clear();
    h.api.emit('session.snapshot', {
      'sessionId': 'g-arm',
      'kind': 'group',
      'state': 'active',
      'revision': 1,
      'stateVersion': 1,
      'queuePlan': plan.toJson(),
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 0,
        'playing': false,
        'rate': 1.0,
        'version': 2,
        'authority': 'coordinator',
        'itemIndex': 0,
        'itemId': plan.items.first.id,
        'itemCount': 2,
        'phase': 'arming',
        'startPlaying': true,
      },
      'playback': {'playing': false, 'positionMs': 0},
      'outputs': [
        {'deviceId': 'self', 'role': 'active', 'online': true},
      ],
      'controller': {'deviceId': 'self', 'name': '我的电脑', 'leaseEpoch': 1},
      'transfer': null,
      'group': {'active': true, 'playMode': 'sequence'},
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    await tester.pump(const Duration(milliseconds: 100));
    expect(h.control.mode, PlaybackControlMode.group);
    expect(h.control.session?.timeline.isArming, isTrue);
    expect(h.control.displayPlaying, isTrue, reason: 'arming 阶段 UI 仍应显示期望的播放态');
    expect(h.player.current?.sourceRef, '/music/a.flac');
    expect(h.player.playing, isFalse, reason: '装载阶段不能提前出声');
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/sessions/g-arm/timeline/ack') &&
          r.contains('armed: true') &&
          r.contains('timelineVersion: 2')),
      isTrue,
      reason: '装载并定位完成必须回报 armed 与对应时间线版本',
    );

    // 正式时间线带未来锚点（测试里锚点已过）：队列已装载，立即按期望位置起播。
    h.api.emit('group.timeline', {
      'sessionId': 'g-arm',
      'queuePlan': plan.toJson(),
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 0,
        'playing': true,
        'rate': 1.0,
        'version': 3,
        'authority': 'coordinator',
        'itemIndex': 0,
        'itemId': plan.items.first.id,
        'itemCount': 2,
      },
    });
    await _flushEvents(tester);
    await tester.pump(const Duration(milliseconds: 100));
    expect(h.control.session?.timeline.isArming, isFalse);
    expect(h.control.session?.timeline.playing, isTrue);
    expect(h.player.playing, isTrue);
    expect(h.control.displayPlaying, isTrue);

    await _disposeHarness(tester, h);
  });

  _testControlWidgets('被控端断线默认停播；关闭设置后断线保持本机继续播放', (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);
    expect(h.player.playing, isTrue);
    expect(h.direct.settings.controlDisconnectStopTarget, isTrue);

    h.api.emit('session.attach', {
      'sessionId': 's1',
      'kind': 'remote',
      'state': 'active',
      'leaseEpoch': 1,
      'controller': {'deviceId': 'b', 'name': '客厅音箱', 'leaseEpoch': 1},
      'outputs': [
        {'deviceId': 'self', 'role': 'active', 'online': true},
      ],
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(h.control.mode, PlaybackControlMode.remoteTarget);
    expect(h.player.hasControlSessionContext, isTrue);
    h.adapter.requests.clear();
    h.control.onRemoteControlTrackCompleted();
    await _flushEvents(tester);
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/sessions/s1/events') &&
          r.contains('track_completed')),
      isTrue,
      reason: '被控端曲末只上报控制端，不自行决定下一首',
    );

    h.api.emit('control.released', {
      'sessionId': 's1',
      'reason': 'controller_lost',
      'byDeviceId': 'b',
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    await tester.pump(const Duration(milliseconds: 100));
    expect(h.control.mode, PlaybackControlMode.local);
    expect(h.player.playing, isFalse,
        reason: '默认设置：控制端断线时被控端停播');
    expect(h.player.hasControlSessionContext, isFalse);

    // 关闭设置后：断线退出被控但继续本机播放
    h.direct.settings.controlDisconnectStopTarget = false;
    Object? evaluate() {
      final p = h.player;
      return p.playing;
    }
    await tester.runAsync(() async {
      await h.player.runWithoutIngress(() async {
        if (!h.player.playing) await h.player.resumeFromNotifier();
      });
    });
    await _flushEvents(tester);
    expect(evaluate(), isTrue);

    h.api.emit('session.attach', {
      'sessionId': 's2',
      'kind': 'remote',
      'state': 'active',
      'leaseEpoch': 1,
      'controller': {'deviceId': 'b', 'name': '客厅音箱', 'leaseEpoch': 1},
      'outputs': [
        {'deviceId': 'self', 'role': 'active', 'online': true},
      ],
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(h.control.mode, PlaybackControlMode.remoteTarget);
    h.api.emit('control.released', {
      'sessionId': 's2',
      'reason': 'lease_expired',
      'byDeviceId': 'b',
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    await tester.pump(const Duration(milliseconds: 100));
    expect(h.control.mode, PlaybackControlMode.local);
    expect(h.player.playing, isTrue,
        reason: '关闭设置：断线退出被控后保持本机播放');

    await _disposeHarness(tester, h);
  });

  _testControlWidgets('遥控控制端计算预载与下一首并通过显式指令下发给被控端', (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);
    final plan = _planWithPlaylist('pl-remote', withSecond: true);

    h.api.emit('session.snapshot', {
      'sessionId': 'r1',
      'kind': 'remote',
      'state': 'active',
      'revision': 1,
      'stateVersion': 1,
      'queuePlan': plan.toJson(),
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 0,
        'playing': true,
        'rate': 1.0,
        'version': 1,
        'authority': 'output',
        'itemIndex': 0,
        'itemId': plan.items.first.id,
        'itemCount': 2,
      },
      'playback': {'playing': true, 'positionMs': 0, 'currentIndex': 0},
      'outputs': [
        {'deviceId': 'b', 'role': 'active', 'online': true},
      ],
      'controller': {'deviceId': 'self', 'name': '我的电脑', 'leaseEpoch': 1},
      'transfer': null,
      'group': {},
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(h.control.mode, PlaybackControlMode.remoteController);
    h.adapter.requests.clear();
    h.api.emit('session.state', {
      'sessionId': 'r1',
      'state': 'active',
      'stateVersion': 2,
      'playback': {'playing': true, 'positionMs': 1000, 'currentIndex': 0},
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 0,
        'playing': true,
        'rate': 1.0,
        'version': 1,
        'authority': 'output',
        'itemIndex': 0,
        'itemId': plan.items.first.id,
        'itemCount': 2,
      },
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/sessions/r1/commands') &&
          r.contains('PREPARE_ITEM') &&
          r.contains('index: 1')),
      isTrue,
      reason: '控制端按普通播放逻辑提前计算并指令预载下一首',
    );

    h.adapter.requests.clear();
    h.api.emit('session.event', {
      'sessionId': 'r1',
      'deviceId': 'b',
      'type': 'track_completed',
      'itemId': plan.items.first.id,
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/sessions/r1/commands') &&
          r.contains('PLAY_ITEM') &&
          r.contains('index: 1') &&
          r.contains('pushHistory: true')),
      isTrue,
      reason: '被控端曲末上报后，由控制端显式下发下一首指令并记录会话历史',
    );
    expect(
      h.player.current?.sourceRef,
      '/music/a.flac',
      reason: '控制端本身不切歌，只下发指令',
    );

    await _disposeHarness(tester, h);
  });

  _testControlWidgets('遥控目标音量：读取状态并通过 SET_VOLUME 下发与静音', (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);

    h.api.emit('session.snapshot', {
      'sessionId': 'r-vol',
      'kind': 'remote',
      'state': 'active',
      'revision': 1,
      'stateVersion': 1,
      'queuePlan': {},
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 0,
        'playing': false,
        'rate': 1.0,
        'version': 0,
        'authority': 'output',
        'itemIndex': 0,
        'itemId': '',
        'itemCount': 0,
      },
      'playback': {'playing': false, 'appVolume': 42},
      'outputs': [
        {'deviceId': 'b', 'role': 'active', 'online': true},
      ],
      'controller': {'deviceId': 'self', 'name': '我的电脑', 'leaseEpoch': 1},
      'transfer': null,
      'group': {},
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(h.control.mode, PlaybackControlMode.remoteController);
    expect(h.control.remoteTargetVolume, 42);

    h.adapter.requests.clear();
    await tester.runAsync(() async {
      await h.control.setRemoteVolume(35);
    });
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/sessions/r-vol/commands') &&
          r.contains('SET_VOLUME') &&
          r.contains('volume: 35')),
      isTrue,
      reason: '拖动远程音量应下发 SET_VOLUME 命令',
    );

    h.api.emit('session.state', {
      'sessionId': 'r-vol',
      'state': 'active',
      'stateVersion': 2,
      'playback': {'playing': false, 'appVolume': 35},
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 0,
        'playing': false,
        'rate': 1.0,
        'version': 0,
        'authority': 'output',
        'itemIndex': 0,
        'itemId': '',
        'itemCount': 0,
      },
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(h.control.remoteTargetVolume, 35);

    h.adapter.requests.clear();
    await tester.runAsync(() async {
      await h.control.toggleRemoteVolumeMute();
    });
    expect(
      h.adapter.requests.any((r) =>
          r.contains('SET_VOLUME') && r.contains('volume: 0')),
      isTrue,
      reason: '静音应把目标端音量调到 0',
    );

    await _disposeHarness(tester, h);
  });

  _testControlWidgets('被控端收到 SET_VOLUME 调整本机音量并回报状态', (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);

    h.api.emit('session.attach', {
      'sessionId': 's-vol-target',
      'kind': 'remote',
      'state': 'active',
      'leaseEpoch': 1,
      'controller': {'deviceId': 'b', 'name': '客厅音箱', 'leaseEpoch': 1},
      'outputs': [
        {'deviceId': 'self', 'role': 'active', 'online': true},
      ],
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(h.control.mode, PlaybackControlMode.remoteTarget);

    h.adapter.requests.clear();
    h.api.emit('command', {
      'sessionId': 's-vol-target',
      'commandId': 'vol-1',
      'leaseEpoch': 1,
      'type': 'SET_VOLUME',
      'payload': {'volume': 37},
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(h.player.appVolume, 37);
    expect(
      h.adapter.requests.any((r) =>
          r.contains('/commands/vol-1/result') && r.contains('applied')),
      isTrue,
    );
    expect(
      h.adapter.requests.any((r) =>
          r.contains('/sessions/s-vol-target/state') &&
          r.contains('appVolume: 37')),
      isTrue,
      reason: '被控端执行后应把本机应用音量回报给控制端',
    );

    await _disposeHarness(tester, h);
  });

  _testControlWidgets('续播源端不进入遥控模式：本端停播待机，完成后保持本机且不自动恢复', (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);
    expect(h.player.playing, isTrue);

    h.api.emit('session.snapshot', {
      'sessionId': 'h-local',
      'kind': 'handoff',
      'state': 'handoff',
      'revision': 1,
      'stateVersion': 1,
      'queuePlan': _planWithPlaylist('pl-handoff').toJson(),
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 0,
        'playing': true,
        'rate': 1.0,
        'version': 0,
        'authority': 'coordinator',
        'itemIndex': 0,
        'itemId': 'webdav:bg|/music/a.flac',
        'itemCount': 1,
      },
      'playback': {'playing': true, 'positionMs': 0},
      'outputs': [
        {'deviceId': 'self', 'role': 'active', 'online': true},
        {'deviceId': 'b', 'role': 'preparing', 'online': true},
      ],
      'controller': {'deviceId': 'self', 'name': '我的电脑', 'leaseEpoch': 1},
      'transfer': {
        'transferId': 't-local',
        'sessionId': 'h-local',
        'sourceDeviceId': 'self',
        'targetDeviceId': 'b',
        'phase': 'preparing',
        'expiresAt': 999999,
        'uncertain': false,
      },
      'group': {},
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(h.control.mode, PlaybackControlMode.local,
        reason: '本地发起的续播不应进入遥控模式/显示遥控中');
    expect(h.control.isControllerView, isFalse);
    expect(h.player.playing, isTrue, reason: '目标准备阶段源端照常播放');

    h.api.emit('handoff.pause', {
      'transferId': 't-local',
      'sessionId': 'h-local',
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(h.player.playing, isFalse);
    expect(h.control.mode, PlaybackControlMode.local);
    expect(h.control.isStandby, isTrue);

    h.api.emit('handoff.finalize', {
      'transferId': 't-local',
      'sessionId': 'h-local',
      'status': 'completed',
      'serverTime': 1000,
    });
    h.api.emit('session.ended', {
      'sessionId': 'h-local',
      'reason': 'handoff_completed',
      'byDeviceId': 'b',
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(h.control.mode, PlaybackControlMode.local);
    expect(h.control.isStandby, isFalse);
    expect(h.control.session, isNull);
    expect(h.player.playing, isFalse, reason: '续播完成后源端停播且不自动恢复');
    expect(h.adapter.requests.any((r) => r.contains('/session.attach')), isFalse);

    await _disposeHarness(tester, h);
  });

  _testControlWidgets('齐播控制端计算预载与自然下一首并通过群组指令下发', (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);
    final plan = _planWithPlaylist('pl-group-plan', withSecond: true);
    expect(plan.isPlaylistSpec, isTrue);
    h.adapter.requests.clear();
    h.api.emit('session.snapshot', {
      'sessionId': 'g-plan',
      'kind': 'group',
      'state': 'active',
      'revision': 1,
      'stateVersion': 1,
      'queuePlan': plan.toJson(),
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 0,
        'playing': true,
        'rate': 1.0,
        'version': 1,
        'authority': 'coordinator',
        'itemIndex': 0,
        'itemId': plan.items.first.id,
        'itemCount': 2,
      },
      'playback': {'playing': true, 'positionMs': 0},
      'outputs': [
        {'deviceId': 'self', 'role': 'active', 'online': true},
        {'deviceId': 'other', 'role': 'active', 'online': true},
      ],
      'controller': {'deviceId': 'self', 'name': '我的电脑', 'leaseEpoch': 1},
      'transfer': null,
      'group': {'active': true, 'playMode': 'sequence'},
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    await tester.pump(const Duration(milliseconds: 100));
    expect(h.control.mode, PlaybackControlMode.group);
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/sessions/g-plan/commands') &&
          r.contains('PREPARE_ITEM') &&
          r.contains('index: 1')),
      isFalse,
      reason: '起播关键窗口内暂不预载下一首，避免和起播抢资源',
    );
    // 稳定播放约 2 秒后再下发预载。
    await tester.pump(const Duration(milliseconds: 2200));
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/sessions/g-plan/commands') &&
          r.contains('PREPARE_ITEM') &&
          r.contains('index: 1')),
      isTrue,
      reason: '起播关键窗口结束后控制端计算并指令预载下一首',
    );

    h.adapter.requests.clear();
    h.api.emit('session.event', {
      'sessionId': 'g-plan',
      'deviceId': 'other',
      'type': 'track_completed',
      'itemId': plan.items.first.id,
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/sessions/g-plan/commands') &&
          r.contains('PLAY_ITEM') &&
          r.contains('index: 1')),
      isTrue,
      reason: '成员曲末上报后由控制端计算并显式下发下一首',
    );

    // 服务端下发下一首时间线后，控制端按新时间线继续规划。
    h.api.emit('group.timeline', {
      'sessionId': 'g-plan',
      'queuePlan': plan.toJson(),
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 0,
        'playing': true,
        'rate': 1.0,
        'version': 2,
        'authority': 'coordinator',
        'itemIndex': 1,
        'itemId': plan.items[1].id,
        'itemCount': 2,
      },
    });
    await _flushEvents(tester);
    await tester.pump(const Duration(milliseconds: 100));
    h.adapter.requests.clear();
    h.api.emit('session.event', {
      'sessionId': 'g-plan',
      'deviceId': 'other',
      'type': 'track_completed',
      'itemId': plan.items[1].id,
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/sessions/g-plan/commands') &&
          r.contains('PAUSE')),
      isTrue,
      reason: '顺序播放到队尾由控制端显式下发暂停，服务端 tick 不再自行推进',
    );

    await _disposeHarness(tester, h);
  });

  _testControlWidgets('齐播普通成员曲末上报成员事件，不本地推进共享队列', (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);
    final plan = _planWithPlaylist('pl-group-member', withSecond: true);
    h.adapter.requests.clear();
    h.api.emit('session.snapshot', {
      'sessionId': 'g-member',
      'kind': 'group',
      'state': 'active',
      'revision': 1,
      'stateVersion': 1,
      'queuePlan': plan.toJson(),
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 0,
        'playing': true,
        'rate': 1.0,
        'version': 1,
        'authority': 'coordinator',
        'itemIndex': 0,
        'itemId': plan.items.first.id,
        'itemCount': 2,
      },
      'playback': {'playing': true, 'positionMs': 0},
      'outputs': [
        {'deviceId': 'self', 'role': 'active', 'online': true},
        {'deviceId': 'other', 'role': 'active', 'online': true},
      ],
      'controller': {'deviceId': 'other', 'name': '客厅电脑', 'leaseEpoch': 1},
      'transfer': null,
      'group': {'active': true, 'playMode': 'sequence'},
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    await tester.pump(const Duration(milliseconds: 100));
    expect(h.control.mode, PlaybackControlMode.group);
    final before = h.player.current?.sourceRef;
    h.adapter.requests.clear();
    h.control.onGroupTimelineTrackCompleted();
    await _flushEvents(tester);
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/sessions/g-member/events') &&
          r.contains('track_completed') &&
          r.contains(plan.items.first.id)),
      isTrue,
      reason: '普通成员曲末只上报事件，等待控制端显式指令',
    );
    expect(h.player.current?.sourceRef, before,
        reason: '普通齐播成员不得在本地自行推进队列');

    await _disposeHarness(tester, h);
  });

  _testControlWidgets('续播/播控开始前触发一次基线同步', (tester) async {
    var syncCalls = 0;
    final h = await _createHarness(tester, syncBaseline: () async {
      syncCalls++;
    });
    await _startAndReady(tester, h);
    expect(syncCalls, 0);

    final plan = _planWithPlaylist('pl-handoff');
    h.adapter.requests.clear();
    h.api.emit('handoff.prepare', {
      'transferId': 't-sync',
      'sessionId': 's1',
      'queuePlan': plan.toJson(),
      'currentIndex': 0,
      'positionMs': 0,
      'playing': true,
      'playMode': 'sequence',
      'expiresAt': 0,
    });
    await _flushEvents(tester);
    expect(syncCalls, 1);
    expect(
      h.adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/transfers/t-sync/result') &&
          r.contains('ready') &&
          r.contains('ok')),
      isTrue,
    );

    await _disposeHarness(tester, h);
  });

  _testControlWidgets('齐播成员同步只触发成员状态通知，不触发全局 UI 通知',
      (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);
    final plan = _planWithPlaylist('pl-sync', withSecond: true);
    h.api.emit('session.snapshot', {
      'sessionId': 'g-sync',
      'kind': 'group',
      'state': 'active',
      'revision': 1,
      'stateVersion': 1,
      'queuePlan': plan.toJson(),
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 0,
        'playing': false,
        'rate': 1.0,
        'version': 1,
        'authority': 'coordinator',
        'itemIndex': 0,
        'itemId': plan.items.first.id,
        'itemCount': 2,
      },
      'playback': {'playing': false, 'positionMs': 0},
      'outputs': [
        {'deviceId': 'other', 'role': 'active', 'online': true},
      ],
      'controller': {'deviceId': 'self', 'name': '我的电脑', 'leaseEpoch': 1},
      'transfer': null,
      'group': {'active': true, 'playMode': 'sequence'},
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    await tester.pump(const Duration(milliseconds: 100));
    expect(h.control.mode, PlaybackControlMode.group);

    var globalNotifies = 0;
    var memberNotifies = 0;
    void onGlobal() => globalNotifies++;
    void onMember() => memberNotifies++;
    h.control.addListener(onGlobal);
    h.control.groupMemberRevision.addListener(onMember);

    Map<String, dynamic> sync({
      required double driftMs,
      String health = 'ok',
      int version = 1,
    }) =>
        {
          'sessionId': 'g-sync',
          'deviceId': 'other',
          'timelineVersion': version,
          'driftMs': driftMs,
          'health': health,
          'serverTime': 2000,
        };

    h.api.emit('member.sync', sync(driftMs: 12.5, health: 'resync'));
    await _flushEvents(tester);
    expect(memberNotifies, 1);
    expect(globalNotifies, 0, reason: '成员 ack 不应触发播放页等全局 UI 通知');
    final out = h.control.session!.outputOf('other')!;
    expect(out.driftMs, 12.5);
    expect(out.health, 'resync');

    // 相同 ack 重发不产生任何通知。
    h.api.emit('member.sync', sync(driftMs: 12.5, health: 'resync'));
    await _flushEvents(tester);
    expect(memberNotifies, 1);
    expect(globalNotifies, 0);

    // 仅漂移量变化仍只走成员状态通知。
    h.api.emit('member.sync', sync(driftMs: 20.0, health: 'resync'));
    await _flushEvents(tester);
    expect(memberNotifies, 2);
    expect(globalNotifies, 0);
    expect(h.control.session!.outputOf('other')!.driftMs, 20.0);

    h.control.removeListener(onGlobal);
    h.control.groupMemberRevision.removeListener(onMember);
    await _disposeHarness(tester, h);
  });

  _testControlWidgets('设备 presence 仅摘要易变字段变化不触发全局通知', (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);

    Map<String, dynamic> device({
      required int positionMs,
      required int updatedAt,
      String title = '歌曲A',
      bool online = true,
    }) =>
        {
          'clientId': 'b',
          'name': '客厅音箱',
          'platform': 'windows',
          'online': online,
          'allowRemote': true,
          'capabilities': ['remoteControl', 'handoff', 'groupPlayback'],
          'playback': {
            'playing': true,
            'positionMs': positionMs,
            'updatedAt': updatedAt,
            'song': {'title': title},
          },
        };

    h.api.emit('device.presence', {
      'devices': [device(positionMs: 1000, updatedAt: 1)],
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    expect(h.control.deviceById('b')?.playingTitle, '歌曲A');
    expect(h.control.hasControllableDevice, isTrue);

    var globalNotifies = 0;
    void onGlobal() => globalNotifies++;
    h.control.addListener(onGlobal);

    h.api.emit('device.presence', {
      'devices': [device(positionMs: 5000, updatedAt: 2)],
      'serverTime': 2000,
    });
    await _flushEvents(tester);
    expect(globalNotifies, 0, reason: '仅 positionMs/updatedAt 变化不应触发全局通知');
    expect(h.control.deviceById('b')?.playback['positionMs'], 5000,
        reason: '内部摘要仍应更新，供下次打开设备面板使用');

    h.api.emit('device.presence', {
      'devices': [device(positionMs: 6000, updatedAt: 3, title: '歌曲B')],
      'serverTime': 3000,
    });
    await _flushEvents(tester);
    expect(globalNotifies, 1);
    expect(h.control.deviceById('b')?.playingTitle, '歌曲B');

    h.api.emit('device.presence', {
      'devices': [device(positionMs: 7000, updatedAt: 4, title: '歌曲B', online: false)],
      'serverTime': 4000,
    });
    await _flushEvents(tester);
    expect(globalNotifies, 2);
    expect(h.control.deviceById('b')?.online, isFalse);
    expect(h.control.hasControllableDevice, isFalse);

    h.control.removeListener(onGlobal);
    await _disposeHarness(tester, h);
  });

  _testControlWidgets('被控状态心跳仅位置变化不触发全局通知', (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);
    final plan = _planWithPlaylist('pl-state', withSecond: true);
    final songMap = plan.items.first.songMap;

    Map<String, dynamic> playback(int pos, {bool playing = true}) => {
          'playing': playing,
          'positionMs': pos,
          'durationMs': 236000,
          'currentIndex': 0,
          'song': songMap,
        };

    Map<String, dynamic> timeline({
      required int pos,
      required bool playing,
      int version = 1,
    }) =>
        {
          'anchorServerTimeMs': 1000 + pos,
          'positionMs': pos,
          'playing': playing,
          'rate': 1.0,
          'version': version,
          'authority': 'output',
          'itemIndex': 0,
          'itemId': plan.items.first.id,
          'itemCount': 2,
        };

    h.api.emit('session.snapshot', {
      'sessionId': 'r-state',
      'kind': 'remote',
      'state': 'active',
      'revision': 1,
      'stateVersion': 1,
      'queuePlan': plan.toJson(),
      'timeline': timeline(pos: 0, playing: true),
      'playback': playback(0),
      'outputs': [
        {'deviceId': 'b', 'role': 'active', 'online': true},
      ],
      'controller': {'deviceId': 'self', 'name': '我的电脑', 'leaseEpoch': 1},
      'transfer': null,
      'group': {},
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    await tester.pump(const Duration(milliseconds: 100));
    expect(h.control.mode, PlaybackControlMode.remoteController);

    var globalNotifies = 0;
    void onGlobal() => globalNotifies++;
    h.control.addListener(onGlobal);

    // 位置/锚点/stateVersion 变化（每秒状态上报）不广播全局 UI 重建。
    h.api.emit('session.state', {
      'sessionId': 'r-state',
      'state': 'active',
      'stateVersion': 2,
      'playback': playback(1200),
      'timeline': timeline(pos: 1200, playing: true, version: 5),
      'queuePlan': plan.toJson(),
      'queuePlanUpdated': true,
      'serverTime': 2200,
    });
    await _flushEvents(tester);
    expect(globalNotifies, 0);

    // 可见播放态变化仍正常通知。
    h.api.emit('session.state', {
      'sessionId': 'r-state',
      'state': 'active',
      'stateVersion': 3,
      'playback': playback(1300, playing: false),
      'timeline': timeline(pos: 1300, playing: false, version: 6),
      'queuePlan': plan.toJson(),
      'queuePlanUpdated': true,
      'serverTime': 2300,
    });
    await _flushEvents(tester);
    expect(globalNotifies, 1);
    expect(h.control.displayPlaying, isFalse);

    h.control.removeListener(onGlobal);
    await _disposeHarness(tester, h);
  });

  _testControlWidgets('播控按字段订阅：无关全局通知不重建，相关切片变化才重建',
      (tester) async {
    final h = await _createHarness(tester);
    await _startAndReady(tester, h);

    var builds = 0;
    await tester.pumpWidget(
      ChangeNotifierProvider<PlaybackControlProvider>.value(
        value: h.control,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: _ControlSubscriptionProbe(onBuild: () => builds++),
        ),
      ),
    );
    expect(builds, 1);
    await tester.pump();
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump();
    builds = 0;
    expect(find.text('probe-false-false'), findsOneWidget);

    // 可见设备变化会触发 provider 全局通知，但探针未订阅该字段 → 不重建。
    h.api.emit('device.presence', {
      'devices': [
        {
          'clientId': 'b',
          'name': '客厅音箱',
          'platform': 'windows',
          'online': true,
          'allowRemote': true,
          'capabilities': ['remoteControl', 'handoff', 'groupPlayback'],
          'playback': {'playing': true},
        },
      ],
      'serverTime': 2000,
    });
    await _flushEvents(tester);
    expect(h.control.deviceById('b'), isNotNull);
    expect(builds, 0, reason: '无关全局通知不应重建按字段订阅的组件');

    // 订阅切片变化（进入遥控视图）才重建。
    final plan = _planWithPlaylist('pl-selector', withSecond: true);
    h.api.emit('session.snapshot', {
      'sessionId': 'r-selector',
      'kind': 'remote',
      'state': 'active',
      'revision': 1,
      'stateVersion': 1,
      'queuePlan': plan.toJson(),
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 0,
        'playing': false,
        'rate': 1.0,
        'version': 1,
        'authority': 'output',
        'itemIndex': 0,
        'itemId': plan.items.first.id,
        'itemCount': 2,
      },
      'playback': {'playing': false, 'positionMs': 0},
      'outputs': [
        {'deviceId': 'b', 'role': 'active', 'online': true},
      ],
      'controller': {'deviceId': 'self', 'name': '我的电脑', 'leaseEpoch': 1},
      'transfer': null,
      'group': {},
      'serverTime': 1000,
    });
    await _flushEvents(tester);
    await tester.pump(const Duration(milliseconds: 100));
    expect(builds, greaterThan(0));
    expect(find.text('probe-true-false'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await _disposeHarness(tester, h);
  });
}
