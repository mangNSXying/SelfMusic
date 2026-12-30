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
import 'package:selfmusic/control/control_models.dart';
import 'package:selfmusic/control/playback_control_provider.dart';
import 'package:selfmusic/control/playback_executor.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/screens/player/player_now_playing.dart';
import 'package:selfmusic/services/api_client.dart';
import 'package:selfmusic/services/log_buffer.dart';
import 'package:selfmusic/services/server_settings.dart';
import 'package:selfmusic/widgets/playback_state_capsule.dart';
import 'package:selfmusic/widgets/row_action_button.dart';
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
  String? failContains;
  int failStatus = 500;

  static ResponseBody _json(Object body, {int status = 200}) =>
      ResponseBody.fromString(
        jsonEncode(body),
        status,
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
    if (failContains != null && path.contains(failContains!)) {
      return _json({'code': 50001, 'message': 'fake failure'}, status: failStatus);
    }
    if (method == 'GET' && path.endsWith('/control/devices')) {
      return _json({'data': {'devices': devices, 'serverTime': 1000}});
    }
    if (method == 'PUT' && path.endsWith('/control/device')) {
      return _json({'data': {'clientId': 'self', 'serverTime': 1000}});
    }
    if (method == 'GET' && path.contains('/control/sessions/')) {
      return _json({'data': {'sessionId': 's1', 'kind': 'remote', 'state': 'active'}});
    }
    return _json({'data': {'ok': true, 'accepted': true, 'serverTime': 1000}});
  }

  @override
  void close({bool force = false}) {}
}

