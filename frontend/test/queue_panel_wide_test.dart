import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/layout/app_shell.dart';
import 'package:selfmusic/layout/mini_player_bar.dart';
import 'package:selfmusic/layout/queue_panel.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/theme/theme_provider.dart';
import 'package:selfmusic/widgets/app_icons.dart';
import 'package:selfmusic/widgets/app_volume_control.dart';
import 'package:selfmusic/widgets/player_controls.dart';
import 'package:selfmusic/widgets/player_sheet_anim.dart';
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

/// 宽屏右侧队列面板回归（2026-09-30 平板真机：打开即空白/渲染错乱）。
///
/// 根因：AppShell 宽屏分支把 QueuePanel 以 width=null 塞进 Row——Row 的
/// 非 flex 子项拿到**无界宽度**，面板头部 Row 里的 Spacer(flex) 抛
/// "non-zero flex but incoming width constraints are unbounded"，
/// 整棵子树布局失败 → 面板空白。窄屏走 ModalBottomSheet（有界约束）不受
/// 影响，所以手机/窄窗口一直正常，恒宽屏的平板必炸。
///
/// 回归口径：宽屏打开面板后布局零异常，面板可见且宽度为 kQueuePanelWidth。
void main() {
  testWidgets('宽屏队列面板：打开后正常渲染（无 unbounded 布局异常）', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
      final dir = await Directory.systemTemp.createTemp('selfmusic_queue_');
      PathProviderPlatform.instance = _FakePathProvider(dir.path);
      direct = DirectSourceManager();
      await direct.init();
      // 非空队列：验证计数栏显示真实长度（不触真实装载）。
      player = PlayerProvider();
      player.loadOverride = (s, src) async {};
      await player.playQueue([for (var i = 1; i <= 3; i++) _song(i)],
          source: _FakeSource());
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    // 宽屏形态：width > 900 门槛之上（与平板横竖屏一致走右侧面板分支）。
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    // 模拟状态栏：面板顶部内容必须让开（顶栏由内容列的 SafeArea 消费，
    // 面板与内容列并排整高，需自行 SafeArea）。
    tester.view.padding = const FakeViewPadding(top: 60, bottom: 0);
    addTearDown(tester.view.reset);

    final nav = NavigationProvider();
    await tester.pumpWidget(
      MaterialApp(
        home: _Host(nav: nav, direct: direct, player: player),
      ),
    );

    nav.toggleQueue(); // 宽屏：右侧面板分支（与迷你栏队列按钮同路径）
    await tester.pump();
    await tester.pump();

    // 修复前：unbounded flex 布局异常 → 面板整棵子树布局失败（空白）。
    expect(tester.takeException(), isNull);
    expect(find.byType(QueuePanel), findsOneWidget);
    expect(find.text('播放队列'), findsOneWidget);
    // 计数栏：与窄屏窗口一致，显示 1 基播放位置（当前第 1 / 共 3 首）。
    expect(find.text('第 1 / 3 首'), findsOneWidget);
    expect(tester.getSize(find.byType(QueuePanel)).width, kQueuePanelWidth);
    // 三列条总高 = 内容条高 + 悬浮卡片留白（左右各 kMiniCardMargin，
    // 上 kMiniCardMarginTop、下 kMiniCardMargin）。卡片必须与边缘脱开，
    // 四角才不会被裁掉。
    expect(tester.getSize(find.byType(MiniPlayerBar)).height,
        kMiniPlayerBarHeight + kMiniCardMargin + kMiniCardMarginTop);
    // 右列三枚工具同尺寸、同图标、同间距（队列保留自己的上滑手势）。
    final modeButton = find.descendant(
        of: find.byType(ModeButton), matching: find.byType(IconButton));
    final volumeButton = find.descendant(
        of: find.byType(AppVolumeButton), matching: find.byType(IconButton));
    final queueButton =
        find.byWidgetPredicate((w) => w is IconButton && w.tooltip == '播放队列');
    final modeRect = tester.getRect(modeButton);
    final volumeRect = tester.getRect(volumeButton);
    final queueRect = tester.getRect(queueButton);
    expect(modeRect.size, const Size(kMiniToolButtonSize, kMiniToolButtonSize));
    expect(
        volumeRect.size, const Size(kMiniToolButtonSize, kMiniToolButtonSize));
    expect(
        queueRect.size, const Size(kMiniToolButtonSize, kMiniToolButtonSize));
    expect(volumeRect.left - modeRect.right, kMiniToolGap);
    expect(queueRect.left - volumeRect.right, kMiniToolGap);
    expect(tester.getSize(find.byType(AppVolumeIcon)).width, kMiniToolIconSize);
    final modeIcon = find.byWidgetPredicate(
        (w) => w is AppIcon && w.icon == AppIconData.playlistPlay);
    expect(tester.getSize(modeIcon).width, kMiniToolIconSize);
    // 面板顶部内容必须让开状态栏（2026-09-30 真机：顶部留白不足）。
    expect(tester.getTopLeft(find.text('播放队列')).dy, greaterThanOrEqualTo(60));
  });

  testWidgets('宽屏队列面板：常驻挂载下每次展开都定位当前曲', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
      final dir = await Directory.systemTemp.createTemp('selfmusic_queue2_');
      PathProviderPlatform.instance = _FakePathProvider(dir.path);
      direct = DirectSourceManager();
      await direct.init();
      player = PlayerProvider();
      player.loadOverride = (s, src) async {};
      // 40 首、从第 31 首起播：首屏（约 9 行）看不到当前曲，必须靠展开定位。
      await player.playQueue([for (var i = 1; i <= 40; i++) _song(i)],
          index: 30, source: _FakeSource());
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    expect(player.currentIndex, 30);
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final nav = NavigationProvider();
    await tester.pumpWidget(
      MaterialApp(home: _Host(nav: nav, direct: direct, player: player)),
    );

    // 面板常驻挂载（宽度 0），State 的 initState 早在启动时跑过。
    nav.toggleQueue();
    await tester.pump();
    await tester.pump();

    final scrollable = find.descendant(
        of: find.byType(QueuePanel), matching: find.byType(Scrollable));
    expect(scrollable, findsOneWidget);
    final pos = tester.state<ScrollableState>(scrollable).position;
    expect(pos.pixels, greaterThan(0),
        reason: '修复前展开恒停在队首（initState 只在启动空面板时定位过一次）');

    // 收起再展开：当前曲不变则仍应定位（证明每次开合都会跳，而非只首开一次）。
    nav.toggleQueue();
    await tester.pump();
    await tester.pump();
    nav.toggleQueue();
    await tester.pump();
    await tester.pump();
    expect(tester.state<ScrollableState>(scrollable).position.pixels,
        greaterThan(0));
  });

  testWidgets('手机横屏队列展开到 224：回退条保留上一首且不溢出', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
      final dir =
          await Directory.systemTemp.createTemp('selfmusic_queue_narrow_');
      PathProviderPlatform.instance = _FakePathProvider(dir.path);
      direct = DirectSourceManager();
      await direct.init();
      player = PlayerProvider();
      player.loadOverride = (s, src) async {};
      await player.playQueue([for (var i = 1; i <= 3; i++) _song(i)],
          source: _FakeSource());
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    // 844 − 260 侧栏 − 360 队列 = 迷你条只剩 224，走极窄回退。
    tester.view.physicalSize = const Size(844, 390);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final nav = NavigationProvider();
    await tester.pumpWidget(
      MaterialApp(home: _Host(nav: nav, direct: direct, player: player)),
    );
    nav.toggleQueue();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(tester.takeException(), isNull);
    expect(find.byType(PlayPauseButton), findsOneWidget);
    final bar = find.byType(MiniPlayerBar);
    final prev = find.descendant(
      of: bar,
      matching: find.byWidgetPredicate(
          (w) => w is AppIcon && w.icon == AppIconData.skipPrevious),
    );
    expect(prev, findsOneWidget);
    final queueIcon = find.descendant(
      of: bar,
      matching: find.byWidgetPredicate((w) =>
          w is AppIcon &&
          (w.icon == AppIconData.queueMusic ||
              w.icon == AppIconData.queueMusicFilled)),
    );
    expect(queueIcon, findsOneWidget);
    final queueWidget = tester.widget<AppIcon>(queueIcon);
    expect(queueWidget.size, 20);
    expect(queueWidget.padding, closeTo(20 * 0.02, 1e-9));
    expect(tester.getSize(prev), const Size(20, 20));
  });
}

