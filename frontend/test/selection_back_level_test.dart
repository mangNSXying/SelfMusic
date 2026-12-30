import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/widgets/list_selection.dart';
import 'package:selfmusic/widgets/selection_back_level.dart';

class _SelectionHost extends StatefulWidget {
  const _SelectionHost();

  @override
  State<_SelectionHost> createState() => _SelectionHostState();
}

class _SelectionHostState extends State<_SelectionHost>
    with SelectionBackLevelMixin<_SelectionHost> {
  final Selection<int> _sel = Selection<int>();

  @override
  Selection<dynamic> get selection => _sel;

  @override
  void cancelSelection() => setState(_sel.cancel);

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        TextButton(
          onPressed: () => setState(() => _sel.startWith(1)),
          child: const Text('开始多选'),
        ),
        if (_sel.active) const Text('多选中'),
      ],
    );
  }
}

void main() {
  testWidgets('多选激活时注册返回层，返回先退出多选', (tester) async {
    final nav = NavigationProvider();
    await tester.pumpWidget(
      ChangeNotifierProvider<NavigationProvider>.value(
        value: nav,
        child: const MaterialApp(home: Scaffold(body: _SelectionHost())),
      ),
    );

    await tester.tap(find.text('开始多选'));
    await tester.pump();
    expect(find.text('多选中'), findsOneWidget);
    expect(nav.hasSelectionLevel, isTrue);

    expect(nav.backToPrevious(), isTrue);
    await tester.pump();
    expect(find.text('多选中'), findsNothing);
    expect(nav.hasSelectionLevel, isFalse);
  });

  testWidgets('TickerMode 关闭的隐藏表面不占用返回层，恢复可见后重新注册', (tester) async {
    final nav = NavigationProvider();
    final visible = ValueNotifier<bool>(false);
    await tester.pumpWidget(
      ChangeNotifierProvider<NavigationProvider>.value(
        value: nav,
        child: MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<bool>(
              valueListenable: visible,
              builder: (_, on, child) => TickerMode(enabled: on, child: child!),
              child: const _SelectionHost(),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('开始多选'));
    await tester.pump();
    expect(find.text('多选中'), findsOneWidget);
    expect(nav.hasSelectionLevel, isFalse, reason: '隐藏页面的多选不消费返回');

    visible.value = true;
    await tester.pump();
    expect(nav.hasSelectionLevel, isTrue);

    expect(nav.backToPrevious(), isTrue);
    await tester.pump();
    expect(find.text('多选中'), findsNothing);
    expect(nav.hasSelectionLevel, isFalse);
  });

  testWidgets('页面销毁时注销返回层', (tester) async {
    final nav = NavigationProvider();
    await tester.pumpWidget(
      ChangeNotifierProvider<NavigationProvider>.value(
        value: nav,
        child: const MaterialApp(home: Scaffold(body: _SelectionHost())),
      ),
    );
    await tester.tap(find.text('开始多选'));
    await tester.pump();
    expect(nav.hasSelectionLevel, isTrue);

    await tester.pumpWidget(
      ChangeNotifierProvider<NavigationProvider>.value(
        value: nav,
        child: const MaterialApp(home: Scaffold(body: SizedBox.shrink())),
      ),
    );
    expect(nav.hasSelectionLevel, isFalse);
  });
}
