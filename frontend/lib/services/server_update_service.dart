import 'dart:convert';

import 'package:dio/dio.dart';

import '../data/local/app_settings.dart' show ServerImageSource;
import 'update_service.dart' show compareVersions, isNewerVersion;
import 'traffic_stats.dart';

/// 镜像仓库请求受限（429）。
class ServerUpdateRateLimitedException implements Exception {
  const ServerUpdateRateLimitedException(this.registry);

  final String registry;

  @override
  String toString() => '$registry 请求受限';
}

/// 服务端镜像版本信息。
class ServerImageRelease {
  const ServerImageRelease({
    required this.version,
    required this.source,
    this.releasedAt,
    this.digest = '',
    this.latestVersion = '',
    this.latestAligned,
  });

  /// 最高稳定版 tag（已去掉 `v` 前缀），如 `1.1.0`。
  final String version;

  /// 版本来源/镜像仓库。
  final ServerImageSource source;

  /// 该 tag 的更新时间（UTC；Gitea tags/list 不提供，为 null）。
  final DateTime? releasedAt;

  /// 该 tag 的镜像 digest（Gitea tags/list 不提供，为空）。
  final String digest;

  /// `latest` tag 当前指向的稳定版本；无法判断时为空串。
  final String latestVersion;

  /// `latest` 与最高稳定版是否同 digest；`null` 表示该源不提供 digest 信息。
  final bool? latestAligned;

  String get imageRepo => source.imageRepo;
  String get imageWithVersion => '$imageRepo:$version';
  String get imageWithLatest => '$imageRepo:latest';
}

final RegExp _stableTag = RegExp(r'^v?\d+\.\d+\.\d+$');

Map? _asMap(Object? data) {
  if (data is Map) return data;
  if (data is String && data.trim().isNotEmpty) {
    try {
      final decoded = jsonDecode(data);
      if (decoded is Map) return decoded;
    } catch (_) {
      return null;
    }
  }
  return null;
}

String _normalizeTag(String tag) {
  var s = tag.trim();
  if (s.startsWith('v') || s.startsWith('V')) s = s.substring(1);
  return s;
}

DateTime? _parseDate(Object? value) {
  final s = value?.toString().trim() ?? '';
  if (s.isEmpty) return null;
  return DateTime.tryParse(s);
}

String? _versionForDigest(List results, String? digest) {
  if (digest == null || digest.isEmpty) return null;
  String? best;
  for (final raw in results) {
    if (raw is! Map) continue;
    final name = (raw['name'] as Object?)?.toString().trim() ?? '';
    if (!_stableTag.hasMatch(name)) continue;
    if ((raw['digest'] as Object?)?.toString() != digest) continue;
    final version = _normalizeTag(name);
    if (best == null || compareVersions(version, best) > 0) best = version;
  }
  return best;
}

/// 解析 Docker Hub tags API 响应，返回最高稳定版与 `latest` 对齐状态。
ServerImageRelease? parseDockerHubTags(
  Object? data, {
  ServerImageSource source = ServerImageSource.dockerHub,
}) {
  final map = _asMap(data);
  if (map == null) return null;
  final results = map['results'];
  if (results is! List) return null;

  String? bestVersion;
  DateTime? bestUpdated;
  String bestDigest = '';
  String? latestDigest;

  for (final raw in results) {
    if (raw is! Map) continue;
    final name = (raw['name'] as Object?)?.toString().trim() ?? '';
    if (name.isEmpty) continue;
    final digest = (raw['digest'] as Object?)?.toString() ?? '';
    if (_normalizeTag(name) == 'latest') {
      latestDigest = digest;
      continue;
    }
    if (!_stableTag.hasMatch(name)) continue;
    final version = _normalizeTag(name);
    if (bestVersion == null || compareVersions(version, bestVersion) > 0) {
      bestVersion = version;
      bestDigest = digest;
      bestUpdated = _parseDate(raw['last_updated'] ?? raw['tag_last_pushed']);
    }
  }

  if (bestVersion == null) return null;
  final latestVersion = _versionForDigest(results, latestDigest) ?? '';
  return ServerImageRelease(
    version: bestVersion,
    source: source,
    releasedAt: bestUpdated,
    digest: bestDigest,
    latestVersion: latestVersion,
    latestAligned: latestDigest != null &&
        latestDigest.isNotEmpty &&
        latestDigest == bestDigest,
  );
}