/// 照 main.dart Root 的装配：PlayerSheetAnimator 需要 TickerProvider，
/// 由宿主 State 提供；宽屏下 Sidebar/迷你栏都会在首帧构建。
class _Host extends StatefulWidget {
  const _Host({required this.nav, required this.direct, required this.player});
  final NavigationProvider nav;
  final DirectSourceManager direct;
  final PlayerProvider player;

  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> with TickerProviderStateMixin {
  late final PlayerSheetAnimator _sheetAnim;

  @override
  void initState() {
    super.initState();
    _sheetAnim = PlayerSheetAnimator(
      vsync: this,
      progress: widget.nav.playerProgress,
    );
  }

  @override
  void dispose() {
    _sheetAnim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        Provider<PlayerSheetAnimator>.value(value: _sheetAnim),
        ChangeNotifierProvider<DirectSourceManager>.value(value: widget.direct),
        ChangeNotifierProvider<NavigationProvider>.value(value: widget.nav),
        ChangeNotifierProvider<PlayerProvider>.value(value: widget.player),
        // 宽屏首帧即构建 Sidebar（_sidebarVisible 初始 true），需要主题。
        // autoLoad=false 绕开 secure storage。
        ChangeNotifierProvider<ThemeProvider>.value(
            value: ThemeProvider(autoLoad: false)),
      ],
      child: const AppShell(content: SizedBox()),
    );
  }
}
