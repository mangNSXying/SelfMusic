import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/layout/screen_metrics.dart';
import 'package:selfmusic/layout/sidebar.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/theme/theme_provider.dart';
import 'package:selfmusic/widgets/search_input.dart';

/// 守卫：三处「不该有的差异」。
///
/// 1. 窄屏抽屉的侧栏必须保持固定宽度，不能铺满窗口。
///    `Scaffold.drawer` 不提供宽度约束，Material 的 Drawer 默认
///    `BoxConstraints.expand(width: 304)`——`expand` 会在窗口更窄时把侧栏
///    拉到满屏。侧栏自己钉死 `kSidebarWidth` 才能两种形态一致。
///
/// 2. 列表行左右内边距必须对称。
///    Material 3 的 `ListTile` 默认是 `only(start: 16, end: 24)`，右边多 8px
///    （给 trailing 留的余量）。主题里不显式抹平，列表右边距就会明显大于左边。
///
/// 3. 侧栏的搜索框高度必须与其他搜索框一致。
///    `SearchInput` 的 `verticalPadding` 单独覆盖会让侧栏输入框比顶栏/列表内
///    高出一档，在贴边的窄栏里尤其显眼。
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

  testWidgets('侧栏搜索框与其他搜索框同高', (tester) async {
    final nav = NavigationProvider();

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<NavigationProvider>.value(value: nav),
          ChangeNotifierProvider<ThemeProvider>.value(
              value: ThemeProvider(autoLoad: false)),
        ],
        child: MaterialApp(
          theme: AppTheme.build().themeData,
          home: const Scaffold(body: Sidebar()),
        ),
      ),
    );
    await tester.pump();

    final sidebarField = tester.getRect(find.byType(TextField));

    // 同一主题下拉一个独立搜索框作为参照。
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.build().themeData,
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 300,
              child: SearchInput(controller: controller, hintText: '搜索'),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final plainField = tester.getRect(find.byType(TextField));
    expect(sidebarField.height, plainField.height,
        reason: '侧栏 ${sidebarField.height} vs 其他 ${plainField.height}：'
            '侧栏不应单独覆盖 verticalPadding');
  });

  testWidgets('侧栏行左右内缩对称，且与底栏同一条左缘', (tester) async {
    final nav = NavigationProvider();

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<NavigationProvider>.value(value: nav),
          ChangeNotifierProvider<ThemeProvider>.value(
              value: ThemeProvider(autoLoad: false)),
        ],
        child: MaterialApp(
          theme: AppTheme.build().themeData,
          home: const Scaffold(body: Sidebar()),
        ),
      ),
    );
    await tester.pump();

    // 设置列表的第一行（侧栏底部还有 4 行常驻动作）。
    final rows = tester.widgetList<ListTile>(find.byType(ListTile)).length;
    final first = tester.getRect(find.byType(ListTile).first);
    final bottom = tester.getRect(find.byType(ListTile).last);
    final panel = tester.getRect(find.byType(Sidebar));

    expect(first.left - panel.left, kSidebarRowInset.left,
        reason: '行签距面板左缘应为 ${kSidebarRowInset.left}');
    expect(panel.right - first.right, kSidebarRowInset.right,
        reason: '行签距面板右缘应与左侧对称');
    expect(bottom.left, first.left,
        reason: '底部动作行与设置行必须同一条左缘（同一面板两种左缘很难看）');
    expect(rows, greaterThan(1));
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
