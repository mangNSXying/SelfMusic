import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/theme/app_surfaces.dart';

/// 守卫：分界遮罩在**接缝一侧**必须是最浓的，且只朝外衰减。
///
/// 曾经用「0 → 峰值 → 0」三段色标去模拟模糊的两侧衰减，结果接缝处完全透明、
/// 最暗点被推到内侧约 8px，跨过边界时出现「先变亮再变暗」的台阶——看上去
/// 就是阴影没接上边界。这里直接断言渐变的色标顺序。
void main() {
  /// 取出 [AppSurfaces.edgeScrim] 的渐变色标（alpha）。
  List<double> alphasOf(BoxDecoration d) {
    final g = d.gradient! as LinearGradient;
    return g.colors.map((c) => c.a).toList();
  }

  testWidgets('左侧面板：接缝在右端，右端最浓', (tester) async {
    late BoxDecoration deco;
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) {
        deco = surfacesOf(context).edgeScrim(atRight: true);
        return const SizedBox();
      }),
    ));

    final g = deco.gradient! as LinearGradient;
    final alphas = alphasOf(deco);

    // begin 在右 → colors 从右往左排：首项即接缝侧。
    expect(g.begin, Alignment.centerRight);
    expect(alphas.first, greaterThan(0),
        reason: '接缝处不能是透明的，否则会出现台阶');
    expect(alphas.last, 0, reason: '远端应衰减到 0');
    expect(alphas.first, greaterThan(alphas.last));
  });

  testWidgets('右侧面板：接缝在左端，左端最浓', (tester) async {
    late BoxDecoration deco;
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) {
        deco = surfacesOf(context).edgeScrim(atRight: false);
        return const SizedBox();
      }),
    ));

    final g = deco.gradient! as LinearGradient;
    final alphas = alphasOf(deco);

    expect(g.begin, Alignment.centerLeft);
    expect(alphas.first, greaterThan(0));
    expect(alphas.last, 0);
  });

  testWidgets('只有两个色标（单边斜坡，不是中间峰值的三段式）', (tester) async {
    late BoxDecoration deco;
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) {
        deco = surfacesOf(context).edgeScrim(atRight: true);
        return const SizedBox();
      }),
    ));

    final g = deco.gradient! as LinearGradient;
    expect(g.colors.length, 2,
        reason: '三段式会把最暗点推到内侧，接缝处变透明');
    expect(g.stops, isNull, reason: '两段线性斜坡不需要 stops');
  });
}
