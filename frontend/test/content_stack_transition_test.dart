import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/widgets/content_stack.dart';

/// 内容栈的过渡：**同层换页**（歌曲信息换页签、歌曲信息 ↔ 关于软件）也要
/// 按「切换动画」设置过渡，而不是瞬间替换。
///
/// 进出栈（长度 ±1）本来就有动画；这一组守的是「长度不变、页换了」的情况：
/// - 换的是同一族页（设置分区）→ 不播动画（页内自己处理）；
/// - 换的是不同页（歌曲信息 → 关于软件）→ 播动画，旧页留在下面当衬底。
void main() {
  String labelOf(ContentRoute route) => switch (route) {
        AboutRoute() => 'about',
        LibraryInfoRoute(:final page) => 'info-${page.name}',
        SettingsRoute(:final item) => 'settings-${item.name}',
        _ => 'other',
      };

  Widget host(List<ContentRoute> routes, PlayerTransition transition) {
    return MaterialApp(
      home: Scaffold(
        body: ContentStack(
          base: const Text('base'),
          routes: routes,
          builder: (context, route) => Text(labelOf(route)),
          transition: transition,
          baseKey: 'songs/full',
        ),
      ),
    );
  }

  double leftOf(WidgetTester tester, String text) =>
      tester.getTopLeft(find.text(text)).dx;

  testWidgets('进出栈：新页从右侧滑入', (tester) async {
    await tester
        .pumpWidget(host(const [LibraryInfoRoute(LibraryInfoPage.overview)],
            PlayerTransition.slide));
    await tester.pumpAndSettle();

    await tester.pumpWidget(host(const [
      LibraryInfoRoute(LibraryInfoPage.overview),
      AboutRoute(),
    ], PlayerTransition.slide));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(leftOf(tester, 'about'), greaterThan(0), reason: '推进过程中应在右侧');
    expect(find.text('info-overview'), findsOneWidget, reason: '旧页还是衬底');

    await tester.pumpAndSettle();
    expect(leftOf(tester, 'about'), 0);
  });

  testWidgets('同层换页：歌曲信息 → 关于软件，旧页留作衬底', (tester) async {
    await tester
        .pumpWidget(host(const [LibraryInfoRoute(LibraryInfoPage.meta)],
            PlayerTransition.slide));
    await tester.pumpAndSettle();
    expect(leftOf(tester, 'info-meta'), 0);

    await tester.pumpWidget(
        host(const [AboutRoute()], PlayerTransition.slide));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(leftOf(tester, 'about'), greaterThan(0), reason: '同层换页也要滑动');
    expect(find.text('info-meta'), findsOneWidget, reason: '旧页要留在下面当衬底');

    await tester.pumpAndSettle();
    expect(leftOf(tester, 'about'), 0);
    expect(find.text('info-meta'), findsNothing, reason: '动画结束后旧页销毁');
  });

  testWidgets('歌曲信息换页签：内容栈不动，过渡由页内做', (tester) async {
    await tester
        .pumpWidget(host(const [LibraryInfoRoute(LibraryInfoPage.overview)],
            PlayerTransition.slide));
    await tester.pumpAndSettle();

    await tester.pumpWidget(host(
        const [LibraryInfoRoute(LibraryInfoPage.play)], PlayerTransition.slide));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(leftOf(tester, 'info-play'), 0, reason: '整页不该位移（页签栏要站住）');
    expect(find.text('info-overview'), findsNothing, reason: '旧页不留在栈里');
  });

  testWidgets('设置分区：同层替换不播动画（页内自己处理）', (tester) async {
    await tester
        .pumpWidget(host(const [SettingsRoute(SettingsItem.appearance)],
            PlayerTransition.slide));
    await tester.pumpAndSettle();

    await tester.pumpWidget(
        host(const [SettingsRoute(SettingsItem.system)], PlayerTransition.slide));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(leftOf(tester, 'settings-system'), 0, reason: '分区切换不位移');
    expect(find.text('settings-appearance'), findsNothing);
  });

  testWidgets('入场/退场动画结束不重建路由子树（State 与异步加载不丢失）',
      (tester) async {
    var inits = 0;
    var disposes = 0;
    Widget counterHost(List<ContentRoute> routes) => MaterialApp(
          home: Scaffold(
            body: ContentStack(
              base: const Text('base'),
              routes: routes,
              builder: (context, route) => _StateProbe(
                key: ObjectKey(route),
                label: labelOf(route),
                onInit: () => inits++,
                onDispose: () => disposes++,
              ),
              transition: PlayerTransition.slide,
              baseKey: 'songs/full',
            ),
          ),
        );

    await tester.pumpWidget(
        counterHost(const [LibraryInfoRoute(LibraryInfoPage.overview)]));
    await tester.pumpAndSettle();
    expect(inits, 1);
    expect(disposes, 0);

    // 再压一层：新页面入场动画结束时原地保留，旧页面退居底层也不重建。
    await tester.pumpWidget(counterHost(const [
      LibraryInfoRoute(LibraryInfoPage.overview),
      AboutRoute(),
    ]));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(inits, 2);
    await tester.pumpAndSettle();
    expect(inits, 2, reason: '入场动画结束不能重建路由子树');
    expect(disposes, 0);

    // 返回：弹出页退场、底层页重新成为顶层，底层 State 仍保留。
    await tester.pumpWidget(
        counterHost(const [LibraryInfoRoute(LibraryInfoPage.overview)]));
    await tester.pumpAndSettle();
    expect(inits, 2);
    expect(disposes, 1, reason: '只应销毁被弹出的那一层');
  });

  testWidgets('关闭动画：同层换页直接定格', (tester) async {
    await tester
        .pumpWidget(host(const [LibraryInfoRoute(LibraryInfoPage.meta)],
            PlayerTransition.none));
    await tester.pumpAndSettle();

    await tester.pumpWidget(host(const [AboutRoute()], PlayerTransition.none));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(leftOf(tester, 'about'), 0);
    expect(find.text('info-meta'), findsNothing);
  });
}

class _StateProbe extends StatefulWidget {
  const _StateProbe({
    super.key,
    required this.label,
    required this.onInit,
    required this.onDispose,
  });

  final String label;
  final VoidCallback onInit;
  final VoidCallback onDispose;

  @override
  State<_StateProbe> createState() => _StateProbeState();
}

class _StateProbeState extends State<_StateProbe> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  void dispose() {
    widget.onDispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Text(widget.label);
}
