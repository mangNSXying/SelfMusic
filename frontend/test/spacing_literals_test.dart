import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 守卫：全站间距与圆角必须走 `app_spacing.dart` 的 token。
///
/// 这条测试不是审美洁癖——散落的字面量正是「同一条间距写成七八个值」
/// 的成因，而那种漂移不会自己暴露，只能靠机械检查。
///
/// 允许清单里的每一项都必须有理由，新增前先想清楚为什么不进网格。
void main() {
  test('lib 下没有网格外的间距/圆角字面量', () {
    const allowed = <String, String>{
      // 计数头上下 6：与多选栏等高，content_layout_test 钉死。
      'lib/widgets/count_header.dart': '计数头与多选栏等高',
      // 横屏播放三列垂直空间精确算过，player_landscape_test 钉死。
      'lib/screens/player/player_layouts.dart': '横屏播放页垂直几何',
      // 底部安全区偏移 76：随视口变化，不是固定间距。
      'lib/widgets/app_toast.dart': '底部安全区偏移',
      // 1px 竖分隔线：线宽不是间距。
      'lib/widgets/list_detail_split.dart': '分隔线线宽',
      // token 定义文件本身。
      'lib/theme/app_spacing.dart': 'token 定义',
      'lib/theme/app_metrics.dart': '派生常量定义',
      'lib/theme/app_theme.dart': '主题定义',
      // 阴影规格：模糊半径/偏移不是间距，且同样需要单一事实源。
      'lib/theme/app_shadows.dart': '阴影规格',
    };

    final spacingPattern = RegExp(
      r'SizedBox\((?:height|width): (\d+)\)|'
      r'EdgeInsets\.(?:all|symmetric|only|fromLTRB)\([^)]*\b(\d+)\b[^)]*\)|'
      r'BorderRadius\.circular\((\d+)\)',
    );
    const grid = {0, 4, 8, 12, 16, 24, 76, 1, 999, 2, 3, 6};

    final offenders = <String>[];

    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final path = entity.path.replaceAll(r'\', '/');
      if (allowed.keys.any(path.endsWith)) continue;

      final lines = entity.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        if (line.trimLeft().startsWith('//')) continue;
        for (final m in spacingPattern.allMatches(line)) {
          final value = int.tryParse(
            m.group(1) ?? m.group(2) ?? m.group(3) ?? '',
          );
          if (value == null || grid.contains(value)) continue;
          // 乘法结构（如 36 * scale）不是间距，跳过。
          if (RegExp(r'\d+ \* ').hasMatch(line)) continue;
          offenders.add('$path:${i + 1}  $value  ${line.trim()}');
        }
      }
    }

    expect(
      offenders,
      isEmpty,
      reason: '这些间距/圆角不在 4pt 网格上，改用 app_spacing.dart 的 token：\n'
          '${offenders.join('\n')}',
    );
  });
}
