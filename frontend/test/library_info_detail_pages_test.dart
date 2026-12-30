import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/screens/library_info/artist_detail_screen.dart';
import 'package:selfmusic/screens/library_info/format_detail_screen.dart';
import 'package:selfmusic/screens/library_info/library_info_content.dart';
import 'package:selfmusic/screens/library_info/meta_detail_screen.dart';
import 'package:selfmusic/screens/library_info/play_detail_screen.dart';
import 'package:selfmusic/widgets/app_panel.dart';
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

/// 250 首 + 逐首 play_sec=i*10（song_0 未播放），消息面覆盖两种布局。
/// 格式三档：mp3 125 / flac 75 / m4a 50。
Future<DirectSourceManager> _seed() async {
  open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
  final dir = await Directory.systemTemp.createTemp('selfmusic_infodetail_');
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final mgr = DirectSourceManager();
  await mgr.init();
  final rows = <DirectSongRow>[
    for (var i = 0; i < 250; i++)
      DirectSongRow(
        sourceKey: 'local:test',
        ref: 'song_$i',
        title: '歌曲 $i',
        artist: '歌手 ${i % 5}',
        album: i % 3 == 0 ? null : '专辑',
        duration: 100,
        format: i < 125 ? 'mp3' : (i < 200 ? 'flac' : 'm4a'),
        size: 1024,
        mtime: i,
      ),
  ];
  await mgr.index.upsertSongs(rows);
  for (var i = 1; i < 250; i++) {
    await mgr.index.upsertPlayMeta('local:test', 'song_$i', playSec: i * 10);
  }
  await mgr.index.recordProgress('local:test', 'song_249', 100);
  return mgr;
}

Widget _wrap(DirectSourceManager mgr, Widget child) =>
    ChangeNotifierProvider<DirectSourceManager>.value(
      value: mgr,
      child: MaterialApp(home: Scaffold(body: child)),
    );

