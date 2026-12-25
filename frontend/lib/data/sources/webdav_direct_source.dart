import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:xml/xml.dart';

import '../../models/song.dart';
import '../../utils/media_kinds.dart';
import '../../utils/song_key.dart';
import '../../utils/url_display.dart';
import 'cache_stream.dart';
import '../../services/origin_envelope.dart';
import '../../services/traffic_stats.dart';
import 'music_source.dart';
import 'scan_commit.dart';
import 'scan_worker.dart';
import 'source_write_guard.dart';
import 'webdav_url.dart';
import '../local/local_index.dart';
import '../local/audio_metadata.dart';

/// WebDAV 直连源完整实现（阶段 3）。
///
/// - 扫描：Isolate 内递归 PROPFIND + Range 读头部 + 纯 Dart 解析元数据，
///   [runScan] 驱动（可汇报进度 / 可取消），产出 [_WebdavWalkOut] 列表，
///   主 isolate 批量落库到 [LocalIndex]。
/// - 增量：比对 `(size, mtime, etag)` 指纹，未变化直接跳过读头（零音频下载）。
/// - 快速：只建索引——只用 PROPFIND 的 ref/size/mtime/etag 落库，不读音频内容，
///   元数据与封面全部留空，交给播放时补读与后台补读；
///   时长/封面等留待播放时懒补全。
/// - 播放：dart:io HTTP Range GET，支持 seek/断点；或直接交给原生播放器。
class WebdavDirectSource extends MusicSource {
  @override
  final String name;
  final String baseUrl;
  final String username;
  final String password;
  final LocalIndex index;

  /// 源凭据 v2 信封（null=测试/直连构建，始终 v1）。
  final OriginEnvelope? envelope;

  /// 信任自签名证书（settings.md §3.3 服务端）：扫描/播放/缓存的 dart:io 请求
  /// 跳过证书校验；播放器层（ExoPlayer/mpv 原生起流）不受此开关影响。
  final bool allowSelfSigned;

  /// 播放链路偏好（新增/编辑源弹窗可配，持久化在源配置 `route` 键）。
  @override
  final SourceRoute route;

  /// 备用源实例为 true：忽略主源扫描期持久化的 [Song.sourceUrl]，始终按
  /// 本备用源 base+ref 重建（否则会误用主源 URL 做探针/复制/服务端备份）。
  final bool ignoreSongSourceUrl;

  WebdavDirectSource({
    required this.name,
    required this.baseUrl,
    this.username = '',
    this.password = '',
    required this.index,
    this.envelope,
    this.allowSelfSigned = false,
    this.route = SourceRoute.direct,
    this.ignoreSongSourceUrl = false,
  }) : _base = webdavNormalizeBase(baseUrl);

  final String _base;

  /// 测试连接：对根目录发 Depth: 0 的 PROPFIND，验证地址可达、鉴权通过且
  /// 目标目录存在。不读写本地索引；客户端配置与扫描/播放一致（含自签证书开关）。
  static Future<void> testConnection({
    required String baseUrl,
    String username = '',
    String password = '',
    bool allowSelfSigned = false,
  }) async {
    final base = webdavNormalizeBase(baseUrl);
    // 目录请求补尾斜杠，避免部分服务器 301 后把重定向当失败。
    final url = base.endsWith('/') ? base : '$base/';
    final client = _newClient(allowSelfSigned);
    try {
      final req = await client.openUrl('PROPFIND', Uri.parse(url));
      req.headers.set('Depth', '0');
      _auth(req, username, password);
      final resp = await req.close().timeout(_kRequestDeadline);
      await resp.drain<void>().timeout(_kRequestDeadline);
      if (resp.statusCode != 207 &&
          resp.statusCode != 200 &&
          resp.statusCode != 204) {
        throw WebdavStatusException(resp.statusCode, url);
      }
    } finally {
      client.close(force: true);
    }
  }

  @override
  String get key => 'webdav:$name';

  @override
  SourceKind get kind => SourceKind.webdav;

  @override
  bool get supportsDirect => true;

  @override
  Future<List<Song>> search(
          {String? query, int page = 1, int size = 100}) async =>
      index.searchSongs(sourceKey: key, query: query, page: page, size: size);

  // ---------- 直连扫描 ----------

  @override
  Future<ScanSummary> scan(
      {ScanOptions options = const ScanOptions(),
      ScanToken? token,
      void Function(ScanProgress)? onProgress}) async {
    // 只传可跨 isolate 发送的原始值（不含 this）。
    debugPrint('[webdav:scan] key=$key '
        '${webdavCredFingerprint(username, password)} base=$_base');
    await _logDnsResolution(_base);
    final known = index.scanFingerprint(key);
    final out = await runScan<List<ScannedSong>>(
      entry: _webdavWalkEntry,
      params: <String, Object?>{
        'key': key,
        'baseUrl': _base,
        'username': username,
        'password': password,
        'allowSelfSigned': allowSelfSigned,
        'minSizeBytes': options.minSizeBytes,
        'known': known,
      },
      token: token,
      onProgress: onProgress,
    );

    // 数据安全闸：扫描正常完成但结果为空、而本地库该源已有曲目时，大概率是
    // 指到了空目录/配错路径——中止并报错，绝不静默清库。取消的半途扫描不在此列。
    return commitScan(index,
        sourceKey: key,
        items: out,
        known: known,
        cancelled: token?.cancelled ?? false);
  }

