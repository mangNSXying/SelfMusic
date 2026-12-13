/// 源凭据 v2 信封（客户端侧）：v2.<base64url(nonce[12] || ciphertext || tag[16])>。
///
/// 密钥 = HKDF-SHA256(ikm=pairing_token, salt=device client_id,
/// info="selfmusic-origin-v2")，AES-256-GCM；明文
/// `{"ts":epoch秒,"value":"v1 的完整头值"}`，AAD = `<METHOD>\n<origin>`。
///
/// 服务端在 `/meta/server` 的 `originEnvelope` 声明支持 `v2` 时才启用；
/// 旧服务端、未配对或没拉到配对密钥时一律回落 v1 原文。
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

const String kOriginEnvelopePrefix = 'v2.';
const String kOriginEnvelopeInfo = 'selfmusic-origin-v2';
const int kOriginEnvelopeNonceLen = 12;
const int kOriginEnvelopeKeyLen = 32;

/// 派生信封密钥（与服务端 `OriginCrypto.deriveKey` 同口径）。
Uint8List deriveOriginEnvelopeKey({
  required String pairingToken,
  required String clientId,
}) {
  final kdf = HKDFKeyDerivator(SHA256Digest());
  kdf.init(HkdfParameters(
    Uint8List.fromList(utf8.encode(pairingToken)),
    kOriginEnvelopeKeyLen,
    Uint8List.fromList(utf8.encode(clientId)),
    Uint8List.fromList(utf8.encode(kOriginEnvelopeInfo)),
  ));
  return kdf.process(Uint8List(0));
}

/// 加密一次源凭据头值。[nonce] 仅在测试/向量生成时注入。
String encryptOriginValue({
  required String value,
  required String pairingToken,
  required String clientId,
  required String method,
  required String origin,
  Uint8List? nonce,
  DateTime? now,
}) {
  final key = deriveOriginEnvelopeKey(
      pairingToken: pairingToken, clientId: clientId);
  final n = nonce ?? _randomNonce();
  if (n.length != kOriginEnvelopeNonceLen) {
    throw ArgumentError('nonce 必须为 $kOriginEnvelopeNonceLen 字节');
  }
  try {
    final plain = Uint8List.fromList(utf8.encode(jsonEncode({
      'ts': (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000,
      'value': value,
    })));
    final aad = Uint8List.fromList(
        utf8.encode('${method.toUpperCase()}\n$origin'));
    final cipher = GCMBlockCipher(AESEngine())
      ..init(true, AEADParameters(KeyParameter(key), 128, n, aad));
    final ciphertext = cipher.process(plain);
    final payload = Uint8List(n.length + ciphertext.length)
      ..setAll(0, n)
      ..setAll(n.length, ciphertext);
    return kOriginEnvelopePrefix +
        base64Url.encode(payload).replaceAll('=', '');
  } finally {
    key.fillRange(0, key.length, 0);
  }
}

/// 解密 v2 信封（测试/向量校验用；App 运行期不需要）。
String decryptOriginValue({
  required String header,
  required String pairingToken,
  required String clientId,
  required String method,
  required String origin,
  DateTime? now,
}) {
  if (!header.startsWith(kOriginEnvelopePrefix)) return header;
  final key = deriveOriginEnvelopeKey(
      pairingToken: pairingToken, clientId: clientId);
  try {
    final raw = base64Url.decode(_padBase64(header.substring(3)));
    if (raw.length <= kOriginEnvelopeNonceLen + 16) {
      throw const FormatException('信封过短');
    }
    final nonce = raw.sublist(0, kOriginEnvelopeNonceLen);
    final ciphertext = raw.sublist(kOriginEnvelopeNonceLen);
    final aad =
        Uint8List.fromList(utf8.encode('${method.toUpperCase()}\n$origin'));
    final cipher = GCMBlockCipher(AESEngine())
      ..init(false, AEADParameters(KeyParameter(key), 128, nonce, aad));
    final plain = utf8.decode(cipher.process(ciphertext));
    final obj = jsonDecode(plain) as Map<String, dynamic>;
    final ts = (obj['ts'] as num?)?.toInt() ?? 0;
    final nowSec =
        (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
    if (ts <= 0 || (nowSec - ts).abs() > 120) {
      throw const FormatException('信封已过期');
    }
    final value = obj['value'];
    if (value is! String || value.isEmpty) {
      throw const FormatException('信封缺少内容');
    }
    return value;
  } finally {
    key.fillRange(0, key.length, 0);
  }
}

String _padBase64(String raw) {
  final rem = raw.length % 4;
  return rem == 0 ? raw : raw + '=' * (4 - rem);
}

Uint8List _randomNonce() {
  final r = Random.secure();
  return Uint8List.fromList(
      List<int>.generate(kOriginEnvelopeNonceLen, (_) => r.nextInt(256)));
}

/// 按服务端能力与当前配对状态包裹请求头值。
class OriginEnvelope {
  OriginEnvelope({
    required this.pairingToken,
    required this.clientId,
    required this.serverMeta,
    required this.baseUrl,
    required this.allowInsecureHttp,
  });

  final Future<String?> Function() pairingToken;
  final Future<String?> Function() clientId;
  final Future<Map<String, dynamic>?> Function() serverMeta;
  final String Function() baseUrl;
  final bool Function() allowInsecureHttp;

  bool? _v2;
  DateTime? _metaAt;

  /// 测试用：清掉能力缓存。
  void resetMetaCache() {
    _v2 = null;
    _metaAt = null;
  }

  Future<String> wrap({
    required String value,
    required String method,
    required String origin,
  }) async {
    if (value.isEmpty) return value;
    if (!await _v2Supported()) return value;
    final base = baseUrl().trim();
    if (base.startsWith('http://') && !allowInsecureHttp()) {
      throw StateError(
          '服务端地址为明文 http://，已停止发送源凭据；请改用 https:// 或开启「允许 HTTP」');
    }
    final token = (await pairingToken())?.trim() ?? '';
    final cid = (await clientId())?.trim() ?? '';
    if (token.isEmpty || cid.isEmpty) return value;
    return encryptOriginValue(
      value: value,
      pairingToken: token,
      clientId: cid,
      method: method,
      origin: origin,
    );
  }

  Future<bool> _v2Supported() async {
    final now = DateTime.now();
    if (_v2 != null &&
        _metaAt != null &&
        now.difference(_metaAt!) < const Duration(minutes: 5)) {
      return _v2!;
    }
    try {
      final meta = await serverMeta();
      final list = meta?['originEnvelope'];
      _v2 = list is List && list.contains('v2');
    } catch (_) {
      _v2 = false;
    }
    _metaAt = now;
    return _v2!;
  }
}
