import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/services/musicbrainz_gate.dart';

DioException _dioError({
  int? status,
  Map<String, List<String>>? headers,
  DioExceptionType type = DioExceptionType.badResponse,
  Object? error,
}) {
  final options = RequestOptions(path: '/ws/2/artist/');
  final response = status == null
      ? null
      : Response<dynamic>(
          requestOptions: options,
          statusCode: status,
          headers: headers == null ? null : Headers.fromMap(headers),
        );
  return DioException(
    requestOptions: options,
    type: type,
    response: response,
    error: error,
  );
}

typedef _Harness = ({
  MusicBrainzGate gate,
  DateTime Function() now,
  List<Duration> sleeps,
});

_Harness _makeGate({
  Duration minGap = const Duration(milliseconds: 1010),
  Duration cooldownBase = const Duration(seconds: 2),
  Duration cooldownCap = const Duration(seconds: 60),
}) {
  var now = DateTime.fromMillisecondsSinceEpoch(1700000000000);
  final sleeps = <Duration>[];
  final gate = MusicBrainzGate(
    minGap: minGap,
    cooldownBase: cooldownBase,
    cooldownCap: cooldownCap,
    clock: () => now,
    sleep: (d) async {
      sleeps.add(d);
      now = now.add(d);
    },
  );
  return (gate: gate, now: () => now, sleeps: sleeps);
}

