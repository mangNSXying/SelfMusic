import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/control/playback_control_provider.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/services/api_client.dart';
import 'package:selfmusic/services/server_settings.dart';
import 'package:selfmusic/widgets/playback_device_sheet.dart';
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

class _FakeAdapter implements HttpClientAdapter {
  final requests = <String>[];
  List<Map<String, dynamic>> devices = [];
  List<String> groupPrepareIds = [];

  static Map<String, dynamic> _mapOf(Object? data) {
    if (data is Map) {
      return data.map((k, v) => MapEntry(k.toString(), v));
    }
    return const <String, dynamic>{};
  }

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
        'data': {'devices': devices, 'serverTime': 1000}
      });
    }
    if (method == 'PUT' && path.endsWith('/control/device')) {
      return _json({
        'data': {'clientId': 'self', 'serverTime': 1000}
      });
    }
    if (method == 'POST' && path.endsWith('/control/sessions')) {
      final body = _mapOf(options.data);
      if (body['intent'] == 'group_prepare') {
        final ids = <String>['self'];
        final raw = body['memberDeviceIds'];
        if (raw is List) {
          for (final e in raw) {
            final id = e.toString();
            if (id != 'self' && !ids.contains(id)) ids.add(id);
          }
        }
        groupPrepareIds = ids;
        return _json({'data': _groupSnapshot(prepared: false, ids: ids)});
      }
    }
    if (method == 'POST' && path.endsWith('/group/start')) {
      return _json({
        'data':
            _groupSnapshot(prepared: true, ids: groupPrepareIds, active: true)
      });
    }
    return _json({
      'data': {'ok': true, 'accepted': true, 'serverTime': 1000}
    });
  }

  @override
  void close({bool force = false}) {}
}