/// 挂完整的歌曲信息内容页（页签栏 + 子页）：表格/冻结开关在页签栏里。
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
    mgr = await _seed();
  });

  testWidgets('播放数据·窄屏卡片：可滚动卡片列表，不渲染分页表格', (tester) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_wrap(mgr, const PlayDetailScreen()));
    await tester.pumpAndSettle();

    // 默认次数降序：song_249（24.9 次）在最前。
    expect(find.text('歌曲 249'), findsOneWidget);
    expect(find.text('24.9 次'), findsOneWidget);
    expect(find.byKey(const Key('play-detail-table')), findsNothing);
    // 总览播放数据在筛选行右侧，与曲数合并成一条（不再独占左上角一行）。
    expect(find.textContaining('共 250 首 · 累计'), findsOneWidget);

    // 扁平开关：仅看有播放（song_0 没有播放记录）。
    expect(find.text('仅看有播放'), findsOneWidget);
    await tester.tap(find.text('仅看有播放'));
    await tester.pumpAndSettle();
    // 过滤后显示「过滤后 / 全部」，总量与累计仍在同一行。
    expect(find.textContaining('249 / 250 首 · 累计'), findsOneWidget);

    // 展开卡片看明细行。
    await tester.tap(find.text('歌曲 249'));
    await tester.pumpAndSettle();
    expect(find.text('播放时长'), findsOneWidget);
    expect(find.text('歌曲时长'), findsOneWidget);
    // 排序改为单一下拉菜单，展开卡片后只剩明细行这一处。
    expect(find.text('排序：次数 ↓'), findsOneWidget);
    expect(find.text('长期平均进度'), findsOneWidget);
    expect(find.text('长期中位进度'), findsOneWidget);
    expect(find.text('100%'), findsWidgets);
  });

  testWidgets('播放数据·宽屏分页表格：只渲染当前页 25 行', (tester) async {
    // 新增「长期平均进度」列后各列可读下限之和增加，宽度给足以保持自适应表头。
    tester.view.physicalSize = const Size(1320, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_wrap(mgr, const PlayDetailScreen()));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('play-detail-table')), findsOneWidget);
    expect(find.text('歌曲 249'), findsOneWidget);
    // 总量与累计在同一行（右侧），分页条另有 1–25 / 250。
    expect(find.textContaining('共 250 首 · 累计'), findsOneWidget);
    expect(find.text('1–25 / 250'), findsOneWidget);
    expect(find.text('长期平均进度'), findsOneWidget);
    expect(find.text('长期中位进度'), findsOneWidget);
    expect(find.text('100%'), findsWidgets);
    // 第 26 名不在当前页，未被构建。
    expect(find.text('歌曲 224'), findsNothing);

    // 表头可排序：点歌曲名 → 升序，第 1 页出现歌曲 0。
    await tester.tap(find.text('歌曲名'));
    await tester.pumpAndSettle();
    expect(find.text('歌曲 0'), findsOneWidget);

    // 表头可拖拽：列宽写入持久化设置。
    final handle = find.byKey(const ValueKey('table-resize-title'));
    expect(handle, findsOneWidget);
    await tester.drag(handle, const Offset(48, 0));
    await tester.pumpAndSettle();
    expect(mgr.settings.tableColumnWeights('library_play_detail'), isNotNull);
  });

  testWidgets('元数据·窄屏卡片：展开 12 维明细', (tester) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_wrap(mgr, const MetaDetailScreen()));
    await tester.pumpAndSettle();

    // 默认歌曲名升序：song_0 在最前（种子数据多数字段留空 → 有缺失）。
    expect(find.text('歌曲 0'), findsOneWidget);
    expect(find.textContaining('缺 '), findsWidgets);

    await tester.tap(find.text('歌曲 0'));
    await tester.pumpAndSettle();
    expect(find.text('专辑歌手'), findsOneWidget);
    expect(find.text('封面'), findsOneWidget);
  });

  testWidgets('元数据·窄屏：筛选与排序菜单', (tester) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_wrap(mgr, const MetaDetailScreen()));
    await tester.pumpAndSettle();

    expect(find.text('筛选：全部'), findsOneWidget);
    expect(find.text('排序：歌曲名 ↑'), findsOneWidget);

    await tester.tap(find.text('筛选：全部'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('缺专辑'));
    await tester.pumpAndSettle();
    expect(find.text('筛选：缺专辑'), findsOneWidget);
    // 种子里 i%3==0 的 84 首没有专辑。
    expect(find.text('84 / 250 首'), findsOneWidget);

    await tester.tap(find.text('排序：歌曲名 ↑'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('缺失数'));
    await tester.pumpAndSettle();
    expect(find.text('排序：缺失数 ↓'), findsOneWidget);
  });

  testWidgets('元数据·宽屏分页表格：14 列与缺失值直显', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_wrap(mgr, const MetaDetailScreen()));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('meta-detail-table')), findsOneWidget);
    expect(find.text('缺失数'), findsOneWidget);
    expect(find.text('1–25 / 250'), findsOneWidget);

    final handle = find.byKey(const ValueKey('table-resize-title'));
    expect(handle, findsOneWidget);
    await tester.drag(handle, const Offset(40, 0));
    await tester.pumpAndSettle();
    expect(mgr.settings.tableColumnWeights('library_meta_detail'), isNotNull);
  });

  testWidgets('歌手详情：窄屏也同时有摘要与逐身份卡片', (tester) async {
    // 写隔离的 Future 要在真实异步环境里等，否则 widget test 会挂住。
    await tester.runAsync(() async {
      for (final (key, status) in [
        ('a1', 'resolved'),
        ('a2', 'ambiguous'),
        ('a3', 'pending'),
        ('a4', 'local'),
      ]) {
        await mgr.index.artistUpsert(
          artistKey: key,
          canonicalKey: key,
          displayName: key,
          status: status,
          errorCount: 0,
          nextAt: 0,
        );
      }
    });
    tester.view.physicalSize = const Size(800, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_wrap(mgr, const ArtistDetailScreen()));
    await tester.pumpAndSettle();

    // 摘要：解析概览 + 四个状态条 + 一条映射条。
    expect(find.text('解析概览'), findsOneWidget);
    expect(find.text('1 个 · 25%'), findsNWidgets(4));
    expect(find.text('0 / 250 首 · 0%'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNWidgets(5));
    // 逐身份卡片：四个身份各一张，此前窄屏只有汇总、看不到具体是谁。
    for (final name in ['a1', 'a2', 'a3', 'a4']) {
      expect(find.text(name), findsOneWidget, reason: '应有 $name 的卡片');
    }
  });

  testWidgets('格式详情：与总览/歌手同一套条状展示与卡片', (tester) async {
    tester.view.physicalSize = const Size(800, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_wrap(mgr, const FormatDetailScreen()));
    await tester.pumpAndSettle();

    // 一张卡片承载三条 CoverageCell，文案走 infoCountLabel 口径。
    expect(find.byType(AppPanel), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNWidgets(3));
    expect(find.text('125 首 · 50%'), findsOneWidget);
    expect(find.text('75 首 · 30%'), findsOneWidget);
    expect(find.text('50 首 · 20%'), findsOneWidget);
    expect(find.text('共 250 首 · 3 种格式'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('格式详情：窄屏不溢出', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_wrap(mgr, const FormatDetailScreen()));
    await tester.pumpAndSettle();

    expect(find.text('125 首 · 50%'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('格式详情·宽屏表格：占比/总大小/平均大小/估算码率列', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_wrap(mgr, const FormatDetailScreen()));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('format-detail-table')), findsOneWidget);
    // 默认按「曲目」降序，该列表头带方向箭头，故单独断言。
    for (final h in ['格式', '占比', '总大小', '平均大小', '平均时长', '估算码率']) {
      expect(find.text(h), findsOneWidget, reason: '表头应含 $h');
    }
    expect(find.textContaining('曲目'), findsWidgets);
    // 三种格式各一行；占比按曲目数算（125/250 = 50.0%）。
    expect(find.text('mp3'), findsOneWidget);
    expect(find.text('50.0%'), findsOneWidget);
    // 有格式行就不可能再有卡片。
    expect(find.byType(AppPanel), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('歌手详情·宽屏表格：状态徽标与逐身份行', (tester) async {
    await tester.runAsync(() async {
      for (final (key, status) in [
        ('a1', 'resolved'),
        ('a2', 'ambiguous'),
        ('a3', 'pending'),
        ('a4', 'local'),
      ]) {
        await mgr.index.artistUpsert(
          artistKey: key,
          canonicalKey: key,
          displayName: key,
          status: status,
          errorCount: 0,
          nextAt: 0,
        );
      }
    });
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_wrap(mgr, const ArtistDetailScreen()));
    await tester.pumpAndSettle();

    // 表格态同样带摘要卡（此前只有卡片态有汇总）。
    expect(find.text('解析概览'), findsOneWidget);
    expect(find.byKey(const Key('artist-detail-table')), findsOneWidget);
    // 默认按「曲目」降序，该列表头带方向箭头，故单独断言。
    for (final h in ['歌手', '类型', '最近解析']) {
      expect(find.text(h), findsOneWidget, reason: '表头应含 $h');
    }
    // 「解析状态」既是表头、也出现在摘要的状态名里，故用 findsWidgets。
    expect(find.text('解析状态'), findsWidgets);
    expect(find.textContaining('曲目'), findsWidgets);
    // 四个身份各一行；状态徽标在表格行与摘要中各出现一次。
    expect(find.text('a1'), findsOneWidget);
    for (final label in ['已解析', '待确认', '待解析', '未命中']) {
      expect(find.text(label), findsNWidgets(2),
          reason: '$label 应在表格徽标与摘要分布各出现一次');
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('歌手详情：状态筛选用同一套 rows，两态都生效', (tester) async {
    await tester.runAsync(() async {
      for (final (key, status) in [
        ('r1', 'resolved'),
        ('m1', 'ambiguous'),
        ('l1', 'local'),
        ('p1', 'pending'),
      ]) {
        await mgr.index.artistUpsert(
          artistKey: key,
          canonicalKey: key,
          displayName: key,
          status: status,
          errorCount: 0,
          nextAt: 0,
        );
      }
    });
    tester.view.physicalSize = const Size(800, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_wrap(mgr, const ArtistDetailScreen()));
    await tester.pumpAndSettle();

    // 菜单项文本与摘要/徽标重名（如「未命中」），必须限定在 PopupMenuItem 内点。
    Future<void> pickFilter(String from, String to) async {
      await tester.tap(find.text('筛选：$from'));
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(
        of: find.byType(PopupMenuItem<String>),
        matching: find.text(to),
      ));
      await tester.pumpAndSettle();
    }

    // 默认全部：四个身份都在。
    expect(find.text('r1'), findsOneWidget);
    expect(find.text('p1'), findsOneWidget);
    expect(find.text('4 / 4 个身份'), findsOneWidget);

    // 切「待处理」：只剩未解析成功的三个。
    await pickFilter('全部', '待处理');
    expect(find.text('筛选：待处理'), findsOneWidget);
    expect(find.text('r1'), findsNothing, reason: '已解析不在待处理里');
    expect(find.text('m1'), findsOneWidget);
    expect(find.text('l1'), findsOneWidget);
    expect(find.text('p1'), findsOneWidget);
    expect(find.text('3 / 4 个身份'), findsOneWidget);

    // 具体状态：只剩未命中。
    await pickFilter('待处理', '未命中');
    expect(find.text('l1'), findsOneWidget);
    expect(find.text('m1'), findsNothing);
    expect(find.text('1 / 4 个身份'), findsOneWidget);
  });

  testWidgets('元数据表格态铺满内容区，卡片态仍 1080 居中', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    // 开关在页签栏，必须挂完整内容页才有。
    await tester.pumpWidget(_wrapNav(mgr, LibraryInfoPage.meta));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('meta-detail-table')), findsOneWidget);
    // 表格态铺满内容区（工具栏动作行内边距 16，pill 内还有图标+内边距）。
    final tableLeft = tester.getTopLeft(find.text('筛选：全部')).dx;
    expect(tableLeft, lessThan(100));

    // 关掉表格 → 回卡片态，工具栏回到 1080 居中（左缘明显右移）。
    await tester.tap(find.byTooltip('切换为卡片'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('meta-detail-table')), findsNothing);
    final cardLeft = tester.getTopLeft(find.text('筛选：全部')).dx;
    expect(cardLeft, greaterThan(tableLeft + 100));
    expect(mgr.settings.libraryInfoTable, isFalse);
  });

  testWidgets('表格/冻结开关固定在页签栏右侧：切子页、切形态都不移动', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_wrapNav(mgr, LibraryInfoPage.meta));
    await tester.pumpAndSettle();

    // 两个按钮都在页签栏（同一行 y），且在右侧。
    final metaTableBtn = tester.getCenter(find.byTooltip('切换为卡片'));
    final metaFreezeBtn = tester.getCenter(find.byTooltip('取消冻结首列'));
    expect(metaTableBtn.dy, metaFreezeBtn.dy, reason: '两个开关同一行');
    expect(metaTableBtn.dx, greaterThan(1000), reason: '应贴右侧');
    expect(metaTableBtn.dy, lessThan(60), reason: '应位于页签栏');

    // 切到卡片态：位置不变（这是本次要修的「按钮飘来飘去」）。
    await tester.tap(find.byTooltip('切换为卡片'));
    await tester.pumpAndSettle();
    expect(tester.getCenter(find.byTooltip('切换为表格')), metaTableBtn);

    // 切到其他子页：位置同样不变。
    await tester.tap(find.byKey(const ValueKey('library-info-tab-overview')));
    await tester.pumpAndSettle();
    expect(tester.getCenter(find.byTooltip('切换为表格')), metaTableBtn);
    expect(tester.getCenter(find.byTooltip('取消冻结首列')), metaFreezeBtn);
  });

  testWidgets('冻结首列开关：关掉后首列随横向滚动', (tester) async {
    tester.view.physicalSize = const Size(900, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_wrapNav(mgr, LibraryInfoPage.meta));
    await tester.pumpAndSettle();
    expect(mgr.settings.libraryInfoFreezeFirst, isTrue, reason: '默认冻结');

    // 冻结态：首列不在横向滚动视图里——它是滚动区之外的独立 SizedBox。
    // 关掉冻结后首列并入滚动区，于是「横向滚动视图里能找到首列」即为判据。
    Finder firstCellInHScroll() => find.descendant(
          of: find.byWidgetPredicate((w) =>
              w is SingleChildScrollView &&
              w.scrollDirection == Axis.horizontal),
          matching: find.text('歌曲 0'),
        );
    expect(firstCellInHScroll(), findsNothing, reason: '冻结态首列在滚动区外');

    await tester.tap(find.byTooltip('取消冻结首列'));
    await tester.pumpAndSettle();
    expect(mgr.settings.libraryInfoFreezeFirst, isFalse);
    expect(firstCellInHScroll(), findsWidgets, reason: '关闭后首列并入滚动区');
  });
}
