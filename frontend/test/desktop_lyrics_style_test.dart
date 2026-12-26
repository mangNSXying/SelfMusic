import 'package:flutter/painting.dart' show Color;
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_frame.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_style.dart';
import 'package:selfmusic/utils/lyric_scale.dart' show kLyricUnsungAlpha;

void main() {
  group('LyricsStyle 默认值（双行排版）', () {
    test('默认值快照：调样式时若误改默认，这里会失败', () {
      const s = LyricsStyle();
      expect(s.fontSize, 30);
      expect(s.fontWeight, 400);
      // 默认底色透明度 60%（原 96% 太重）。
      expect(s.opacity, closeTo(0.60, 1e-9));
      // 14 → 16 / 14 → 16：接入 4pt 网格（kRadius16 / kSpace16）。
      expect(s.backgroundRadius, 16);
      expect(s.backgroundPadding, 16);
      expect(s.lineGap, 4);
      expect(s.nextLineGap, 8);
      expect(s.translationScale, closeTo(0.60, 1e-9));
      // 左右双栏下下一句与当前句同字号同字重，只靠 nextLineOpacity 淡化。
      expect(s.nextLineOpacity, closeTo(0.45, 1e-9));
      expect(s.showTranslation, isTrue);
      expect(s.showNextLine, isTrue);
      expect(s.toolbarAutoHideSec, 1);
    });

    test('默认工具栏按钮：全选', () {
      expect(const LyricsStyle().toolbarActions,
          LyricsToolbarAction.defaultActions);
      expect(LyricsToolbarAction.defaultActions, [
        LyricsToolbarAction.previous,
        LyricsToolbarAction.playPause,
        LyricsToolbarAction.next,
        LyricsToolbarAction.favorite,
        LyricsToolbarAction.settings,
        LyricsToolbarAction.lock,
        LyricsToolbarAction.lyricAdvance,
        LyricsToolbarAction.lyricDelay,
        LyricsToolbarAction.close,
      ]);
      // 全选 = 所有用户可选按钮，避免以后新增按钮却漏了默认值。
      // 位置/对齐属于系统动作，不进入设置页多选。
      expect(LyricsToolbarAction.defaultActions.toSet(),
          LyricsToolbarAction.userSelectableActions.toSet());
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
      // 下一句不再按比例缩小，这个键必须彻底消失（否则原生会以为还能调）。
      expect(m.containsKey('nextLineScale'), isFalse);
      expect(m['backgroundPadding'], 16);
      expect(m['toolbarActions'], isA<String>());
      expect(m['toolbarAutoHideSec'], 1);
    });

    test('字重以 fontWeight 下发（与持久化读回的键名一致）', () {
      // 键名写错的历史：曾用 `fontWeightValue`，导致持久化按 `fontWeight`
      // 读不到，字重改了重启就丢（也被误报为「字重修改无效」）。
      expect(const LyricsStyle().toMap()['fontWeight'], 400);
      expect(const LyricsStyle(fontWeight: 800).toMap()['fontWeight'], 800);
    });

    test('下一句译文随帧下发（左右双栏各栏都有副行）', () {
      const f = LyricsFrame(
        current: 'a',
        translation: 'a译',
        next: 'b',
        nextTranslation: 'b译',
      );
      final m = f.toMap();
      expect(m['translation'], 'a译');
      expect(m['nextTranslation'], 'b译');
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

    test('宽度改为屏幕百分比，当前句侧默认自动交替', () {
      const s = LyricsStyle();
      expect(s.widthPercent, 0.70);
      expect(s.currentSide, LyricsCurrentSide.auto);
      final m = s.toMap();
      expect(m['widthPercent'], 0.70);
      expect(m['currentSide'], 'auto');
    });

    test('LyricsCurrentSide.parse：非法/空值回退到 auto', () {
      expect(LyricsCurrentSide.parse('right'), LyricsCurrentSide.right);
      expect(LyricsCurrentSide.parse('auto'), LyricsCurrentSide.auto);
      expect(LyricsCurrentSide.parse(''), LyricsCurrentSide.auto);
      expect(LyricsCurrentSide.parse(null), LyricsCurrentSide.auto);
      expect(LyricsCurrentSide.parse('bogus'), LyricsCurrentSide.auto);
    });

    test('copyWith 只改指定字段，其余保留', () {
      const base = LyricsStyle(fontSize: 40, textColor: 0xFF112233);
      final next = base.copyWith(lineGap: 12);
      expect(next.fontSize, 40);
      expect(next.textColor, 0xFF112233);
      expect(next.lineGap, 12);
    });

    test('toMap 的字重键与持久化读回的键一致（曾因键名错位丢失）', () {
      const s = LyricsStyle(fontWeight: 800);
      final m = s.toMap();
      // 持久化层按 'fontWeight' 读回；键名不一致会导致重启后字重回默认。
      expect(m['fontWeight'], 800);
    });

    test('resolveColors：未自定义时跟随强调色', () {
      const accent = Color(0xFFFF5722);
      final resolved = const LyricsStyle().resolveColors(accent);

      expect(resolved.textColor, accent.toARGB32());
      // 未唱色是强调色的淡化版：色相一致，alpha 更低。
      final inactive = Color(resolved.inactiveColor);
      expect(inactive.r, closeTo(accent.r, 0.01));
      expect(inactive.a, lessThan(1.0));
    });

    test('resolveColors：手动改过的颜色不被强调色覆盖', () {
      const accent = Color(0xFF00FF00);
      const custom = LyricsStyle(
        textColor: 0xFF123456,
        textColorCustom: true,
      );
      expect(custom.resolveColors(accent).textColor, 0xFF123456);

      // 只自定义主句色时，未唱色仍跟随强调色。
      const another = LyricsStyle(
        inactiveColor: 0xFF654321,
        inactiveColorCustom: true,
      );
      final r = another.resolveColors(accent);
      expect(r.inactiveColor, 0xFF654321);
      expect(r.textColor, accent.toARGB32());
    });

    test('textColorCustom 随 toMap 持久化', () {
      const s = LyricsStyle(textColorCustom: true, inactiveColorCustom: true);
      final m = s.toMap();
      expect(m['textColorCustom'], true);
      expect(m['inactiveColorCustom'], true);
      // 默认（未自定义）要明确写成 false，读取端据此决定是否跟随强调色。
      expect(const LyricsStyle().toMap()['textColorCustom'], false);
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

    test('锁定紧跟设置、关闭最右，且不受存量配置串顺序影响', () {
      // 回归：早期枚举把 close 声明在 lock 之前，用户点过一次设置页
      // 「确定」就把「关闭在锁定左侧」写进配置并长期留存。
      // 现在输出按枚举顺序归一化，按钮位置只由声明顺序决定。
      const legacyOrder = 'prev,playPause,next,favorite,settings,close,lock';
      final parsed = LyricsToolbarAction.parseList(legacyOrder);

      final settingsIdx = parsed.indexOf(LyricsToolbarAction.settings);
      final lockIdx = parsed.indexOf(LyricsToolbarAction.lock);
      final closeIdx = parsed.indexOf(LyricsToolbarAction.close);

      expect(lockIdx, settingsIdx + 1, reason: '锁定应紧跟设置右侧');
      expect(closeIdx, parsed.length - 1, reason: '关闭应在最右');
      expect(closeIdx, greaterThan(lockIdx));
    });

    test('默认集合即满足「锁定在设置右侧、关闭最右」', () {
      const defaults = LyricsToolbarAction.defaultActions;
      expect(
        defaults.indexOf(LyricsToolbarAction.settings),
        lessThan(defaults.indexOf(LyricsToolbarAction.lock)),
      );
      expect(defaults.last, LyricsToolbarAction.close);
    });
  });

  group('三档颜色的档位口径', () {
    // 歌词页的逐字高亮只有「已唱 / 当前句未唱」两档，必须与桌面歌词的第二档
    // 取同一个不透明度，否则同一首歌在两处观感不一致。
    test('歌词页未唱档 = 桌面歌词「当前句未唱」', () {
      const style = LyricsStyle();
      final inactiveAlpha = (style.inactiveColor >> 24 & 0xFF) / 255;
      expect(inactiveAlpha, closeTo(kLyricUnsungAlpha, 0.005),
          reason: 'LyricsStyle.inactiveColor 默认 alpha 应等于 kLyricUnsungAlpha');
    });

    test('下一句比当前句未唱更淡', () {
      const style = LyricsStyle();
      final inactiveAlpha = (style.inactiveColor >> 24 & 0xFF) / 255;
      final nextAlpha = inactiveAlpha * style.nextLineOpacity;
      expect(nextAlpha, lessThan(inactiveAlpha));
      expect(nextAlpha, lessThan(kLyricUnsungAlpha),
          reason: '下一句必须比歌词页的未唱更淡，三档才拉得开');
    });
  });
}
