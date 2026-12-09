import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 守卫：全站阴影必须走 `app_shadows.dart` / `app_surfaces.dart` 的 token。
///
/// 与 `spacing_literals_test` 同一个理由：散落的 `BoxShadow(...)` 字面量不会
/// 自己暴露漂移，只能靠机械检查。阴影比间距更容易出事——一处 blur 写大了
/// 就是整块界面发脏，而它不会在 diff 里显眼。
void main() {
  test('lib 下没有 token 之外的阴影构造', () {
    // token 定义文件本身。
    const allowed = <String>[
      'lib/theme/app_shadows.dart',
      'lib/theme/app_surfaces.dart',
    ];

    final shadowPattern = RegExp(r'\bBoxShadow\s*\(');

    final offenders = <String>[];

    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final path = entity.path.replaceAll(r'\', '/');
      if (allowed.any(path.endsWith)) continue;

      final lines = entity.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        if (line.trimLeft().startsWith('//')) continue;
        if (shadowPattern.hasMatch(line)) {
          offenders.add('$path:${i + 1}  ${line.trim()}');
        }
      }
    }

    expect(
      offenders,
      isEmpty,
      reason: '阴影只能在 app_shadows.dart 定义，调用点用 surfacesOf(context) '
          '取现成的档位（shadowSoft/shadowMedium/shadowHigh/...）：\n'
          '${offenders.join('\n')}',
    );
  });
}
