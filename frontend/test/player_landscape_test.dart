import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
import 'package:selfmusic/screens/player/player_layouts.dart';
import 'package:selfmusic/widgets/lyrics_content_fab.dart';
import 'package:selfmusic/widgets/lyrics_view.dart';
import 'package:sqlite3/open.dart';
import 'package:wakelock_plus_platform_interface/wakelock_plus_platform_interface.dart';

/// 横屏播放页布局回归：
/// - 手机三列左栏封面按剩余高度自适应收缩，矮屏不再 RenderFlex overflow
///   （旧实现把封面以外的高度写死为 150，低估实际固定内容 → 必溢 4px+）；
/// - 横屏铺满到屏幕底，底部系统手势条安全区不留占位空白（竖屏仍保留）。
///
/// 桌面测试宿主上 `Platform.isLinux` 为真，经 [PlayerScreen] 恒走桌面双栏
/// 分支，故三列布局直接挂载 [LandscapePlayer] 覆盖。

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
  String get key => 'webdav:land';
  @override
  String get name => 'land';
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
      sourceKey: 'webdav:land',
      title: '横屏测试曲目',
      artist: '测试歌手',
      albumName: '测试专辑',
      source: 'webdav',
      sourceRef: 'a.mp3',
      fileSize: 0,
    );

Future<DirectSourceManager> _openDirect() async {
  open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
  final dir = await Directory.systemTemp.createTemp('selfmusic_land_');
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final direct = DirectSourceManager();
  await direct.init();
  return direct;
}

/// 置入「正在播放」现场：不触真实装载（loadOverride），只为让
/// [PlayerProvider.hasCurrent] 成立，渲染三列播放布局。
Future<PlayerProvider> _playerWithCurrent() async {
  final p = PlayerProvider();
  p.loadOverride = (s, src) async {};
  await p.playQueue([_song()], source: _FakeSource());
  return p;
}

