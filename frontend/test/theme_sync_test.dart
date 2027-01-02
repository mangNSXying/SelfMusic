import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/theme/theme_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('主题本地变更回调；远端应用抑制回声并校验非法值', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final provider = ThemeProvider(autoLoad: false);
    final events = <String>[];
    provider.onSettingChanged = (key, value) => events.add('$key=$value');

    // 未显式设置过的默认值不参与补种。
    expect(await provider.syncValue(ThemeProvider.syncKeyMode), isNull);
    expect(await provider.syncValue(ThemeProvider.syncKeyAccent), isNull);
    expect(await provider.syncValue(ThemeProvider.syncKeyBackground), isNull);
    expect(await provider.syncValue(ThemeProvider.syncKeyPureDark), isNull);
    expect(provider.pureDark, isTrue, reason: '纯净深色默认开启');

    const accent = Color(0xFF123456);
    const background = Color(0xFF101010);
    await provider.setThemeMode(ThemeMode.dark);
    await provider.setAccent(accent);
    await provider.setBackground(background);
    await provider.setPureDark(false);
    expect(events, [
      'theme_mode=dark',
      'theme_accent=${accent.toARGB32()}',
      'theme_background=${background.toARGB32()}',
      'theme_pure_dark=0',
    ]);

    expect(await provider.syncValue(ThemeProvider.syncKeyMode), 'dark');
    expect(await provider.syncValue(ThemeProvider.syncKeyAccent),
        accent.toARGB32().toString());
    expect(await provider.syncValue(ThemeProvider.syncKeyBackground),
        background.toARGB32().toString());
    expect(await provider.syncValue(ThemeProvider.syncKeyPureDark), '0');

    events.clear();
    expect(
        await provider.applyRemoteSyncValue(ThemeProvider.syncKeyMode, 'light'),
        isTrue);
    expect(provider.themeMode, ThemeMode.light);
    expect(
        await provider.applyRemoteSyncValue(
            ThemeProvider.syncKeyBackground, ''),
        isTrue);
    expect(provider.background, isNull);
    expect(
        await provider.applyRemoteSyncValue(ThemeProvider.syncKeyPureDark, '1'),
        isTrue);
    expect(provider.pureDark, isTrue);
    expect(
        await provider.applyRemoteSyncValue(ThemeProvider.syncKeyPureDark, 'x'),
        isFalse);
    expect(
        await provider.applyRemoteSyncValue(ThemeProvider.syncKeyAccent, '-1'),
        isFalse);
    expect(
        await provider.applyRemoteSyncValue(ThemeProvider.syncKeyMode, 'bogus'),
        isFalse);
    expect(events, isEmpty, reason: '远端应用不得回推');

    await provider.resetDefaults();
    expect(events, [
      'theme_accent=${AppTheme.defaultAccent.toARGB32()}',
      'theme_background=',
      'theme_mode=system',
      'theme_pure_dark=1',
    ]);
    expect(await provider.syncValue(ThemeProvider.syncKeyBackground), '');
    expect(await provider.syncValue(ThemeProvider.syncKeyPureDark), '1');
  });

  test('纯净深色将深色主题大面积底色压成纯黑，浅色与关闭时不受影响', () {
    final pure = AppTheme.build(brightness: Brightness.dark, pureDark: true);
    expect(pure.palette.background, Colors.black);
    expect(pure.palette.surface, Colors.black);
    expect(pure.palette.fieldSurface, Colors.black);
    expect(pure.themeData.scaffoldBackgroundColor, Colors.black);
    expect(pure.themeData.colorScheme.surface, Colors.black);
    expect(pure.themeData.colorScheme.surfaceContainerHigh, Colors.black);
    expect(
      (pure.themeData.dialogTheme.shape as RoundedRectangleBorder).side.color,
      pure.palette.hairline,
      reason: '纯黑弹窗与背景同色，需要 hairline 描边区分边界',
    );

    final customPure = AppTheme.build(
      brightness: Brightness.dark,
      background: const Color(0xFF101010),
      pureDark: true,
    );
    expect(customPure.palette.background, Colors.black);

    final normal = AppTheme.build(brightness: Brightness.dark, pureDark: false);
    expect(normal.palette.background, isNot(Colors.black));
    expect(normal.palette.surface, isNot(Colors.black));

    final light = AppTheme.build(brightness: Brightness.light, pureDark: true);
    expect(light.palette.background, isNot(Colors.black));
  });
}
