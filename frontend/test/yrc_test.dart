import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/services/online_meta/qrc_decoder.dart';
import 'package:selfmusic/utils/lrc_parser.dart';
import 'package:selfmusic/utils/yrc.dart';

void main() {
  group('yrc → Enhanced LRC', () {
    test('词级段转内联标签', () {
      expect(
        yrcToEnhancedLrc('[12000,1300](12000,400,0)Hel(12400,300,0)lo '
            '(12700,600,0)world'),
        '[00:12.00]<00:12.00>Hel<00:12.40>lo <00:12.70>world',
      );
    });

    test('中日文每字一段', () {
      expect(
        yrcToEnhancedLrc('[5000,900](5000,300,0)あ(5300,300,0)い(5600,300,0)う'),
        '[00:05.00]<00:05.00>あ<00:05.30>い<00:05.60>う',
      );
    });

    test('多行保留顺序', () {
      final out = yrcToEnhancedLrc(
        '[1000,500](1000,500,0)一\n[3000,500](3000,500,0)二',
      );
      expect(out, '[00:01.00]<00:01.00>一\n[00:03.00]<00:03.00>二');
    });

    test('无段文本的间奏行跳过', () {
      expect(
        yrcToEnhancedLrc('[1000,500]\n[3000,500](3000,500,0)二'),
        '[00:03.00]<00:03.00>二',
      );
    });

    test('空/无效输入返回 null', () {
      expect(yrcToEnhancedLrc(null), isNull);
      expect(yrcToEnhancedLrc(''), isNull);
      expect(yrcToEnhancedLrc('   '), isNull);
      expect(yrcToEnhancedLrc('不是逐字歌词'), isNull);
      expect(yrcToEnhancedLrc('[1000,500]'), isNull);
    });

    test('毫秒进位与分钟进位', () {
      expect(
        yrcToEnhancedLrc('[59999,1000](59999,1000,0)x'),
        '[00:59.99]<00:59.99>x',
      );
      expect(
        yrcToEnhancedLrc('[65000,1000](65000,1000,0)x'),
        '[01:05.00]<01:05.00>x',
      );
    });

    test('产出可被 mergeEnhancedLrc 正确消费（端到端）', () {
      const enhanced =
          '[00:12.00]<00:12.00>Hel<00:12.40>lo<00:12.70> world';
      final lines = parseLyrics('[00:12.00]Hello world').lines;
      final merged = mergeEnhancedLrc(lines, enhanced);
      expect(merged.single.hasTokens, isTrue);
      expect(merged.single.tokens.map((e) => e.text).join(), 'Hello world');
    });
  });

  group('QRC → Enhanced LRC（括号在词后）', () {
    test('词在括号之前', () {
      // `Lately ` 属于 (358)，`I've ` 属于 (1694)；末尾 `been` 无括号 → 行时间兜底。
      expect(
        qrcToEnhancedLrc('[358,4575]Lately (358,1336)I\'ve (1694,487)been'),
        '[00:00.35]<00:00.35>Lately <00:01.69>I\'ve <00:00.35>been',
      );
    });

    test('中日文逐字', () {
      // 願(241) → 願@241；い(592) → い@592；～(761) → ～@761。
      // 末段终点 761+161=922 早于行尾 241+5911=6152 → 补终点标记 <00:00.92>。
      expect(
        qrcToEnhancedLrc('[241,5911]願(241,351)い(592,169)～(761,161)'),
        '[00:00.24]<00:00.24>願<00:00.59>い<00:00.76>～<00:00.92>',
      );
    });

    test('首个括号前的文字挂行时间', () {
      // `Intro xx` 在首个括号前 → 行时间；`yy` 属于 (1200)。
      // 末段终点 1400 早于行尾 1500 → 补 <00:01.40>。
      expect(
        qrcToEnhancedLrc('[1000,500]Intro xx(1000,200)yy(1200,200)'),
        '[00:01.00]<00:01.00>Intro xx<00:01.20>yy<00:01.40>',
      );
    });

    test('末段终点与行尾对齐时不补终点标记', () {
      // QRC 的常见情形：末段正好收在行尾。
      expect(
        qrcToEnhancedLrc('[1000,800]甲(1000,300)乙(1300,500)'),
        '[00:01.00]<00:01.00>甲<00:01.30>乙',
      );
      // yrc 同理（实测网易 yrc 的末段终点恒等于行尾）。
      expect(
        yrcToEnhancedLrc('[21110,1660](21110,700,0)甲(21820,950,0)乙'),
        '[00:21.11]<00:21.11>甲<00:21.82>乙',
      );
    });

    test('末段终点与行尾差距在阈值内不补', () {
      // 差 20ms（< 30ms 阈值）→ 视为对齐误差。
      expect(
        qrcToEnhancedLrc('[1000,820]甲(1000,300)乙(1300,500)'),
        '[00:01.00]<00:01.00>甲<00:01.30>乙',
      );
    });

    test('空值返回 null', () {
      expect(qrcToEnhancedLrc(null), isNull);
      expect(qrcToEnhancedLrc(''), isNull);
      expect(qrcToEnhancedLrc('[1000,500]'), isNull);
    });

    test('官方样本：QRC 正文可转成 Enhanced LRC 并可被解析', () {
      final xml = File('test/qrc_sample.txt').readAsStringSync();
      final content = extractQrcLyricContent(xml);
      expect(content, isNotNull);
      final enhanced = qrcToEnhancedLrc(content);
      expect(enhanced, isNotNull);

      // 取第一行验证能被 mergeEnhancedLrc 并入——去掉内联标签后的纯文本
      // 必须与 Enhanced LRC 的段文本拼接一致。
      final first = enhanced!.split('\n').first;
      final lineTag = RegExp(r'^\[([^\]]+)\]').firstMatch(first)!.group(0)!;
      final plain = first.replaceAll(RegExp(r'<[^>]*>'), '');
      final body = plain.substring(lineTag.length);
      expect(body, isNotEmpty);

      final lines = parseLyrics('$lineTag$body').lines;
      final merged = mergeEnhancedLrc(lines, first);
      expect(merged.single.hasTokens, isTrue, reason: '样本首行应能逐字');
    },
        skip: File('test/qrc_sample.txt').existsSync()
            ? false
            : '缺少本地样本 test/qrc_sample.txt');
  });

  group('yrc → 标准 LRC（与逐字同源产出）', () {
    test('剥掉段括号，只留行时间与文本', () {
      expect(
        yrcToLrc('[12000,1300](12000,400,0)Hel(12400,300,0)lo'),
        '[00:12.00]Hello',
      );
    });

    test('中日文逐字同样可转行级', () {
      expect(
        yrcToLrc('[5000,900](5000,300,0)あ(5300,300,0)い(5600,300,0)う'),
        '[00:05.00]あいう',
      );
    });

    test('元信息行原样保留', () {
      expect(
        yrcToLrc('[ti:标题]\n[0,1000](0,1000,0)作词 : X'),
        '[ti:标题]\n[00:00.00]作词 : X',
      );
    });

    test('与 yrcToEnhancedLrc 的行文本完全一致', () {
      const raw = '[11000,12960](11000,890,0)誰(11890,9800,0)が(21690,400,0)袖';
      final lrc = yrcToLrc(raw)!;
      final elrc = yrcToEnhancedLrc(raw)!;
      // 去掉 ELRC 的内联标签后，两份的行文本必须相同。
      final stripped = elrc.replaceAll(RegExp(r'<[^>]*>'), '');
      expect(stripped, lrc);
    });

    test('空值返回 null', () {
      expect(yrcToLrc(null), isNull);
      expect(yrcToLrc(''), isNull);
      expect(yrcToLrc('[1000,500]'), isNull);
    });

    test('来源专属元信息 [kana:...] 丢弃，不污染正文（QRC）', () {
      // QRC 的注音行内部混着词级时间戳，混进标准 LRC 后下游会当歌词行解析。
      const raw = '[ti:标题]\n'
          '[kana:1よる1か1ふ(9201,192)た(9393,258)]\n'
          '[11000,12960]誰(11000,890)が(11890,9800)';
      final lrc = qrcToLrc(raw)!;
      expect(lrc, isNot(contains('kana')));
      expect(lrc, isNot(contains('(9201,192)')));
      expect(lrc, contains('[ti:标题]'), reason: '标准元信息要保留');
      expect(lrc, contains('[00:11.00]誰が'));
    });

    test('来源专属元信息 [kana:...] 丢弃，不污染正文（yrc）', () {
      const raw = '[ti:标题]\n'
          '[kana:1よる1か1ふ(9201,192)た(9393,258)]\n'
          '[11000,12960](11000,890,0)誰(11890,9800,0)が';
      final lrc = yrcToLrc(raw)!;
      expect(lrc, isNot(contains('kana')));
      expect(lrc, isNot(contains('9201')));
      expect(lrc, contains('[ti:标题]'));
      expect(lrc, contains('[00:11.00]誰が'));
    });

    test('逐字同样丢弃 [kana:...]', () {
      const raw = '[kana:1よる(9201,192)]\n'
          '[11000,12960](11000,890,0)誰(11890,9800,0)が';
      final elrc = yrcToEnhancedLrc(raw)!;
      expect(elrc, isNot(contains('kana')));
      expect(elrc, isNot(contains('9201')));
      expect(elrc, contains('誰'));

      const rawQrc = '[kana:1よる(9201,192)]\n'
          '[11000,12960]誰(11000,890)が(11890,9800)';
      final elrc2 = qrcToEnhancedLrc(rawQrc)!;
      expect(elrc2, isNot(contains('kana')));
      expect(elrc2, contains('誰'));
    });
  });
}
