import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/services/artist_resolver.dart';
import 'package:selfmusic/services/musicbrainz_gate.dart';
import 'package:sqlite3/open.dart';

DynamicLibrary _openOnLinux() {
  try {
    return DynamicLibrary.open('libsqlite3.so');
  } on ArgumentError {
    return DynamicLibrary.open('libsqlite3.so.0');
  }
}

class _FakePathProvider extends PathProviderPlatform {
  final String dir;
  _FakePathProvider(this.dir);
  @override
  Future<String> getApplicationSupportPath() async => dir;
  @override
  Future<String> getApplicationCachePath() async => dir;
}

Future<(LocalIndex, Directory)> _openIndex() async {
  open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
  final dir = await Directory.systemTemp.createTemp('selfmusic_artist_net_');
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final index = LocalIndex();
  await index.open();
  return (index, dir);
}

Future<void> _dispose(LocalIndex index, Directory dir) async {
  await index.closeAndWait();
  await dir.delete(recursive: true);
}

DirectSongRow _song(String ref, String artist) => DirectSongRow(
      sourceKey: 'local:test',
      ref: ref,
      title: '标题 $ref',
      artist: artist,
      album: '专辑',
      duration: 100,
      format: 'mp3',
      size: 1024,
      mtime: 1,
    );

class _ResponseAdapter implements HttpClientAdapter {
  final int? status;
  final Map<String, List<String>> headers;
  final Object? error;

  _ResponseAdapter({this.status, this.headers = const {}, this.error});

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final err = error;
    if (err != null) throw err;
    return ResponseBody.fromString('{}', status ?? 200, headers: headers);
  }

  @override
  void close({bool force = false}) {}
}

/// 第一次请求返回 503 + Retry-After:1，之后正常返回搜索与实体 JSON。
class _RetryOnceAdapter implements HttpClientAdapter {
  int calls = 0;

  static ResponseBody _json(Object body) => ResponseBody.fromString(
        jsonEncode(body),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    calls++;
    if (calls == 1) {
      return ResponseBody.fromString('{}', 503, headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
        'retry-after': ['1'],
      });
    }
    if (options.uri.path.endsWith('/artist/')) {
      return _json({
        'artists': [
          {'id': 'mb-1', 'name': '测试歌手', 'score': 100, 'type': 'Group'},
        ],
      });
    }
    return _json({
      'id': 'mb-1',
      'name': '测试歌手',
      'type': 'Group',
      'relations': <Object>[],
    });
  }

  @override
  void close({bool force = false}) {}
}

Dio _dioOf(HttpClientAdapter adapter) {
  final dio = Dio(BaseOptions(baseUrl: 'https://mb.test/ws/2'));
  dio.httpClientAdapter = adapter;
  return dio;
}

MusicBrainzGate _fastGate() => MusicBrainzGate(
      minGap: Duration.zero,
      clock: () => DateTime.fromMillisecondsSinceEpoch(1700000000000),
      sleep: (d) async {},
    );

typedef _LogCapture = ({List<String> lines, void Function() restore});

_LogCapture _captureDebugPrint() {
  final saved = debugPrint;
  final lines = <String>[];
  debugPrint = (String? message, {int? wrapWidth}) {
    if (message != null) lines.add(message);
  };
  return (lines: lines, restore: () => debugPrint = saved);
}

Future<void> _runResolverWithAdapter(
  HttpClientAdapter adapter, {
  required MusicBrainzGate gate,
  required void Function(ArtistResolver resolver) verify,
}) async {
  final (index, dir) = await _openIndex();
  final resolver = ArtistResolver(index, dio: _dioOf(adapter), gate: gate);
  try {
    await index.upsertSongs([_song('a', '测试歌手')]);
    await index.reconcileArtists();
    await resolver.runOnceNow();
    verify(resolver);
  } finally {
    resolver.dispose();
    await _dispose(index, dir);
  }
}

void main() {
  test('429/503 不算 networkDown；错误日志单行并含状态码与 Retry-After', () async {
    for (final status in [429, 503]) {
      final gate = _fastGate();
      final capture = _captureDebugPrint();
      try {
        await _runResolverWithAdapter(
          _ResponseAdapter(
            status: status,
            headers: {
              'content-type': ['application/json'],
              'retry-after': ['30'],
            },
          ),
          gate: gate,
          verify: (resolver) {
            expect(resolver.networkDown, isFalse,
                reason: 'HTTP $status 是服务端限流/暂时不可用，不是网络不可达');
          },
        );
        expect(gate.consecutiveThrottles, 1);
        expect(gate.blockedUntil, isNotNull);
        final artistLogs = capture.lines
            .where((l) => l.contains('[artist-resolve]'))
            .toList();
        expect(artistLogs, hasLength(1), reason: '每个失败只打印一条日志');
        expect(artistLogs.single, contains('status=$status'));
        expect(artistLogs.single, contains('retry-after=30'));
        expect(artistLogs.single, isNot(contains('\n')),
            reason: '日志必须压缩成单行');
      } finally {
        capture.restore();
      }
    }
  });

  test('短 Retry-After 的 503 自动重试一次，不打印错误日志', () async {
    var now = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    final gate = MusicBrainzGate(
      minGap: Duration.zero,
      clock: () => now,
      sleep: (d) async {
        now = now.add(d);
      },
    );
    final adapter = _RetryOnceAdapter();
    final capture = _captureDebugPrint();
    try {
      await _runResolverWithAdapter(
        adapter,
        gate: gate,
        verify: (resolver) {
          expect(resolver.resolvedCount, 1);
          expect(resolver.networkDown, isFalse);
        },
      );
      expect(adapter.calls, 3);
      expect(gate.consecutiveThrottles, 0);
      final artistLogs = capture.lines
          .where((l) => l.contains('[artist-resolve]'))
          .toList();
      expect(artistLogs, isEmpty);
    } finally {
      capture.restore();
    }
  });

  test('真实连接错误标记 networkDown=true，日志仍为单行', () async {
    final gate = _fastGate();
    final capture = _captureDebugPrint();
    try {
      await _runResolverWithAdapter(
        _ResponseAdapter(
          error: DioException(
            requestOptions: RequestOptions(path: '/ws/2/artist/'),
            type: DioExceptionType.connectionError,
            error: const SocketException('offline'),
          ),
        ),
        gate: gate,
        verify: (resolver) {
          expect(resolver.networkDown, isTrue);
        },
      );
      expect(gate.consecutiveThrottles, 0);
      final artistLogs = capture.lines
          .where((l) => l.contains('[artist-resolve]'))
          .toList();
      expect(artistLogs, hasLength(1));
      expect(artistLogs.single, contains('type=connectionError'));
      expect(artistLogs.single, contains('offline'));
      expect(artistLogs.single, isNot(contains('\n')));
    } finally {
      capture.restore();
    }
  });
}
