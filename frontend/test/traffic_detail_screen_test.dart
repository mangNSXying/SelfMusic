import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/local/song_weight_store.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/screens/library_info/library_info_content.dart';
import 'package:selfmusic/services/traffic_stats.dart';
import 'package:selfmusic/utils/network_info.dart';
import 'package:selfmusic/utils/song_key.dart';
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

Future<DirectSourceManager> _seed() async {
  open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
  final dir = await Directory.systemTemp.createTemp('selfmusic_traffic_');
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final mgr = DirectSourceManager();
  // 只初始化页面依赖，避免后台元数据回填在测试结束后继续访问数据库。
  await mgr.index.open();
  mgr.settings = AppSettings(mgr.index);
  mgr.weight = SongWeightStore(mgr.index);
  await mgr.index.upsertSongs([
    DirectSongRow(
      sourceKey: 'webdav:test',
      ref: 'song_0',
      title: '流量测试歌',
      artist: '测试歌手',
      format: 'flac',
      size: 30 * 1024 * 1024,
      mtime: 1,
    ),
  ]);
  return mgr;
}

Widget _wrapNav(DirectSourceManager mgr, LibraryInfoPage page) => MultiProvider(
      providers: [
        ChangeNotifierProvider<DirectSourceManager>.value(value: mgr),
        ChangeNotifierProvider<NavigationProvider>(
          create: (_) => NavigationProvider(),
        ),
      ],
      child: MaterialApp(
        home: Scaffold(body: LibraryInfoContent(page: page)),
      ),
    );

void main() {
  late DirectSourceManager mgr;

  setUp(() async {
    TrafficStats.instance.reset();
    mgr = await _seed();
  });

  tearDown(() async {
    TrafficStats.instance.reset();
    TrafficStats.instance.setPersistence(null);
    mgr.dispose();
    await mgr.index.closeAndWait();
    final paths = PathProviderPlatform.instance as _FakePathProvider;
    await Directory(paths.dir).delete(recursive: true);
  });

  testWidgets('流量页签：正交日桶落库后展示 KPI / 构成 / 趋势 / 明细 / 单曲', (tester) async {
    final songKey = songKeyOf('webdav:test', 'song_0');
    // 计量时探测网络也涉及真实 I/O；采集和写隔离回执使用同一事件循环。
    await tester.runAsync(() async {
      TrafficStats.instance.setPersistence(mgr.index.trafficUpsert,
          detectNetwork: () async => NetworkKind.wifi);
      TrafficStats.instance.add(TrafficScene.stream, 10 * 1024 * 1024,
          sourceKey: 'webdav:test', songKey: songKey);
      TrafficStats.instance.add(TrafficScene.stream, 2 * 1024 * 1024,
          sourceKey: 'webdav:test', songKey: songKey);
      TrafficStats.instance.add(TrafficScene.preload, 3 * 1024 * 1024,
          sourceKey: 'webdav:test', songKey: songKey);
      TrafficStats.instance.add(TrafficScene.stream, 1024 * 1024,
          estimated: true, sourceKey: 'webdav:test', songKey: songKey);
      TrafficStats.instance
          .add(TrafficScene.pull, 2 * 1024 * 1024, sourceKey: 'server');
      TrafficStats.instance.add(TrafficScene.push, 128 * 1024,
          direction: TrafficDirection.up, sourceKey: 'server');
      TrafficStats.instance.add(TrafficScene.cover, 100 * 1024,
          sourceKey: 'webdav:test', songKey: songKey);
      // 写隔离回包在 FakeAsync 里不推进：落库走 runAsync 让真实事件循环跑完。
      await TrafficStats.instance.flush(reason: 'test');
      await mgr.index.flushWrites();
    });

    tester.view.physicalSize = const Size(1400, 3200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_wrapNav(mgr, LibraryInfoPage.traffic));
    await tester.pumpAndSettle();

    expect(find.text('流量概览'), findsOneWidget);
    expect(find.text('流量构成'), findsOneWidget);
    expect(find.text('按日趋势'), findsOneWidget);
    // 构成已合并了二级场景（分类环图 + 图例），不再有独立的场景明细表。
    expect(find.text('场景明细'), findsNothing);
    expect(find.text('播放'), findsWidgets);
    expect(find.text('同步'), findsWidgets);
    expect(find.text('直连流'), findsWidgets);
    expect(find.text('总流量'), findsOneWidget);
    expect(find.text('直连估算'), findsOneWidget);

    // 图例/扇区联动高亮：点击图例行后重绘选中扇区不报错。
    await tester.tap(find.text('直连流').first);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('直连流'), findsWidgets);

    expect(find.text('单曲流量 Top 1'), findsOneWidget);
    expect(find.textContaining('流量测试歌'), findsOneWidget);

    // 点单曲排行打开歌曲信息弹窗，流量区块展示累计与场景拆分。
    await tester.tap(find.textContaining('流量测试歌'));
    await tester.pumpAndSettle();
    expect(find.text('歌曲信息'), findsOneWidget);
    expect(find.text('累计流量'), findsOneWidget);
    expect(find.text('直连流'), findsWidgets);
    await tester.tap(find.text('关闭').last);
    await tester.pumpAndSettle();

    // 窄屏不溢出：缺省宽度卡片态渲染。
    tester.view.physicalSize = const Size(420, 800);
    await tester.pumpAndSettle();
    expect(find.text('流量概览'), findsOneWidget);
    tester.view.physicalSize = const Size(1400, 3200);
    await tester.pumpAndSettle();
    await tester.tap(find.text('链路：全部'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('上行'));
    await tester.pumpAndSettle();
    expect(find.text('直连估算'), findsNothing);
    expect(find.text('单曲流量 Top 1'), findsNothing);
    expect(find.text('直连流'), findsNothing);
    expect(find.textContaining('128 KB'), findsWidgets);
  });

  testWidgets('流量页签空态提示', (tester) async {
    await tester.pumpWidget(_wrapNav(mgr, LibraryInfoPage.traffic));
    await tester.pumpAndSettle();
    expect(find.textContaining('暂无流量记录'), findsOneWidget);
  });
}
