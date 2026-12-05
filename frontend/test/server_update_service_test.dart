import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/data/local/app_settings.dart' show ServerImageSource;
import 'package:selfmusic/services/server_update_service.dart';

Map<String, Object?> _tag(String name, String digest, String updated) => {
      'name': name,
      'digest': digest,
      'last_updated': updated,
    };

void main() {
  group('Docker Hub tags 解析', () {
    final results = [
      _tag('latest', 'sha256:same', '2026-11-24T11:29:12Z'),
      _tag('1.1.0', 'sha256:same', '2026-11-24T11:25:23Z'),
      _tag('1.0.0', 'sha256:old', '2026-10-18T07:08:51Z'),
      _tag('1.2.0-rc1', 'sha256:rc', '2026-12-01T00:00:00Z'),
      _tag('dev', 'sha256:dev', '2026-12-02T00:00:00Z'),
    ];

    test('选最高稳定版，忽略 latest / 预发布 / dev', () {
      final release = parseDockerHubTags({'results': results})!;
      expect(release.version, '1.1.0');
      expect(release.source, ServerImageSource.dockerHub);
      expect(release.latestVersion, '1.1.0');
      expect(release.latestAligned, isTrue);
      expect(release.imageWithVersion, 'leeshamiko/selfmusic-backend:1.1.0');
      expect(release.releasedAt, DateTime.utc(2026, 11, 24, 11, 25, 23));
    });

    test('latest digest 不一致时标记未对齐', () {
      final release = parseDockerHubTags({
        'results': [
          _tag('latest', 'sha256:old', '2026-11-24T00:00:00Z'),
          ...results,
          _tag('1.2.0', 'sha256:new', '2026-12-03T00:00:00Z'),
        ],
      })!;
      expect(release.version, '1.2.0');
      expect(release.latestAligned, isFalse);
      expect(release.latestVersion, '1.1.0',
          reason: 'latest 的 digest 对应 1.1.0');
    });

    test('无稳定版 tag 返回 null', () {
      expect(
        parseDockerHubTags({
          'results': [
            _tag('latest', 'sha256:x', '2026-11-24T00:00:00Z'),
            _tag('dev', 'sha256:y', '2026-11-24T00:00:00Z'),
            _tag('1.2.0-rc1', 'sha256:z', '2026-11-24T00:00:00Z'),
          ],
        }),
        isNull,
      );
      expect(parseDockerHubTags({'results': <dynamic>[]}), isNull);
    });

    test('兼容 JSON 字符串与异常结构', () {
      final release = parseDockerHubTags(jsonEncode({'results': results}))!;
      expect(release.version, '1.1.0');
      expect(parseDockerHubTags(null), isNull);
      expect(parseDockerHubTags('not json'), isNull);
      expect(parseDockerHubTags({'message': 'Not Found'}), isNull);
      expect(parseDockerHubTags({'results': 'bad'}), isNull);
    });
  });

  group('Gitea tags 解析', () {
    test('选最高稳定版，忽略 latest / 预发布 / dev', () {
      final release = parseGiteaTags({
        'name': 'shamiko/selfmusic-backend',
        'tags': ['latest', '1.0.0', '1.1.0', '1.2.0-rc1', 'dev'],
      })!;
      expect(release.version, '1.1.0');
      expect(release.source, ServerImageSource.gitea);
      expect(release.imageWithVersion,
          'gitea.shamiko.site/shamiko/selfmusic-backend:1.1.0');
      expect(release.latestAligned, isNull,
          reason: 'tags/list 不提供 digest，无法判断 latest 对齐');
      expect(release.releasedAt, isNull);
    });

    test('无稳定版 / 异常结构返回 null', () {
      expect(
          parseGiteaTags({
            'tags': ['latest', 'dev', '1.2.0-rc1']
          }),
          isNull);
      expect(parseGiteaTags({'tags': <dynamic>[]}), isNull);
      expect(parseGiteaTags({'tags': 'bad'}), isNull);
      expect(parseGiteaTags(null), isNull);
      expect(parseGiteaTags('not json'), isNull);
    });

    test('兼容 JSON 字符串', () {
      final release = parseGiteaTags(jsonEncode({
        'tags': ['latest', '1.1.0'],
      }))!;
      expect(release.version, '1.1.0');
    });
  });

  group('服务端提示去重', () {
    test('同一客户端/服务端组合只提示一次', () {
      expect(
        shouldPromptServerVersion(
          clientVersion: '1.1.0+7',
          serverVersion: '1.1.0',
          latestVersion: '1.2.0',
          promptedClient: '',
          promptedServer: '',
        ),
        isTrue,
        reason: '有更新，首次提示',
      );
      expect(
        shouldPromptServerVersion(
          clientVersion: '1.1.0+7',
          serverVersion: '1.1.0',
          latestVersion: '1.2.0',
          promptedClient: '1.1.0+7',
          promptedServer: '1.1.0',
        ),
        isFalse,
        reason: '同一组合已提示',
      );
      expect(
        shouldPromptServerVersion(
          clientVersion: '1.2.0+8',
          serverVersion: '1.1.0',
          latestVersion: '1.2.0',
          promptedClient: '1.1.0+7',
          promptedServer: '1.1.0',
        ),
        isTrue,
        reason: '客户端更新后重置',
      );
      expect(
        shouldPromptServerVersion(
          clientVersion: '1.1.0+7',
          serverVersion: '1.2.0',
          latestVersion: '1.2.0',
          promptedClient: '1.1.0+7',
          promptedServer: '1.1.0',
        ),
        isTrue,
        reason: '服务端更新后重置',
      );
    });

    test('无更新且版本一致 / dev / 未知不提示', () {
      expect(
        shouldPromptServerVersion(
          clientVersion: '1.1.0+7',
          serverVersion: '1.1.0',
          latestVersion: '1.1.0',
          promptedClient: '',
          promptedServer: '',
        ),
        isFalse,
      );
      expect(
        shouldPromptServerVersion(
          clientVersion: '1.1.0+7',
          serverVersion: 'dev',
          latestVersion: '1.2.0',
          promptedClient: '',
          promptedServer: '',
        ),
        isFalse,
      );
      expect(
        shouldPromptServerVersion(
          clientVersion: '未知',
          serverVersion: '1.1.0',
          latestVersion: '1.2.0',
          promptedClient: '',
          promptedServer: '',
        ),
        isFalse,
      );
    });
  });

  group('ServerUpdateService', () {
    test('URL 映射', () {
      expect(
        ServerUpdateService.tagsUrl(ServerImageSource.gitea),
        'https://gitea.shamiko.site/v2/shamiko/selfmusic-backend/tags/list',
      );
      expect(
        ServerUpdateService.tagsUrl(ServerImageSource.dockerHub),
        'https://hub.docker.com/v2/repositories/leeshamiko/selfmusic-backend/tags',
      );
      expect(
        ServerUpdateService.packageUrl(ServerImageSource.gitea),
        'https://gitea.shamiko.site/shamiko/-/packages',
      );
      expect(
        ServerUpdateService.packageUrl(ServerImageSource.dockerHub),
        'https://hub.docker.com/r/leeshamiko/selfmusic-backend/tags',
      );
    });

    test('Docker Hub 跟随 next 分页并选出最高版本', () async {
      final adapter = _TagsAdapter([
        {
          'count': 3,
          'next':
              'https://hub.docker.com/v2/repositories/leeshamiko/selfmusic-backend/tags?page=2&page_size=100',
          'results': [
            _tag('latest', 'sha256:same', '2026-11-24T00:00:00Z'),
            _tag('1.0.0', 'sha256:old', '2026-10-18T00:00:00Z'),
          ],
        },
        {
          'count': 3,
          'next': null,
          'results': [
            _tag('1.1.0', 'sha256:same', '2026-11-24T00:00:00Z'),
          ],
        },
      ]);
      final dio = Dio()..httpClientAdapter = adapter;
      final service = ServerUpdateService(dio: dio);

      final release = await service.fetchLatest(ServerImageSource.dockerHub);
      expect(release!.version, '1.1.0');
      expect(release.latestAligned, isTrue);
      expect(adapter.requests, hasLength(2));
      expect(adapter.requests.first.queryParameters['page_size'], '100');
    });

    test('Gitea 走 tags/list 并选出最高版本', () async {
      final adapter = _TagsAdapter([
        {
          'name': 'shamiko/selfmusic-backend',
          'tags': ['latest', '1.0.0', '1.1.0'],
        },
      ]);
      final dio = Dio()..httpClientAdapter = adapter;
      final service = ServerUpdateService(dio: dio);

      final release = await service.fetchLatest(ServerImageSource.gitea);
      expect(release!.version, '1.1.0');
      expect(release.source, ServerImageSource.gitea);
      expect(release.latestAligned, isNull);
      expect(adapter.requests, hasLength(1));
      expect(
        adapter.requests.single.path,
        '/v2/shamiko/selfmusic-backend/tags/list',
      );
    });

    test('Gitea 401 走匿名 token 后重试', () async {
      final adapter = _GiteaAuthAdapter();
      final dio = Dio()..httpClientAdapter = adapter;
      final service = ServerUpdateService(dio: dio);

      final release = await service.fetchLatest(ServerImageSource.gitea);
      expect(release!.version, '1.1.0');
      expect(adapter.requests, hasLength(3));
      expect(
        adapter.requests[0].uri.path,
        '/v2/shamiko/selfmusic-backend/tags/list',
      );
      expect(adapter.requests[1].uri.path, '/v2/token');
      expect(
        adapter.requests[1].queryParameters['service'],
        'container_registry',
      );
      expect(adapter.requests[1].queryParameters['scope'], '*');
      expect(adapter.requests[2].headers['Authorization'], 'Bearer tok');
    });

    test('Gitea 跟随 Link 分页', () async {
      final adapter = _GiteaPagesAdapter([
        {
          'tags': ['1.0.0'],
          'link':
              '</v2/shamiko/selfmusic-backend/tags/list?last=1.0.0>; rel="next"',
        },
        {
          'tags': ['1.1.0', 'latest'],
        },
      ]);
      final dio = Dio()..httpClientAdapter = adapter;
      final service = ServerUpdateService(dio: dio);

      final release = await service.fetchLatest(ServerImageSource.gitea);
      expect(release!.version, '1.1.0');
      expect(adapter.requests, hasLength(2));
      expect(adapter.requests[1].uri.queryParameters['last'], '1.0.0');
    });

    test('Gitea 失败不回退 Docker Hub', () async {
      final adapter = _TagsAdapter([401]);
      final dio = Dio()..httpClientAdapter = adapter;
      final service = ServerUpdateService(dio: dio);

      await expectLater(
        service.fetchLatest(ServerImageSource.gitea),
        throwsA(isA<DioException>()),
      );
      expect(adapter.requests, hasLength(1));
      expect(
        adapter.requests.single.path,
        '/v2/shamiko/selfmusic-backend/tags/list',
      );
    });

    test('404 返回 null，429 抛专用异常', () async {
      final notFound = ServerUpdateService(
        dio: Dio()..httpClientAdapter = _TagsAdapter([404]),
      );
      expect(await notFound.fetchLatest(ServerImageSource.dockerHub), isNull);

      final limited = ServerUpdateService(
        dio: Dio()..httpClientAdapter = _TagsAdapter([429]),
      );
      await expectLater(
        limited.fetchLatest(ServerImageSource.dockerHub),
        throwsA(isA<ServerUpdateRateLimitedException>()),
      );
    });
  });
}

