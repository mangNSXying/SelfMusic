import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/layout/screen_metrics.dart';
import 'package:selfmusic/layout/sidebar.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/theme/theme_provider.dart';

/// 守卫：两处「不该有的差异」。
///
/// 1. 窄屏抽屉的侧栏必须保持固定宽度，不能铺满窗口。
///    `Scaffold.drawer` 不提供宽度约束，Material 的 Drawer 默认
///    `BoxConstraints.expand(width: 304)`——`expand` 会在窗口更窄时把侧栏
///    拉到满屏。侧栏自己钉死 `kSidebarWidth` 才能两种形态一致。
///
/// 2. 列表行左右内边距必须对称。
///    Material 3 的 `ListTile` 默认是 `only(start: 16, end: 24)`，右边多 8px
///    （给 trailing 留的余量）。主题里不显式抹平，列表右边距就会明显大于左边。
void main() {
  testWidgets('窄屏抽屉里的侧栏不铺满窗口', (tester) async {
    // 400 宽 < M3 Drawer 默认 304 之外的任何拉伸条件，足以暴露 expand 行为。
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final nav = NavigationProvider();
    final scaffoldKey = GlobalKey<ScaffoldState>();

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<NavigationProvider>.value(value: nav),
          ChangeNotifierProvider<ThemeProvider>.value(
              value: ThemeProvider(autoLoad: false)),
        ],
        child: MaterialApp(
          theme: AppTheme.build().themeData,
          home: Scaffold(
            key: scaffoldKey,
            drawer: const Sidebar(),
            body: const SizedBox(),
          ),
        ),
      ),
    );

    scaffoldKey.currentState!.openDrawer();
    await tester.pumpAndSettle();

    final box = tester.getRect(find.byType(Sidebar));
    expect(box.width, kSidebarWidth,
        reason: '侧栏必须钉死 $kSidebarWidth，不能随窗口变宽');
    expect(box.width, lessThan(400),
        reason: '窄屏下侧栏不该铺满整个窗口');
  });

  test('列表行的水平内边距左右对称', () {
    final padding = AppTheme.build().themeData.listTileTheme.contentPadding;
    expect(padding, isNotNull,
        reason: '必须显式给 contentPadding，否则吃 M3 默认的 16/24 不对称值');

    final resolved = padding!.resolve(TextDirection.ltr);
    expect(resolved.left, resolved.right,
        reason: '左右不对称会让列表右边距明显大于左边：'
            '左 ${resolved.left} / 右 ${resolved.right}');
  });
}
