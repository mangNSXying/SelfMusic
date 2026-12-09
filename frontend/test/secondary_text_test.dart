import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/widgets/section_title.dart' show secondaryTextStyle;

/// 守卫：次要说明文字必须比主信息「更小更浅」。
///
/// 这条不是审美洁癖——`ListTile` 会把副标题颜色强行改写成 `onSurface`
/// （见 flutter 的 `list_tile.dart` 里 `subtitleStyle.copyWith(color:
/// effectiveColor)`），所以只要调用点漏了 `secondaryTextStyle`，那一行就会
/// 和标题一样重；而这种回归在代码里完全看不出来，只能靠断言拦。
void main() {
  testWidgets('次要文字比正文更小、且比正文更浅', (tester) async {
    late TextStyle style;
    late ThemeData theme;
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.build().themeData,
      home: Builder(builder: (context) {
        theme = Theme.of(context);
        style = secondaryTextStyle(context)!;
        return const SizedBox();
      }),
    ));

    final body = theme.textTheme.bodyMedium!;

    expect(style.fontSize, lessThan(body.fontSize!),
        reason: '次要文字必须比正文小');
    expect(style.color, isNot(theme.colorScheme.onSurface),
        reason: '次要色若与正文同色，会和标题抢视觉重量');
  });

  test('主题把 onSurfaceVariant 覆写成真正的次要色', () {
    final built = AppTheme.build();
    final scheme = built.themeData.colorScheme;

    expect(scheme.onSurfaceVariant, built.palette.textSecondary,
        reason: '不覆写时它是 seed 派生色，实测与 onSurface 几乎同色');
    expect(scheme.onSurfaceVariant, isNot(scheme.onSurface));
    // 浅色下次要色应当明显更浅（亮度更高）。
    expect(scheme.onSurfaceVariant.computeLuminance(),
        greaterThan(scheme.onSurface.computeLuminance()));
  });
}
