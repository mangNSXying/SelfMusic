import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/services/online_meta/qrc_decoder.dart';
import 'package:selfmusic/utils/yrc.dart';

/// QRC 解密的字节级回归。
///
/// 依赖 `test/qrc_sample.hex`（密文）与 `test/qrc_sample.txt`（期望明文）。
/// 这两个文件是真实歌曲的加密歌词样本，含受版权保护的歌词正文，**不纳入
/// 版本库**——本地放入即可启用本组回归，缺失时整组跳过。
///
/// 样本格式：hex 编码的 QRC 密文；对应明文是 `<QrcInfos>...LyricContent="..."`
/// 的 XML。要重新生成样本，可用任意 QRC 抓取工具取 `lyric` 字段。
const _hexPath = 'test/qrc_sample.hex';
const _txtPath = 'test/qrc_sample.txt';

bool get _hasFixture =>
    File(_hexPath).existsSync() && File(_txtPath).existsSync();

void main() {
  group('QRC 解密', () {
    test('与官方样本字节级一致', () {
      final got = qrcDecrypt(File(_hexPath).readAsStringSync());
      expect(got, File(_txtPath).readAsStringSync());
    }, skip: _hasFixture ? false : '缺少本地样本 $_hexPath / $_txtPath');

    test('样本可提取 LyricContent 并转 Enhanced LRC', () {
      final xml = qrcDecrypt(File(_hexPath).readAsStringSync());
      final content = extractQrcLyricContent(xml);
      expect(content, isNotNull);
      expect(content!, contains('['));
      // QRC 的括号在词后，必须用 qrcToEnhancedLrc（不是 yrc 版）。
      final enhanced = qrcToEnhancedLrc(content);
      expect(enhanced, isNotNull);
      expect(enhanced!, contains('<'));
      expect(enhanced, contains('[00:'));
    }, skip: _hasFixture ? false : '缺少本地样本 $_hexPath / $_txtPath');
  });

  test('非法输入抛 QrcDecodeError', () {
    expect(() => qrcDecrypt(''), throwsA(isA<QrcDecodeError>()));
    expect(() => qrcDecrypt('zzzz'), throwsA(isA<QrcDecodeError>()));
    // 合法 hex 但长度非 8 的倍数。
    expect(() => qrcDecrypt('0011'), throwsA(isA<QrcDecodeError>()));
  });
}