class _UiApi extends ApiClient {
  _UiApi(Dio dio, _MemStorage storage) : super(dio: dio, storage: storage);
  final StreamController<Uint8List> sse = StreamController<Uint8List>();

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
    return Response<ResponseBody>(
      requestOptions: RequestOptions(path: path),
      statusCode: 200,
      data: ResponseBody(sse.stream, 200, headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      }),
    );
  }

  void emit(String event, Map<String, dynamic> data) {
    sse.add(Uint8List.fromList(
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
  String get key => 'webdav:ui';
  @override
  String get name => 'ui';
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
      sourceKey: 'webdav:ui',
      title: '光年之外',
      artist: '邓紫棋',
      albumName: '光年之外',
      duration: 236,
      source: 'webdav',
      sourceRef: '/music/a.flac',
      fileSize: 10,
    );

Map<String, dynamic> _device(String id, String name,
        {String platform = 'windows', bool playing = false}) =>
    {
      'clientId': id,
      'name': name,
      'platform': platform,
      'online': true,
      'allowRemote': true,
      'capabilities': ['remoteControl', 'handoff', 'groupPlayback'],
      'playback': {
        if (playing) 'playing': true,
      },
    };

Map<String, dynamic> _snapshot({required String controllerId}) => {
      'sessionId': 's1',
      'kind': 'remote',
      'state': 'active',
      'revision': 2,
      'stateVersion': 5,
      'queuePlan': {
        'portable': true,
        'readable': true,
        'playMode': 'sequence',
        'items': [
          {
            'id': 'webdav:ui|/music/a.flac',
            'durationMs': 236000,
            'song': {
              'id': 7,
              'sourceKey': 'webdav:ui',
              'sourceRef': '/music/a.flac',
              'title': '光年之外',
              'artist': '邓紫棋',
              'duration': 236,
            },
          }
        ],
      },
      'timeline': {
        'anchorServerTimeMs': 1000,
        'positionMs': 1000,
        'playing': true,
        'rate': 1.0,
        'version': 5,
        'authority': 'output',
        'itemIndex': 0,
        'itemId': 'webdav:ui|/music/a.flac',
        'itemCount': 1,
      },
      'playback': {
        'playing': true,
        'positionMs': 1000,
        'durationMs': 236000,
        'currentIndex': 0,
      },
      'outputs': [
        {'deviceId': 'b', 'role': 'active', 'online': true},
      ],
      'controller': {
        'deviceId': controllerId,
        'name': '我的电脑',
        'leaseEpoch': 3,
      },
      'transfer': null,
      'group': {},
      'serverTime': 1000,
    };

Map<String, dynamic> _groupSnapshot({
  required bool prepared,
  required List<String> ids,
  bool active = false,
}) {
  final base = _snapshot(controllerId: 'self');
  final members = ids.isEmpty ? const ['self', 'b'] : ids;
  return {
    ...base,
    'sessionId': 'g1',
    'kind': 'group',
    'state': active ? 'active' : 'preparing',
    'revision': 4,
    'outputs': [
      for (final id in members)
        {
          'deviceId': id,
          'role': active ? 'active' : (prepared ? 'ready' : 'preparing'),
          'online': true,
        }
    ],
    'group': active
        ? {
            'prepared': true,
            'preparing': false,
            'commonCount': 1,
            'excludedCount': 0,
            'active': true,
          }
        : {
            'prepared': prepared,
            'preparing': !prepared,
            'commonCount': prepared ? 1 : 0,
            'excludedCount': 0,
          },
    'timeline': {
      ...(base['timeline'] as Map<String, dynamic>),
      'authority': 'coordinator',
      'version': 25,
    },
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('准备齐播后自动进入齐播状态，不再保留开始齐播按钮', (tester) async {
    late DirectSourceManager direct;
    late PlayerProvider player;
    late _UiApi api;
    late _FakeAdapter adapter;
    late PlaybackControlProvider control;

    await tester.runAsync(() async {
      open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
      final dir = await Directory.systemTemp.createTemp('selfmusic_grp_ui_');
      PathProviderPlatform.instance = _FakePathProvider(dir.path);
      direct = DirectSourceManager();
      await direct.init();
      player = PlayerProvider();
      player.loadOverride = (s, src) async {};
      await player.playQueue([_localSong()], source: _FakeSource());
    });

    adapter = _FakeAdapter()
      ..devices = [
        _device('self', '我的电脑'),
        _device('b', '客厅音箱', playing: true),
      ];
    final dio = Dio(BaseOptions(baseUrl: 'https://example.test'));
    dio.httpClientAdapter = adapter;
    final storage = _MemStorage();
    api = _UiApi(dio, storage);
    await api.saveTokens(accessToken: 't', refreshToken: 'r', clientId: 'self');
    control = PlaybackControlProvider(
      api: api,
      serverSettings: _FakeServerSettings('https://example.test'),
      direct: direct,
      player: player,
    );

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
          ChangeNotifierProvider<PlayerProvider>.value(value: player),
          ChangeNotifierProvider<PlaybackControlProvider>.value(value: control),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (c) => TextButton(
                  onPressed: () => showPlaybackControlPanel(c),
                  child: const Text('open-collab'),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    control.start();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    api.emit('ready', {'serverTime': 1000});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    api.emit('device.presence', {
      'devices': adapter.devices,
      'serverTime': 1000,
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    api.emit('session.snapshot', _snapshot(controllerId: 'self'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));

    await tester.tap(find.text('open-collab'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('加入齐播'));
    await tester.pumpAndSettle();
    expect(find.text('准备齐播（2 台）'), findsOneWidget);
    expect(find.text('开始齐播'), findsNothing);

    await tester.tap(find.text('准备齐播（2 台）'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    expect(
      adapter.requests.any((r) => r.contains('group_prepare')),
      isTrue,
    );
    expect(find.textContaining('开始齐播'), findsNothing);
    expect(find.text('正在准备齐播…'), findsOneWidget);

    // 所有设备准备完成后自动发起 group/start，不展示「开始齐播」按钮或准备页。
    api.emit(
        'session.snapshot', _groupSnapshot(prepared: true, ids: ['self', 'b']));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    await tester.pump(const Duration(milliseconds: 30));
    expect(
      adapter.requests.any((r) => r.contains('/sessions/g1/group/start')),
      isTrue,
    );
    expect(find.textContaining('开始齐播'), findsNothing);
    expect(find.text('退出齐播'), findsOneWidget);
    expect(find.text('结束齐播'), findsOneWidget);

    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    control.dispose();
    player.dispose();
    direct.dispose();
    unawaited(api.sse.close());
    await tester.pump(const Duration(seconds: 3));
  });
}
