import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/providers/playlists_provider.dart';
import 'package:selfmusic/screens/player/player_band.dart';
import 'package:selfmusic/screens/player/player_layouts.dart';
import 'package:selfmusic/screens/player/player_now_playing.dart';
import 'package:selfmusic/screens/player/player_screen.dart';
import 'package:selfmusic/services/api_client.dart';
import 'package:selfmusic/services/log_buffer.dart';
import 'package:selfmusic/services/server_settings.dart';
import 'package:selfmusic/shortcuts/shortcut_settings.dart';
import 'package:selfmusic/widgets/app_shortcuts.dart';
import 'package:selfmusic/widgets/app_volume_control.dart';
import 'package:selfmusic/widgets/draggable_sheet.dart';
import 'package:selfmusic/widgets/player_sheet_anim.dart';
import 'package:selfmusic/widgets/playback_device_sheet.dart';
import 'package:selfmusic/widgets/playback_state_capsule.dart';
import 'package:selfmusic/widgets/row_action_button.dart';
import 'package:sqlite3/open.dart';
import 'package:wakelock_plus_platform_interface/wakelock_plus_platform_interface.dart';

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
  String? failContains;
  int failStatus = 500;

  static Map<String, dynamic> _mapOf(Object? data) {
    if (data is Map) {
      return data.map((k, v) => MapEntry(k.toString(), v));
    }
    return const <String, dynamic>{};
  }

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
        'data': _groupSnapshot(
            prepared: true, ids: groupPrepareIds, active: true)
      });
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

class _FakeWakelock extends WakelockPlusPlatformInterface {
  @override
  Future<void> toggle({required bool enable}) async {}
  @override
  Future<bool> get enabled async => false;
}

/// 为播放页手势测试提供 Root 持有的 PlayerSheetAnimator。
class _SheetAnimatorHost extends StatefulWidget {
  const _SheetAnimatorHost({required this.nav, required this.child});
  final NavigationProvider nav;
  final Widget child;

  @override
  State<_SheetAnimatorHost> createState() => _SheetAnimatorHostState();
}

