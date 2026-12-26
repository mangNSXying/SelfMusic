import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/layout/app_shell.dart';
import 'package:selfmusic/layout/top_bar.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/library_provider.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/providers/playlists_provider.dart';
import 'package:selfmusic/screens/content/app_content.dart';
import 'package:selfmusic/screens/library_info/library_info_content.dart';
import 'package:selfmusic/screens/library_info/meta_detail_screen.dart';
import 'package:selfmusic/services/artist_resolver.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/theme/theme_provider.dart';
import 'package:selfmusic/widgets/collapsible_scroll.dart';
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

Future<DirectSourceManager> _openDirect({
  PlayerTransition transition = PlayerTransition.slide,
  int songs = 0,
}) async {
  open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
  final dir = await Directory.systemTemp.createTemp('selfmusic_info_swipe_');
  addTearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final mgr = DirectSourceManager();
  await mgr.init();
  mgr.settings.playerTransition = transition;
  if (songs > 0) {
    final rows = <DirectSongRow>[
      for (var i = 0; i < songs; i++)
        DirectSongRow(
          sourceKey: 'local:test',
          ref: 'song_$i',
          title: '歌曲 $i',
          artist: '歌手 ${i % 5}',
          album: '专辑',
          duration: 180,
          format: 'mp3',
          size: 1024,
          mtime: i,
        ),
    ];
    await mgr.index.upsertSongs(rows);
  }
  addTearDown(mgr.dispose);
  return mgr;
}

Widget _infoApp(DirectSourceManager mgr, NavigationProvider nav,
        ArtistResolver resolver) =>
    MultiProvider(
      providers: [
        ChangeNotifierProvider<DirectSourceManager>.value(value: mgr),
        ChangeNotifierProvider<ArtistResolver>.value(value: resolver),
        ChangeNotifierProvider<NavigationProvider>.value(value: nav),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: Consumer<NavigationProvider>(
            builder: (context, nav, _) => LibraryInfoContent(
              page: nav.libraryInfoPage ?? LibraryInfoPage.overview,
            ),
          ),
        ),
      ),
    );

