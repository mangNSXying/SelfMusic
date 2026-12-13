import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/services/origin_envelope.dart';

const _pairing = 'pairing-token-for-test';
const _client = 'device-client-id';
const _origin = 'https://nas:5006/music/a.flac';
const _value = 'Basic dXNlcjpwYXNz';
const _ts = 1700000000;

Uint8List _nonce() => Uint8List.fromList(utf8.encode('0123456789ab'));

String _header({String value = _value}) => encryptOriginValue(
      value: value,
      pairingToken: _pairing,
      clientId: _client,
      method: 'GET',
      origin: _origin,
      nonce: _nonce(),
      now: DateTime.fromMillisecondsSinceEpoch(_ts * 1000, isUtc: true),
    );

void main() {
  test('deterministic vector round-trip', () {
    final header = _header();
    expect(header.startsWith(kOriginEnvelopePrefix), isTrue);
    // 与服务端 OriginCryptoTest 共用的固定向量（nonce/ts 固定）。
    expect(
      decryptOriginValue(
        header: header,
        pairingToken: _pairing,
        clientId: _client,
        method: 'GET',
        origin: _origin,
        now: DateTime.fromMillisecondsSinceEpoch(_ts * 1000, isUtc: true),
      ),
      _value,
    );
    // 供服务端测试固定向量打印（flutter test 输出里取用）。
    // ignore: avoid_print
    print('ORIGIN_VECTOR=$header');
  });

  test('nonce changes ciphertext', () {
    final a = _header();
    final b = encryptOriginValue(
      value: _value,
      pairingToken: _pairing,
      clientId: _client,
      method: 'GET',
      origin: _origin,
      nonce: Uint8List.fromList(utf8.encode('abcdefghijkl')),
      now: DateTime.fromMillisecondsSinceEpoch(_ts * 1000, isUtc: true),
    );
    expect(a, isNot(b));
  });

  test('wrong device/origin rejected', () {
    final header = _header();
    final at = DateTime.fromMillisecondsSinceEpoch(_ts * 1000, isUtc: true);
    expect(
      () => decryptOriginValue(
        header: header,
        pairingToken: _pairing,
        clientId: 'other',
        method: 'GET',
        origin: _origin,
        now: at,
      ),
      throwsA(anything),
    );
    expect(
      () => decryptOriginValue(
        header: header,
        pairingToken: _pairing,
        clientId: _client,
        method: 'POST',
        origin: _origin,
        now: at,
      ),
      throwsA(anything),
    );
  });

  test('wrap falls back to v1 without capability or key', () async {
    var v2 = true;
    var token = '';
    final env = OriginEnvelope(
      pairingToken: () async => token,
      clientId: () async => _client,
      serverMeta: () async => {'originEnvelope': v2 ? ['v1', 'v2'] : ['v1']},
      baseUrl: () => 'https://server:18088',
      allowInsecureHttp: () => false,
    );
    expect(await env.wrap(value: _value, method: 'GET', origin: _origin), _value);
    token = _pairing;
    expect(
      await env.wrap(value: _value, method: 'GET', origin: _origin),
      startsWith(kOriginEnvelopePrefix),
    );
    env.resetMetaCache();
    expect(
      await env.wrap(value: _value, method: 'GET', origin: _origin),
      startsWith(kOriginEnvelopePrefix),
    );
    v2 = false;
    env.resetMetaCache();
    expect(await env.wrap(value: _value, method: 'GET', origin: _origin), _value);
  });

  test('wrap rejects plaintext http without consent', () async {
    final env = OriginEnvelope(
      pairingToken: () async => _pairing,
      clientId: () async => _client,
      serverMeta: () async => {'originEnvelope': ['v1', 'v2']},
      baseUrl: () => 'http://server:18088',
      allowInsecureHttp: () => false,
    );
    expect(
      () => env.wrap(value: _value, method: 'GET', origin: _origin),
      throwsA(isA<StateError>()),
    );
  });
}
