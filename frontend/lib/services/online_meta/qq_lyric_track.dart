import 'dart:convert';

import '../../utils/yrc.dart';
import 'qrc_decoder.dart';

/// 解码 QQ 歌词接口的可选轨（`trans` / `roma`）并归一成标准 LRC。
///
/// `crypt=1` 时三条轨都加密，但解密后的形态不一致：
/// - `lyric` / `roma` 是 QRC XML（`LyricContent` 属性）；
/// - `trans` 是**标准 LRC 明文**（常带 `[kana:...]` 元信息）。
///
/// 所以这里不能套用 `extractQrcLyricContent`：统一先解密/解码，再按内容形态
/// 识别——QRC XML/正文转 LRC，明文 LRC 原样返回；识别不了返回 null。
///
/// [updatedAt] 对应接口的 `trans_t` / `roma_t`：非零表示该轨为密文。
String? decodeQqTrackLrc(Object? payload, Object? updatedAt) {
  final raw = payload is String ? payload.trim() : '';
  if (raw.isEmpty) return null;
  final encrypted = updatedAt is num && updatedAt != 0;
  final String text;
  if (encrypted) {
    try {
      text = qrcDecrypt(raw);
    } catch (_) {
      return null;
    }
  } else {
    text = _decodeMaybeBase64(raw);
  }
  return _normalizeToLrc(text);
}

/// 非密文轨可能是 base64 LRC，也可能已经是明文；base64 解不开时原样返回。
String _decodeMaybeBase64(String raw) {
  try {
    final decoded = utf8.decode(base64.decode(base64.normalize(raw))).trim();
    return decoded.isEmpty ? raw : decoded;
  } catch (_) {
    return raw;
  }
}

final RegExp _qrcLineHead = RegExp(r'^\[\d+,\d+]', multiLine: true);
final RegExp _lrcTimeTag =
    RegExp(r'\[\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?]');

String? _normalizeToLrc(String raw) {
  final text = raw.replaceFirst('\uFEFF', '').trim();
  if (text.isEmpty) return null;
  final content = extractQrcLyricContent(text);
  if (content != null) return qrcToLrc(content);
  if (_qrcLineHead.hasMatch(text)) return qrcToLrc(text);
  if (_lrcTimeTag.hasMatch(text)) return text;
  return null;
}
