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
import 'package:selfmusic/screens/library_info/detail_shared.dart';
import 'package:selfmusic/screens/library_info/library_info_content.dart';
import 'package:selfmusic/services/api_client.dart';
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

class _TrafficApi implements ApiClient {
  @override
  String get baseUrl => 'test';

  @override
  Future<Map<String, dynamic>?> fetchServerTraffic({int days = 30}) async => {
        'items': [
          for (final device in ['设备甲', '设备乙'])
            for (final direction in ['up', 'down'])
              {
                'day': TrafficStats.dayOf(DateTime.now()),
                'device_client_id': device,
                'kind': 'sync',
                'direction': direction,
                'bytes': 1024,
                'ops': 1
              }
        ]
      };

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TrafficManager extends DirectSourceManager {
  @override
  final ApiClient api = _TrafficApi();
}

Future<DirectSourceManager> _seed() async {
  open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
  final dir = await Directory.systemTemp.createTemp('selfmusic_traffic_');
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final mgr = _TrafficManager();
  // 只初始化页面依赖，避免后台元数据回填在测试结束后继续访问数据库。
  await mgr.index.open();
  mgr.settings = AppSettings(mgr.index)..libraryInfoTable = false;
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

    // 窄屏不溢出：缺省宽度卡片态渲染。
    tester.view.physicalSize = const Size(420, 800);
    await tester.pumpAndSettle();
    expect(find.text('流量概览'), findsOneWidget);
    tester.view.physicalSize = const Size(1400, 3200);
    await tester.pumpAndSettle();
    await tester.tap(find.text('方向：全部'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('上行'));
    await tester.pumpAndSettle();
    expect(find.text('直连估算'), findsNothing);
    expect(find.text('直连流'), findsNothing);
    expect(find.textContaining('128 KB'), findsWidgets);
  });

