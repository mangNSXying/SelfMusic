import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/screens/player/player_now_playing.dart';
import 'package:selfmusic/widgets/app_icons.dart';
import 'package:selfmusic/widgets/lyrics_content_fab.dart';
import 'package:sqlite3/open.dart';

/// 歌词页展示内容：首块（作词/作曲）不再丢失，右下悬浮按钮三档循环。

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

class _FakeSource extends MusicSource {
  @override
  String get key => 'webdav:lyrics_content';
  @override
  String get name => 'lyrics_content';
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
      sourceKey: 'webdav:lyrics_content',
      title: '歌词内容测试曲目',
      source: 'webdav',
      sourceRef: 'a.mp3',
      fileSize: 0,
    );

Future<DirectSourceManager> _openDirect() async {
  open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
  final dir = await Directory.systemTemp.createTemp('selfmusic_lyrics_content_');
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final direct = DirectSourceManager();
  await direct.init();
  return direct;
}

Future<PlayerProvider> _playerWithCurrent() async {
  final p = PlayerProvider();
  p.loadOverride = (s, src) async {};
  await p.playQueue([_song()], source: _FakeSource());
  return p;
}

const _lrc = '作词 : 词作者\n作曲 : 曲作者\n'
    '[00:01.00]Hello / 你好\n[00:03.00]World';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('首块与译文开关：作词块渲染为列表首项，译文可关', (tester) async {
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
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    player.debugApplyLyrics(_lrc);
    await tester.runAsync(() async {});
    expect(player.lyricHeader, ['作词 : 词作者', '作曲 : 曲作者']);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
          ],
          child: const Scaffold(body: LyricsPage()),
        ),
      ),
    );
    await tester.pump();

    expect(find.textContaining('作词 : 词作者'), findsOneWidget,
        reason: '首块不再丢弃');
    expect(find.text('你好'), findsOneWidget, reason: '默认显示译文');

    direct.settings.lyricShowTranslation = false;
    direct.refresh();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(find.text('你好'), findsNothing, reason: '关闭后译文行消失');
    expect(find.text('Hello'), findsOneWidget, reason: '原文仍在');
  });

  testWidgets('悬浮按钮按可用内容裁剪档位：仅译文时两档循环', (tester) async {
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
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    player.debugApplyLyrics(_lrc);
    await tester.runAsync(() async {});
    expect(player.lyricHasTranslation, isTrue);
    expect(player.lyricHasRomaji, isFalse);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
          ],
          child: const Scaffold(body: LyricsPage()),
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(LyricsContentFab), findsOneWidget);
    // 文案/译文档位用统一矢量字幕图标，关闭后切到「关闭字幕」。
    Finder fabIcon(AppIconData icon) => find.descendant(
          of: find.byType(LyricsContentFab),
          matching: find.byWidgetPredicate(
              (w) => w is AppIcon && w.icon == icon),
        );
    expect(fabIcon(AppIconData.subtitles), findsOneWidget);
    // 只有译文：档位是 [仅原文, +译文]，点两次回到起点。
    expect(direct.settings.lyricShowTranslation, isTrue);
    expect(direct.settings.lyricShowRomaji, isFalse);

    await tester.tap(find.byType(LyricsContentFab));
    await tester.pump();
    expect(direct.settings.lyricShowTranslation, isFalse,
        reason: '两档循环：+译文 → 仅原文');
    expect(direct.settings.lyricShowRomaji, isFalse);
    expect(fabIcon(AppIconData.subtitlesOff), findsOneWidget);

    await tester.tap(find.byType(LyricsContentFab));
    await tester.pump();
    expect(direct.settings.lyricShowTranslation, isTrue,
        reason: '仅原文 → +译文');
    expect(direct.settings.lyricShowRomaji, isFalse);
  });

  testWidgets('无译文也无罗马音时不显示切换按钮', (tester) async {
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
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    // 纯单语歌词：切换没有任何可见差异，按钮应是空尺寸。
    player.debugApplyLyrics('[00:01.00]Only\n[00:03.00]Original');
    await tester.runAsync(() async {});
    expect(player.lyricHasSecondaryContent, isFalse);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
          ],
          child: const Scaffold(body: LyricsPage()),
        ),
      ),
    );
    await tester.pump();

    expect(tester.getSize(find.byType(LyricsContentFab)), Size.zero);
  });

  testWidgets('设置项关闭时不显示切换按钮', (tester) async {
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
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    direct.settings.lyricShowSwitchButton = false;
    player.debugApplyLyrics(_lrc);
    await tester.runAsync(() async {});

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
          ],
          child: const Scaffold(body: LyricsPage()),
        ),
      ),
    );
    await tester.pump();

    expect(tester.getSize(find.byType(LyricsContentFab)), Size.zero);
  });
}
