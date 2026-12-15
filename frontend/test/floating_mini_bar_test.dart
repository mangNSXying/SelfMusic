import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/layout/app_shell.dart';
import 'package:selfmusic/layout/mini_player_bar.dart';
import 'package:selfmusic/layout/screen_metrics.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/widgets/corner_add_button.dart';
import 'package:selfmusic/widgets/row_list.dart';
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
  final dir = await Directory.systemTemp.createTemp('selfmusic_float_');
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final direct = DirectSourceManager();
  await direct.init();
  return direct;
}

/// 底部迷你条「悬浮」：视觉上早就是卡片，但以前仍占据底部高度，把内容截断。
/// 现在它叠在内容之上，内容延伸到底；滚动内容在末尾让出 [kMiniBarOverlayHeight]，
/// 最后一项仍能滚到条上方。
void main() {
  testWidgets('迷你条叠在内容上：内容延伸到底，末行可滚到条上方', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async => direct = await _openDirect());
    addTearDown(direct.dispose);

    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<NavigationProvider>(
                create: (_) => NavigationProvider()),
            ChangeNotifierProvider<PlayerProvider>(
                create: (_) => PlayerProvider()),
          ],
          child: AppShell(
            content: RowList(
              count: 30,
              itemBuilder: (c, i) => Text('行 $i'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final bar = tester.getRect(find.byType(MiniPlayerBar));
    expect(bar.height, kMiniBarOverlayHeight);
    expect(bar.bottom, 800, reason: '条仍贴底，与之前同一位置');

    // 内容区（列表视口）一直延伸到底，不再在条上方被截断。
    final list = find.descendant(
        of: find.byType(RowList), matching: find.byType(ListView));
    expect(tester.getRect(list).bottom, 800);

    // 滚到底：最后一行停在条上方，而不是被条压住。
    final scrollable = tester.state<ScrollableState>(find.descendant(
        of: find.byType(RowList), matching: find.byType(Scrollable)));
    scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
    await tester.pump();

    final last = tester.getRect(find.text('行 29'));
    expect(last.bottom, lessThanOrEqualTo(bar.top + 0.01),
        reason: '最后一行要能滚到条上方');
  });

  testWidgets('底部安全区：迷你条底边距与内容留白随 padding 动态变化', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async => direct = await _openDirect());
    addTearDown(direct.dispose);

    const safe = 24.0;
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = const FakeViewPadding(bottom: safe);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            ChangeNotifierProvider<NavigationProvider>(
                create: (_) => NavigationProvider()),
            ChangeNotifierProvider<PlayerProvider>(
                create: (_) => PlayerProvider()),
          ],
          child: AppShell(
            content: CornerFabLayer(
              content: RowList(
                count: 30,
                itemBuilder: (c, i) => Text('行 $i'),
              ),
              fab: CornerAddButton(onPressed: () {}, tooltip: '添加'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 条总高 = 基准占高 + 底部安全区；卡片底边距 = 8 + 安全区。
    final bar = tester.getRect(find.byType(MiniPlayerBar));
    expect(bar.height, kMiniBarOverlayHeight + safe);
    expect(bar.bottom, 800);
    final card = tester.getRect(find
        .descendant(
            of: find.byType(MiniPlayerBar), matching: find.byType(Material))
        .first);
    expect(card.bottom, 800 - kMiniCardMargin - safe);

    // 内容末尾留白同步变大：滚到底最后一行仍停在条上方。
    final scrollable = tester.state<ScrollableState>(find.descendant(
        of: find.byType(RowList), matching: find.byType(Scrollable)));
    scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
    await tester.pump();
    expect(tester.getRect(find.text('行 29')).bottom,
        lessThanOrEqualTo(bar.top + 0.01));

    // 右下角按钮同样按含安全区的占高上移。
    final fab = tester.getRect(find.byType(CornerAddButton));
    expect(fab.bottom, 800 - 16 - kMiniBarOverlayHeight - safe);
  });

  testWidgets('右下角悬浮按钮随迷你条上移', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ScreenMetrics(
            windowSize: const Size(400, 800),
            contentWidth: 400,
            bottomInset: kMiniBarOverlayHeight,
            child: CornerFabLayer(
              content: const SizedBox.expand(),
              fab: CornerAddButton(onPressed: () {}, tooltip: '添加'),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final fab = tester.getRect(find.byType(CornerAddButton));
    expect(fab.bottom, 800 - kMiniBarOverlayHeight - 16);
  });
}