  testWidgets('多维分析：自动选图、交换轴、分面、下钻与收藏恢复', (tester) async {
    await tester.runAsync(() async {
      TrafficStats.instance.setPersistence(mgr.index.trafficUpsert,
          detectNetwork: () async => NetworkKind.wifi);
      TrafficStats.instance
          .add(TrafficScene.stream, 3072, sourceKey: 'webdav:test');
      TrafficStats.instance.add(TrafficScene.pull, 1024, sourceKey: 'server');
      await TrafficStats.instance.flush(reason: 'test');
      await mgr.index.flushWrites();
    });
    tester.view.physicalSize = const Size(1200, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_wrapNav(mgr, LibraryInfoPage.traffic));
    await tester.pumpAndSettle();
    Future<void> tap(Finder f) async {
      await tester.ensureVisible(f.last);
      await tester.tap(f.last);
      await tester.pumpAndSettle();
    }

    Future<void> select(String button, String item) async {
      await tap(find.text(button));
      await tap(find.text(item));
    }

    expect(find.text('流量概览'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('多维分析'), 300,
        scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    expect(find.text('时间：累计'), findsOneWidget);
    expect(find.textContaining('折线图'), findsOneWidget);
    await select('行（分组）：日期', '功能');
    expect(find.textContaining('环形图'), findsOneWidget);
    expect(find.textContaining('75.0%'), findsOneWidget);
    await select('列（展开）：无', '网络');
    await tap(find.byTooltip('交换行与列'));
    expect(find.text('行（分组）：网络'), findsOneWidget);
    await select('显示：绝对值', '百分比');
    expect(find.textContaining('100%堆叠柱状图'), findsOneWidget);
    await select('筛选：无', '传输方向');
    await tap(find.byTooltip('收藏当前分析'));
    await tap(find.textContaining(' / 播放'));
    expect(find.text('功能：播放'), findsOneWidget);
    await tap(find.byTooltip('已收藏的分析'));
    await tap(find.textContaining('累计 · 网络'));
    expect(find.text('功能：播放'), findsNothing);
    await select('图表：自动', '热力图');
    for (final width in [320, 375, 768, 1024, 1440, 2560]) {
      tester.view.physicalSize = Size(width.toDouble(), 1400);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
    await select('图表：热力图', '条形图');
    await select('时间：累计', '近7日');
    expect(find.text('时间：近7日'), findsOneWidget);
    expect(find.text('图表：条形图'), findsOneWidget);
  });

  testWidgets('服务端汇总底部复用筛选，分面卡片使用总览间距', (tester) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_wrapNav(mgr, LibraryInfoPage.traffic));
    await tester.pumpAndSettle();
    for (final item in ['视角：本机', '服务端', '筛选：无', '设备']) {
      await tester.tap(find.text(item).last);
      await tester.pumpAndSettle();
    }
    expect(find.text('时间：累计'), findsOneWidget);
    expect(find.textContaining('设备 · 2 组 · 合计 4 KB'), findsOneWidget);
    final cards = find
        .byWidgetPredicate((w) => w is InfoCard && w.title.startsWith('设备'));
    expect(cards, findsNWidgets(2));
    final a = tester.getRect(cards.first);
    final b = tester.getRect(cards.last);
    expect(a.top, b.top);
    expect(b.left - a.right, closeTo(kInfoCardGap, 0.01));
    tester.view.physicalSize = const Size(375, 3000);
    await tester.pumpAndSettle();
    expect(tester.getRect(cards.last).top - tester.getRect(cards.first).bottom,
        closeTo(kInfoCardGap, 0.01));
  });

  testWidgets('表格视图隐藏固定报表，支持透视、分面和跨视图下钻', (tester) async {
    tester.view.physicalSize = const Size(1400, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_wrapNav(mgr, LibraryInfoPage.traffic));
    await tester.pumpAndSettle();
    Future<void> tap(Finder f) async {
      await tester.tap(f.first);
      await tester.pumpAndSettle();
    }

    await tap(find.text('视角：本机'));
    await tap(find.text('服务端'));
    await tap(find.byTooltip('切换为表格'));
    expect(find.byType(InfoCard), findsNothing);
    expect(find.text('总占比'), findsOneWidget);
    await tap(find.byTooltip('常用组合'));
    await tap(find.text('功能与传输方向'));
    expect(find.text('2 KB'), findsNWidgets(4));
    await tap(find.text('筛选：无'));
    await tap(find.text('设备'));
    await tap(find.byTooltip('展开分面'));
    expect(find.text('设备甲'), findsOneWidget);
    await tap(find.text('总占比'));
    await tap(find.text('设备甲'));
    expect(find.text('设备：设备甲'), findsOneWidget);
    await tap(find.byTooltip('切换为卡片'));
    expect(find.text('服务端流量'), findsOneWidget);
    expect(find.text('行（分组）：功能'), findsOneWidget);
    expect(find.text('设备：设备甲'), findsOneWidget);
  });

  testWidgets('播放子页展示全部歌曲的单曲流量并支持排序筛选', (tester) async {
    await tester.runAsync(() async {
      TrafficStats.instance.setPersistence(mgr.index.trafficUpsert,
          detectNetwork: () async => NetworkKind.wifi);
      TrafficStats.instance.add(TrafficScene.stream, 2 * 1024 * 1024,
          sourceKey: 'webdav:test', songKey: songKeyOf('webdav:test', 'song_0'));
      await TrafficStats.instance.flush(reason: 'test');
      await mgr.index.flushWrites();
    });
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_wrapNav(mgr, LibraryInfoPage.play));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('切换为表格'));
    await tester.pumpAndSettle();
    expect(find.text('流量'), findsWidgets);
    expect(find.text('仅看有流量'), findsOneWidget);
    await tester.tap(find.text('仅看有流量'));
    await tester.pumpAndSettle();
    expect(find.text('2 MB'), findsOneWidget);
  });

  testWidgets('流量页签空态提示', (tester) async {
    await tester.pumpWidget(_wrapNav(mgr, LibraryInfoPage.traffic));
    await tester.pumpAndSettle();
    expect(find.textContaining('暂无流量记录'), findsOneWidget);
  });
}