void main() {
  testWidgets('滑动档：横滑切换子页，到边界不循环', (tester) async {
    late final DirectSourceManager mgr;
    await tester.runAsync(() async {
      mgr = await _openDirect(transition: PlayerTransition.slide);
    });
    final resolver = ArtistResolver(mgr.index);
    addTearDown(resolver.dispose);
    final nav = NavigationProvider();
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_infoApp(mgr, nav, resolver));
    nav.openLibraryInfo(LibraryInfoPage.overview);
    await tester.pumpAndSettle();

    expect(find.byType(PageView), findsOneWidget);
    // 首页右滑：边界不循环。
    await tester.fling(find.byType(PageView), const Offset(400, 0), 1000);
    await tester.pumpAndSettle();
    expect(nav.libraryInfoPage, LibraryInfoPage.overview);

    // 左滑 → 元数据。
    await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();
    expect(nav.libraryInfoPage, LibraryInfoPage.meta);
    expect(find.byType(MetaDetailScreen), findsOneWidget);

    // 右滑 → 回总览。
    await tester.fling(find.byType(PageView), const Offset(400, 0), 1000);
    await tester.pumpAndSettle();
    expect(nav.libraryInfoPage, LibraryInfoPage.overview);
  });

  testWidgets('淡入档：横滑也按设置的过渡切页', (tester) async {
    late final DirectSourceManager mgr;
    await tester.runAsync(() async {
      mgr = await _openDirect(transition: PlayerTransition.fade);
    });
    final resolver = ArtistResolver(mgr.index);
    addTearDown(resolver.dispose);
    final nav = NavigationProvider();
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_infoApp(mgr, nav, resolver));
    nav.openLibraryInfo(LibraryInfoPage.overview);
    await tester.pumpAndSettle();

    expect(find.byType(PageView), findsNothing);
    await tester.fling(
        find.byType(LibraryInfoContent), const Offset(-400, 0), 1000);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(FadeTransition), findsWidgets, reason: '淡入档横滑要播放淡入过渡');
    await tester.pumpAndSettle();
    expect(nav.libraryInfoPage, LibraryInfoPage.meta);
    expect(find.byType(MetaDetailScreen), findsOneWidget);
  });

  testWidgets('歌曲统计窄屏：纵向滚动同时收起/展开工具顶栏与页签栏', (tester) async {
    late final DirectSourceManager mgr;
    await tester.runAsync(() async {
      mgr = await _openDirect(songs: 60);
    });
    final lib = LibraryProvider()..attachDirectManager(mgr);
    final nav = NavigationProvider();
    final resolver = ArtistResolver(mgr.index);
    addTearDown(resolver.dispose);

    const size = Size(400, 800);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<NavigationProvider>.value(value: nav),
          ChangeNotifierProvider<DirectSourceManager>.value(value: mgr),
          ChangeNotifierProvider<LibraryProvider>.value(value: lib),
          ChangeNotifierProvider<PlaylistsProvider>.value(
              value: PlaylistsProvider(mgr.playlists)),
          ChangeNotifierProvider<PlayerProvider>(
              create: (_) => PlayerProvider()),
          ChangeNotifierProvider<ArtistResolver>.value(value: resolver),
          ChangeNotifierProvider<ThemeProvider>.value(
              value: ThemeProvider(autoLoad: false)),
        ],
        child: const MaterialApp(
          home: Scaffold(body: AppShell(content: AppContent())),
        ),
      ),
    );
    await tester.pumpAndSettle();

    nav.openLibraryInfo(LibraryInfoPage.overview);
    await tester.pumpAndSettle();
    final bar = find.byType(TopBar);
    final tabReveal = find.ancestor(
      of: find.byKey(const ValueKey('library-info-tab-meta')),
      matching: find.byType(CollapsedReveal),
    );
    expect(tabReveal, findsOneWidget);
    final expandedBar = tester.getSize(bar).height;
    final expandedTabs = tester.getSize(tabReveal).height;
    expect(expandedBar, greaterThan(40));
    expect(expandedTabs, greaterThan(30));

    final list = find.descendant(
      of: find.byType(LibraryInfoContent),
      matching: find.byType(ListView),
    );
    await tester.drag(list.last, const Offset(0, -300));
    await tester.pumpAndSettle();
    expect(tester.getSize(bar).height, closeTo(0, 0.01), reason: '向下浏览收起工具顶栏');
    expect(tester.getSize(tabReveal).height, closeTo(0, 0.01),
        reason: '页签栏跟随同一份折叠状态收起');

    await tester.drag(list.last, const Offset(0, 300));
    await tester.pumpAndSettle();
    expect(tester.getSize(bar).height, closeTo(expandedBar, 1));
    expect(tester.getSize(tabReveal).height, closeTo(expandedTabs, 1));
  });

  testWidgets('窄屏：从设置页返回不继承折叠，设置滚动也不触发折叠', (tester) async {
    late final DirectSourceManager mgr;
    await tester.runAsync(() async {
      mgr = await _openDirect(songs: 60);
    });
    final nav = NavigationProvider();

    const size = Size(400, 800);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    Widget list(String key, int count) => ListView.builder(
          key: ValueKey(key),
          itemCount: count,
          itemExtent: 60,
          itemBuilder: (c, i) => Text('行$i'),
        );

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<NavigationProvider>.value(value: nav),
          ChangeNotifierProvider<DirectSourceManager>.value(value: mgr),
          ChangeNotifierProvider<PlayerProvider>(
              create: (_) => PlayerProvider()),
          ChangeNotifierProvider<ThemeProvider>.value(
              value: ThemeProvider(autoLoad: false)),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: AppShell(
              content: Consumer<NavigationProvider>(
                builder: (context, nav, _) {
                  // 设置页不包 CollapsibleScroll；内容页才接折叠。
                  if (nav.inSettings) return list('settings-list', 100);
                  return CollapsibleScroll(child: list('content-list', 100));
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final bar = find.byType(TopBar);
    final expandedBar = tester.getSize(bar).height;
    expect(expandedBar, greaterThan(100));

    // 内容页滚到收起。
    await tester.drag(
        find.byKey(const ValueKey('content-list')), const Offset(0, -300));
    await tester.pumpAndSettle();
    expect(tester.getSize(bar).height, closeTo(0, 0.01));

    // 打开设置：切到设置页变体；设置自身滚动不驱动折叠也不会残留在状态里。
    nav.openSettings(SettingsItem.appearance);
    await tester.pumpAndSettle();
    final settingsBar = tester.getSize(bar).height;
    await tester.drag(
        find.byKey(const ValueKey('settings-list')), const Offset(0, -300));
    await tester.pumpAndSettle();
    expect(tester.getSize(bar).height, closeTo(settingsBar, 0.01));

    // 返回内容页：保持展开，不继承旧折叠状态。
    nav.backToPrevious(keepSearch: true);
    await tester.pumpAndSettle();
    expect(tester.getSize(bar).height, closeTo(expandedBar, 1));
  });
}
