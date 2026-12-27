import 'dart:ffi';
import 'dart:io';

import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryButton;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/widgets/app_icons.dart';
import 'package:selfmusic/widgets/app_toast.dart';
import 'package:selfmusic/widgets/selection_badge.dart';
import 'package:selfmusic/widgets/song_list.dart';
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

class _FakeSource extends MusicSource {
  @override
  String get key => 'webdav:t';
  @override
  String get name => 't';
  @override
  SourceKind get kind => SourceKind.webdav;
}


/// 落库走后台写隔离（真实 isolate 往返）：`pump` 不推进真实消息，
/// 需交替 runAsync（真实事件循环）与 pump（推进回调链）。
Future<void> settleWriter(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump();
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)));
  }
  await tester.pumpAndSettle();
}

void main() {

  testWidgets('播放中：封面保留，指示在标题后（改进.txt）', (tester) async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    late final Directory dir;
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('selfmusic_tileplay_');
      PathProviderPlatform.instance = _FakePathProvider(dir.path);
      direct = DirectSourceManager();
      await direct.init();
    });

    final song = Song(
      id: 1,
      sourceKey: 'webdav:t',
      title: '测试歌',
      artist: '歌手',
      duration: 200,
      source: 'webdav',
      sourceRef: '/dav/play.mp3',
      fileSize: 1024,
    );

    Future<void> pumpTile(bool playing) async {
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<PlayerProvider>(
                create: (_) => PlayerProvider()),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: SongTile(
                song: song,
                source: _FakeSource(),
                playing: playing,
                onPlay: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    await pumpTile(false);
    // 普通行：无播放指示，封面缩略图在位
    expect(find.byIcon(Icons.graphic_eq), findsNothing);
    expect(find.byType(CoverThumb), findsOneWidget);

    await pumpTile(true);
    // 播放行：封面仍在（指示不再替换封面）
    expect(find.byType(CoverThumb), findsOneWidget);
    expect(find.byIcon(Icons.graphic_eq), findsOneWidget);

    // 指示排在标题之后：标题右边界 ≤ 指示左边界
    final titleRect = tester.getRect(find.textContaining('测试歌'));
    final eqRect = tester.getRect(find.byIcon(Icons.graphic_eq));
    expect(eqRect.left, greaterThanOrEqualTo(titleRect.right));
    // 指示用强调色（与标题同色）
    final cs = Theme.of(tester.element(find.byIcon(Icons.graphic_eq))).colorScheme;
    expect(tester.widget<Icon>(find.byIcon(Icons.graphic_eq)).color, cs.primary);

    await tester.runAsync(() async {
      direct.dispose();
      await direct.index.closeAndWait();
      await dir.delete(recursive: true);
    });
  });
  testWidgets('多选态：勾选框叠在封面左上角，点标记等同点行', (tester) async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    late final Directory dir;
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('selfmusic_tilesel_');
      PathProviderPlatform.instance = _FakePathProvider(dir.path);
      direct = DirectSourceManager();
      await direct.init();
    });

    final song = Song(
      id: 1,
      sourceKey: 'webdav:t',
      title: '测试歌',
      artist: '歌手',
      albumName: '测试专辑',
      duration: 200,
      source: 'webdav',
      sourceRef: '/dav/sel.mp3',
      fileSize: 1024,
    );

    var taps = 0;
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
          ChangeNotifierProvider<PlayerProvider>(
              create: (_) => PlayerProvider()),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: SongTile(
              song: song,
              source: _FakeSource(),
              onPlay: () {},
              selectionMode: true,
              selected: false,
              onSelect: () => taps++,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // 勾选框不再顶替封面：两者同时在位
    expect(find.byType(CoverThumb), findsOneWidget);
    final badge = find.byType(SelectionBadge);
    expect(badge, findsOneWidget);
    // 标记叠在封面左上角（不居中、不在行外）
    final coverRect = tester.getRect(find.byType(CoverThumb));
    final badgeRect = tester.getRect(badge);
    expect(badgeRect.left, lessThan(coverRect.center.dx));
    expect(badgeRect.top, lessThan(coverRect.center.dy));
    expect(badgeRect.bottom, lessThanOrEqualTo(coverRect.bottom));
    expect(badgeRect.right, lessThanOrEqualTo(coverRect.right));
    expect(
        tester.widget<Checkbox>(find.byType(Checkbox)).value, isFalse);

    // 点标记 → 走 onSelect（与点整行一致）
    await tester.tap(badge);
    expect(taps, 1);

    await tester.runAsync(() async {
      direct.dispose();
      await direct.index.closeAndWait();
      await dir.delete(recursive: true);
    });
  });

  testWidgets('队列行与列表行统一完整形态：有封面、副标题歌手·专辑、有菜单', (tester) async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    late final Directory dir;
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('selfmusic_tilecompact_');
      PathProviderPlatform.instance = _FakePathProvider(dir.path);
      direct = DirectSourceManager();
      await direct.init();
    });

    final song = Song(
      id: 1,
      sourceKey: 'webdav:t',
      title: '测试歌',
      artist: '曲目歌手',
      albumName: '测试专辑',
      albumArtist: '专辑歌手',
      duration: 200,
      source: 'webdav',
      sourceRef: '/dav/c.mp3',
      fileSize: 1024,
    );
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
          ChangeNotifierProvider<PlayerProvider>(
              create: (_) => PlayerProvider()),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: SongTile(song: song, source: _FakeSource(), onPlay: () {}),
          ),
        ),
      ),
    );
    await tester.pump();

    // 与内容区歌曲列表同形态：封面在位
    expect(find.byType(CoverThumb), findsOneWidget);
    expect(find.text('曲目歌手、专辑歌手 · 测试专辑'), findsOneWidget);
    direct.settings.songArtistFormat = SongArtistFormat.albumArtist;
    direct.refresh();
    await tester.pump();
    expect(find.text('测试专辑 · 曲目歌手、专辑歌手'), findsOneWidget);
    // 尾部菜单与时长在位
    expect(find.byType(PopupMenuButton<String>), findsOneWidget);
    expect(find.text('03:20'), findsOneWidget);

    await tester.runAsync(() async {
      direct.dispose();
      await direct.index.closeAndWait();
      await dir.delete(recursive: true);
    });
  });

  testWidgets('三点菜单内切换喜欢态；副标题展示专辑歌手', (tester) async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    late final Directory dir;
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('selfmusic_tilefav_');
      PathProviderPlatform.instance = _FakePathProvider(dir.path);
      direct = DirectSourceManager();
      await direct.init();
    });

    final song = Song(
      id: 1,
      sourceKey: 'webdav:t',
      title: '测试歌',
      artist: '曲目歌手',
      albumArtist: '专辑歌手',
      albumName: '测试专辑',
      duration: 200,
      source: 'webdav',
      sourceRef: '/dav/a.mp3',
      fileSize: 1024,
    );

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
          ChangeNotifierProvider<PlayerProvider>(
              create: (_) => PlayerProvider()),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: SongTile(
              song: song,
              source: _FakeSource(),
              onPlay: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // 专辑歌手紧跟歌手；时长由秒换算为 mm:ss。
    expect(find.text('曲目歌手、专辑歌手 · 测试专辑'), findsOneWidget);
    expect(find.text('03:20'), findsOneWidget);
    Finder appIcon(AppIconData icon) =>
        find.byWidgetPredicate((w) => w is AppIcon && w.icon == icon);

    // 列表行不再直接放置喜欢按钮。
    expect(appIcon(AppIconData.heart), findsNothing);

    Future<void> openMenu() async {
      await tester.tap(appIcon(AppIconData.moreVert));
      await tester.pumpAndSettle();
    }

    await openMenu();
    expect(find.text('喜欢'), findsOneWidget);
    expect(appIcon(AppIconData.heart), findsOneWidget);

    await tester.tap(find.text('喜欢'));
    await settleWriter(tester);

    expect(appIcon(AppIconData.heartFilled), findsOneWidget);

    await openMenu();
    expect(find.text('取消喜欢'), findsOneWidget);
    expect(appIcon(AppIconData.heartFilled), findsNWidgets(2));

    await tester.tap(find.text('取消喜欢'));
    await settleWriter(tester);

    expect(appIcon(AppIconData.heartFilled), findsNothing);

    await openMenu();
    expect(find.text('喜欢'), findsOneWidget);

    await tester.tap(find.text('不喜欢'));
    await settleWriter(tester);

    expect(appIcon(AppIconData.thumbDownFilled), findsOneWidget);

    await openMenu();
    expect(find.text('取消不喜欢'), findsOneWidget);
    expect(appIcon(AppIconData.thumbDownFilled), findsNWidgets(2));

    await tester.tap(find.text('取消不喜欢'));
    await settleWriter(tester);

    expect(appIcon(AppIconData.thumbDownFilled), findsNothing);

    await tester.runAsync(() async {
      direct.dispose();
      await direct.index.closeAndWait();
      await dir.delete(recursive: true);
    });
  });

  testWidgets('三点菜单含「下一首播放」；点击后提示已加入', (tester) async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    late final Directory dir;
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('selfmusic_tilenext_');
      PathProviderPlatform.instance = _FakePathProvider(dir.path);
      direct = DirectSourceManager();
      await direct.init();
    });

    final song = Song(
      id: 1,
      sourceKey: 'webdav:t',
      title: '测试歌',
      duration: 200,
      source: 'webdav',
      sourceRef: '/dav/next.mp3',
      fileSize: 1024,
    );

    final player = PlayerProvider();
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
          ChangeNotifierProvider<PlayerProvider>.value(value: player),
        ],
        child: MaterialApp(
          navigatorKey: appNavigatorKey,
          home: Scaffold(
            body: SongTile(
              song: song,
              source: _FakeSource(),
              onPlay: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    Finder appIcon(AppIconData icon) =>
        find.byWidgetPredicate((w) => w is AppIcon && w.icon == icon);
    await tester.tap(appIcon(AppIconData.moreVert));
    await tester.pumpAndSettle();
    expect(find.text('下一首播放'), findsOneWidget);
    expect(appIcon(AppIconData.playlistPlay), findsOneWidget);

    await tester.tap(find.text('下一首播放'));
    await tester.pump();
    expect(find.text('已加入下一首播放'), findsOneWidget);
    // toast 自带消失计时器：推到过期，避免测试结束时仍有 pending timer。
    await tester.pump(const Duration(milliseconds: 3000));

    await tester.runAsync(() async {
      direct.dispose();
      await direct.index.closeAndWait();
      await dir.delete(recursive: true);
    });
  });

  testWidgets('右键在指针位置弹出同款菜单；多选态不响应', (tester) async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    late final Directory dir;
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('selfmusic_tilert_');
      PathProviderPlatform.instance = _FakePathProvider(dir.path);
      direct = DirectSourceManager();
      await direct.init();
    });

    final song = Song(
      id: 1,
      sourceKey: 'webdav:t',
      title: '测试歌',
      artist: '歌手',
      duration: 200,
      source: 'webdav',
      sourceRef: '/dav/right.mp3',
      fileSize: 1024,
    );

    var plays = 0;
    var extra = '';
    Future<void> pumpTile({bool selectionMode = false}) async {
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<PlayerProvider>(
                create: (_) => PlayerProvider()),
          ],
          child: MaterialApp(
            navigatorKey: appNavigatorKey,
            home: Scaffold(
              body: SongTile(
                song: song,
                source: _FakeSource(),
                playing: false,
                onPlay: () => plays++,
                selectionMode: selectionMode,
                selected: false,
                onSelect: () {},
                extraMenuItems: const [
                  PopupMenuItem(value: 'row:extra', child: Text('自定义项')),
                ],
                onExtraMenu: (v) => extra = v,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    await pumpTile();

    // 右键标题处：在指针位置弹出与三点按钮相同的菜单（含自定义项）。
    final tapPoint = tester.getCenter(find.textContaining('测试歌'));
    await tester.tapAt(tapPoint,
        buttons: kSecondaryButton, kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.text('下一首播放'), findsOneWidget);
    expect(find.text('自定义项'), findsOneWidget);
    expect(plays, 0, reason: '右键不触发播放');

    // 菜单从指针处展开（允许菜单内边距）。
    final menuRect = tester.getRect(find.byType(PopupMenuItem<String>).first);
    expect((menuRect.topLeft.dx - tapPoint.dx).abs(), lessThan(48));
    expect((menuRect.topLeft.dy - tapPoint.dy).abs(), lessThan(48));

    // 点菜单项：走与三点按钮相同的回调。
    await tester.tap(find.text('自定义项'));
    await tester.pumpAndSettle();
    expect(extra, 'row:extra');

    // 左键仍只触发播放，不弹菜单。
    await tester.tap(find.textContaining('测试歌'));
    await tester.pump();
    expect(plays, 1);
    expect(find.text('下一首播放'), findsNothing);

    // 多选态：菜单按钮隐藏，右键同样不响应。
    await pumpTile(selectionMode: true);
    await tester.tapAt(tapPoint,
        buttons: kSecondaryButton, kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.text('下一首播放'), findsNothing);

    await tester.runAsync(() async {
      direct.dispose();
      await direct.index.closeAndWait();
      await dir.delete(recursive: true);
    });
  });
}
