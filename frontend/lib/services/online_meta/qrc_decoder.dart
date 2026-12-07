/// QQ 音乐 QRC 加密歌词解码（纯 Dart，零外部依赖）。
///
/// 算法不是标准 DES：QQ 音乐对 DES 做了魔改——自定义 IP/FP 置换、
/// S-box 有两处单字节偏移（S2[23]=15、S4[53]=10）、P 置换按 S-box 分组重排，
/// 且 16 轮子密钥是官方二进制里预计算好的硬编码流。
///
/// 因此 **pointycastle 等标准 DES 实现无法解密 QRC**，必须移植这套表与
/// 流程。整体结构是 D-E-D（解密-加密-解密）三轮，最后去尾部 0x00 再 zlib
/// 解压得到 UTF-8 明文（XML 外壳，逐字数据在 `LyricContent` 属性里）。
///
/// 实现依据：<https://github.com/KevinllBin/qrc-decoder>（GPL-3.0，算法逆向）。
/// 密钥与表均为公开常量，本项目仅用于读取用户自己有权访问的歌词。
library;

import 'dart:convert';
import 'dart:io' show ZLibDecoder;
import 'dart:typed_data';

/// 解密失败（长度非法 / 解压失败 / 非 UTF-8）。
class QrcDecodeError implements Exception {
  final String message;
  const QrcDecodeError(this.message);
  @override
  String toString() => 'QrcDecodeError: $message';
}

// ---------- DES 置换表（提取自官方客户端） ----------

const List<int> _ip = [
  34, 42, 50, 58, 2, 10, 18, 26,
  36, 44, 52, 60, 4, 12, 20, 28,
  38, 46, 54, 62, 6, 14, 22, 30,
  40, 48, 56, 64, 8, 16, 24, 32,
  33, 41, 49, 57, 1, 9, 17, 25,
  35, 43, 51, 59, 3, 11, 19, 27,
  37, 45, 53, 61, 5, 13, 21, 29,
  39, 47, 55, 63, 7, 15, 23, 31,
];

const List<int> _fp = [
  37, 5, 45, 13, 53, 21, 61, 29,
  38, 6, 46, 14, 54, 22, 62, 30,
  39, 7, 47, 15, 55, 23, 63, 31,
  40, 8, 48, 16, 56, 24, 64, 32,
  33, 1, 41, 9, 49, 17, 57, 25,
  34, 2, 42, 10, 50, 18, 58, 26,
  35, 3, 43, 11, 51, 19, 59, 27,
  36, 4, 44, 12, 52, 20, 60, 28,
];

const List<int> _e = [
  32, 1, 2, 3, 4, 5,
  4, 5, 6, 7, 8, 9,
  8, 9, 10, 11, 12, 13,
  12, 13, 14, 15, 16, 17,
  16, 17, 18, 19, 20, 21,
  20, 21, 22, 23, 24, 25,
  24, 25, 26, 27, 28, 29,
  28, 29, 30, 31, 32, 1,
];

/// 标准 DES 的 8 个 S-box，其中 S2[23]=15（标准 14）、S4[53]=10（标准 1）。
const List<List<int>> _sbox = [
  [
    14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7,
    0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8,
    4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0,
    15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13,
  ],
  [
    15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10,
    3, 13, 4, 7, 15, 2, 8, 15, 12, 0, 1, 10, 6, 9, 11, 5,
    0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15,
    13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9,
  ],
  [
    10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8,
    13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1,
    13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7,
    1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12,
  ],
  [
    7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15,
    13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9,
    10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4,
    3, 15, 0, 6, 10, 10, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14,
  ],
  [
    2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9,
    14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6,
    4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14,
    11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3,
  ],
  [
    12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11,
    10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8,
    9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6,
    4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13,
  ],
  [
    4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1,
    13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6,
    1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2,
    6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12,
  ],
  [
    13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7,
    1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2,
    7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8,
    2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11,
  ],
];

/// 每个 S-box block 的 4 位输出重排。
const List<List<int>> _outputPerms = [
  [0, 1, 2, 3], [2, 0, 3, 1], [3, 1, 0, 2], [3, 2, 1, 0],
  [3, 0, 1, 2], [0, 2, 3, 1], [3, 1, 2, 0], [0, 2, 3, 1],
];

/// 每个 block 的 P 置换输出位（MSB-first，0..31）。
const List<List<int>> _blockPPos = [
  [8, 16, 22, 30], [1, 12, 17, 27], [5, 15, 23, 29], [0, 9, 19, 25],
  [2, 7, 13, 24], [3, 10, 18, 28], [6, 11, 21, 31], [4, 14, 20, 26],
];

// ---------- 预计算的 16 轮子密钥（每把 96 字节） ----------
// K1/K3 以解密顺序存储（第 16 轮在前），K2 为加密顺序。

const String _subkeysK1DecHex =
    'f03a0018caa23082024b5020d0808e1914194984a0408e98532401c28864042d'
    '8504106101691007508a1048496a001f13109032b0412502890462c9a90113dc'
    '008602c12330060664c140a1e2004054568b205000b640144c1120182600682c';

const String _subkeysK2EncHex =
    '30a04440a0c9c03c5464a45944e6402b944a42d5220cd422e881430c4c6421c2'
    '0bc8c8d021119281c6193408d19b160008595019123604694d1548a403650100'
    '28d5490da1a3a095d1a0892306831186821e00077018864640c4003e2044a8c2';