/// 解析 Gitea / OCI Registry `tags/list` 响应。
///
/// 只含 tag 名称，没有更新时间与 digest；`latest` 对齐状态未知。
ServerImageRelease? parseGiteaTags(Object? data) {
  final map = _asMap(data);
  if (map == null) return null;
  final tags = map['tags'];
  if (tags is! List) return null;

  String? best;
  for (final raw in tags) {
    final name = raw?.toString().trim() ?? '';
    if (name.isEmpty) continue;
    if (!_stableTag.hasMatch(name)) continue;
    final version = _normalizeTag(name);
    if (best == null || compareVersions(version, best) > 0) best = version;
  }
  if (best == null) return null;
  return ServerImageRelease(
    version: best,
    source: ServerImageSource.gitea,
  );
}

/// 服务端更新 / 版本不一致是否需要提示。
///
/// 同一（客户端版本, 服务端版本）组合只提示一次；任一版本变化后
/// 组合不同，允许再次提示。[latestVersion] 为空时只判断版本不一致。
bool shouldPromptServerVersion({
  required String clientVersion,
  required String serverVersion,
  required String? latestVersion,
  required String promptedClient,
  required String promptedServer,
}) {
  if (clientVersion.isEmpty || clientVersion == '未知') return false;
  if (serverVersion.isEmpty || serverVersion == 'dev') return false;
  if (promptedClient == clientVersion && promptedServer == serverVersion) {
    return false;
  }
  final mismatch = compareVersions(clientVersion, serverVersion) != 0;
  final hasUpdate = latestVersion != null &&
      latestVersion.isNotEmpty &&
      isNewerVersion(latestVersion, serverVersion);
  return mismatch || hasUpdate;
}

/// 检查服务端镜像最新版本。
///
/// 只查调用方指定的镜像源，**不做跨源回退**；版本 tag 是唯一事实源。
class ServerUpdateService {
  ServerUpdateService({Dio? dio})
      : _dio = dio ??
            (Dio(BaseOptions(
              connectTimeout: const Duration(seconds: 10),
              receiveTimeout: const Duration(seconds: 15),
            ))
              ..interceptors
                  .add(TrafficDioInterceptor(
                      scene: TrafficScene.serverImageCheck,
                      sourceKey: 'online')));

  static const String _userAgent = 'SelfMusic (self-hosted music player)';

  static const String giteaTagsUrl =
      'https://gitea.shamiko.site/v2/shamiko/selfmusic-backend/tags/list';
  static const String dockerHubTagsUrl =
      'https://hub.docker.com/v2/repositories/leeshamiko/selfmusic-backend/tags';
  static const String giteaPackageUrl =
      'https://gitea.shamiko.site/shamiko/-/packages';
  static const String dockerHubPackageUrl =
      'https://hub.docker.com/r/leeshamiko/selfmusic-backend/tags';

  static final ServerUpdateService instance = ServerUpdateService();

  final Dio _dio;

  static String tagsUrl(ServerImageSource source) => switch (source) {
        ServerImageSource.gitea => giteaTagsUrl,
        ServerImageSource.dockerHub => dockerHubTagsUrl,
      };

  static String packageUrl(ServerImageSource source) => switch (source) {
        ServerImageSource.gitea => giteaPackageUrl,
        ServerImageSource.dockerHub => dockerHubPackageUrl,
      };

  /// 拉取所选源的最高稳定版；仓库不存在 / 无稳定版 tag 返回 null。
  ///
  /// 429 抛 [ServerUpdateRateLimitedException]，其他网络错误原样上抛；
  /// 不会自动尝试另一个镜像源。
  Future<ServerImageRelease?> fetchLatest(ServerImageSource source) {
    return switch (source) {
      ServerImageSource.gitea => _fetchGitea(),
      ServerImageSource.dockerHub => _fetchDockerHub(),
    };
  }