/// 当前焦点是否落在输入框内（与 player_screen 判定口径一致：TextField 的焦点
/// 挂在内部外层 Focus 上，沿祖先链找输入框）。
bool _focusIsTextInput() {
  final ctx = FocusManager.instance.primaryFocus?.context;
  if (ctx == null) return false;
  if (ctx.widget is EditableText) return true;
  if (ctx.findAncestorWidgetOfExactType<EditableText>() != null) return true;
  return ctx.findAncestorWidgetOfExactType<TextField>() != null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final savedWakelock = WakelockPlusPlatformInterface.instance;
  setUp(() => WakelockPlusPlatformInterface.instance = _FakeWakelock());
  tearDown(() => WakelockPlusPlatformInterface.instance = savedWakelock);

  test('横屏布局分流：桌面平台恒双栏；手机窄横屏三列；超宽屏双栏', () {
    // 手机横屏（窄屏）：三列紧凑。
    expect(useDesktopLandscape(const Size(800, 480), isDesktopPlatform: false),
        isFalse);
    // 桌面平台即使窗口不长：双栏居中。
    expect(useDesktopLandscape(const Size(800, 480), isDesktopPlatform: true),
        isTrue);
    // 超宽屏（大平板横屏，Android）：双栏。
    expect(useDesktopLandscape(const Size(1440, 900), isDesktopPlatform: false),
        isTrue);
    // 临界值 1000。
    expect(useDesktopLandscape(const Size(999, 600), isDesktopPlatform: false),
        isFalse);
    expect(useDesktopLandscape(const Size(1000, 600), isDesktopPlatform: false),
        isTrue);
  });

  testWidgets('手机横屏三列：封面自适应收缩，底部不溢出', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    tester.view.physicalSize = const Size(800, 360);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
          ],
          child: Scaffold(
            body: LandscapePlayer(
              player: player,
              direct: direct,
              cs: ColorScheme.fromSeed(seedColor: Colors.teal),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // 修复前：写死的固定高度预算（150 < 实际 ~154）让左栏必溢 4px+。
    expect(tester.takeException(), isNull,
        reason: '手机横屏左栏不得 RenderFlex overflow');

    final slider = find.byType(Slider);
    expect(slider, findsOneWidget);
    // 进度条贴着左栏底边（padding 10），说明固定行之外的空间全给了封面，
    // 三列恰好放满一屏而不是溢出/滚动。
    final bottom = tester.getBottomLeft(slider).dy;
    expect(bottom, closeTo(350, 1));
    expect(bottom, lessThanOrEqualTo(360));
  });

  testWidgets('横屏播放页铺满到屏幕底：底部系统安全区不占位', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    // 桌面测试宿主走双栏分支。宽度取 800：既考察底部安全区口径，也覆盖
    // 左栏被 clamp 到最小宽 320 时控制行（~302 > 280）的横向溢出回归。
    tester.view.physicalSize = const Size(800, 360);
    tester.view.devicePixelRatio = 1.0;
    // 模拟状态栏 24 / 手势条 24：横屏只让出顶部，底边不再留白。
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<NavigationProvider>(
                create: (_) => NavigationProvider()),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
            ChangeNotifierProvider<PlaylistsProvider>(
                create: (_) => PlaylistsProvider(direct.playlists)),
          ],
          child: const PlayerScreen(),
        ),
      ),
    );
    await tester.pump();

    expect(tester.takeException(), isNull);
    // 修复前：SafeArea 连底边一起让出 → 高 312（360-24-24），底部一条空白；
    // 修复后仅顶部 24 让位 → 336。
    expect(tester.getSize(find.byType(PageView)).height, closeTo(336, 0.5));

    // 卸载以取消播放页控件自动隐藏 Timer。
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('手机横屏分栏：左歌单右播放同显，不溢出', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    tester.view.physicalSize = const Size(800, 360);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
          ],
          child: Scaffold(
            body: LandscapePlaylistSplit(
              player: player,
              direct: direct,
              cs: ColorScheme.fromSeed(seedColor: Colors.teal),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(tester.takeException(), isNull, reason: '手机横屏分栏不得溢出');
    // 左栏歌单（无绑定歌单时兜底队列，完整搜索框保留）与右窗播放同显。
    expect(find.textContaining('播放队列'), findsOneWidget);
    expect(find.byType(Slider), findsOneWidget);
    // 右窗进度条贴着底边，说明分栏恰好放满一屏。
    expect(
        tester.getBottomLeft(find.byType(Slider)).dy, lessThanOrEqualTo(360));
  });

  testWidgets('桌面横屏分栏：左歌单右播放同显，不溢出', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
          ],
          child: Scaffold(
            body: DesktopPlaylistSplit(
              player: player,
              direct: direct,
              cs: ColorScheme.fromSeed(seedColor: Colors.teal),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(tester.takeException(), isNull, reason: '桌面横屏分栏不得溢出');
    expect(find.textContaining('播放队列'), findsOneWidget);
    expect(find.byType(Slider), findsOneWidget);
  });

  testWidgets('4K 桌面播放页：封面与内容随视口放大、不溢出', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    tester.view.physicalSize = const Size(3840, 2160);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<NavigationProvider>(
                create: (_) => NavigationProvider()),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
            ChangeNotifierProvider<PlaylistsProvider>(
                create: (_) => PlaylistsProvider(direct.playlists)),
          ],
          child: const PlayerScreen(),
        ),
      ),
    );
    await tester.pump();

    expect(tester.takeException(), isNull, reason: '4K 播放页不得溢出');
    final cover = find.byKey(const Key('player-cover'));
    expect(cover, findsOneWidget);
    final coverSize = tester.getSize(cover);
    expect(coverSize.width, closeTo(950.4, 1));
    expect(coverSize.width / 3840, greaterThan(0.24));
    // 内容区占 85% 宽：封面靠左、歌词列吃满右侧，不再缩在中间。
    expect(tester.getTopLeft(cover).dx, closeTo(328, 1));
    expect(
      tester.getSize(find.byType(LyricsView)).width,
      closeTo(2137.6, 1),
    );
    expect(tester.getSize(find.byType(PageView)).height, 2160);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('1280 桌面播放页：内容铺满，不受 85% 上限约束', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<NavigationProvider>(
                create: (_) => NavigationProvider()),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
            ChangeNotifierProvider<PlaylistsProvider>(
                create: (_) => PlaylistsProvider(direct.playlists)),
          ],
          child: const PlayerScreen(),
        ),
      ),
    );
    await tester.pump();

    expect(tester.takeException(), isNull, reason: '1280 播放页不得溢出');
    final cover = find.byKey(const Key('player-cover'));
    expect(cover, findsOneWidget);
    expect(tester.getSize(cover).width, closeTo(352, 1));
    expect(tester.getTopLeft(cover).dx, closeTo(20, 1));
    expect(
      tester.getSize(find.byType(LyricsView)).width,
      closeTo(840, 1),
    );

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('播放页封面右键：弹出与右上「更多」相同的菜单', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<NavigationProvider>(
                create: (_) => NavigationProvider()),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
            ChangeNotifierProvider<PlaylistsProvider>(
                create: (_) => PlaylistsProvider(direct.playlists)),
          ],
          child: const PlayerScreen(),
        ),
      ),
    );
    await tester.pump();

    final cover = find.byKey(const Key('player-cover'));
    expect(cover, findsOneWidget);
    await tester.tapAt(tester.getCenter(cover),
        buttons: kSecondaryButton, kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.text('歌曲信息'), findsOneWidget);
    expect(find.text('查看歌手'), findsOneWidget);
    expect(find.text('查看专辑'), findsOneWidget);
    expect(find.text('修改信息'), findsNothing,
        reason: '两窗已合并，菜单只留「歌曲信息」');

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('4K 桌面分栏：右窗播放列同步放大、不溢出', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    tester.view.physicalSize = const Size(3840, 2160);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
          ],
          child: Scaffold(
            body: DesktopPlaylistSplit(
              player: player,
              direct: direct,
              cs: ColorScheme.fromSeed(seedColor: Colors.teal),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(tester.takeException(), isNull, reason: '4K 桌面分栏不得溢出');
    final cover = find.byKey(const Key('player-cover'));
    expect(cover, findsOneWidget);
    expect(tester.getSize(cover).width, closeTo(800, 1));
    expect(find.textContaining('播放队列'), findsOneWidget);
  });

  testWidgets('竖屏平板播放页：封面突破 480 上限、不溢出', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    tester.view.physicalSize = const Size(800, 1280);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<NavigationProvider>(
                create: (_) => NavigationProvider()),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
            ChangeNotifierProvider<PlaylistsProvider>(
                create: (_) => PlaylistsProvider(direct.playlists)),
          ],
          child: const PlayerScreen(desktopPlatformOverride: false),
        ),
      ),
    );
    await tester.pump();

    expect(tester.takeException(), isNull, reason: '竖屏平板播放页不得溢出');
    final cover = find.byKey(const Key('player-cover'));
    expect(cover, findsOneWidget);
    expect(tester.getSize(cover).width, closeTo(640, 1));
    expect(tester.getSize(cover).width, greaterThan(480));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('横屏滑到歌单页后：左歌单右播放分栏 settle', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    tester.view.physicalSize = const Size(800, 360);
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<NavigationProvider>(
                create: (_) => NavigationProvider()),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
            ChangeNotifierProvider<PlaylistsProvider>(
                create: (_) => PlaylistsProvider(direct.playlists)),
          ],
          child: const PlayerScreen(),
        ),
      ),
    );
    await tester.pump();
    // 等邻页预热（350ms/800ms 计时）使 page0 装配。
    await tester.pump(const Duration(milliseconds: 900));

    // 桌面测试宿主走桌面分支：初始在播放页，右滑进入分栏歌单页。
    await tester.fling(find.byType(PageView), const Offset(400, 0), 2000);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(DesktopPlaylistSplit), findsOneWidget);
    expect(find.textContaining('播放队列'), findsOneWidget);
    expect(find.byType(Slider), findsWidgets);

    // 卸载以取消播放页控件自动隐藏 Timer。
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('ESC 关闭播放页（停在播放页时）', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    final nav = NavigationProvider();
    addTearDown(() {
      player.dispose();
      direct.dispose();
      nav.dispose();
    });
    tester.view.physicalSize = const Size(800, 360);
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<NavigationProvider>.value(value: nav),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
            ChangeNotifierProvider<PlaylistsProvider>(
                create: (_) => PlaylistsProvider(direct.playlists)),
          ],
          child: const PlayerScreen(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));

    expect(nav.playerView, isTrue);
    final split = tester.widget<DesktopPlaylistSplit>(
        find.byType(DesktopPlaylistSplit, skipOffstage: false));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(nav.playerView, isFalse);
    expect(
      identical(
          tester.widget<DesktopPlaylistSplit>(
              find.byType(DesktopPlaylistSplit, skipOffstage: false)),
          split),
      isTrue,
    );

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('ESC 在歌单页先回播放页，不关闭播放页', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    final nav = NavigationProvider();
    addTearDown(() {
      player.dispose();
      direct.dispose();
      nav.dispose();
    });
    tester.view.physicalSize = const Size(800, 360);
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<NavigationProvider>.value(value: nav),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
            ChangeNotifierProvider<PlaylistsProvider>(
                create: (_) => PlaylistsProvider(direct.playlists)),
          ],
          child: const PlayerScreen(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));

    // 右滑进入分栏歌单页（page0）。
    await tester.fling(find.byType(PageView), const Offset(400, 0), 2000);
    await tester.pumpAndSettle();
    expect(find.byType(DesktopPlaylistSplit), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(nav.playerView, isTrue);
    final bandCtrl = tester.widget<PageView>(find.byType(PageView)).controller!;
    expect(bandCtrl.page?.round(), 1, reason: '首页子页先回播放页');

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('搜索框聚焦时 ESC 先失焦、再按关闭', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    final nav = NavigationProvider();
    addTearDown(() {
      player.dispose();
      direct.dispose();
      nav.dispose();
    });
    tester.view.physicalSize = const Size(800, 360);
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<NavigationProvider>.value(value: nav),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
            ChangeNotifierProvider<PlaylistsProvider>(
                create: (_) => PlaylistsProvider(direct.playlists)),
          ],
          child: const PlayerScreen(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));

    // 右滑进入分栏歌单页，点搜索框聚焦（无绑定歌单时兜底嵌入式队列）。
    await tester.fling(find.byType(PageView), const Offset(400, 0), 2000);
    await tester.pumpAndSettle();
    await tester.tap(find.byType(TextField));
    await tester.pump();
    expect(_focusIsTextInput(), isTrue);

    // 左滑回到播放页（搜索框焦点仍在后台 page0），第一次 ESC 只失焦。
    await tester.fling(find.byType(PageView), const Offset(-400, 0), 2000);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(nav.playerView, isTrue);
    expect(_focusIsTextInput(), isFalse);

    // 第二次 ESC 关闭播放页。
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(nav.playerView, isFalse);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('边缘悬停箭头：双向切换歌单页与播放页', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    final nav = NavigationProvider();
    addTearDown(() {
      player.dispose();
      direct.dispose();
      nav.dispose();
    });
    tester.view.physicalSize = const Size(800, 360);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<NavigationProvider>.value(value: nav),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
            ChangeNotifierProvider<PlaylistsProvider>(
                create: (_) => PlaylistsProvider(direct.playlists)),
          ],
          child: const PlayerScreen(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));

    PageController controller() =>
        tester.widget<PageView>(find.byType(PageView)).controller!;
    expect(controller().page, closeTo(1, 0.01));

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(400, 180));
    addTearDown(mouse.removePointer);

    // 左边缘悬停 → 左箭头淡入，点击进入歌单页。
    await mouse.moveTo(const Offset(20, 180));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.byKey(const Key('player-edge-previous')));
    await tester.pumpAndSettle();
    expect(controller().page, closeTo(0, 0.01));
    expect(find.byType(DesktopPlaylistSplit), findsOneWidget);

    // 右边缘悬停 → 右箭头淡入，点击回到播放页。
    await mouse.moveTo(const Offset(780, 180));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.byKey(const Key('player-edge-next')));
    await tester.pumpAndSettle();
    expect(controller().page, closeTo(1, 0.01));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Alt+←/→ 切换歌单页与播放页（输入框聚焦时忽略）', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    final nav = NavigationProvider();
    addTearDown(() {
      player.dispose();
      direct.dispose();
      nav.dispose();
    });
    tester.view.physicalSize = const Size(800, 360);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<NavigationProvider>.value(value: nav),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
            ChangeNotifierProvider<PlaylistsProvider>(
                create: (_) => PlaylistsProvider(direct.playlists)),
          ],
          child: const PlayerScreen(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));

    PageController controller() =>
        tester.widget<PageView>(find.byType(PageView)).controller!;

    Future<void> altArrow(LogicalKeyboardKey key) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.pumpAndSettle();
    }

    await altArrow(LogicalKeyboardKey.arrowLeft);
    expect(controller().page, closeTo(0, 0.01));

    // 输入框聚焦时不抢方向键。
    await tester.tap(find.byType(TextField).first);
    await tester.pump();
    expect(_focusIsTextInput(), isTrue);
    await altArrow(LogicalKeyboardKey.arrowRight);
    expect(controller().page, closeTo(0, 0.01));

    // ESC 先失焦并把焦点交还播放页（与既有“第一次 ESC 只失焦”一致）。
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(nav.playerView, isTrue);
    expect(_focusIsTextInput(), isFalse);

    await altArrow(LogicalKeyboardKey.arrowRight);
    expect(controller().page, closeTo(1, 0.01));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('手机三列下滑：播放列触发、歌词区不触发', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    tester.view.physicalSize = const Size(800, 360);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    var dragged = false;
    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
          ],
          child: Scaffold(
            body: LandscapePlayer(
              player: player,
              direct: direct,
              cs: ColorScheme.fromSeed(seedColor: Colors.teal),
              onVerticalDragStart: (_) => dragged = true,
              onVerticalDragUpdate: (_) {},
              onVerticalDragEnd: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // 封面区（左播放列，宽 336）下滑：触发跟手。
    await tester.dragFrom(const Offset(168, 120), const Offset(0, 150));
    await tester.pump();
    expect(dragged, isTrue);

    // 歌词区（中列）下滑：detector 未覆盖，不触发（歌词纵滚接管）。
    dragged = false;
    await tester.dragFrom(const Offset(532, 180), const Offset(0, 150));
    await tester.pump();
    expect(dragged, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('桌面双栏下滑：左播放列触发、歌词列不触发', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    var starts = 0;
    var updates = 0;
    var ends = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
          ],
          child: Scaffold(
            body: DesktopLandscapePlayer(
              player: player,
              direct: direct,
              cs: ColorScheme.fromSeed(seedColor: Colors.teal),
              onVerticalDragStart: (_) => starts++,
              onVerticalDragUpdate: (_) => updates++,
              onVerticalDragEnd: (_) => ends++,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // 左播放列（内容未溢出，无内层滚动识别器竞争）下滑：外层跟手接管。
    final left = tester.getRect(find.byType(DesktopPlayerColumn));
    await tester.dragFrom(Offset(left.center.dx, left.top + left.height * 0.25),
        const Offset(0, 150));
    await tester.pump();
    expect(starts, 1);
    expect(updates, greaterThan(0));
    expect(ends, 1);

    // 右歌词列下滑：detector 未覆盖，不触发（歌词纵滚继续独占）。
    starts = 0;
    updates = 0;
    ends = 0;
    final lyrics = tester.getRect(find.byType(LyricsView));
    await tester.dragFrom(lyrics.center, const Offset(0, 150));
    await tester.pump();
    expect(starts, 0);
    expect(updates, 0);
    expect(ends, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('桌面双栏矮窗口：左栏可滚动时滚动优先、不触发下滑关闭', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    // 1000×360 下左播放列内容溢出 SingleChildScrollView，内层滚动识别器接管。
    tester.view.physicalSize = const Size(1000, 360);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    var starts = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
          ],
          child: Scaffold(
            body: DesktopLandscapePlayer(
              player: player,
              direct: direct,
              cs: ColorScheme.fromSeed(seedColor: Colors.teal),
              onVerticalDragStart: (_) => starts++,
              onVerticalDragUpdate: (_) {},
              onVerticalDragEnd: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final left = tester.getRect(find.byType(DesktopPlayerColumn));
    await tester.dragFrom(
        Offset(left.center.dx, left.center.dy), const Offset(0, 120));
    await tester.pump();
    expect(starts, 0,
        reason: '左栏内容溢出时纵向拖动应交给 SingleChildScrollView，不误关播放页');
    expect(tester.takeException(), isNull);
  });

  testWidgets('横屏两套布局的歌词列都挂载切换按钮', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    tester.view.physicalSize = const Size(1000, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    // 有译文才显示按钮。
    player.debugApplyLyrics('[00:01.00]Hello / 你好\n[00:03.00]World');
    await tester.runAsync(() async {});

    for (final desktop in [false, true]) {
      await tester.pumpWidget(
        MaterialApp(
          home: MultiProvider(
            providers: [
              ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
              ChangeNotifierProvider<PlayerProvider>.value(value: player),
            ],
            child: Scaffold(
              body: desktop
                  ? DesktopLandscapePlayer(
                      player: player,
                      direct: direct,
                      cs: const ColorScheme.light())
                  : LandscapePlayer(
                      player: player,
                      direct: direct,
                      cs: const ColorScheme.light()),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(LyricsContentFab), findsOneWidget,
          reason: 'desktop=$desktop 横屏歌词列应有切换按钮');
      expect(tester.getSize(find.byType(LyricsContentFab)).width,
          greaterThan(0),
          reason: 'desktop=$desktop 非空尺寸');
      // 按钮必须落在歌词区而不是被 EdgeFade 的 ShaderMask 吃掉。
      expect(
          tester.getRect(find.byType(LyricsView)).overlaps(
              tester.getRect(find.byType(LyricsContentFab))),
          isTrue,
          reason: 'desktop=$desktop 按钮应浮在歌词区上');
    }
  });
}
