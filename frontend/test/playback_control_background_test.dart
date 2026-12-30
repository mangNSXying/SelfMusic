import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/control/playback_control_provider.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/services/api_client.dart';
import 'package:selfmusic/services/log_buffer.dart';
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
      return _json({'data': {'devices': [], 'serverTime': 1000}});
    }
    if (method == 'GET' && path.contains('/control/sessions/')) {
      return _json({
        'data': {'sessionId': 's1', 'kind': 'remote', 'state': 'active'}
      });
    }
    return _json({'data': {'ok': true, 'accepted': true, 'serverTime': 1000}});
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
      data: ResponseBody(controller.stream, 200,
          headers: {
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

Future<_Harness> _createHarness(WidgetTester tester) async {
  final h = _Harness();
  await tester.runAsync(() async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    final dir = await Directory.systemTemp.createTemp('selfmusic_bg_ctrl_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    h.direct = DirectSourceManager();
    await h.direct.init();
    h.player = PlayerProvider();
    h.player.loadOverride = (s, src) async {};
    await h.player.playQueue([_localSong()], source: _FakeSource());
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
  h.api.emit('ready', {'serverTime': 1000});
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 30));
  expect(h.control.connected, isTrue);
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  _testControlWidgets('生命周期/心跳/断流/重连日志完整，回前台触发重连', (tester) async {
    final h = await _createHarness(tester);
    h.control.start();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    expect(h.api.openCount, 1);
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
    expect(h.control.mode, PlaybackControlMode.local);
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
}