  Future<ServerImageRelease?> _fetchGitea() async {
    try {
      return await _fetchGiteaPages();
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null;
      if (e.response?.statusCode == 429) {
        throw const ServerUpdateRateLimitedException('Gitea');
      }
      if (e.response?.statusCode != 401) rethrow;

      // Gitea / OCI registry 对匿名 `/v2/...` 也先返回 401 挑战；
      // 公开包可凭挑战里的 realm 拿匿名 token，再带 Bearer 重试。
      final challenge = e.response?.headers.value('www-authenticate') ?? '';
      String? token;
      try {
        token = await _giteaAnonymousToken(challenge);
      } catch (_) {
        token = null;
      }
      if (token == null) rethrow;

      try {
        return await _fetchGiteaPages(token: token);
      } on DioException catch (e2) {
        if (e2.response?.statusCode == 404) return null;
        if (e2.response?.statusCode == 429) {
          throw const ServerUpdateRateLimitedException('Gitea');
        }
        rethrow;
      }
    }
  }

  Future<ServerImageRelease?> _fetchGiteaPages({String? token}) async {
    final tags = <String>[];
    String? next = giteaTagsUrl;
    for (var page = 0; page < 5 && next != null; page++) {
      final resp = await _dio.get<dynamic>(
        next,
        options: Options(headers: {
          'User-Agent': _userAgent,
          'Accept': 'application/json',
          if (token != null) 'Authorization': 'Bearer $token',
        }),
      );
      final map = _asMap(resp.data);
      final pageTags = map?['tags'];
      if (pageTags is List) {
        for (final raw in pageTags) {
          final name = raw?.toString().trim() ?? '';
          if (name.isNotEmpty) tags.add(name);
        }
      }
      next = _nextLink(resp.headers.value('link'));
    }
    if (tags.isEmpty) return null;
    return parseGiteaTags({'tags': tags});
  }

  Future<String?> _giteaAnonymousToken(String challenge) async {
    final realm = _challengeParam(challenge, 'realm');
    if (realm == null || realm.isEmpty) return null;
    final service = _challengeParam(challenge, 'service');
    final scope = _challengeParam(challenge, 'scope');
    final resp = await _dio.get<dynamic>(
      realm,
      queryParameters: {
        if (service != null && service.isNotEmpty) 'service': service,
        if (scope != null && scope.isNotEmpty) 'scope': scope,
      },
      options: Options(headers: {
        'User-Agent': _userAgent,
        'Accept': 'application/json',
      }),
    );
    final map = _asMap(resp.data);
    final token = (map?['token'] ?? map?['access_token'])?.toString().trim();
    return token == null || token.isEmpty ? null : token;
  }

  static String? _challengeParam(String header, String key) {
    final match = RegExp('$key="([^"]*)"').firstMatch(header);
    return match?.group(1);
  }

  static String? _nextLink(String? header) {
    if (header == null || header.isEmpty) return null;
    final match = RegExp(r'<([^>]+)>\s*;\s*rel="?next"?').firstMatch(header);
    if (match == null) return null;
    final raw = match.group(1)!;
    if (raw.startsWith('http://') || raw.startsWith('https://')) return raw;
    return Uri.parse(giteaTagsUrl).resolve(raw).toString();
  }

  Future<ServerImageRelease?> _fetchDockerHub() async {
    final results = <dynamic>[];
    String? next;
    try {
      for (var page = 0; page < 5; page++) {
        final resp = await _dio.get<dynamic>(
          next ?? dockerHubTagsUrl,
          queryParameters: next == null
              ? const {'page_size': 100, 'ordering': 'last_updated'}
              : null,
          options: Options(headers: {
            'User-Agent': _userAgent,
            'Accept': 'application/json',
          }),
        );
        final map = _asMap(resp.data);
        if (map == null) break;
        final pageResults = map['results'];
        if (pageResults is List) results.addAll(pageResults);
        final nextUrl = map['next'];
        next = nextUrl is String && nextUrl.isNotEmpty ? nextUrl : null;
        if (next == null) break;
      }
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null;
      if (e.response?.statusCode == 429) {
        throw const ServerUpdateRateLimitedException('Docker Hub');
      }
      rethrow;
    }
    if (results.isEmpty) return null;
    return parseDockerHubTags({'results': results});
  }
}
