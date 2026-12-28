import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/providers/playlists_provider.dart';
import 'package:selfmusic/screens/player/player_screen.dart';
import 'package:selfmusic/layout/sidebar.dart';
import 'package:selfmusic/theme/theme_provider.dart';
import 'package:sqlite3/open.dart';
import 'package:wakelock_plus_platform_interface/wakelock_plus_platform_interface.dart';

/// 播放页歌单页侧栏按钮：点击打开非常驻侧栏抽屉，选中项会关闭抽屉并离开播放页。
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

class _FakeWakelock extends WakelockPlusPlatformInterface {
  @override
  Future<void> toggle({required bool enable}) async {}
  @override
  Future<bool> get enabled async => false;
}

class _FakeSource extends MusicSource {
  @override
  String get key => 'webdav:sidebar';
  @override
  String get name => 'sidebar';
  @override
  SourceKind get kind => SourceKind.webdav;
  @override
  bool get supportsDirect => true;
  @override
  DirectStream? directStream(Song song) =>
      const DirectStream('https://example.com/a.mp3');
}

Song _song() => Song(
      id: 0,
      sourceKey: 'webdav:sidebar',
      title: '测试曲目',
      source: 'webdav',
      sourceRef: 'a.mp3',
      fileSize: 0,
    );

class _Env {
  _Env(this.direct, this.player, this.playlists, this.nav, this.theme);
  final DirectSourceManager direct;
  final PlayerProvider player;
  final PlaylistsProvider playlists;
  final NavigationProvider nav;
  final ThemeProvider theme;

  Widget app() => MultiProvider(
        providers: [
          ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
          ChangeNotifierProvider<NavigationProvider>.value(value: nav),
          ChangeNotifierProvider<PlayerProvider>.value(value: player),
          ChangeNotifierProvider<PlaylistsProvider>.value(value: playlists),
          ChangeNotifierProvider<ThemeProvider>.value(value: theme),
        ],
        child: const MaterialApp(home: PlayerScreen()),
      );

  void dispose() {
    player.dispose();
    playlists.dispose();
    nav.dispose();
    direct.dispose();
    theme.dispose();
  }
}

Future<_Env> _env() async {
  open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
  final dir = await Directory.systemTemp.createTemp('selfmusic_playersidebar_');
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final direct = DirectSourceManager();
  await direct.init();
  final player = PlayerProvider();
  player.loadOverride = (s, src) async {};
  await player.playQueue([_song()], source: _FakeSource());
  final playlists = PlaylistsProvider(direct.playlists)..refresh();
  return _Env(direct, player, playlists, NavigationProvider(),
      ThemeProvider(autoLoad: false));
}

Future<void> _enterBandPage(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 900));
  await tester.fling(find.byType(PageView), const Offset(400, 0), 2000);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final savedWakelock = WakelockPlusPlatformInterface.instance;
  setUp(() => WakelockPlusPlatformInterface.instance = _FakeWakelock());
  tearDown(() => WakelockPlusPlatformInterface.instance = savedWakelock);

  testWidgets('竖屏歌单页：汉堡按钮打开抽屉，选中设置后收起并离开播放页', (tester) async {
    late final _Env env;
    await tester.runAsync(() async => env = await _env());
    addTearDown(env.dispose);
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(env.app());
    await tester.pump();
    await _enterBandPage(tester);

    expect(find.byIcon(Icons.menu), findsOneWidget);
    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    expect(find.byType(Sidebar), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('关于软件'));
    await tester.pumpAndSettle();
    expect(env.nav.playerView, isFalse);
    expect(env.nav.contentTop, isNotNull);
  });

  testWidgets('横屏歌单页：汉堡按钮打开抽屉不溢出', (tester) async {
    late final _Env env;
    await tester.runAsync(() async => env = await _env());
    addTearDown(env.dispose);
    tester.view.physicalSize = const Size(800, 360);
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(env.app());
    await tester.pump();
    await _enterBandPage(tester);

    expect(find.byIcon(Icons.menu), findsOneWidget);
    expect(find.byTooltip('回到内容页'), findsNothing);
    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    expect(find.byType(Sidebar), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