void main() {
  test('并发请求串行过闸，任意两次请求间隔不小于 minGap', () async {
    final h = _makeGate(minGap: const Duration(milliseconds: 1010));
    final starts = <int>[];
    Future<int> req(int id) => h.gate.run(() async {
          starts.add(h.now().millisecondsSinceEpoch);
          return id;
        });

    final results = await Future.wait([req(1), req(2), req(3)]);

    expect(results, [1, 2, 3]);
    final base = starts.first;
    expect(starts, [base, base + 1010, base + 2020]);
    expect(
      h.sleeps,
      [
        const Duration(milliseconds: 1010),
        const Duration(milliseconds: 1010),
      ],
    );
  });

  test('429/503 指数冷却：Retry-After 优先，取最大 blockedUntil，成功后清零', () async {
    final h = _makeGate(minGap: Duration.zero);
    final t0 = h.now();

    expect(
      h.gate.noteFailure(_dioError(status: 429)),
      const Duration(seconds: 2),
    );
    expect(h.gate.consecutiveThrottles, 1);
    expect(h.gate.blockedUntil, t0.add(const Duration(seconds: 2)));

    expect(
      h.gate.noteFailure(_dioError(status: 503)),
      const Duration(seconds: 4),
    );
    expect(h.gate.consecutiveThrottles, 2);
    expect(h.gate.blockedUntil, t0.add(const Duration(seconds: 4)));

    expect(
      h.gate.noteFailure(
        _dioError(status: 429, headers: {
          'retry-after': ['10'],
        }),
      ),
      const Duration(seconds: 10),
    );
    expect(h.gate.consecutiveThrottles, 3);
    expect(h.gate.blockedUntil, t0.add(const Duration(seconds: 10)));

    // 更短的 Retry-After 不得缩短已存在的全局冷却窗口。
    expect(
      h.gate.noteFailure(
        _dioError(status: 503, headers: {
          'retry-after': ['1'],
        }),
      ),
      const Duration(seconds: 1),
    );
    expect(h.gate.consecutiveThrottles, 4);
    expect(h.gate.blockedUntil, t0.add(const Duration(seconds: 10)));

    // 非 429/503 不计入限流冷却。
    expect(h.gate.noteFailure(_dioError(status: 400)), isNull);
    expect(h.gate.consecutiveThrottles, 4);
    expect(h.gate.blockedUntil, t0.add(const Duration(seconds: 10)));

    h.gate.noteSuccess();
    expect(h.gate.consecutiveThrottles, 0);

    // 成功清零后，下一次 429/503 从基础冷却重新开始。
    expect(
      h.gate.noteFailure(_dioError(status: 429)),
      const Duration(seconds: 2),
    );
    expect(h.gate.consecutiveThrottles, 1);
  });

  test('run：收到 429 后阻塞到冷却结束，成功请求清零计数', () async {
    final h = _makeGate(minGap: Duration.zero);
    final t0 = h.now();

    await expectLater(
      h.gate.run<void>(() async => throw _dioError(status: 429)),
      throwsA(isA<DioException>()),
    );
    expect(h.gate.consecutiveThrottles, 1);
    expect(h.now(), t0);

    int? startedAt;
    final result = await h.gate.run(() async {
      startedAt = h.now().millisecondsSinceEpoch;
      return 42;
    });

    expect(result, 42);
    expect(startedAt, t0.add(const Duration(seconds: 2)).millisecondsSinceEpoch);
    expect(h.sleeps, [const Duration(seconds: 2)]);
    expect(h.gate.consecutiveThrottles, 0);
    expect(h.gate.blockedUntil, isNull);
  });

  test('run：503 的 Retry-After 优先于指数退避', () async {
    final h = _makeGate(minGap: Duration.zero);
    final t0 = h.now();

    await expectLater(
      h.gate.run<void>(() async => throw _dioError(
            status: 503,
            headers: {
              'retry-after': ['5'],
            },
          )),
      throwsA(isA<DioException>()),
    );

    expect(h.gate.blockedUntil, t0.add(const Duration(seconds: 5)));
  });

  test('formatDioError：单行、含状态码与 Retry-After；无状态码时含类型与单行原因',
      () {
    final withStatus = _dioError(
      status: 429,
      headers: {
        'retry-after': ['120'],
      },
    );
    final formatted = MusicBrainzGate.formatDioError(withStatus);
    expect(formatted, 'status=429 retry-after=120');
    expect(formatted, isNot(contains('\n')));

    final noStatus = _dioError(
      type: DioExceptionType.connectionError,
      error: 'line1\nline2\t wrapped',
    );
    final text = MusicBrainzGate.formatDioError(noStatus);
    expect(text, contains('type=connectionError'));
    expect(text, contains('line1 line2 wrapped'));
    expect(text, isNot(contains('\n')));

    expect(MusicBrainzGate.oneLine('a\n b\t c'), 'a b c');
  });

  test('isNetworkError：连接/超时算网络不可达，429/503 等响应不算', () {
    for (final type in [
      DioExceptionType.connectionTimeout,
      DioExceptionType.sendTimeout,
      DioExceptionType.receiveTimeout,
      DioExceptionType.transformTimeout,
      DioExceptionType.connectionError,
    ]) {
      expect(
        MusicBrainzGate.isNetworkError(_dioError(status: null, type: type)),
        isTrue,
        reason: type.name,
      );
    }

    expect(
      MusicBrainzGate.isNetworkError(
          _dioError(type: DioExceptionType.unknown, error: const SocketException('x'))),
      isTrue,
    );
    expect(
      MusicBrainzGate.isNetworkError(
          _dioError(type: DioExceptionType.unknown, error: TimeoutException('t'))),
      isTrue,
    );
    expect(
      MusicBrainzGate.isNetworkError(
          _dioError(type: DioExceptionType.unknown, error: const HttpException('h'))),
      isTrue,
    );
    expect(
      MusicBrainzGate.isNetworkError(
          _dioError(type: DioExceptionType.unknown, error: StateError('x'))),
      isFalse,
    );

    expect(MusicBrainzGate.isNetworkError(_dioError(status: 429)), isFalse);
    expect(MusicBrainzGate.isNetworkError(_dioError(status: 503)), isFalse);
    expect(
      MusicBrainzGate.isNetworkError(
          _dioError(status: null, type: DioExceptionType.cancel)),
      isFalse,
    );
    expect(
      MusicBrainzGate.isNetworkError(
          _dioError(status: null, type: DioExceptionType.badCertificate)),
      isFalse,
    );
  });
}
