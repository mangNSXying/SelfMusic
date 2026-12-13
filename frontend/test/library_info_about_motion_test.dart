import 'dart:ffi' hide Size;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/layout/screen_metrics.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/library_provider.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/providers/playlists_provider.dart';
import 'package:selfmusic/screens/about_screen.dart';
import 'package:selfmusic/screens/content/app_content.dart';
import 'package:selfmusic/screens/library_info/library_info_overview.dart';
import 'package:selfmusic/screens/library_info/library_info_tabs.dart';
import 'package:selfmusic/screens/library_info/meta_detail_screen.dart';
import 'package:selfmusic/services/artist_resolver.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/theme/theme_provider.dart';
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

/// 真实内容区里的「同层换页」过渡：歌曲信息换页签、歌曲信息 ↔ 关于软件。
///
/// 这一组必须走**真外壳**（`AppContent` + 真实 provider）而不是单独 pump
/// `ContentStack`：单测里页面是真的在动，但真实外壳下曾因为退场层被立刻清掉
/// 而完全不动（见 `ContentStack.didUpdateWidget` 里「先归位再置 `_flying`」）。
void main() {
  testWidgets('歌曲信息页内换页签、与关于软件互切都按「切换动画」过渡', (tester) async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    late final Directory dir;
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('selfmusic_motion_');
      PathProviderPlatform.instance = _FakePathProvider(dir.path);
      direct = DirectSourceManager();
      await direct.init();
      direct.settings.playerTransition = PlayerTransition.slide;
    });
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
    final lib = LibraryProvider()..attachDirectManager(direct);
    final nav = NavigationProvider();
    final resolver = ArtistResolver(direct.index);
    addTearDown(resolver.dispose);

    const size = Size(1280, 800);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<NavigationProvider>.value(value: nav),
          ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
          ChangeNotifierProvider<LibraryProvider>.value(value: lib),
          ChangeNotifierProvider<PlaylistsProvider>.value(
              value: PlaylistsProvider(direct.playlists)),
          ChangeNotifierProvider<PlayerProvider>(
              create: (_) => PlayerProvider()),
          ChangeNotifierProvider<ArtistResolver>.value(value: resolver),
          ChangeNotifierProvider<ThemeProvider>.value(
              value: ThemeProvider(autoLoad: false)),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: ScreenMetrics(
              windowSize: size,
              contentWidth: size.width - 260,
              child: const AppContent(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    nav.select(NavSection.songs);
    await tester.pumpAndSettle();
    nav.openLibraryInfo(LibraryInfoPage.overview);
    await tester.pumpAndSettle();

    // 换页签：照内容页的做法 —— 页签栏站住，只有内容区按方向进出。
    final tabBarLeft = tester.getTopLeft(find.byType(LibraryInfoTabBar)).dx;
    nav.openLibraryInfo(LibraryInfoPage.meta);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.getTopLeft(find.byType(LibraryInfoTabBar)).dx, tabBarLeft,
        reason: '页签栏不能跟着内容区一起动');
    expect(find.byType(LibraryInfoScreen), findsOneWidget,
        reason: '旧页还在，跟着一起位移');
    expect(tester.getTopLeft(find.byType(LibraryInfoScreen)).dx, lessThan(0),
        reason: '旧页往左滑出，新页从右滑入（与内容页横滑同一手感）');
    expect(tester.getTopLeft(find.byType(MetaDetailScreen)).dx, greaterThan(0),
        reason: '往后翻的新页应从右侧滑入');
    await tester.pumpAndSettle();
    expect(find.byType(LibraryInfoScreen), findsNothing);

    // 往回翻：新页应从左侧进（方向跟着页签序号差走）。
    nav.openLibraryInfo(LibraryInfoPage.overview);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.getTopLeft(find.byType(MetaDetailScreen)).dx, greaterThan(0),
        reason: '旧页往右滑出');
    expect(tester.getTopLeft(find.byType(LibraryInfoScreen)).dx, lessThan(0),
        reason: '往前翻的新页应从左侧滑入');
    await tester.pumpAndSettle();

    // 歌曲信息 → 关于软件：旧页留在下面。
    nav.openAbout();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(LibraryInfoTabBar), findsOneWidget,
        reason: '旧页（歌曲信息）应还在，作为衬底');
    expect(find.byType(AboutScreen), findsOneWidget);
    expect(tester.getTopLeft(find.byType(AboutScreen)).dx, greaterThan(0),
        reason: '关于软件应从右侧滑入');

    await tester.pumpAndSettle();
    expect(find.byType(LibraryInfoTabBar), findsNothing);
    expect(tester.getTopLeft(find.byType(AboutScreen)).dx, 0);
  });
}
