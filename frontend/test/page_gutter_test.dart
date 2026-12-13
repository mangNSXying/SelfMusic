import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/theme/app_spacing.dart';
import 'package:selfmusic/widgets/row_list.dart' show contentInsetLeft, rowListInsetOf;
import 'package:selfmusic/widgets/row_list.dart' show contentInsetLeft;

/// 守卫：页面级左右留白（让开侧栏 / 右队列的接缝阴影）。
///
/// 口径：宽屏 16、窄屏 0；加上页面自身 16 的内边距，内容左缘正好落在内容页
/// 列表行的基线上（`contentInsetLeft` = 宽 32 / 窄 16）。设置页、歌曲信息、
/// 关于软件、设置子页都用它，所以只在这里守一次。
void main() {
  Future<(double gutter, double baseline)> measure(
      WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    late double gutter;
    late double baseline;
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) {
        gutter = rowListInsetOf(context);
        baseline = contentInsetLeft(context);
        return const SizedBox.shrink();
      }),
    ));
    return (gutter, baseline);
  }

  testWidgets('宽屏让出 16：内容左缘与列表行同基线（32）', (tester) async {
    final (gutter, baseline) = await measure(tester, const Size(1280, 800));
    expect(gutter, kSpace16);
    expect(kSpace16 + gutter, baseline, reason: '16 页面内边距 + 16 接缝留白');
  });

  testWidgets('窄屏不让：没有侧栏也没有接缝阴影', (tester) async {
    final (gutter, baseline) = await measure(tester, const Size(400, 800));
    expect(gutter, 0);
    expect(kSpace16 + gutter, baseline);
  });
}