  // ---------- 直连播放 ----------

  /// 播放/缓存用完整 URL：优先扫描期持久化的 [Song.sourceUrl]，历史行回落到
  /// base+ref（先解码一层防双重编码），最后统一做「单层编码」规范化。
  /// 备用源实例忽略主源持久化 URL，按本源 base+ref 重建。
  String? _playUrl(Song song) {
    final raw = (!ignoreSongSourceUrl && song.sourceUrl != null)
        ? song.sourceUrl!
        : webdavResolveRefForPlay(song.sourceRef, _base);
    return webdavCanonicalUrl(raw);
  }

  @override
  String displayPath(Song song) =>
      decodeUrlForDisplay(_playUrl(song) ?? song.sourceRef);

  /// 预热：1 字节 Range 请求——够走完 DNS/TCP/TLS/鉴权与路由，又不下载音频。
  ///
  /// 用 GET+Range 而不是 HEAD：部分 WebDAV 服务对 HEAD 返回 405，却正常支持
  /// Range（与 [open] 的取流路径完全一致，避免预热与实际装载口径不同）。
  @override
  Future<void> probe(Song song) async {
    final url = _playUrl(song);
    if (url == null) throw StateError('WebDAV 缺少播放地址，无法预热');
    debugPrint('[webdav:probe] key=$key ${webdavCredFingerprint(username, password)} url=$url');
    await _logDnsResolution(url);
    final client = _newClient(allowSelfSigned);
    try {
      final req = await client.getUrl(Uri.parse(url));
      _auth(req, username, password);
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
      final resp = await req.close();
      if (resp.statusCode != 200 && resp.statusCode != 206) {
        if (resp.statusCode == 401 || resp.statusCode == 403) {
          debugPrint('[webdav:401] probe ${webdavAuthDiag(resp, url)} '
              '${webdavCredFingerprint(username, password)}');
          throw SourceAuthException(WebdavStatusException(resp.statusCode, url).toString());
        }
        throw WebdavStatusException(resp.statusCode, url);
      }
      // 只取到第一块数据就收手：Range 被忽略时这里是 200 + 整首，drain 会把整首
      // 读下来（预热反而成了隐藏的整曲下载）。读完即取消订阅，最后强制关 client。
      try {
        final first = await resp.first;
        TrafficStats.instance.add(TrafficScene.probe, first.length,
            sourceKey: key, songKey: song.uid);
      } on StateError {
        // 空响应体：状态码已确认可达，不算失败。
      }
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<OpenedStream> open(Song song,
      {IntRange? range,
      TrafficScene scene = TrafficScene.metaRead,
      String? songKey}) async {
    final url = _playUrl(song)!;
    debugPrint('[webdav:open] key=$key ${webdavCredFingerprint(username, password)} url=$url');
    await _logDnsResolution(url);
    final client = _newClient(allowSelfSigned);
    final req = await client.getUrl(Uri.parse(url));
    _auth(req, username, password);
    if (range != null) {
      req.headers.set(HttpHeaders.rangeHeader,
          'bytes=${range.start}-${range.end ?? ''}');
    }
    final resp = await req.close();
    if (resp.statusCode != 200 && resp.statusCode != 206) {
      if (resp.statusCode == 401 || resp.statusCode == 403) {
        debugPrint('[webdav:401] open ${webdavAuthDiag(resp, url)} '
            '${webdavCredFingerprint(username, password)}');
      }
      try {
        await countTrafficStream(resp, scene, sourceKey: key,
            songKey: songKey ?? song.uid, completed: TrafficStatus.failed).drain<void>();
      } finally {
        client.close(force: true);
      }
      if (resp.statusCode == 401 || resp.statusCode == 403) {
        throw SourceAuthException(WebdavStatusException(resp.statusCode, url).toString());
      }
      throw WebdavStatusException(resp.statusCode, url);
    }
    final contentType =
        resp.headers.contentType?.mimeType ?? 'application/octet-stream';
    int contentLength;
    if (range == null) {
      contentLength = resp.contentLength;
    } else {
      contentLength = (range.length ??
          (resp.contentLength > 0 ? resp.contentLength : 0));
    }
    // 范围读取时 contentLength 只是「这次拿到多少」，资源真实大小在
    // Content-Range 尾部（`bytes 0-8388607/20971520`）。调用方（如同目录图片
    // 探测）要靠它判断读到的字节是不是被截断的片段。
    int? totalLength;
    if (range == null) {
      if (resp.contentLength > 0) totalLength = resp.contentLength;
    } else {
      final cr = resp.headers.value(HttpHeaders.contentRangeHeader);
      if (cr != null) {
        final slash = cr.lastIndexOf('/');
        if (slash >= 0 && slash + 1 < cr.length) {
          final t = int.tryParse(cr.substring(slash + 1).trim());
          if (t != null && t > 0) totalLength = t;
        }
      }
      // 服务端忽略 Range 直接返回 200 全量时，contentLength 就是资源大小。
      if (totalLength == null &&
          resp.statusCode == 200 &&
          resp.contentLength > 0 &&
          resp.contentLength > contentLength) {
        totalLength = resp.contentLength;
      }
    }
    // 唯一的响应订阅归消费方，提前取消 Range 时同步关连接，避免后台继续下载。
    return OpenedStream(
      contentLength: contentLength,
      contentType: contentType,
      stream: countTrafficStream(resp, scene,
          sourceKey: key,
          onClosed: () => client.close(force: true),
          songKey: songKey ?? song.uid),
      totalLength: totalLength,
    );
  }

  @override
  Future<void> close() async {}

  /// 直接把 WebDAV URL 交给 just_audio 原生播放（ExoPlayer Range/seek 更可靠）。
  @override
  DirectStream? directStream(Song song) {
    final headers = _basicAuthHeaders();
    // 关键对照点：401 若出自探针而这里指纹一致，说明凭据本身没问题，
    // 差别只在“谁发请求”（dart:io vs 原生播放器）。
    debugPrint('[webdav:directStream] key=$key '
        '${webdavCredFingerprint(username, password)} '
        'headers=${headers == null ? '无(none)' : headers.keys.join(",")} '
        'url=${_playUrl(song)}');
    return DirectStream(_playUrl(song)!, headers: headers);
  }

  Map<String, String>? _basicAuthHeaders() => username.isEmpty
      ? null
      : {
          'Authorization':
              'Basic ${base64Encode(utf8.encode('$username:$password'))}',
        };

  /// 代理 origin 即播放 URL（单层编码，见 [_playUrl]）。
  @override
  String? proxyOrigin(Song song) => _playUrl(song);

  /// 代理鉴权头（`X-Origin-Auth: Basic …`，无用户时空）。
  @override
  Future<Map<String, String>> proxyAuthHeaders(Song song,
      {String method = 'GET'}) async {
    final basic = _basicAuthHeaders()?['Authorization'];
    if (basic == null || basic.isEmpty) return const {};
    final origin = proxyOrigin(song);
    if (origin == null) return const {};
    final value = envelope == null
        ? basic
        : await envelope!.wrap(value: basic, method: method, origin: origin);
    return {'X-Origin-Auth': value};
  }

  // ---------- 离线缓存（DEVELOPER.md「客户端同步与缓存批处理」） ----------

  @override
  Future<String?> cachedFilePath(Song song) async =>
      index.cachedPath(cacheKeyForSong(song));

  @override
  Future<String?> userCachedFilePath(Song song) async => index.cachedPath(
      cacheKeyForSong(song),
      kind: CacheEntryKind.user);

  @override
  Future<void> cacheSong(Song song,
      {bool Function()? shouldAbort,
      CacheEntryKind kind = CacheEntryKind.user}) async {
    final cacheKey = cacheKeyForSong(song);
    if (index.isCached(cacheKey)) return;
    final client = _newClient(allowSelfSigned);
    try {
      final req = await client.getUrl(Uri.parse(_playUrl(song)!));
      _auth(req, username, password);
      final resp = await _withDeadline(
          req.close(), _kRequestDeadline, 'WebDAV 缓存取流（${_playUrl(song)}）');
      if (resp.statusCode != 200 && resp.statusCode != 206) {
        await countTrafficStream(resp, kind == CacheEntryKind.preloadOrigin
            ? TrafficScene.preload : TrafficScene.cache,
            sourceKey: key, songKey: song.uid, completed: TrafficStatus.failed).drain<void>();
        if (resp.statusCode == 401 || resp.statusCode == 403) {
          throw SourceAuthException(
              WebdavStatusException(resp.statusCode, _playUrl(song)!).toString());
        }
        throw WebdavStatusException(resp.statusCode, _playUrl(song)!);
      }
      // 整曲下载带总时限：后台预热遇到半死不活的连接不能无限期占着槽位。
      await _withDeadline(
        cacheStreamToFile(
          index,
          cacheKey: cacheKey,
          sourceKey: key,
          songRef: song.sourceRef,
          stream: countTrafficStream(
              resp,
              kind == CacheEntryKind.preloadOrigin
                  ? TrafficScene.preload
                  : TrafficScene.cache,
              sourceKey: key,
              songKey: song.uid),
          kind: kind,
          shouldAbort: shouldAbort,
        ),
        _kCacheDownloadDeadline,
        'WebDAV 缓存整曲下载',
      );
    } finally {
      client.close(force: true);
    }
  }

  // ---------- 直写管理（阶段6，WebDAV 直写） ----------

  @override
  bool get supportsWrite => true;

  String _writeUrl(String parentRef, String leaf) {
    // parentRef 为 '' 即源根；filename 不得含 `/` 与 `..`。
    guardWriteParent(parentRef);
    guardWriteName(leaf);
    String decodedParent;
    try {
      decodedParent = Uri.decodeComponent(parentRef);
    } catch (_) {
      decodedParent = parentRef;
    }
    // ref 是服务器绝对路径（含 base 前缀），写口按 base+parent 拼接：
    // 先剥一层 base 前缀，否则写到翻倍路径（.../dav/dav/...）。
    final relative = webdavRelativeParent(decodedParent, _base);
    final segs = <String>[
      ...relative.split('/').where((s) => s.isNotEmpty),
      leaf,
    ];
    final enc = '/${segs.map(Uri.encodeComponent).join('/')}';
    final base = _base.endsWith('/') ? _base.substring(0, _base.length - 1) : _base;
    return '$base$enc';
  }

  @override
  Future<void> uploadFile(String parentRef, String filename,
      Stream<List<int>> bytes, int length) async {
    if (!isAudioFileName(filename) && !isSidecarFileName(filename)) {
      throw StateError('仅支持上传音频文件（mp3/flac/m4a/aac/ogg/wav/aif[f][c]）与歌词/封面 sidecar（.lrc/.jpg/.png/.webp）');
    }
    await _put(_writeUrl(parentRef, filename), bytes, length);
  }

  /// 原子替换：先 PUT 临时名，再 MOVE 覆盖；服务器不支持时回落直接 PUT。
  @override
  Future<void> replaceFile(String parentRef, String filename,
      Stream<List<int>> Function() bytes, int length) async {
    final target = _writeUrl(parentRef, filename);
    final temp = _writeUrl(parentRef,
        '.selfmusic-embed-${DateTime.now().microsecondsSinceEpoch}.tmp');
    try {
      await _put(temp, bytes(), length);
    } catch (_) {
      await _put(target, bytes(), length);
      return;
    }
    final client = _newClient(allowSelfSigned);
    try {
      final req = await client.openUrl('MOVE', Uri.parse(temp));
      _auth(req, username, password);
      req.headers.set('Destination', target);
      req.headers.set('Overwrite', 'T');
      final resp = await req.close().timeout(_kRequestDeadline);
      await resp.drain<void>();
      if (resp.statusCode == 200 || resp.statusCode == 201 ||
          resp.statusCode == 204 || resp.statusCode == 207) {
        return;
      }
    } catch (_) {
      // 回落直接覆盖。
    } finally {
      client.close(force: true);
    }
    await _deleteQuietly(temp);
    await _put(target, bytes(), length);
  }

  Future<void> _put(String url, Stream<List<int>> bytes, int length) async {
    final client = _newClient(allowSelfSigned);
    try {
      final req = await client.openUrl('PUT', Uri.parse(url));
      _auth(req, username, password);
      req.contentLength = length;
      req.headers.set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
      await req.addStream(bytes);
      final resp = await _withDeadline(
          req.close(), _kCacheDownloadDeadline, 'WebDAV 上传（$url）');
      await resp.drain<void>();
      if (resp.statusCode != 200 && resp.statusCode != 201 && resp.statusCode != 204) {
        if (resp.statusCode == 401) {
          throw SourceAuthException(
              WebdavStatusException(resp.statusCode, url).toString());
        }
        throw WebdavStatusException(resp.statusCode, url, write: true);
      }
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _deleteQuietly(String url) async {
    final client = _newClient(allowSelfSigned);
    try {
      final req = await client.openUrl('DELETE', Uri.parse(url));
      _auth(req, username, password);
      await req.close().timeout(_kRequestDeadline);
    } catch (_) {
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<void> deleteSong(Song song) async {
    final url = _playUrl(song);
    if (url == null) throw StateError('WebDAV 缺少删除地址');
    final client = _newClient(allowSelfSigned);
    try {
      final req = await client.openUrl('DELETE', Uri.parse(url));
      _auth(req, username, password);
      final resp = await _withDeadline(req.close(), _kRequestDeadline, 'WebDAV 删除（$url）');
      await resp.drain<void>();
      if (resp.statusCode != 200 && resp.statusCode != 202 && resp.statusCode != 204) {
        if (resp.statusCode == 401) {
          throw SourceAuthException(WebdavStatusException(resp.statusCode, url).toString());
        }
        throw WebdavStatusException(resp.statusCode, url, write: true);
      }
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<void> deleteSidecar(String parentRef, String filename) async {
    if (!isSidecarFileName(filename)) {
      throw StateError('仅支持删除歌词/封面 sidecar（.lrc/.jpg/.png/.webp）');
    }
    final url = _writeUrl(parentRef, filename);
    final client = _newClient(allowSelfSigned);
    try {
      final req = await client.openUrl('DELETE', Uri.parse(url));
      _auth(req, username, password);
      final resp = await _withDeadline(req.close(), _kRequestDeadline, 'WebDAV 删除 sidecar（$url）');
      await resp.drain<void>();
      // 404=本就没有该文件：嵌入后清理的幂等语义，视为成功。
      if (resp.statusCode == 404) return;
      if (resp.statusCode != 200 && resp.statusCode != 202 && resp.statusCode != 204) {
        if (resp.statusCode == 401) {
          throw SourceAuthException(WebdavStatusException(resp.statusCode, url).toString());
        }
        throw WebdavStatusException(resp.statusCode, url, write: true);
      }
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<void> createFolder(String parentRef, String name) async {
    final url = _writeUrl(parentRef, name);
    final client = _newClient(allowSelfSigned);
    try {
      final req = await client.openUrl('MKCOL', Uri.parse(url));
      _auth(req, username, password);
      final resp = await _withDeadline(req.close(), _kRequestDeadline, 'WebDAV 新建文件夹（$url）');
      await resp.drain<void>();
      // 405/409 常表示已存在：视为成功（幂等），避免重复建目录报错。
      if (resp.statusCode == 405 || resp.statusCode == 409) return;
      if (resp.statusCode != 200 && resp.statusCode != 201) {
        if (resp.statusCode == 401) {
          throw SourceAuthException(WebdavStatusException(resp.statusCode, url).toString());
        }
        throw WebdavStatusException(resp.statusCode, url, write: true);
      }
    } finally {
      client.close(force: true);
    }
  }

  // ---------- config ----------

  Map<String, String> get configJ => {
        'name': name,
        'baseUrl': baseUrl,
        'username': username,
        'password': password,
      };

  String get configJson => jsonEncode(configJ);
}

// ---------- isolate worker（runScan entry） ----------

void _webdavWalkEntry(Map<String, Object?> msg) {
  final progressPort = msg['progress']! as SendPort;
  runScanEntry(msg, (params, progress, isCancelled) => _webdavWalk(
        key: params['key']! as String,
        baseUrl: params['baseUrl']! as String,
        username: params['username']! as String,
        password: params['password']! as String,
        allowSelfSigned: params['allowSelfSigned']! as bool,
        minSizeBytes: params['minSizeBytes']! as int,
        known: (params['known']! as Map<Object?, Object?>)
            .map((k, v) => MapEntry(k as String, v as ScanFingerprint)),
        onProgress: progress,
        isCancelled: isCancelled,
        onScanBytes: (n, status) => progressPort
            .send(ScanTraffic(n, params['key']! as String, status)),
      ));
}

typedef _ScanBytes = void Function(int bytes, TrafficStatus status);

/// 进入 worker isolate：递归 PROPFIND + Range 读头部元数据，返回可落库行与封面字节。
Future<List<ScannedSong>> _webdavWalk({
  required String key,
  required String baseUrl,
  required String username,
  required String password,
  required bool allowSelfSigned,
  required int minSizeBytes,
  required Map<String, ScanFingerprint> known,
  void Function(ScanProgress)? onProgress,
  bool Function()? isCancelled,
  required _ScanBytes onScanBytes,
}) async {
  final client = _newClient(allowSelfSigned);
  final files = <_WebdavEntry>[];
  final out = <ScannedSong>[];
  onProgress?.call(const ScanProgress(listing: true, done: 0, total: 0));
  try {
    await _listRecursive(client, baseUrl, files, username, password,
        isCancelled: isCancelled, onScanBytes: onScanBytes);
    if (isCancelled?.call() ?? false) return out;
    onProgress?.call(ScanProgress(listing: false, done: 0, total: files.length));
    var done = 0;
    for (final f in files) {
      done++;
      if (isCancelled?.call() ?? false) break;
      onProgress?.call(
          ScanProgress(listing: false, done: done, total: files.length));
      // 快速：只建索引。已存在且指纹未变 → 原样回传；否则仅用枚举信息落库，
      // 一个字节的音频内容都不读（PROPFIND 已经给了 ref/size/mtime/etag）。
      final fp = known[f.href];
      final kind = fp == null ? ScanItemKind.added : ScanItemKind.updated;
      // 「忽略音频」大小过滤：枚举已带 size，无需读文件。
      if (minSizeBytes > 0 && f.size > 0 && f.size < minSizeBytes) continue;
      out.add(ScannedSong(
        row: _rowFor(key, f),
        kind: fp != null && fp.same(f.size, f.mtime, f.etag)
            ? ScanItemKind.unchanged
            : kind,
      ));
    }
  } finally {
    client.close(force: true);
  }
  return out;
}

/// 快速：只建索引 —— 全部字段只来自枚举信息与文件名，元数据一律留空
/// （时长/曲目/年份/流派/封面全交给播放时补读与后台补读回填）。
DirectSongRow _rowFor(String key, _WebdavEntry f) {
  return DirectSongRow(
    sourceKey: key,
    ref: f.href,
    url: f.fullUrl,
    title: fallbackTitle(f.href),
    titleFromMeta: false,
    artist: null,
    album: null,
    albumArtist: null,
    trackNo: null,
    year: null,
    genre: null,
    duration: null,
    format: f.ext,
    size: f.size,
    mtime: f.mtime,
    etag: f.etag,
    coverPath: null,
  );
}

// ---------- helpers ----------

class _WebdavEntry {
  final bool isDir;
  final String href;
  final int size;
  final String fullUrl;
  final int mtime;
  final String? etag;
  _WebdavEntry({
    required this.isDir,
    required this.href,
    this.size = 0,
    this.fullUrl = '',
    this.mtime = 0,
    this.etag,
  });

  String get ext => audioExtOf(href);
}

/// WebDAV 非 2xx 响应：携带状态码，供上层按语义分流（子目录 404 竞态容忍）。
/// toString 面向用户（扫描错误 / 播放 toast 直接展示，无 Exception 前缀）。
class WebdavStatusException implements Exception {
  final int status;
  final String url;

  /// 写链路（PUT/DELETE/MKCOL）：401 才是凭据问题，403 表示**鉴权已过但服务器
  /// 拒绝这次写**（只读挂载 / 账号无写权限 / 文件被锁）。两者文案必须分开——
  /// 否则用户改完账密仍 403，却被反复引导去改账密（与 SMB 写链路「无写入权限」
  /// 同口径）。
  final bool write;
  const WebdavStatusException(this.status, this.url, {this.write = false});

  @override
  String toString() {
    switch (status) {
      case 401:
        return 'WebDAV 鉴权失败（HTTP 401）：用户名或密码不正确或已失效，'
            '请在「源管理」编辑该源重新输入（$url）';
      case 403:
        return write
            ? 'WebDAV 拒绝写入（HTTP 403）：账号鉴权已通过，但对目标位置没有写权限'
                '（目录只读 / 账号无写权限 / 文件被锁定），请改用有写权限的账号或目录（$url）'
            : 'WebDAV 拒绝访问（HTTP 403）：该账号可能没有此路径的访问权限（$url）';
      case 404:
        return 'WebDAV 路径不存在（HTTP 404）：请检查源地址与服务器目录（$url）';
      default:
        return 'WebDAV 请求失败（HTTP $status，$url）';
    }
  }
}

/// 套接字空档时限：两段数据之间超过这么久没有收发就判定连接死了。
/// dart:io 默认也是 15s，这里显式写死——它同时是「大文件中途断流」的兜底，
/// 不依赖 SDK 默认值。
const Duration _kIdleTimeout = Duration(seconds: 15);

/// 单次「小请求」总时限（连接 + 响应头 + 传输），覆盖 [_getHead] 这类
/// 取头部/采样字节的调用。[_kIdleTimeout] 只管数据间的空档，管不住「一直慢吞吞
/// 地传」，也管不住那些并不经过字节流的路径，故再补一道总闸。
const Duration _kRequestDeadline = Duration(seconds: 30);

/// 整曲缓存下载的总时限。缓存是后台预热，失败可重来，绝不能无限期占着连接；
/// 但慢速网络下几十 MB 的歌也要给够余量，故取宽松值。
const Duration _kCacheDownloadDeadline = Duration(minutes: 15);

/// TCP 建连时限：黑洞路由（IPv6 不可达、代理 DNS 给出假地址）只能靠它止损。
/// 曾经的 15s 让「主源 + 备用」要白等半分钟；真实服务器握手正常时远低于 5s，
/// 超时只会发生在连不上/被拦截的场景。
const Duration _kConnectTimeout = Duration(seconds: 5);

HttpClient _newClient(bool allowSelfSigned) => HttpClient()
  ..connectionTimeout = _kConnectTimeout
  ..idleTimeout = _kIdleTimeout
  ..userAgent = 'SelfMusic'
  ..badCertificateCallback =
      allowSelfSigned ? (cert, host, port) => true : null;

/// 已打过 DNS 诊断的主机（毫秒时间戳）：每个主机 5 分钟内只打一行。
final Map<String, int> _kDnsLoggedAtMs = {};

/// 判断是否为代理 fake-ip 网段（Clash/Mihomo：A 用 198.18.0.0/15，
/// AAAA 用 fc00::/18）。命中即说明 DNS 被代理接管，连接目标是虚拟地址。
@visibleForTesting
bool isFakeIpAddress(InternetAddress a) {
  final b = a.rawAddress;
  if (a.type == InternetAddressType.IPv4) {
    return b.length == 4 && b[0] == 198 && (b[1] & 0xfe) == 18;
  }
  return b.length == 16 && b[0] == 0xfc && (b[1] & 0xc0) == 0;
}

/// 解析并记录目标主机的地址族与 fake-ip 特征。
///
/// IPv6-only 域名 + 只查 IPv4 的代理 DNS 是「能扫描/偶发超时但不是 401」的
/// 经典根因：应用拿到假 IPv4 后一路黑洞，日志里只看到 TimeoutException。
/// 这里把 v4/v6 数量、是否 fake-ip、具体地址一次打出来，便于直接定性。
Future<void> _logDnsResolution(String url) async {
  Uri u;
  try {
    u = Uri.parse(url);
  } catch (_) {
    return;
  }
  final host = u.host;
  if (host.isEmpty) return;
  final now = DateTime.now().millisecondsSinceEpoch;
  final last = _kDnsLoggedAtMs[host];
  if (last != null && now - last < 5 * 60 * 1000) return;
  _kDnsLoggedAtMs[host] = now;
  try {
    // 解析本身也可能被黑洞（代理 DNS 不响应）：加短超时，诊断不能反噬主流程。
    final addrs = await InternetAddress.lookup(host)
        .timeout(const Duration(seconds: 3));
    final v4 = addrs.where((a) => a.type == InternetAddressType.IPv4).length;
    final v6 = addrs.length - v4;
    final fake = addrs.any(isFakeIpAddress);
    final onlyV6 = v6 > 0 && v4 == 0;
    debugPrint('[webdav:dns] host=$host v4=$v4 v6=$v6 fakeIp=$fake '
        '${onlyV6 ? 'ipv6-only ' : ''}'
        'addrs=${addrs.map((a) => a.address).join(",")}');
  } catch (e) {
    debugPrint('[webdav:dns] host=$host 解析失败: $e');
  }
}

/// 给 [future] 加总时限，超时抛 [TimeoutException] 并带上可读原因。
/// 注意 Dart 的 `.timeout` 不会真正掐断底层 socket（真正的回收靠调用方
/// `finally` 里的 `client.close(force: true)`），这里只保证「不会无限期挂着」。
Future<T> _withDeadline<T>(Future<T> future, Duration limit, String what) {
  return future.timeout(limit, onTimeout: () {
    throw TimeoutException('$what 超时（${limit.inSeconds}s）');
  });
}

void _auth(HttpClientRequest req, String username, String password) {
  if (username.isEmpty) return;
  final cred = base64Encode(utf8.encode('$username:$password'));
  req.headers.set(HttpHeaders.authorizationHeader, 'Basic $cred');
}

/// 凭据指纹（临时诊断用）：只输出长度与短哈希，绝不打印明文。
/// 同一份账密在扫描/探针/播放三条链路上应产出同一个指纹，对不上即说明
/// 某条链路拿到的是空密码或旧密码。
String webdavCredFingerprint(String username, String password) {
  final s = '$username:$password';
  var h = 0x811c9dc5;
  for (final b in utf8.encode(s)) {
    h ^= b;
    h = (h * 0x01000193) & 0xffffffff;
  }
  return 'user=${username.length} pwd=${password.length} fp=${h.toRadixString(16).padLeft(8, '0')}';
}

/// 401/403 取证：把响应头与对端地址打成一行。
///
/// 真实服务器拒绝与中间层拦截的响应头特征不同——真机服务器是
/// `Server: nginx/...` + `WWW-Authenticate: Basic realm="..."`；若是 CDN/代理/
/// 鉴权网关拦截，`Server`/`realm`/`Via`/`X-Cache` 往往对不上，或状态码来自
/// 50ms 内的本地应答。凭据本身正确却偶发 401 时，这行日志用来定性。
String webdavAuthDiag(HttpClientResponse resp, String url) {
  final h = resp.headers;
  String v(String name) => h.value(name) ?? '-';
  final ci = resp.connectionInfo;
  final remote = ci == null
      ? '-'
      : '${ci.remoteAddress.address}:${ci.remotePort}';
  return 'status=${resp.statusCode} remote=$remote '
      'server=${v(HttpHeaders.serverHeader)} '
      'www-auth=${v(HttpHeaders.wwwAuthenticateHeader)} '
      'via=${v('via')} x-cache=${v('x-cache')} '
      'content-length=${resp.contentLength} '
      'content-type=${v(HttpHeaders.contentTypeHeader)} url=$url';
}

Future<void> _listRecursive(HttpClient client, String url,
    List<_WebdavEntry> out, String username, String password,
    {bool Function()? isCancelled, required _ScanBytes onScanBytes}) async {
  // WebDAV 目录请求须以 '/' 结尾（如 /dav/ → 207；/dav → 部分服务器 301 重定向
  // 导致 3xx 被 _propfind 判为非 207/200 而返回空）。目录 href 已带尾斜杠，
  // 仅根 base 被 webdavNormalizeBase 去掉了尾斜杠，这里补上。
  final dirUrl = url.endsWith('/') ? url : '$url/';
  final entries = await _propfind(client, dirUrl, username, password, onScanBytes);
  final dirs = <String>[];
  for (final e in entries) {
    if (isCancelled?.call() ?? false) return;
    if (!e.isDir && isAudioFileName(e.href)) {
      out.add(e);
    } else if (e.isDir) {
      dirs.add(e.fullUrl);
    }
    if (out.length >= 20000) {
      throw StateError('单源超过 20000 首上限（DEVELOPER.md「客户端扫描与元数据」 大目录保护）');
    }
  }
  // 目录递归并发（有界 6），显著缩短大目录树的枚举时间。
  await _mapConcurrent(dirs, 6, (d) async {
    if (isCancelled?.call() ?? false) return;
    try {
      await _listRecursive(client, d, out, username, password,
          isCancelled: isCancelled, onScanBytes: onScanBytes);
    } on WebdavStatusException catch (e) {
      // 子目录在遍历中途被删（404）属正常竞态，跳过该分支继续；
      // 401/5xx 等其余错误上抛终止整源扫描。
      if (e.status != 404) rethrow;
    }
  });
}

Future<List<_WebdavEntry>> _propfind(
    HttpClient client, String url, String username, String password, _ScanBytes report) async {
  final req = await client.openUrl('PROPFIND', Uri.parse(url));
  req.headers.set('Depth', '1');
  _auth(req, username, password);
  final resp = await req.close().timeout(const Duration(seconds: 30));
  var received = 0;
  final counted = resp.map((chunk) {
    received += chunk.length;
    return chunk;
  });
  if (resp.statusCode != 207 && resp.statusCode != 200) {
    if (resp.statusCode == 401 || resp.statusCode == 403) {
      // 扫描侧也留一行：与播放侧 401 对照，判断是否只有某些链路被拒。
      debugPrint('[webdav:401] propfind ${webdavAuthDiag(resp, url)} '
          '${webdavCredFingerprint(username, password)}');
    }
    try {
      await counted.drain<void>();
    } finally {
      report(received, TrafficStatus.failed);
    }
    // 鉴权/路径/服务端错误必须响亮失败：曾静默返回空列表，上层把整库当
    // 「全部消失」清掉（2026-09-29 真机：密码过期 401 → 扫描"成功"0 首 →
    // 清空本地曲库，且 UI 无任何报错）。
    throw WebdavStatusException(resp.statusCode, url);
  }
  var status = TrafficStatus.failed;
  try {
    final body = await utf8.decodeStream(counted).timeout(const Duration(seconds: 30));
    status = TrafficStatus.success;
    return _parsePropfind(body, url);
  } finally {
    report(received, status);
  }
}

List<_WebdavEntry> _parsePropfind(String xml, String dirUrl) {
  final out = <_WebdavEntry>[];
  final dirPath = webdavPathOf(dirUrl);
    final doc = XmlDocument.parse(xml);
    for (final resp in doc.findAllElements('response', namespace: '*')) {
      final hrefEl = resp.getElement('href', namespace: '*');
      if (hrefEl == null) continue;
      final raw = hrefEl.innerText.trim();
      if (raw.isEmpty) continue;
      final pathOnly = webdavPathOf(raw);
    if (pathOnly == dirPath || pathOnly == '$dirPath/') continue;
    // resourcetype/getcontentlength/getlastmodified/getetag 位于 propstat/prop 内。
    final rt = _firstByName(resp, 'resourcetype');
    final isDir = rt != null &&
        rt.children.any((c) => c is XmlElement && c.name.local == 'collection');
    var size = 0;
    final sizeEl = _firstByName(resp, 'getcontentlength');
    if (sizeEl != null) size = int.tryParse(sizeEl.innerText.trim()) ?? 0;
    var mtime = 0;
    final mt = _firstByName(resp, 'getlastmodified');
    if (mt != null) {
      mtime = _parseHttpDateMs(mt.innerText.trim());
    }
    String? etag;
    final et = _firstByName(resp, 'getetag');
    if (et != null && et.innerText.trim().isNotEmpty) {
      etag = et.innerText.trim();
    }
    out.add(_WebdavEntry(
      isDir: isDir,
      // 存人类可读的路径（解码后）作为 ref/标题来源；网络请求用的 fullUrl 保持编码。
      href: webdavDecodePath(pathOnly.trimLeft()),
      size: size,
      fullUrl: webdavResolve(raw, dirUrl),
      mtime: mtime,
      etag: etag,
    ));
  }
  return out;
}

/// getlastmodified（RFC1123，如 `Wed, 18 Sep 2026 10:00:00 GMT`）→ epoch 秒（UTC）。
int _parseHttpDateMs(String value) {
  try {
    return HttpDate.parse(value).millisecondsSinceEpoch ~/ 1000;
  } catch (_) {
    return 0;
  }
}

/// 在 [node] 整棵子树里按 local name 找第一个匹配元素（无视 DAV: 命名空间前缀）。
XmlElement? _firstByName(XmlNode node, String name) {
  for (final c in node.descendants) {
    if (c is XmlElement && c.name.local == name) return c;
  }
  return null;
}

/// 有界并发：至多 [pool] 个 [fn] 同时执行（顺序保序）。
Future<void> _mapConcurrent<T>(
    List<T> items, int pool, Future<void> Function(T) fn) async {
  if (items.isEmpty) return;
  var next = 0;
  Future<void> worker() async {
    while (true) {
      final i = next++;
      if (i >= items.length) return;
      await fn(items[i]);
    }
  }
  await Future.wait([for (var i = 0; i < pool; i++) worker()]);
}
