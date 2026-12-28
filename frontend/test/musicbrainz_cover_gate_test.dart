import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/services/musicbrainz_gate.dart';
import 'package:selfmusic/services/online_meta/musicbrainz_cover_provider.dart';

class _CallbackAdapter implements HttpClientAdapter {
  _CallbackAdapter(this.onFetch);
  final Future<ResponseBody> Function(RequestOptions options) onFetch;
  final List<Uri> calls = [];

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) {
    calls.add(options.uri);
    return onFetch(options);
  }

  @override
  void close({bool force = false}) {}
}

Dio _dioOf(String baseUrl, HttpClientAdapter adapter) {
  final dio = Dio(BaseOptions(baseUrl: baseUrl));
  dio.httpClientAdapter = adapter;
  return dio;
}

ResponseBody _json(Object body, {int status = 200}) =>
    ResponseBody.fromString(jsonEncode(body), status, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    });

Map<String, Object> _searchBody() => {
      'recordings': [
        {
          'id': 'rec-1',
          'title': 'Song',
          'score': 100,
          'artist-credit': [
            {'name': 'Artist'},
          ],
          'releases': [
            {'id': 'rel-1', 'title': 'Album'},
          ],
        },
      ],
    };

typedef _GateHarness = ({
  MusicBrainzGate gate,
  DateTime Function() now,
  List<Duration> sleeps,
});

_GateHarness _gateHarness({
  Duration minGap = const Duration(milliseconds: 1010),
}) {
  var now = DateTime.fromMillisecondsSinceEpoch(1700000000000);
  final sleeps = <Duration>[];
  final gate = MusicBrainzGate(
    minGap: minGap,
    clock: () => now,
    sleep: (d) async {
      sleeps.add(d);
      now = now.add(d);
    },
  );
  return (gate: gate, now: () => now, sleeps: sleeps);
}

void main() {
  test('MB 搜索经过注入 gate：并发请求间隔受全局限流', () async {
    final h = _gateHarness(minGap: const Duration(milliseconds: 1010));
    final starts = <int>[];
    final firstStarted = Completer<void>();
    final secondStarted = Completer<void>();
    final releaseFirst = Completer<void>();
    final adapter = _CallbackAdapter((options) async {
      starts.add(h.now().millisecondsSinceEpoch);
      if (starts.length == 1) {
        firstStarted.complete();
        await releaseFirst.future;
      } else if (starts.length == 2) {
        secondStarted.complete();
      }
      return _json(_searchBody());
    });
    final provider = MusicBrainzCoverProvider(
      mbDio: _dioOf(MusicBrainzCoverProvider.mbBase, adapter),
      gate: h.gate,
    );

    final first =
        provider.searchRecording(title: 'Song', artist: 'Artist');
    await firstStarted.future.timeout(const Duration(seconds: 1));
    final second =
        provider.searchRecording(title: 'Song', artist: 'Artist');
    await secondStarted.future.timeout(const Duration(seconds: 1));

    expect(starts, hasLength(2));
    expect(starts[1] - starts[0], 1010);
    expect(h.sleeps, [const Duration(milliseconds: 1010)]);

    releaseFirst.complete();
    final results = await Future.wait([first, second]);
    expect(results.every((r) => r.length == 1), isTrue);
    expect(adapter.calls.every((u) => u.path.endsWith('/recording/')), isTrue);
  });

  test('MB 搜索收到 429 进入全局冷却，后续请求等 Retry-After 后再发', () async {
    final h = _gateHarness();
    var attempt = 0;
    final adapter = _CallbackAdapter((options) async {
      attempt++;
      if (attempt == 1) {
        return ResponseBody.fromString('{}', 429, headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
          'retry-after': ['5'],
        });
      }
      return _json(_searchBody());
    });
    final provider = MusicBrainzCoverProvider(
      mbDio: _dioOf(MusicBrainzCoverProvider.mbBase, adapter),
      gate: h.gate,
    );

    await expectLater(
      provider.searchRecording(title: 'Song'),
      throwsA(isA<DioException>()),
    );
    expect(h.gate.consecutiveThrottles, 1);
    final blockedAt = h.now().add(const Duration(seconds: 5));
    expect(h.gate.blockedUntil, blockedAt);

    final results = await provider.searchRecording(title: 'Song');
    expect(results, hasLength(1));
    expect(h.now(), blockedAt);
    expect(h.sleeps, contains(const Duration(seconds: 5)));
    expect(h.gate.consecutiveThrottles, 0);
    expect(adapter.calls, hasLength(2));
  });

  test('CAA 封面下载不经过 MB gate（即使 MB 正在全局冷却）', () async {
    final h = _gateHarness(minGap: Duration.zero);
    h.gate.noteFailure(DioException(
      requestOptions: RequestOptions(path: '/recording/'),
      response: Response<dynamic>(
        requestOptions: RequestOptions(path: '/recording/'),
        statusCode: 429,
        headers: Headers.fromMap({
          'retry-after': ['60'],
        }),
      ),
    ));
    expect(h.gate.blockedUntil, isNotNull);

    // 若 CAA 误走 gate，会触发这里的 sleep 并立即失败。
    var gateSleeps = 0;
    final blockedGate = MusicBrainzGate(
      minGap: Duration.zero,
      clock: h.now,
      sleep: (d) async {
        gateSleeps++;
        throw StateError('CAA 不应经过 MusicBrainzGate');
      },
    );
    blockedGate.noteFailure(DioException(
      requestOptions: RequestOptions(path: '/recording/'),
      response: Response<dynamic>(
        requestOptions: RequestOptions(path: '/recording/'),
        statusCode: 429,
        headers: Headers.fromMap({
          'retry-after': ['60'],
        }),
      ),
    ));

    final bytes = Uint8List.fromList([1, 2, 3, 4]);
    final caa = _CallbackAdapter((options) async {
      expect(options.uri.host, 'coverartarchive.org');
      return ResponseBody.fromBytes(bytes, 200, headers: {
        Headers.contentTypeHeader: ['image/jpeg'],
      });
    });
    final provider = MusicBrainzCoverProvider(
      caaDio: _dioOf(MusicBrainzCoverProvider.caaBase, caa),
      gate: blockedGate,
    );

    final got = await provider
        .fetchFrontBytes('rel-1')
        .timeout(const Duration(seconds: 1));
    expect(got, bytes);
    expect(caa.calls.single.path, '/release/rel-1/front-500');
    expect(gateSleeps, 0);
  });

  test('默认注入共享 gate，保证与 ArtistResolver 同一限流口径', () {
    final provider = MusicBrainzCoverProvider(
      mbDio: Dio(BaseOptions(baseUrl: MusicBrainzCoverProvider.mbBase)),
      caaDio: Dio(BaseOptions(baseUrl: MusicBrainzCoverProvider.caaBase)),
    );
    expect(provider.gate, same(MusicBrainzGate.shared));
  });
}