class _UiApi extends ApiClient {
  _UiApi(Dio dio, _MemStorage storage) : super(dio: dio, storage: storage);
  final StreamController<Uint8List> sse = StreamController<Uint8List>();
  int streams = 0;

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
    streams++;
    return Response<ResponseBody>(
      requestOptions: RequestOptions(path: path),
      statusCode: 200,
      data: ResponseBody(sse.stream, 200,
          headers: {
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
        {String platform = 'windows',
        bool playing = false,
        bool online = true}) =>
    {
      'clientId': id,
      'name': name,
      'platform': platform,
      'online': online,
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
        'song': {
          'id': 8,
          'sourceKey': 'webdav:ui',
          'sourceRef': '/music/a.flac',
          'title': '光年之外',
          'artist': '邓紫棋',
          'duration': 236,
        },
      },
      'outputs': [
        {'deviceId': 'b', 'role': 'active', 'online': true},
      ],
      'controller': {
        'deviceId': controllerId,
        'name': controllerId == 'self' ? '我的电脑' : '客厅电脑',
        'leaseEpoch': 3,
      },
      'transfer': null,
      'group': {},
      'serverTime': 1000,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('标题栏胶囊（非歌手栏、无下拉箭头）、被控面板与远端状态切换', (tester) async {
    late DirectSourceManager direct;
    late PlayerProvider player;
    late _UiApi api;
    late _FakeAdapter adapter;
    late PlaybackControlProvider control;

    await tester.runAsync(() async {
      open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
      final dir = await Directory.systemTemp.createTemp('selfmusic_ctrl_');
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
        _device('off', '离线音箱', online: false),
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
              child: SizedBox(
                width: 420,
                child: TitleBlock(player: player, direct: direct),
              ),
            ),
          ),
        ),
      ),
    );

    control.start();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    expect(api.streams, 1);

    api.emit('ready', {'serverTime': 1000});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    // 本机播放态：中性胶囊只在已配对且服务端声明能力时出现。
    expect(find.text('本机播放'), findsOneWidget);
    expect(find.byType(PlaybackStateCapsule), findsOneWidget);

    api.emit('device.presence', {
      'devices': adapter.devices,
      'serverTime': 1000,
    });
    api.emit('session.snapshot', _snapshot(controllerId: 'self'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));

    expect(find.text('遥控中'), findsOneWidget);
    final capsule = find.byType(PlaybackStateCapsule);
    expect(capsule, findsOneWidget);
    // 胶囊在歌名所在的标题行，而不是歌手栏。
    final titleRow = find.ancestor(of: capsule, matching: find.byType(Row)).first;
    expect(find.descendant(of: titleRow, matching: find.text('光年之外')), findsOneWidget);
    expect(find.descendant(of: titleRow, matching: find.text('邓紫棋')), findsNothing);
    // 胶囊内无倒三角/箭头图标。
    expect(find.descendant(of: capsule, matching: find.byType(Icon)), findsNothing);

    // 点击胶囊打开精简控制面板：三组小标题；当前遥控目标行的「退出」在播控列表内，
    // 勾选与底部「退出遥控」「停止播放」按钮都已移除。
    await tester.tap(capsule);
    await tester.pumpAndSettle();
    expect(find.text('播放设备'), findsOneWidget);
    expect(find.text('续播'), findsOneWidget);
    expect(find.text('播控'), findsOneWidget);
    expect(find.text('齐播'), findsOneWidget);
    expect(find.text('退出'), findsOneWidget);
    expect(find.text('退出遥控'), findsNothing);
    expect(find.text('停止播放'), findsNothing);
    expect(find.byIcon(Icons.check_rounded), findsNothing);
    expect(find.text('在这里继续'), findsOneWidget);
    // 离线设备不进入可操作列表，只在「N 台不可控」里折叠说明原因。
    expect(find.text('1 台不可控'), findsOneWidget);
    expect(find.text('离线音箱'), findsNothing);
    await tester.tap(find.text('1 台不可控'));
    await tester.pumpAndSettle();
    expect(find.text('不可控设备'), findsOneWidget);
    expect(find.text('离线音箱'), findsOneWidget);
    expect(find.text('离线'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    // 当前目标行的红色「退出」直接结束遥控关系并回到本机播放。
    final exitButton = find.widgetWithText(RowActionTextButton, '退出');
    expect(exitButton, findsOneWidget);
    expect(
      tester.widget<RowActionTextButton>(exitButton).color,
      Theme.of(tester.element(exitButton)).colorScheme.error,
    );
    await tester.tap(exitButton);
    await tester.pumpAndSettle();
    expect(find.text('本机播放'), findsOneWidget);
    expect(
      adapter.requests.any((r) =>
          r.startsWith('DELETE /api/v1/control/sessions/s1/lease')),
      isTrue,
    );

    // 目标端：同一会话变为其他设备遥控本机。
    api.emit('session.attach', {
      'sessionId': 's1',
      'leaseEpoch': 4,
      'controller': {'deviceId': 'b', 'name': '客厅音箱', 'leaseEpoch': 4},
      'serverTime': 1000,
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    expect(find.text('被控中'), findsOneWidget);

    // 被控面板：控制者名称一次 + 唯一主按钮。
    await tester.tap(find.byType(PlaybackStateCapsule));
    await tester.pumpAndSettle();
    expect(find.text('播放控制'), findsOneWidget);
    expect(find.text('客厅音箱'), findsOneWidget);
    expect(find.text('正在遥控本机'), findsOneWidget);
    expect(find.text('停止播放并拿回控制'), findsOneWidget);
    expect(find.text('续播'), findsNothing);

    await tester.tap(find.text('停止播放并拿回控制'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.text('本机播放'), findsOneWidget);
    expect(
      adapter.requests.any((r) =>
          r.startsWith('POST /api/v1/control/sessions/s1/local-takeover') &&
          r.contains('stop_take_back')),
      isTrue,
    );

    // 控制操作失败必须进入日志缓冲区的 ERROR 级别，不能静默吞掉。
    LogBuffer.instance.clear();
    adapter.failContains = '/control/sessions';
    await tester.runAsync(() async {
      await expectLater(
        control.startRemote(ControlDevice.fromJson(_device('b', '客厅音箱'))),
        throwsA(isA<ControlFailure>()),
      );
    });
    final failureLogs = LogBuffer.instance.recentLogs();
    expect(failureLogs, contains('[ERROR] [control]'));
    expect(failureLogs, contains('POST /sessions failed'));
    expect(failureLogs, contains('fake failure'));

    // 清掉控制流/心跳/状态摘要定时器，避免测试结束仍有挂起 Timer。
    control.dispose();
    player.dispose();
    direct.dispose();
    unawaited(api.sse.close());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('「接续到这里」行内文字按钮的字体与字号跟随主题', (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(useMaterial3: true, fontFamily: 'SelfMusicTestFont'),
      home: Scaffold(
        body: RowActionTextButton(
          label: '接续到这里',
          onPressed: () {},
        ),
      ),
    ));
    final button = tester.widget<TextButton>(
      find.widgetWithText(TextButton, '接续到这里'),
    );
    final resolved = button.style?.textStyle?.resolve({});
    final expected = Theme.of(tester.element(find.text('接续到这里')))
        .textTheme
        .labelLarge
        ?.copyWith(fontWeight: FontWeight.w500);
    expect(expected?.fontFamily, 'SelfMusicTestFont');
    expect(resolved?.fontFamily, expected?.fontFamily);
    expect(resolved?.fontSize, expected?.fontSize);
    expect(resolved?.fontWeight, FontWeight.w500);
  });
}
