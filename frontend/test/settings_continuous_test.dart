import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/theme/app_spacing.dart';
import 'package:selfmusic/widgets/row_list.dart' show rowListInsetOf;
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/widgets/settings_scroll_page.dart';
import 'package:selfmusic/widgets/settings_section_header.dart';

/// 守卫：设置页是**一张连续滚动的页面**。
///
/// 三个契约：
/// 1. 六个分区的页头同时存在（不再是一页一个分区）；
/// 2. 侧栏点分区 = 定位到该段（`settingsScrollRequest`），重复点同一段也生效；
/// 3. 滚动到哪一段，`settingsInView` 就跟到哪一段（顶栏标题/侧栏高亮的数据源），
///    但**不改路由**。
///
/// 这里用桩分区（每段固定 700 高）而不是真实面板：真实面板要拉起六个分区的
/// 全部 provider，与本文件要守的滚动行为无关。
void main() {
  const items = SettingsItem.values;

  Future<void> pumpPage(WidgetTester tester, NavigationProvider nav,
      {SettingsItem? initial}) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ChangeNotifierProvider<NavigationProvider>.value(
        value: nav,
        child: MaterialApp(
          theme: AppTheme.build().themeData,
          home: Scaffold(
            body: SettingsScrollPage(
              items: items,
              initial: initial,
              bodyOf: (item) => SizedBox(
                height: 700,
                child: Text('body-${item.name}'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('六个分区页头同时存在，且自上而下按枚举顺序排列', (tester) async {
    await pumpPage(tester, NavigationProvider());

    var last = double.negativeInfinity;
    for (final item in items) {
      final finder = find.text(item.label);
      expect(finder, findsOneWidget, reason: '缺少分区页头 ${item.label}');
      final dy = tester.getTopLeft(finder).dy;
      expect(dy, greaterThan(last), reason: '${item.label} 顺序不对');
      last = dy;
    }
  });

  testWidgets('点侧栏分区 = 滚到该段，顶栏/侧栏的数据源跟着变', (tester) async {
    final nav = NavigationProvider();
    await pumpPage(tester, nav);

    expect(nav.settingsInView.value, SettingsItem.appearance);

    nav.openSettings(SettingsItem.system);
    await tester.pumpAndSettle();

    final header = tester.getTopLeft(find.text(SettingsItem.system.label)).dy;
    // 页头自身有 12 的上内边距，文字比色带顶端低 12。
    expect(header, lessThanOrEqualTo(kSpace12),
        reason: '分区页头应停在视口顶部，实际 $header');
    expect(nav.settingsInView.value, SettingsItem.system,
        reason: '顶栏标题与侧栏高亮要跟到滚到的那一段');

    // 再滚回顶部：高亮跟着回去，但路由仍是最后点过的那个。
    await tester.drag(find.text('body-system'), const Offset(0, 8000));
    await tester.pumpAndSettle();
    expect(nav.settingsInView.value, SettingsItem.appearance);
    expect(nav.settings, SettingsItem.system, reason: '滚动不该改路由');
  });

  testWidgets('重复点同一个分区，仍会滚回它的页头', (tester) async {
    final nav = NavigationProvider();
    await pumpPage(tester, nav);

    nav.openSettings(SettingsItem.storage);
    await tester.pumpAndSettle();
    expect(nav.settingsInView.value, SettingsItem.storage);

    // 手动滚到底（离开 storage 段），再点同一个分区。
    await tester.drag(find.text('body-storage'), const Offset(0, -3000));
    await tester.pumpAndSettle();
    expect(nav.settingsInView.value, isNot(SettingsItem.storage));

    nav.openSettings(SettingsItem.storage);
    await tester.pumpAndSettle();
    expect(nav.settingsInView.value, SettingsItem.storage);
    expect(tester.getTopLeft(find.text(SettingsItem.storage.label)).dy,
        lessThanOrEqualTo(kSpace12));
  });

  testWidgets('分区页头：满宽色带，且字号高于组标题', (tester) async {
    final nav = NavigationProvider();
    await pumpPage(tester, nav);

    // 色带横向铺满「整页内容区」：只让出页面级留白（宽屏 16，见
    // [rowListInsetOf]），不能按内容宽度收窄。
    final gutter =
        rowListInsetOf(tester.element(find.byType(SettingsSectionTitle).first));
    final band = tester.getRect(find.byType(SettingsSectionTitle).first);
    expect(band.left, gutter);
    expect(band.width, 800 - gutter * 2);

    // 层级：分区标题要比组标题大一级且更粗，否则读不出「换段」
    // （相邻的分组标题也是加粗主色，只差字号的话几乎分不出）。
    // 这里把两种标题放在一起直接比渲染出来的字号，不依赖 textTheme 的取值。
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.build().themeData,
      home: const Scaffold(
        body: Column(
          children: [
            SettingsSectionTitle(SettingsItem.system),
            SettingsSectionHeader('组标题'),
          ],
        ),
      ),
    ));
    final section = tester.widget<Text>(find.text(SettingsItem.system.label));
    final group = tester.widget<Text>(find.text('组标题'));
    expect(section.style?.fontSize, isNotNull);
    expect(group.style?.fontSize, isNotNull);
    expect(section.style!.fontSize!, greaterThan(group.style!.fontSize!));
    expect(section.style?.fontWeight, FontWeight.w700);
  });

  testWidgets('带 initial 进入时直接落在该分区，不先停在顶部', (tester) async {
    final nav = NavigationProvider();
    await pumpPage(tester, nav, initial: SettingsItem.network);

    expect(tester.getTopLeft(find.text(SettingsItem.network.label)).dy,
        lessThanOrEqualTo(kSpace12));
    expect(nav.settingsInView.value, SettingsItem.network);
  });
}
