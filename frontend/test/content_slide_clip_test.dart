import 'dart:ffi' hide Size;
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/layout/app_shell.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/library_provider.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/providers/playlists_provider.dart';
import 'package:selfmusic/screens/content/app_content.dart';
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

/// 内容区滑动不能画到侧栏上。
///
/// `Stack` 的 `clipBehavior` 只在布局溢出时才裁，而 `SlideTransition` 是绘制期
/// 平移，布局尺寸并没超出——所以没有显式 `ClipRect` 时，往左滑的页面会直接画在
/// 侧栏上（往右滑同理，只是右侧队列面板后绘制把它盖住，肉眼只看到左侧被覆盖）。
///
/// 这里用像素判定：滑动到一半时，侧栏那一条像素必须与静止时完全一致。
void main() {
  Future<List<int>> pixelsOf(
    WidgetTester tester,
    Rect region, {
    required Key shotKey,
  }) async {
    final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(shotKey));
    late List<int> out;
    await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 1);
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final bytes = data!.buffer.asUint8List();
      final width = image.width;
      out = <int>[];
      for (var y = region.top.toInt(); y < region.bottom.toInt(); y++) {
        final rowStart = y * width * 4;
        out.addAll(bytes.sublist(
          rowStart + region.left.toInt() * 4,
          rowStart + region.right.toInt() * 4,
        ));
      }
    });
    return out;
  }

  testWidgets('歌曲信息换页签横滑：内容不覆盖侧栏', (tester) async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    late final Directory dir;
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('selfmusic_clip_');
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

    const shotKey = ValueKey<String>('clip-shot');
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<NavigationProvider>.value(value: nav),
          ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
          ChangeNotifierProvider<LibraryProvider>.value(value: lib),
          ChangeNotifierProvider<PlaylistsProvider>.value(
              value: PlaylistsProvider(direct.playlists)),
          ChangeNotifierProvider<PlayerProvider>(create: (_) => PlayerProvider()),
          ChangeNotifierProvider<ArtistResolver>.value(value: resolver),
          ChangeNotifierProvider<ThemeProvider>.value(
              value: ThemeProvider(autoLoad: false)),
        ],
        child: MaterialApp(
          theme: AppTheme.build().themeData,
          home: RepaintBoundary(
            key: shotKey,
            child: const AppShell(content: AppContent()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    nav.select(NavSection.songs);
    await tester.pumpAndSettle();
    nav.openLibraryInfo(LibraryInfoPage.overview);
    await tester.pumpAndSettle();

    // 侧栏槽 260 宽；滑到一半时旧页整体左移，原先会把空状态文案画到这里。
    // 判定用「像素必须与静止时完全一致」，比找深色像素稳：侧栏自己本来就有字。
    // 顶部 80px 跳过：Logo 图片是异步解码的，两次截图可能落在不同帧上。
    const sideband = Rect.fromLTRB(0, 80, 256, 760);
    final rest = await pixelsOf(tester, sideband, shotKey: shotKey);

    nav.openLibraryInfo(LibraryInfoPage.meta);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    final during = await pixelsOf(tester, sideband, shotKey: shotKey);
    expect(during, equals(rest),
        reason: '横滑中的内容必须被裁在内容区里，侧栏像素不能有任何变化');

    await tester.pumpAndSettle();
    expect(await pixelsOf(tester, sideband, shotKey: shotKey), equals(rest));
  });
}