class _SheetAnimatorHostState extends State<_SheetAnimatorHost>
    with TickerProviderStateMixin {
  late final PlayerSheetAnimator _anim;
  late final AppSheetLauncher _launcher;

  @override
  void initState() {
    super.initState();
    _anim = PlayerSheetAnimator(
      vsync: this,
      progress: widget.nav.playerProgress,
    );
    _launcher = AppSheetLauncher(vsync: this);
  }

  @override
  void dispose() {
    _launcher.dispose();
    _anim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Provider<PlayerSheetAnimator>.value(
        value: _anim,
        child: Provider<AppSheetLauncher>.value(
          value: _launcher,
          child: widget.child,
        ),
      );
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
    'controller': {
      'deviceId': 'self',
      'name': '我的电脑',
      'leaseEpoch': 3,
    },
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

  testWidgets('标题栏不再放状态胶囊入口；协同播放改为统一拖拽弹层', (tester) async {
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
        _device('idle', '书房电脑'),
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
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 420,
                    child: TitleBlock(player: player, direct: direct),
                  ),
                  Builder(
                    builder: (c) => TextButton(
                      onPressed: () => showPlaybackControlPanel(c),
                      child: const Text('open-collab'),
                    ),
                  ),
                ],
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
    // 标题行不再显示状态胶囊入口（状态改由迷你条胶囊与边界光晕表达）。
    expect(find.text('本机播放'), findsNothing);
    expect(find.byType(PlaybackStateCapsule), findsNothing);
    expect(find.text('光年之外'), findsWidgets);
    expect(find.text('邓紫棋'), findsWidgets);

    api.emit('device.presence', {
      'devices': adapter.devices,
      'serverTime': 1000,
    });
    api.emit('session.snapshot', _snapshot(controllerId: 'self'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));

    expect(find.text('遥控中'), findsNothing);
    expect(find.byType(PlaybackStateCapsule), findsNothing);
    expect(find.text('光年之外'), findsWidgets);
    expect(find.text('邓紫棋'), findsWidgets);

    // 统一拖拽弹层打开「协同播放」面板：头部有拖拽把手与关闭按钮；
    // 设备卡片替代旧「续播 / 播控 / 齐播」分组，一台设备只出现一次。
    await tester.tap(find.text('open-collab'));
    await tester.pumpAndSettle();
    expect(find.byType(DraggableScrollableSheet), findsOneWidget);
    expect(find.byKey(const ValueKey('app_sheet_handle')), findsOneWidget);
    expect(find.text('协同播放'), findsOneWidget);
    expect(find.text('续播'), findsNothing);
    expect(find.text('播控'), findsNothing);
    expect(find.text('齐播'), findsNothing);
    expect(find.byKey(const ValueKey('controlDeviceCard-self')), findsOneWidget);
    expect(find.byKey(const ValueKey('controlDeviceCard-b')), findsOneWidget);
    expect(find.byKey(const ValueKey('controlDeviceCard-idle')), findsOneWidget);
    expect(find.text('客厅音箱'), findsOneWidget);
    expect(find.text('退出'), findsOneWidget);
    expect(find.text('退出遥控'), findsNothing);
    expect(find.text('停止播放'), findsNothing);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('controlDeviceCard-self')),
        matching: find.text('接续到这里'),
      ),
      findsOneWidget,
    );
    // 空闲但在线设备同样可以直接遥控；当前目标卡片带远程音量控制。
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('controlDeviceCard-idle')),
        matching: find.text('遥控'),
      ),
      findsOneWidget,
    );
    expect(find.byType(RemoteVolumeSlider), findsOneWidget);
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

    // 弹层头部可拖拽调整高度（统一拖拽窗口语义）。
    final sheetTitle = find.descendant(
      of: find.byType(DraggableScrollableSheet),
      matching: find.text('协同播放'),
    );
    final beforeDrag = tester.getTopLeft(sheetTitle).dy;
    await tester.drag(sheetTitle, const Offset(0, -120));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(sheetTitle).dy, lessThan(beforeDrag),
        reason: '拖标题栏向上可把弹层拉高');
    expect(find.text('协同播放'), findsOneWidget);

    // 齐播功能挂在设备卡片上：点选设备后底部出现准备按钮，可取消选择。
    await tester.tap(find.descendant(
      of: find.byKey(const ValueKey('controlDeviceCard-idle')),
      matching: find.text('加入齐播'),
    ));
    await tester.pumpAndSettle();
    expect(find.text('已选齐播'), findsOneWidget);
    expect(find.text('准备齐播（2 台）'), findsOneWidget);
    expect(find.text('取消选择'), findsOneWidget);
    await tester.tap(find.text('取消选择'));
    await tester.pumpAndSettle();
    expect(find.text('加入齐播'), findsNWidgets(2));
    expect(find.text('准备齐播（2 台）'), findsNothing);
    // 关闭后重开回到普通设备列表。
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(DraggableScrollableSheet), findsNothing);
    await tester.tap(find.text('open-collab'));
    await tester.pumpAndSettle();
    expect(find.text('协同播放'), findsOneWidget);

    // 当前目标行的红色「退出」直接结束遥控关系并回到本机播放。
    final exitButton = find.widgetWithText(TextButton, '退出');
    expect(exitButton, findsOneWidget);
    expect(
      tester.widget<TextButton>(exitButton).style?.foregroundColor?.resolve({}),
      Theme.of(tester.element(exitButton)).colorScheme.error,
    );
    await tester.tap(exitButton);
    await tester.pumpAndSettle();
    expect(find.byType(DraggableScrollableSheet), findsNothing);
    expect(find.text('本机播放'), findsNothing);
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

    // 被控面板：同一个拖拽弹层壳，控制者名称一次 + 唯一主按钮。
    await tester.tap(find.text('open-collab'));
    await tester.pumpAndSettle();
    expect(find.byType(DraggableScrollableSheet), findsOneWidget);
    expect(find.text('播放控制'), findsOneWidget);
    expect(find.text('客厅音箱'), findsOneWidget);
    expect(find.text('正在遥控本机'), findsOneWidget);
    expect(find.text('停止播放并拿回控制'), findsOneWidget);
    expect(find.text('续播'), findsNothing);

    await tester.tap(find.text('停止播放并拿回控制'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.text('本机播放'), findsNothing);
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

  testWidgets('播放页左下角箭头/上划/C 键打开协同播放，下滑仍返回内容页', (tester) async {
    final savedWakelock = WakelockPlusPlatformInterface.instance;
    WakelockPlusPlatformInterface.instance = _FakeWakelock();
    addTearDown(() => WakelockPlusPlatformInterface.instance = savedWakelock);

    late DirectSourceManager direct;
    late PlayerProvider player;
    late _UiApi api;
    late _FakeAdapter adapter;
    late PlaybackControlProvider control;
    late NavigationProvider nav;
    late PlaylistsProvider playlists;
    late ShortcutSettings shortcutSettings;

    await tester.runAsync(() async {
      open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
      final dir = await Directory.systemTemp.createTemp('selfmusic_player_collab_');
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
    nav = NavigationProvider();
    playlists = PlaylistsProvider(direct.playlists);
    shortcutSettings = ShortcutSettings(direct.settings, primaryIsMeta: false);

    tester.view.physicalSize = const Size(420, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
          ChangeNotifierProvider<NavigationProvider>.value(value: nav),
          ChangeNotifierProvider<PlayerProvider>.value(value: player),
          ChangeNotifierProvider<PlaylistsProvider>.value(value: playlists),
          ChangeNotifierProvider<PlaybackControlProvider>.value(value: control),
          ChangeNotifierProvider<ShortcutSettings>.value(value: shortcutSettings),
        ],
        child: MaterialApp(
          home: _SheetAnimatorHost(
            nav: nav,
            child: const Stack(
              children: [
                AppSheetHost(),
                Positioned.fill(
                  child: AppShortcuts(
                    enableGlobalHotkeys: false,
                    child: PlayerScreen(),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    control.start();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));

    api.emit('ready', {'serverTime': 1000});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    expect(find.byType(CollaborationSheetButton), findsOneWidget);
    expect(find.byTooltip('协同播放'), findsOneWidget);
    expect(find.byType(PlaybackStateCapsule), findsNothing);
    final arrowRect = tester.getRect(find.byType(CollaborationSheetButton));
    expect(arrowRect.center.dx, lessThan(60), reason: '箭头位于播放页左下角');
    expect(arrowRect.bottom, greaterThan(740), reason: '箭头贴近底边且让出安全区');

    // 点击左下角箭头打开统一拖拽协同播放弹层。
    await tester.tap(find.byTooltip('协同播放'));
    await tester.pumpAndSettle();
    expect(find.byType(DraggableScrollableSheet), findsOneWidget);
    expect(find.text('协同播放'), findsOneWidget);
    expect(find.byKey(const ValueKey('app_sheet_handle')), findsOneWidget);
    expect(find.text('加入齐播'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(DraggableScrollableSheet), findsNothing);

    // 手指从下往上划：悬浮层跟手逐帧升起（未松手已可见并随手指继续上移）。
    final sheetSurface = find.byKey(const ValueKey('app_sheet_surface'));
    final drag = await tester.startGesture(
        tester.getCenter(find.byType(NowPlaying)));
    await drag.moveBy(const Offset(0, -30));
    await tester.pump();
    await drag.moveBy(const Offset(0, -60));
    await tester.pump();
    expect(sheetSurface, findsOneWidget,
        reason: '手指未松开，协同播放弹层应已随手指升起');
    final partialTop = tester.getTopLeft(sheetSurface).dy;
    expect(partialTop, greaterThan(300), reason: '此时弹层仅部分拉起');
    await drag.moveBy(const Offset(0, -100));
    await tester.pump();
    final afterTop = tester.getTopLeft(sheetSurface).dy;
    expect(partialTop - afterTop, closeTo(100, 2),
        reason: '1:1 跟手：手指上移 100，弹层应同步升起 100');
    // 总行程约弹层高度 1/3（低于旧 40% 阈值）松手也应吸附完全打开。
    await drag.up();
    await tester.pumpAndSettle();
    expect(find.byType(DraggableScrollableSheet), findsOneWidget);
    expect(find.text('协同播放'), findsOneWidget);
    expect(nav.playerView, isTrue, reason: '上划不应把播放页拉回内容页');
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();

    // 先下滑再回滑：方向已锁定为“回内容页”，反向不得拉起协同播放。
    final reverse = await tester.startGesture(
        tester.getCenter(find.byType(NowPlaying)));
    await reverse.moveBy(const Offset(0, 30));
    await tester.pump();
    await reverse.moveBy(const Offset(0, 90));
    await tester.pump();
    expect(nav.playerProgress.value, greaterThan(0.05),
        reason: '下滑已开始拖动播放页');
    await reverse.moveBy(const Offset(0, -220));
    await tester.pump();
    expect(sheetSurface, findsNothing,
        reason: '同一次手势反向回滑不得触发协同播放');
    await reverse.up();
    await tester.pumpAndSettle();
    expect(sheetSurface, findsNothing);
    expect(nav.playerView, isTrue);
    expect(nav.playerProgress.value, closeTo(0, 0.001),
        reason: '取消下滑后播放页回弹归位，不进入另一端动作');

    // 快捷键 C 双向切换：打开后再按一次关闭，再按打开。
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.pumpAndSettle();
    expect(find.byType(DraggableScrollableSheet), findsOneWidget);
    expect(find.text('协同播放'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.pumpAndSettle();
    expect(find.byType(DraggableScrollableSheet), findsNothing,
        reason: 'C 再次按下应关闭协同播放面板');
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.pumpAndSettle();
    expect(find.byType(DraggableScrollableSheet), findsOneWidget);
    // ESC 关闭协同播放面板，不应把播放页一起关掉。
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(DraggableScrollableSheet), findsNothing,
        reason: 'ESC 应关闭协同播放面板');
    expect(nav.playerView, isTrue, reason: 'ESC 只关闭弹层，不应离开播放页');

    // 向下滑动仍保留原有“返回内容页”行为。
    await tester.fling(find.byType(NowPlaying), const Offset(0, 300), 1200);
    await tester.pumpAndSettle();
    expect(nav.playerView, isFalse, reason: '下滑仍打开播放页关闭动画并返回内容页');

    // 宽屏横屏：左下角箭头同样可见，弹层居中限宽（沿用原面板宽度档位）。
    nav.openPlayer();
    tester.view.physicalSize = const Size(900, 500);
    await tester.pumpAndSettle();
    expect(find.byTooltip('协同播放'), findsOneWidget);
    await tester.tap(find.byTooltip('协同播放'));
    await tester.pumpAndSettle();
    expect(find.byType(DraggableScrollableSheet), findsOneWidget);
    final sheetWidth =
        tester.getSize(find.byType(DraggableScrollableSheet)).width;
    expect(sheetWidth, lessThanOrEqualTo(520.5),
        reason: '宽屏协同播放弹层居中限宽，不再全屏铺满');
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();

    // 宽屏双栏：左播放列下滑同样返回内容页（回归：曾因桌面布局未接手势而失效）。
    await tester.fling(
        find.byType(DesktopPlayerColumn), const Offset(0, 300), 1200);
    await tester.pumpAndSettle();
    expect(nav.playerView, isFalse,
        reason: '宽屏双栏左播放列下滑应关闭播放页返回内容页');

    await tester.pumpWidget(const SizedBox());
    control.dispose();
    shortcutSettings.dispose();
    playlists.dispose();
    player.dispose();
    nav.dispose();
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
