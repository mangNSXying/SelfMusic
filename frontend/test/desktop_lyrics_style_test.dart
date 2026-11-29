import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_style.dart';

void main() {
  group('LyricsStyle 默认值（双行排版）', () {
    test('默认值快照：调样式时若误改默认，这里会失败', () {
      const s = LyricsStyle();
      expect(s.fontSize, 30);
      expect(s.fontWeight, 600);
      // 14 → 16 / 14 → 16：接入 4pt 网格（kRadius16 / kSpace16）。
      expect(s.backgroundRadius, 16);
      expect(s.backgroundPadding, 16);
      expect(s.lineGap, 4);
      expect(s.nextLineGap, 8);
      expect(s.translationScale, closeTo(0.60, 1e-9));
      // 下一句必须比译文更小、更淡（否则层级拉不开）。
      expect(s.nextLineScale, lessThan(s.translationScale));
      expect(s.nextLineOpacity, closeTo(0.45, 1e-9));
      expect(s.showTranslation, isTrue);
      expect(s.showNextLine, isTrue);
      expect(s.toolbarAutoHideSec, 3);
    });

    test('默认工具栏按钮：播控三键 + 设置 + 关闭', () {
      expect(const LyricsStyle().toolbarActions,
          LyricsToolbarAction.defaultActions);
      expect(LyricsToolbarAction.defaultActions, [
        LyricsToolbarAction.previous,
        LyricsToolbarAction.playPause,
        LyricsToolbarAction.next,
        LyricsToolbarAction.settings,
        LyricsToolbarAction.close,
      ]);
    });
  });

  group('toMap / copyWith', () {
    test('新增排版与工具栏字段都能进 toMap（原生侧才收得到）', () {
      const s = LyricsStyle(lineGap: 7, nextLineGap: 11, nextLineOpacity: 0.3);
      final m = s.toMap();
      expect(m['lineGap'], 7);
      expect(m['nextLineGap'], 11);
      expect(m['nextLineOpacity'], 0.3);
      expect(m['translationScale'], closeTo(0.60, 1e-9));
      expect(m['nextLineScale'], closeTo(0.58, 1e-9));
      expect(m['backgroundPadding'], 16);
      expect(m['toolbarActions'], isA<String>());
      expect(m['toolbarAutoHideSec'], 3);
    });

    test('字重以 fontWeightValue 下发（原生侧读的就是这个键名）', () {
      // 键名写错的话原生会静默退回默认 400，界面上表现为「调了没反应」。
      expect(const LyricsStyle().toMap()['fontWeightValue'], 600);
      expect(const LyricsStyle(fontWeight: 800).toMap()['fontWeightValue'],
          800);
    });

    test('字体字段：家族名与文件路径都下发', () {
      const s = LyricsStyle(
        fontFamily: 'My Font',
        fontFilePath: r'C:\fonts\a.ttf',
      );
      final m = s.toMap();
      expect(m['fontFamily'], 'My Font');
      expect(m['fontFilePath'], r'C:\fonts\a.ttf');
    });

    test('copyWith 只改指定字段，其余保留', () {
      const base = LyricsStyle(fontSize: 40, textColor: 0xFF112233);
      final next = base.copyWith(lineGap: 12);
      expect(next.fontSize, 40);
      expect(next.textColor, 0xFF112233);
      expect(next.lineGap, 12);
    });
  });

  group('LyricsToolbarAction 解析', () {
    test('id 往返', () {
      for (final a in LyricsToolbarAction.values) {
        expect(LyricsToolbarAction.fromId(a.id), a);
      }
    });

    test('未知 id 返回 null（原生版本更新时不崩）', () {
      expect(LyricsToolbarAction.fromId('futureAction'), isNull);
      expect(LyricsToolbarAction.fromId(null), isNull);
      expect(LyricsToolbarAction.fromId(''), isNull);
    });

    test('配置串解析：空串回默认、非法项忽略、去重', () {
      expect(LyricsToolbarAction.parseList(null),
          LyricsToolbarAction.defaultActions);
      expect(LyricsToolbarAction.parseList(''),
          LyricsToolbarAction.defaultActions);
      expect(
        LyricsToolbarAction.parseList('playPause,next,playPause,bogus'),
        [LyricsToolbarAction.playPause, LyricsToolbarAction.next],
      );
      // 全是非法项时回默认，而不是空工具栏（避免配置损坏导致无按钮可用）。
      expect(LyricsToolbarAction.parseList('bogus'),
          LyricsToolbarAction.defaultActions);
    });

    test('encodeList 与 parseList 往返', () {
      const list = [
        LyricsToolbarAction.previous,
        LyricsToolbarAction.favorite,
        LyricsToolbarAction.lock,
      ];
      final raw = LyricsToolbarAction.encodeList(list);
      expect(raw, 'prev,favorite,lock');
      expect(LyricsToolbarAction.parseList(raw), list);
    });
  });
}
