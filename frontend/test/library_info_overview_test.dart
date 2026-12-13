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
import 'package:selfmusic/screens/library_info/library_info_overview.dart';
import 'package:selfmusic/services/artist_resolver.dart';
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

Future<DirectSourceManager> _openDirect() async {
  open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
  final dir = await Directory.systemTemp.createTemp('selfmusic_info_overview_');
  addTearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final mgr = DirectSourceManager();
  await mgr.init();
  addTearDown(mgr.dispose);
  return mgr;
}

/// 30 首：3 种格式、部分无专辑、部分有播放时长。
Future<DirectSourceManager> _seed() async {
  final mgr = await _openDirect();
  final rows = <DirectSongRow>[
    for (var i = 0; i < 30; i++)
      DirectSongRow(
        sourceKey: 'local:test',
        ref: 'song_$i',
        title: '歌曲 $i',
        artist: '歌手 ${i % 3}',
        album: i % 3 == 0 ? null : '专辑',
        duration: 120,
        format: i < 15 ? 'mp3' : (i < 25 ? 'flac' : 'm4a'),
        size: 1024,
        mtime: i,
      ),
  ];
  await mgr.index.upsertSongs(rows);
  for (var i = 1; i < 30; i++) {
    await mgr.index.upsertPlayMeta('local:test', 'song_$i', playSec: i * 20);
  }
  return mgr;
}

Widget _wrap(DirectSourceManager mgr, ArtistResolver resolver) => MultiProvider(
      providers: [
        ChangeNotifierProvider<DirectSourceManager>.value(value: mgr),
        ChangeNotifierProvider<ArtistResolver>.value(value: resolver),
        ChangeNotifierProvider<NavigationProvider>(
          create: (_) => NavigationProvider(),
        ),
      ],
      child: const MaterialApp(
        home: Scaffold(body: LibraryInfoScreen()),
      ),
    );

/// 挂完整内容页：表格/冻结开关在页签栏里，只挂子页找不到按钮。
Widget _wrapNav(DirectSourceManager mgr, ArtistResolver resolver) =>
    MultiProvider(
      providers: [
        ChangeNotifierProvider<DirectSourceManager>.value(value: mgr),
        ChangeNotifierProvider<ArtistResolver>.value(value: resolver),
        ChangeNotifierProvider<NavigationProvider>(
          create: (_) => NavigationProvider(),
        ),
      ],
      child: const MaterialApp(
        home: Scaffold(
          body: LibraryInfoContent(page: LibraryInfoPage.overview),
        ),
      ),
    );

void main() {
  testWidgets('总览：宽屏表格（覆盖率+分布两列），切卡片后两列/单列齐全', (tester) async {
    late final DirectSourceManager mgr;
    await tester.runAsync(() async {
      mgr = await _seed();
    });
    final resolver = ArtistResolver(mgr.index);
    addTearDown(resolver.dispose);

    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_wrapNav(mgr, resolver));
    await tester.pumpAndSettle();

    // 宽屏默认表格：曲库概览 KPI 保留 + 维度 / 已获取 / 缺失 / 覆盖率 / 分布。
    expect(find.byKey(const Key('overview-coverage-table')), findsOneWidget);
    // 表格态也必须能看到曲库概览（此前只在卡片态显示）。
    expect(find.text('曲库概览'), findsOneWidget);
    for (final kpi in ['曲目总数', '元数据已读', '有封面', '有歌词']) {
      expect(find.text(kpi), findsOneWidget, reason: '表格态应保留 KPI：$kpi');
    }
    // 默认按维度排序列，表头文案带方向箭头（「维度 ↑」）。
    for (final h in ['已获取', '缺失', '覆盖率', '分布']) {
      expect(find.text(h), findsOneWidget, reason: '表头应含 $h');
    }
    expect(find.textContaining('维度'), findsWidgets);
    // 12 个维度行（已读元数据 + 11 维），不分页。
    expect(find.text('已读元数据'), findsOneWidget);
    expect(find.text('码率'), findsOneWidget);
    // 右上角不再显示「N 个维度 · 有效 M 首」计数。
    expect(find.textContaining('个维度'), findsNothing);
    expect(tester.takeException(), isNull);

    // 切回卡片：宽屏两列，五张卡齐全。
    await tester.tap(find.byTooltip('切换为卡片'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('overview-coverage-table')), findsNothing);
    expect(
      tester.getTopLeft(find.text('歌手身份')).dy,
      tester.getTopLeft(find.text('元数据覆盖')).dy,
      reason: '宽屏应为两列卡片',
    );
    for (final title in ['曲库概览', '元数据覆盖', '歌手身份', '格式分布', '播放数据']) {
      await tester.scrollUntilVisible(
        find.text(title),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text(title), findsOneWidget);
    }
    expect(find.text('查看明细'), findsNWidgets(4));
    // 格式 / 播放卡与元数据卡一样走条状展示（右侧带数量）。
    expect(find.text('15 首 · 50%'), findsOneWidget);
    expect(find.text('24 首 · 80%'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 窄屏：即使设置是卡片，也走单列卡片。
    await tester.pumpWidget(const SizedBox());
    tester.view.physicalSize = const Size(400, 900);
    await tester.pumpWidget(_wrap(mgr, resolver));
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.text('歌手身份')).dy,
      greaterThan(tester.getTopLeft(find.text('元数据覆盖')).dy),
      reason: '窄屏应为单列卡片',
    );
    for (final title in ['曲库概览', '元数据覆盖', '歌手身份', '格式分布', '播放数据']) {
      await tester.scrollUntilVisible(
        find.text(title),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text(title), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('总览：空库提示去扫描', (tester) async {
    late final DirectSourceManager mgr;
    await tester.runAsync(() async {
      mgr = await _openDirect();
    });
    final resolver = ArtistResolver(mgr.index);
    addTearDown(resolver.dispose);

    tester.view.physicalSize = const Size(800, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_wrap(mgr, resolver));
    await tester.pumpAndSettle();

    expect(find.text('暂无歌曲，先去播放源页扫描'), findsOneWidget);
  });
}
