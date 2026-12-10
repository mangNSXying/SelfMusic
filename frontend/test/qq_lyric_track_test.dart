import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/services/online_meta/qq_lyric_track.dart';
import 'package:selfmusic/utils/lrc_parser.dart';

/// QQ 可选轨（trans/roma）的解码口径回归。
///
/// 关键差异：`trans_t` / `roma_t` 非零时两条轨都是密文，但解密后的形态不同——
/// `trans` 是明文 LRC，`roma` 是 QRC XML。不能再把 `trans` 当 base64 用。
void main() {
  test('明文 / base64 LRC 归一为 LRC', () {
    const plain = '[ti:测试]\n[kana:1あ]\n[00:01.00]原文\n[00:02.50]原文二';
    expect(decodeQqTrackLrc(plain, null), plain);
    expect(decodeQqTrackLrc(base64.encode(utf8.encode(plain)), 0), plain);
    // 非 LRC 内容不冒充歌词。
    expect(decodeQqTrackLrc('not a lyric', 0), isNull);
    expect(decodeQqTrackLrc('', 0), isNull);
  });

  test('加密轨解密并归一为 LRC', () {
    final hex = File('test/qrc_sample.hex').readAsStringSync();
    final lrc = decodeQqTrackLrc(hex, 1);
    expect(lrc, isNotNull);
    expect(lrc!, contains('[00:'));
    expect(lrc, isNot(contains('LyricContent')));
  }, skip: File('test/qrc_sample.hex').existsSync()
      ? false
      : '缺少本地样本 test/qrc_sample.hex');

  test('译文 // 占位不并入正文', () {
    const lyric = '[00:01.00]line1\n[00:02.00]line2';
    const trans = '[00:01.00]//\n[00:02.00]译2';
    expect(
      mergeLyricTranslation(lyric, trans),
      '[00:01.00]line1\n[00:02.00]line2 / 译2',
    );
  });
}
