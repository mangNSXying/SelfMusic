import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/utils/lrc_parser.dart';

void main() {
  test('基本时间轴解析并排序', () {
    final p = parseLyrics('[00:12.34]第二行\n[00:03.5]第一行\n[01:02]第三行');
    expect(p.lines.length, 3);
    expect(p.lines[0].time, const Duration(seconds: 3, milliseconds: 500));
    expect(p.lines[0].text, '第一行');
    expect(p.lines[1].time, const Duration(seconds: 12, milliseconds: 340));
    expect(p.lines[2].time, const Duration(minutes: 1, seconds: 2));
    expect(p.plain, isNull);
  });

  test('一行多标签生成多行', () {
    final p = parseLyrics('[00:01.00][00:10.00]重复歌词');
    expect(p.lines.length, 2);
    expect(p.lines[0].time, const Duration(seconds: 1));
    expect(p.lines[1].time, const Duration(seconds: 10));
    expect(p.lines.every((l) => l.text == '重复歌词'), isTrue);
  });

  test('offset 元信息作用于所有行', () {
    final p = parseLyrics('[offset:-500]\n[00:01.00]歌词');
    expect(p.lines.single.time, const Duration(milliseconds: 500));
  });

  test('忽略 ti/ar 等元信息与纯时间行', () {
    final p = parseLyrics('[ti:标题]\n[ar:歌手]\n[00:05.00]\n[00:06.00]正文');
    expect(p.lines.length, 1);
    expect(p.lines.single.text, '正文');
  });

  test('无时间标签退化为纯文本', () {
    final p = parseLyrics('第一行\n\n第二行');
    expect(p.lines, isEmpty);
    expect(p.plain, '第一行\n第二行');
  });

  test('空内容不算有歌词', () {
    expect(parseLyrics('').isEmpty, isTrue);
    expect(parseLyrics('\n\n').isEmpty, isTrue);
    expect(parseLyrics('[00:01.00]').isEmpty, isTrue);
  });

  test('毫秒位数一位/两位/三位', () {
    final p = parseLyrics('[00:01.1]a\n[00:02.12]b\n[00:03.123]c');
    expect(p.lines[0].time, const Duration(seconds: 1, milliseconds: 100));
    expect(p.lines[1].time, const Duration(seconds: 2, milliseconds: 120));
    expect(p.lines[2].time, const Duration(seconds: 3, milliseconds: 123));
  });

  group('翻译歌词', () {
    test('同行「原文 / 译文」拆分为译文（同一行整体）', () {
      final p = parseLyrics('[00:01.00]Hello / 你好\n[00:05.00]World');
      expect(p.lines[0].text, 'Hello');
      expect(p.lines[0].translation, '你好');
      expect(p.lines[0].time, const Duration(seconds: 1));
      expect(p.lines[1].translation, isNull);
    });

    test('无时间轴独立译文行归属上一行', () {
      final p = parseLyrics('[00:01.00]Hello\n你好\n[00:05.00]World');
      expect(p.lines.length, 2);
      expect(p.lines[0].text, 'Hello');
      expect(p.lines[0].translation, '你好');
      expect(p.lines[1].translation, isNull);
    });

    test('连续无时间轴行作为多行译文拼接', () {
      final p = parseLyrics('[00:01.00]Hello\n你好\n世界');
      expect(p.lines.single.translation, '你好\n世界');
    });

    test('无时间轴行出现在首行时间轴之前时不误挂', () {
      final p = parseLyrics('作词：某某\n[00:01.00]Hello');
      expect(p.lines.single.text, 'Hello');
      expect(p.lines.single.translation, isNull);
    });

    test('首块收进 header 而不是丢弃', () {
      final p = parseLyrics('作词 : 某某\n作曲 : 某某\n[00:01.00]Hello');
      expect(p.header, ['作词 : 某某', '作曲 : 某某']);
      expect(p.lines.single.text, 'Hello');
      expect(p.lines.single.translation, isNull);
    });

    test('纯文本歌词不填 header（整体走 plain）', () {
      final p = parseLyrics('第一行\n第二行');
      expect(p.header, isEmpty);
      expect(p.plain, '第一行\n第二行');
    });

    test('未知 [tag:value] 行不被当作译文', () {
      final p = parseLyrics('[00:01.00]Hello\n[kana:こんにちは]\n[00:05.00]World');
      expect(p.lines[0].translation, isNull);
      expect(p.lines.length, 2);
    });

    test('分隔符两侧为空时不当译文拆分', () {
      final (t1, tr1) = splitLyricTranslation('A / ');
      expect(tr1, isNull);
      expect(t1, 'A / ');
      final (t2, tr2) = splitLyricTranslation(' / 译文');
      expect(tr2, isNull);
      expect(t2, ' / 译文');
    });
  });

  group('译文合并', () {
    test('按时间轴并入同行并保留元信息/空行结构', () {
      final merged = mergeLyricTranslation(
        '[ti:标题]\n[00:18.46]Hello\n[00:20.00]World\n',
        '[00:18.46]你好\n[00:20.00]世界\n',
      );
      expect(merged, '[ti:标题]\n[00:18.46]Hello / 你好\n[00:20.00]World / 世界');
    });

    test('时间戳毫秒级差异在容差内仍可对齐', () {
      final merged =
          mergeLyricTranslation('[00:18.50]Hello', '[00:18.46]你好');
      expect(merged, '[00:18.50]Hello / 你好');
    });

    test('时间对不上（超出容差）保持原文', () {
      const lyric = '[00:18.80]Hello';
      expect(mergeLyricTranslation(lyric, '[00:18.46]你好'), lyric);
    });

    test('无时间轴译文与原文行数一致时按行序合并', () {
      final merged = mergeLyricTranslation(
        '[00:01.00]Hello\n[00:05.00]World',
        '你好\n世界',
      );
      expect(merged, '[00:01.00]Hello / 你好\n[00:05.00]World / 世界');
    });

    test('无时间轴译文行数不一致时不合并', () {
      const lyric = '[00:01.00]Hello\n[00:05.00]World';
      expect(mergeLyricTranslation(lyric, '你好'), lyric);
    });

    test('已有同行译文不重复追加', () {
      const lyric = '[00:01.00]Hello / 你好';
      expect(mergeLyricTranslation(lyric, '[00:01.00]你好'), lyric);
    });

    test('纯时间行不挂译文，译文与原文相同不追加', () {
      const lyric = '[00:01.00]\n[00:02.00]Hello';
      expect(mergeLyricTranslation(lyric, '[00:02.00]Hello'), lyric);
    });

    test('译文侧元信息与纯时间行忽略', () {
      const lyric = '[00:02.00]Hello';
      expect(
        mergeLyricTranslation(lyric, '[ti:x]\n[kana:か]\n[00:02.00]'),
        lyric,
      );
    });
  });

  group('整体平移时间轴', () {
    const raw = '[ti:标题]\n[offset:100]\n'
        '[00:01.00]第一行\n[00:02.5]第二行\n[00:03]第三行';

    test('推迟保留原有精度与元信息', () {
      expect(
        shiftLyricTimeline(raw, const Duration(milliseconds: 500)),
        '[ti:标题]\n[offset:100]\n'
        '[00:01.50]第一行\n[00:03.0]第二行\n[00:03.50]第三行',
      );
    });

    test('提前逐行钳制：某行到 0 停住，其余行照常前进', () {
      // 首行已在 0：旧实现把整次平移作废，快进永远没反应。
      expect(
        shiftLyricTimeline(
            '[00:00.00]第一行\n[00:05.00]第二行', const Duration(milliseconds: -500)),
        '[00:00.00]第一行\n[00:04.50]第二行',
      );
    });

    test('提前不会把任何一行推到 0 以前', () {
      expect(
        shiftLyricTimeline(raw, const Duration(seconds: -5)),
        '[ti:标题]\n[offset:100]\n'
        '[00:00.00]第一行\n[00:00.0]第二行\n[00:00]第三行',
      );
    });

    test('逐字行同样逐行钳制，行内节奏不变', () {
      const enh = '[00:00.00]<00:00.00>甲<00:00.50>乙\n'
          '[00:05.00]<00:05.00>丙<00:05.60>丁';
      expect(
        shiftEnhancedLrcTimeline(enh, const Duration(milliseconds: -500)),
        '[00:00.00]<00:00.00>甲<00:00.50>乙\n'
        '[00:04.50]<00:04.50>丙<00:05.10>丁',
      );
    });

    test('一行多标签全部平移', () {
      expect(
        shiftLyricTimeline(
            '[00:01.00][00:05.00]重复', const Duration(seconds: 1)),
        '[00:02.00][00:06.00]重复',
      );
    });

    test('无时间标签的纯文本原样返回', () {
      const plain = '第一行\n第二行';
      expect(shiftLyricTimeline(plain, const Duration(seconds: 1)), plain);
      expect(shiftLyricTimeline('', const Duration(seconds: 1)), '');
    });

    test('冒号小数的旧格式保持冒号', () {
      expect(
        shiftLyricTimeline('[00:01:50]歌词', const Duration(milliseconds: 100)),
        '[00:01:60]歌词',
      );
    });
  });

  group('罗马音合并', () {
    const lines = [
      LyricLine(Duration(seconds: 1), 'Hello'),
      LyricLine(Duration(seconds: 5), 'World'),
    ];

    test('按时间轴并入，容差内对齐', () {
      final merged = mergeRomaji(lines, '[00:01.05]herro\n[00:05.00]waarudo');
      expect(merged[0].romaji, 'herro');
      expect(merged[1].romaji, 'waarudo');
      expect(merged[0].text, 'Hello');
    });

    test('超出容差保持 null（不发明内容）', () {
      final merged = mergeRomaji(lines, '[00:01.80]herro');
      expect(merged[0].romaji, isNull);
      expect(merged[1].romaji, isNull);
    });

    test('空输入原样返回', () {
      expect(mergeRomaji(lines, null)[0].romaji, isNull);
      expect(mergeRomaji(lines, '')[0].romaji, isNull);
      expect(mergeRomaji(const [], '[00:01.00]x'), isEmpty);
    });

    test('罗马音侧元信息与纯时间行跳过', () {
      final merged = mergeRomaji(lines, '[ti:x]\n[00:05.00]');
      expect(merged[1].romaji, isNull);
    });

    test('保留已有译文', () {
      const withTr = [LyricLine(Duration(seconds: 1), 'Hello', '你好')];
      final merged = mergeRomaji(withTr, '[00:01.00]herro');
      expect(merged.single.translation, '你好');
      expect(merged.single.romaji, 'herro');
    });
  });

  group('逐字歌词（Enhanced LRC）', () {
    test('词级段拆成字级，按时长均分', () {
      final segs = splitIntoTokens(
        const [
          LyricToken(Duration(milliseconds: 12000), 'Hel'),
          LyricToken(Duration(milliseconds: 12400), 'lo'),
        ],
        const [400, 200],
      );
      // Hel 400ms 拆 3 字：0/133/266
      expect(segs.map((e) => e.text).join(), 'Hello');
      expect(segs[0].time.inMilliseconds, 12000);
      expect(segs[1].time.inMilliseconds, 12133);
      expect(segs[2].time.inMilliseconds, 12266);
      expect(segs[3].time.inMilliseconds, 12400);
      expect(segs[4].time.inMilliseconds, 12500);
    });

    test('emoji 不被劈开（按字素簇切分）', () {
      final segs = splitIntoTokens(
        const [LyricToken(Duration.zero, '👨‍👩‍👧ab')],
        const [300],
      );
      // 家庭 emoji 是一个字素簇，不应被拆成 3 个 codepoint。
      expect(segs.length, 3);
      expect(segs[0].text, '👨‍👩‍👧');
    });

    test('并入歌词行：文本一致时填入 tokens', () {
      const enhanced = '[00:12.00]<00:12.00>He<00:12.30>llo';
      final lines = parseLyrics('[00:12.00]Hello').lines;
      final merged = mergeEnhancedLrc(lines, enhanced);
      expect(merged.single.hasTokens, isTrue);
      expect(merged.single.tokens.map((e) => e.text).join(), 'Hello');
    });

    test('文本不一致时丢弃 tokens（宁可退化也不出错）', () {
      const enhanced = '[00:12.00]<00:12.00>Hey<00:12.30>llo';
      final lines = parseLyrics('[00:12.00]Hello').lines;
      final merged = mergeEnhancedLrc(lines, enhanced);
      expect(merged.single.hasTokens, isFalse, reason: '对不上就不填');
    });

    test('时间对不上（超容差）保持原样', () {
      const enhanced = '[00:30.00]<00:30.00>Hello';
      final lines = parseLyrics('[00:12.00]Hello').lines;
      expect(mergeEnhancedLrc(lines, enhanced).single.hasTokens, isFalse);
    });

    test('保留已有译文与罗马音', () {
      const enhanced = '[00:12.00]<00:12.00>Hello';
      const lines = [
        LyricLine(Duration(seconds: 12), 'Hello', '你好', 'herro'),
      ];
      final merged = mergeEnhancedLrc(lines, enhanced);
      expect(merged.single.translation, '你好');
      expect(merged.single.romaji, 'herro');
      expect(merged.single.hasTokens, isTrue);
    });

    test('空输入原样返回', () {
      final lines = parseLyrics('[00:01.00]a').lines;
      expect(mergeEnhancedLrc(lines, null).single.hasTokens, isFalse);
      expect(mergeEnhancedLrc(lines, '').single.hasTokens, isFalse);
      expect(mergeEnhancedLrc(const [], '[00:01.00]<00:01.00>a'), isEmpty);
    });

    test('sungCharCount：按位置返回已唱字数', () {
      final segs = splitIntoTokens(
        const [
          LyricToken(Duration(milliseconds: 1000), 'ab'),
          LyricToken(Duration(milliseconds: 2000), 'cd'),
        ],
        const [1000, 1000],
      );
      expect(sungCharCount(segs, const Duration(milliseconds: 500)), 0);
      expect(sungCharCount(segs, const Duration(milliseconds: 1000)), 1);
      expect(sungCharCount(segs, const Duration(milliseconds: 1999)), 2);
      expect(sungCharCount(segs, const Duration(milliseconds: 2500)), 4);
      expect(sungCharCount(const [], const Duration(seconds: 9)), 0);
    });

    test('sungCharProgress：字内也返回小数进度', () {
      // 「ab」从 1000 唱到 2000，「cd」从 2000 唱到 3000；每段拆成 2 个字，
      // 故单字时长 500ms。
      final segs = splitIntoTokens(
        const [
          LyricToken(Duration(milliseconds: 1000), 'ab'),
          LyricToken(Duration(milliseconds: 2000), 'cd'),
        ],
        const [1000, 1000],
      );
      // 段首：第 1 个字刚开始，进度 0。
      expect(sungCharProgress(segs, const Duration(milliseconds: 1000)), 0);
      // 半个字：0.5（正在唱第 1 个字的一半）。
      expect(sungCharProgress(segs, const Duration(milliseconds: 1250)), 0.5);
      // 唱满第 1 个字、第 2 个字刚开始：恰好 1.0。
      expect(sungCharProgress(segs, const Duration(milliseconds: 1500)), 1.0);
      // 第 2 个字走一半：1.5。
      expect(sungCharProgress(segs, const Duration(milliseconds: 1750)), 1.5);
      // 早于首段：0；超出末段：满进度。
      expect(sungCharProgress(segs, const Duration(milliseconds: 500)), 0);
      expect(sungCharProgress(segs, const Duration(milliseconds: 9999)), 4.0);
      expect(sungCharProgress(const [], const Duration(seconds: 9)), 0);
    });

    test('sungCharProgress：末字按行尾插值，不会瞬间满格', () {
      // 「ab」1000→2000，拆成 a@1000、b@1500；末字 b 的终点要靠 lineEnd。
      final segs = splitIntoTokens(
        const [LyricToken(Duration(milliseconds: 1000), 'ab')],
        const [1000],
      );
      const end = Duration(milliseconds: 2000);
      // 末字刚开始：1.0，不是 2.0（旧行为会在这里直接返回满进度）。
      expect(sungCharProgress(segs, const Duration(milliseconds: 1500),
          lineEnd: end), 1.0);
      expect(sungCharProgress(segs, const Duration(milliseconds: 1750),
          lineEnd: end), 1.5);
      expect(sungCharProgress(segs, const Duration(milliseconds: 2000),
          lineEnd: end), 2.0);
    });

    test('末字终点标记：合并保留为 0 字符 token 并被进度计算使用', () {
      const content = '[00:01.55]夢ならば\n[00:05.00]次';
      const enhanced = '[00:01.55]<00:01.55>夢<00:01.85>な<00:02.15>ら'
          '<00:02.45>ば<00:02.70>\n[00:05.00]<00:05.00>次';
      final lines = parseLyrics(content).lines;
      final merged = mergeEnhancedLrc(lines, enhanced);
      final toks = merged.first.tokens!;

      // 拼接文本仍是原文（空 token 贡献 0 字），末尾多一个边界 token。
      expect(toks.map((t) => t.text).join(), '夢ならば');
      expect(toks.last.text, isEmpty);
      expect(toks.last.time, const Duration(milliseconds: 2700));

      const lineEnd = Duration(milliseconds: 5000);
      // 末字 ば 从 2450 到 2700（不是拖到下一行 5000）。
      expect(
        sungCharProgress(toks, const Duration(milliseconds: 2575),
            lineEnd: lineEnd),
        closeTo(3.5, 0.01),
      );
      // 终点之后视为唱满。
      expect(
        sungCharProgress(toks, const Duration(milliseconds: 2700),
            lineEnd: lineEnd),
        4.0,
      );
    });

    test('sungCharProgress：无行尾时用相邻间隔兜底', () {
      final segs = splitIntoTokens(
        const [
          LyricToken(Duration(milliseconds: 1000), 'ab'),
          LyricToken(Duration(milliseconds: 2000), 'cd'),
        ],
        const [1000, 1000],
      );
      // 相邻间隔都是 500，末字 d@2500 的兜底终点是 3000。
      expect(sungCharProgress(segs, const Duration(milliseconds: 2750)), 3.5);
      expect(sungCharProgress(segs, const Duration(milliseconds: 3200)), 4.0);
    });

    test('mergeEnhancedLrc：末词按下一行起点摊开', () {
      // 末段词若时长按 0 处理，三个字会挤在同一时刻同时点亮。
      const lines = [
        LyricLine(Duration(milliseconds: 1000), 'Hello', null, null),
        LyricLine(Duration(milliseconds: 3000), 'Next', null, null),
      ];
      final merged = mergeEnhancedLrc(lines, '[00:01.00]<00:01.00>He<00:01.20>llo');
      final times = merged.first.tokens!.map((t) => t.time.inMilliseconds).toList();
      expect(times, [1000, 1100, 1200, 1800, 2400],
          reason: 'llo 的 3 个字要分布在 1200→3000 之间');
    });

    test('mergeRomaji 不丢已并入的 tokens', () {
      const lines = [
        LyricLine(Duration(seconds: 1), 'Hi', null, null,
            [LyricToken(Duration(seconds: 1), 'Hi')]),
      ];
      final merged = mergeRomaji(lines, '[00:01.00]hai');
      expect(merged.single.romaji, 'hai');
      expect(merged.single.hasTokens, isTrue, reason: 'tokens 必须保留');
    });
  });

  group('lyricIndexAt', () {
    final lines = [
      const LyricLine(Duration(seconds: 1), 'a'),
      const LyricLine(Duration(seconds: 3), 'b'),
      const LyricLine(Duration(seconds: 5), 'c'),
    ];

    test('按时间定位当前行', () {
      expect(lyricIndexAt(lines, Duration.zero), -1);
      expect(lyricIndexAt(lines, const Duration(seconds: 1)), 0);
      expect(lyricIndexAt(lines, const Duration(seconds: 4)), 1);
      expect(lyricIndexAt(lines, const Duration(seconds: 5)), 2);
      expect(lyricIndexAt(lines, const Duration(seconds: 99)), 2);
    });

    test('空列表返回 -1', () {
      expect(lyricIndexAt(const [], const Duration(seconds: 1)), -1);
    });
  });

  group('按行微调', () {
    const lrc = '[00:10.00]第一行\n[00:20.00]第二行\n[00:30.00]第三行';

    test('光标所在行的行时间', () {
      // 光标在第 2 行中间。
      final off = lrc.indexOf('第二行') + 1;
      expect(lyricLineTimeAt(lrc, off), 20000);
      // 光标在第 1 行开头。
      expect(lyricLineTimeAt(lrc, 0), 10000);
      // 空行 / 无时间标签行。
      expect(lyricLineTimeAt('[ti:x]\n', 1), isNull);
      expect(lyricLineTimeAt('', 0), isNull);
    });

    test('单行平移只动目标行', () {
      final out = shiftLyricLine(lrc, 20000, 250);
      expect(out, contains('[00:10.00]第一行'));
      expect(out, contains('[00:20.25]第二行'));
      expect(out, contains('[00:30.00]第三行'));
    });

    test('逐字行连同行内 <> 一起平移', () {
      const enh = '[00:10.00]<00:10.00>甲<00:10.50>乙\n'
          '[00:20.00]<00:20.00>丙';
      final out = shiftLyricLine(enh, 10000, 500, enhanced: true);
      expect(out, '[00:10.50]<00:10.50>甲<00:11.00>乙\n[00:20.00]<00:20.00>丙');
    });

    test('平移边界受相邻行与 0 限制', () {
      // 第一行最早可以退到 0（-10000），最晚不能碰到 20000。
      final b1 = lyricLineShiftBounds(lrc, 10000);
      expect(b1.min, -10000);
      expect(b1.max, 9999);
      // 最后一行可以往后走，但退不过 20000（30000-9999=20001）。
      final b3 = lyricLineShiftBounds(lrc, 30000);
      expect(b3.min, -9999);
    });

    test('逐字边界还要保证行内 <> 不越过下一行', () {
      const enh = '[00:10.00]<00:10.00>甲<00:19.00>乙\n[00:20.00]<00:20.00>丙';
      final b = lyricLineShiftBounds(enh, 10000, enhanced: true);
      // 行内最后一个 <> 在 19000，推到 20000 之前最多 +999。
      expect(b.max, 999);
    });

    test('行文本比较忽略时间标签', () {
      expect(sameLyricTextIgnoringTiming(lrc, shiftLyricTimeline(lrc, const Duration(milliseconds: 300))),
          isTrue);
      expect(sameLyricTextIgnoringTiming(lrc, lrc.replaceFirst('第二行', '第二句')),
          isFalse);
      expect(sameLyricTextIgnoringTiming(lrc, '$lrc\n[00:40.00]第四行'), isFalse);
    });
  });

  group('正文改动后保住逐字', () {
    const enh = '[00:10.00]<00:10.00>甲<00:10.50>乙\n'
        '[00:20.00]<00:20.00>丙<00:20.50>丁';

    test('文字没变时整份保留', () {
      const body = '[00:10.00]甲乙\n[00:20.00]丙丁';
      expect(pruneEnhancedLrc(enh, body), enh);
    });

    test('只丢了改文字的那一行', () {
      const body = '[00:10.00]甲乙\n[00:20.00]丙戊';
      final out = pruneEnhancedLrc(enh, body);
      expect(out, isNotNull);
      expect(out, contains('<00:10.00>甲'));
      expect(out, isNot(contains('丙')));
    });

    test('全对不上时返回 null', () {
      const body = '[00:10.00]完全不同的\n[00:20.00]也不一样';
      expect(pruneEnhancedLrc(enh, body), isNull);
    });
  });
}
