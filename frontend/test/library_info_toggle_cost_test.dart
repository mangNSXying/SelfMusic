import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/screens/library_info/library_info_content.dart';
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

void main() {
  testWidgets('切换表格/卡片与冻结首列不触发 provider 通知（不重查数据）',
      (tester) async {
    late DirectSourceManager mgr;
    await tester.runAsync(() async {
      open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
      final dir = await Directory.systemTemp.createTemp('selfmusic_toggle_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      PathProviderPlatform.instance = _FakePathProvider(dir.path);
      mgr = DirectSourceManager();
      await mgr.init();
      addTearDown(mgr.dispose);
      await mgr.index.upsertSongs(<DirectSongRow>[
        for (var i = 0; i < 30; i++)
          DirectSongRow(
            sourceKey: 'local:test',
            ref: 'song_$i',
            title: '歌曲 $i',
            artist: '歌手 $i',
            album: '专辑',
            duration: 100,
            format: 'mp3',
            size: 1024,
            mtime: i,
          ),
      ]);
    });

    var notifications = 0;
    mgr.addListener(() => notifications++);

    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<DirectSourceManager>.value(value: mgr),
          ChangeNotifierProvider<NavigationProvider>(
            create: (_) => NavigationProvider(),
          ),
        ],
        child: const MaterialApp(
          home: Scaffold(
            body: LibraryInfoContent(page: LibraryInfoPage.meta),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 建页期间的无关通知不计入。
    notifications = 0;

    // 切到卡片。
    await tester.tap(find.byTooltip('切换为卡片'));
    await tester.pumpAndSettle();
    expect(mgr.settings.libraryInfoTable, isFalse, reason: '形态已切换');
    expect(notifications, 0,
        reason: '切换形态不应 notifyListeners（否则子页会重跑全库查询）');

    // 切回表格。
    await tester.tap(find.byTooltip('切换为表格'));
    await tester.pumpAndSettle();
    expect(mgr.settings.libraryInfoTable, isTrue);
    expect(notifications, 0);

    // 冻结首列开关同样不通知。
    await tester.tap(find.byTooltip('取消冻结首列'));
    await tester.pumpAndSettle();
    expect(mgr.settings.libraryInfoFreezeFirst, isFalse);
    expect(notifications, 0);
  });
}
