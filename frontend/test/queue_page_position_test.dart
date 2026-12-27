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
import 'package:selfmusic/screens/player/queue_page.dart';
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
  String get key => 'webdav:q';
  @override
  String get name => 'q';
  @override
  SourceKind get kind => SourceKind.webdav;
  @override
  bool get supportsDirect => true;
  @override
  DirectStream? directStream(Song song) =>
      const DirectStream('https://example.com/a.mp3');
}

Song _song(int i) => Song(
      id: 0,
      sourceKey: 'webdav:q',
      title: '队列歌曲 $i',
      source: 'webdav',
      sourceRef: 's$i.mp3',
      fileSize: 0,
    );

/// 队列整页标题的位置口径：1 基、按真实播放下标，搜索/filter 只改展示序，
/// 不改「第几首 / 共几首」。
void main() {
  testWidgets('队列页标题：播放位置随切歌更新，搜索不影响', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    late final Directory dir;
    await tester.runAsync(() async {
      open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
      dir = await Directory.systemTemp.createTemp('selfmusic_queue_page_');
      PathProviderPlatform.instance = _FakePathProvider(dir.path);
      direct = DirectSourceManager();
      await direct.init();
      player = PlayerProvider();
      player.loadOverride = (s, src) async {};
      await player.playQueue(
        [for (var i = 1; i <= 3; i++) _song(i)],
        index: 1,
        source: _FakeSource(),
      );
    });
    addTearDown(() async {
      player.dispose();
      direct.index.close();
      direct.dispose();
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        // 临时目录删除失败不影响断言（Windows 句柄释放有延迟）。
      }
    });
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
          ChangeNotifierProvider<PlayerProvider>.value(value: player),
        ],
        child: const MaterialApp(home: QueuePage()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('播放队列（2/3）'), findsOneWidget,
        reason: '标题按 1 基播放下标显示位置');

    // 顶部动作行（定位/排序/筛选/清空）统一为 36×36 工具条按钮规格。
    final actionButtons = find.descendant(
      of: find.byType(AppBar),
      matching: find.byType(IconButton),
    );
    expect(actionButtons, findsNWidgets(4));
    for (var i = 0; i < 4; i++) {
      expect(tester.getSize(actionButtons.at(i)), const Size(36, 36));
    }

    // 搜索只改展示序：当前曲被过滤掉，标题仍是第 2 / 共 3 首。
    await tester.enterText(find.byType(TextField), '队列歌曲 3');
    await tester.pumpAndSettle();
    expect(find.text('播放队列（2/3）'), findsOneWidget,
        reason: '筛选后位置仍按真实队列下标计算');
    expect(find.text('队列歌曲 2'), findsNothing, reason: '搜索已把当前曲过滤出列表');

    await tester.runAsync(() => player.playAt(2));
    await tester.pumpAndSettle();
    expect(find.text('播放队列（3/3）'), findsOneWidget);
  });
}