class _GiteaAuthAdapter implements HttpClientAdapter {
  final List<RequestOptions> requests = [];

  static ResponseBody _json(Object body) => ResponseBody.fromString(
        jsonEncode(body),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    final path = options.uri.path;
    if (path == '/v2/token') {
      return _json({'token': 'tok'});
    }
    if (path == '/v2/shamiko/selfmusic-backend/tags/list') {
      if (options.headers['Authorization'] == null) {
        return ResponseBody.fromString(
          '{"errors":[{"code":"UNAUTHORIZED"}]}',
          401,
          headers: {
            'www-authenticate': [
              'Bearer realm="https://gitea.shamiko.site/v2/token",'
                  'service="container_registry",scope="*"',
            ],
            Headers.contentTypeHeader: [Headers.jsonContentType],
          },
        );
      }
      return _json({
        'name': 'shamiko/selfmusic-backend',
        'tags': ['1.0.0', '1.1.0', 'latest'],
      });
    }
    return ResponseBody.fromString('', 404);
  }

  @override
  void close({bool force = false}) {}
}

class _GiteaPagesAdapter implements HttpClientAdapter {
  _GiteaPagesAdapter(this.pages);

  final List<Map<String, Object?>> pages;
  final List<RequestOptions> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    if (pages.isEmpty) {
      return ResponseBody.fromString('', 404);
    }
    final page = pages.removeAt(0);
    final link = page['link'] as String?;
    return ResponseBody.fromString(
      jsonEncode({'tags': page['tags']}),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
        if (link != null) 'link': [link],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _TagsAdapter implements HttpClientAdapter {
  _TagsAdapter(this.responses);

  final List<Object> responses;
  final List<Uri> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options.uri);
    if (responses.isEmpty) {
      return ResponseBody.fromString('', 500);
    }
    final next = responses.removeAt(0);
    if (next is int) {
      return ResponseBody.fromString('', next);
    }
    return ResponseBody.fromString(
      jsonEncode(next),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