const String _subkeysK3DecHex =
    'd02c0400ca8210a40443422050288c981011190c80000e88132089c2c0240d09'
    '890810410b41110544880641494a8016075110721040244251046209a01152c8'
    '008220d222320404e0824200e201c094268b00c040a620140415400c26102808';

final Uint8List _k1 = _hexToBytes(_subkeysK1DecHex);
final Uint8List _k2 = _hexToBytes(_subkeysK2EncHex);
final Uint8List _k3 = _hexToBytes(_subkeysK3DecHex);

Uint8List _hexToBytes(String hex) {
  final out = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

// ---------- 核心 DES ----------

List<int> _bytesToBits(List<int> bytes) {
  final out = <int>[];
  for (final b in bytes) {
    for (var i = 7; i >= 0; i--) {
      out.add((b >> i) & 1);
    }
  }
  return out;
}

Uint8List _bitsToBytes(List<int> bits) {
  final out = Uint8List(bits.length ~/ 8);
  for (var i = 0; i < out.length; i++) {
    var v = 0;
    for (var j = 0; j < 8; j++) {
      v = (v << 1) | bits[i * 8 + j];
    }
    out[i] = v;
  }
  return out;
}

List<int> _permute(List<int> bits, List<int> table) =>
    [for (final i in table) bits[i - 1]];

/// F(R, K)：32 位 + 48 位 → 32 位。
List<int> _feistel(List<int> rBits, List<int> kBits) {
  final x = List<int>.generate(48, (i) => rBits[_e[i] - 1] ^ kBits[i]);
  final out = List<int>.filled(32, 0);
  for (var b = 0; b < 8; b++) {
    final base = b * 6;
    final row = (x[base] << 1) | x[base + 5];
    final col = (x[base + 1] << 3) |
        (x[base + 2] << 2) |
        (x[base + 3] << 1) |
        x[base + 4];
    final v = _sbox[b][row * 16 + col];
    final op = _outputPerms[b];
    final positions = _blockPPos[b];
    for (var k = 0; k < 4; k++) {
      out[positions[k]] = (v >> (3 - op[k])) & 1;
    }
  }
  return out;
}

Uint8List _desBlock(List<int> block8, Uint8List subkeys) {
  final bits = _permute(_bytesToBits(block8), _ip);
  var l = bits.sublist(0, 32);
  var r = bits.sublist(32);
  for (var i = 0; i < 16; i++) {
    final kBits =
        _bytesToBits(subkeys.sublist(i * 6, i * 6 + 6)).sublist(0, 48);
    final f = _feistel(r, kBits);
    final nextL = r;
    final nextR = List<int>.generate(32, (j) => l[j] ^ f[j]);
    l = nextL;
    r = nextR;
  }
  return _bitsToBytes(_permute([...r, ...l], _fp));
}

Uint8List _desRun(Uint8List data, Uint8List subkeys) {
  if (data.length % 8 != 0) {
    throw QrcDecodeError('ciphertext length ${data.length} is not a multiple of 8');
  }
  final out = Uint8List(data.length);
  for (var i = 0; i < data.length; i += 8) {
    out.setRange(i, i + 8, _desBlock(data.sublist(i, i + 8), subkeys));
  }
  return out;
}

// ---------- 公开 API ----------

/// 只做三轮 DES 解密，返回仍是 zlib 压缩流（已去尾部 0x00）。
Uint8List qrcDecryptRaw(Uint8List data) {
  var out = _desRun(data, _k1);
  out = _desRun(out, _k2);
  out = _desRun(out, _k3);
  var end = out.length;
  while (end > 0 && out[end - 1] == 0) {
    end--;
  }
  return Uint8List.sublistView(out, 0, end);
}

/// 解密并解压为 UTF-8 文本（QRC XML 文档）。
///
/// 失败抛 [QrcDecodeError]，由调用方决定是否回落到标准 LRC。
String qrcDecrypt(String encrypted) {
  final trimmed = encrypted.trim();
  if (trimmed.isEmpty) throw const QrcDecodeError('empty payload');
  Uint8List cipher;
  try {
    cipher = Uint8List.fromList(_hexToBytes(trimmed));
  } catch (_) {
    // 不是 hex：可能是 base64。
    try {
      cipher = Uint8List.fromList(base64.decode(base64.normalize(trimmed)));
    } catch (e) {
      throw const QrcDecodeError('payload is neither hex nor base64');
    }
  }
  final raw = qrcDecryptRaw(cipher);
  List<int> plain;
  try {
    plain = ZLibDecoder().convert(raw);
  } catch (e) {
    throw QrcDecodeError('zlib inflate failed: $e');
  }
  try {
    return utf8.decode(plain);
  } catch (e) {
    throw QrcDecodeError('payload is not valid UTF-8: $e');
  }
}

/// 从 QRC XML 中提取 `LyricContent` 属性值。
///
/// 不用完整 XML 解析：属性内容含大量未转义字符（`[`/`(`/引号），标准解析器
/// 容易在这里失败。这里按属性边界直接截取。
String? extractQrcLyricContent(String xml) {
  final m = RegExp(r'LyricContent="([^"]*)"').firstMatch(xml);
  if (m == null) return null;
  final v = m.group(1)!;
  return v.isEmpty ? null : v;
}
