import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/theme/app_metrics.dart';
import 'package:selfmusic/theme/app_spacing.dart';

/// 间距 token 是「刻度命名」：名字里的数字必须等于值。
///
/// 这条断言是替换工作的保险——若有人把 `kSpace8` 改成 10，
/// 所有按名字理解间距的调用点都会悄悄变味。
void main() {
  group('间距刻度：名字即数值', () {
    test('kSpaceN 的值等于 N', () {
      expect(kSpace4, 4);
      expect(kSpace8, 8);
      expect(kSpace12, 12);
      expect(kSpace16, 16);
      expect(kSpace24, 24);
    });

    test('间距刻度严格递增', () {
      const values = [kSpace4, kSpace8, kSpace12, kSpace16, kSpace24];
      for (var i = 1; i < values.length; i++) {
        expect(values[i], greaterThan(values[i - 1]));
      }
    });

    test('间距全在 4pt 网格上', () {
      for (final v in [kSpace4, kSpace8, kSpace12, kSpace16, kSpace24]) {
        expect(v % 4, 0, reason: '$v 不在 4pt 网格上');
      }
    });
  });

  group('圆角刻度', () {
    test('kRadiusN 的值等于 N', () {
      expect(kRadius4, 4);
      expect(kRadius8, 8);
      expect(kRadius12, 12);
      expect(kRadius16, 16);
    });

    test('胶囊足够大，与元素高度无关', () {
      // 芯片高度约 20~24，胶囊值必须远大于任何可能的圆角需求。
      expect(kRadiusPill, greaterThan(100));
    });
  });

  group('语义别名只从刻度派生', () {
    test('kPagePadding 复用 kSpace16', () {
      expect(kPagePadding, kSpace16);
    });

    test('kSectionGap 复用 kSpace24', () {
      expect(kSectionGap, kSpace24);
    });

    test('kButtonRadius 复用 kRadius12（不再各写一个 12）', () {
      expect(kButtonRadius, kRadius12);
      expect(kButtonRadius, 12);
    });
  });

  group('预置 EdgeInsets 与刻度一致', () {
    test('kPageInsetH 只有左右，等于 kPagePadding', () {
      expect(kPageInsetH, const EdgeInsets.symmetric(horizontal: kPagePadding));
      expect(kPageInsetH.top, 0);
      expect(kPageInsetH.bottom, 0);
    });

    test('kSettingsTileInset 是 16/8', () {
      expect(kSettingsTileInset.left, kSpace16);
      expect(kSettingsTileInset.right, kSpace16);
      expect(kSettingsTileInset.top, kSpace8);
      expect(kSettingsTileInset.bottom, kSpace8);
    });

    test('kGroupHeaderInset 是 16/8', () {
      expect(kGroupHeaderInset.left, kSpace16);
      expect(kGroupHeaderInset.top, kSpace8);
    });

    test('kChipInset 是 8/4', () {
      expect(kChipInset.left, kSpace8);
      expect(kChipInset.top, kSpace4);
    });
  });
}
