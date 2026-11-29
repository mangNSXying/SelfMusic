import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/data/local/app_settings.dart';

void main() {
  group('DesktopLyricHighlight.parse', () {
    test('合法值往返', () {
      for (final v in DesktopLyricHighlight.values) {
        expect(DesktopLyricHighlight.parse(v.name), v);
      }
    });

    test('非法/空值回退到「整行高亮」', () {
      expect(DesktopLyricHighlight.parse(null), DesktopLyricHighlight.line);
      expect(DesktopLyricHighlight.parse(''), DesktopLyricHighlight.line);
      expect(DesktopLyricHighlight.parse('unknown'), DesktopLyricHighlight.line);
      expect(DesktopLyricHighlight.parse('karaoke'), DesktopLyricHighlight.karaoke);
    });

    test('选项文案与枚举顺序符合设置页展示约定', () {
      expect(DesktopLyricHighlight.line.label, '整行高亮');
      expect(DesktopLyricHighlight.karaoke.label, '伪逐字高亮');
      // 默认项（line）必须是第一个，供单选默认值使用。
      expect(DesktopLyricHighlight.values.first, DesktopLyricHighlight.line);
    });
  });

  group('设置键约定', () {
    test('高亮方式与总开关随设置导出/同步（进 knownKeys）', () {
      expect(AppSettings.knownKeys, contains(AppSettings.kDesktopLyricHighlight));
      expect(AppSettings.knownKeys, contains(AppSettings.kDesktopLyricsEnabled));
    });

    test('窗口几何/可见性/锁定属设备本地（不进 knownKeys）', () {
      expect(AppSettings.knownKeys,
          isNot(contains(AppSettings.kDesktopLyricsBounds)));
      expect(AppSettings.knownKeys,
          isNot(contains(AppSettings.kDesktopLyricsStyle)));
      expect(AppSettings.knownKeys,
          isNot(contains(AppSettings.kDesktopLyricsVisible)));
      expect(AppSettings.knownKeys,
          isNot(contains(AppSettings.kDesktopLyricsLocked)));
    });
  });
}
