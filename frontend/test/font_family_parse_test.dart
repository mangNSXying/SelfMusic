import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/services/ttc_font.dart';

/// 找一个真实存在的系统字体做端到端解析验证。
///
/// 为什么要测真实文件：`readSingleFaceFamily` 是给原生侧用的（DirectWrite /
/// pango 只认文件内家族名），解析错了表现为「自定义字体在悬浮层不生效」，
/// 而这种问题人工很难发现（界面看起来只是字体没换）。
File? _findSystemFont() {
  final candidates = <String>[
    if (Platform.isWindows) ...[
      r'C:\Windows\Fonts\arial.ttf',
      r'C:\Windows\Fonts\segoeui.ttf',
      r'C:\Windows\Fonts\tahoma.ttf',
    ],
    if (Platform.isLinux) ...[
      '/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf',
      '/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf',
    ],
    if (Platform.isMacOS) ...[
      '/System/Library/Fonts/Helvetica.ttc',
    ],
  ];
  for (final path in candidates) {
    final f = File(path);
    if (f.existsSync()) return f;
  }
  return null;
}

void main() {
  group('readSingleFaceFamily（原生侧家族名解析）', () {
    final font = _findSystemFont();

    test('能解析真实系统字体的家族名', () {
      if (font == null) {
        markTestSkipped('本机没有可用的系统字体样本');
        return;
      }
      final bytes = font.readAsBytesSync();
      final family = readSingleFaceFamily(bytes);
      expect(family, isNotNull, reason: '${font.path} 应能解析出家族名');
      expect(family!.trim(), isNotEmpty);
      // Arial/Segoe UI 之类不应带控制字符或多余空白。
      expect(family, isNot(contains('\u0000')));
      expect(family, equals(family.trim()));
    });

    test('家族名对同一文件稳定（不能每次不同）', () {
      if (font == null) {
        markTestSkipped('本机没有可用的系统字体样本');
        return;
      }
      final bytes = font.readAsBytesSync();
      expect(readSingleFaceFamily(bytes), readSingleFaceFamily(bytes));
    });

    test('空/过短数据返回 null，不抛异常', () {
      expect(readSingleFaceFamily(Uint8List(0)), isNull);
      expect(readSingleFaceFamily(Uint8List(11)), isNull);
    });

    test('随机垃圾数据返回 null，不抛异常', () {
      // 伪造一个长度足够但表目录乱填的文件：解析失败必须安全返回。
      final junk = Uint8List.fromList(List.generate(256, (i) => i & 0xFF));
      expect(() => readSingleFaceFamily(junk), returnsNormally);
      expect(readSingleFaceFamily(junk), isNull);
    });

    test('TTC 集合不走这条路（返回 null，由调用方分流）', () {
      final ttc = Uint8List.fromList('ttcf'.codeUnits + List.filled(64, 0));
      expect(isTtcBytes(ttc), isTrue);
      expect(readSingleFaceFamily(ttc), isNull);
    });
  });
}
