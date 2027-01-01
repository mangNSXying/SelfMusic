import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../platform/harmonyos/secure_storage_ohos.dart'
    show createSecureStorage;
import 'traffic_stats.dart';

/// 表示会话已过期且无法续签，需重新配对。
class SessionExpiredException implements Exception {
  final String message;
  SessionExpiredException([this.message = 'refresh token expired']);
  @override
  String toString() => message;
}

class ApiClient {
  // 编译期默认后端地址（可通过 --dart-define 覆盖）。空串表示未配置，
  // 实际地址由「服务端」设置中的运行时 ServerSettings 提供（[setBaseUrl]）。
  static const _baseUrlEnv = String.fromEnvironment('API_BASE_URL', defaultValue: '');

  static const kAccess = 'device_token';
  static const kRefresh = 'refresh_token';
  static const kClientId = 'client_id';

  final Dio dio;
  final FlutterSecureStorage storage;

  Future<bool>? _inflightRefresh;
  void Function()? onSessionExpired;

  /// 校验端点为「安全链路策略」允许的形式；返回错误提示，合法返回 null。
  ///
  /// - 空串：允许（表示未配置）。
  /// - 无 scheme：允许（归一化时会补默认 `https://`）。
  /// - 显式 `http://`：仅当 [allowHttp]（「允许不安全 HTTP」开关）为真时允许。
  /// - 其余 scheme（https 等）：允许。
  static String? validateEndpointUrl(String url, {required bool allowHttp}) {
    final s = url.trim();
    if (s.isEmpty) return null;
    final i = s.indexOf('://');
    if (i > 0) {
      final scheme = s.substring(0, i).trim().toLowerCase();
      if (scheme == 'http' && !allowHttp) {
        return '明文 HTTP 已被默认关闭；如确需使用，请在「允许不安全 HTTP」中启用，或改用 https://';
      }
    }
    return null;
  }

  /// 把 [url] 规整为合法的绝对 URL：缺少 scheme 时补 `https://`（默认安全链路），
  /// 并去掉末尾 `/`，避免用户传入 `192.168.3.25:18443` 这类无协议地址导致 dio 报错。
  /// 需要明文 HTTP 时用户须显式写 `http://`（受「允许不安全 HTTP」开关约束，见 settings.md §3.3）。
  /// 二重保险的最后一道：大小写 scheme（`HTTP://`）视为已有 scheme，不重复补前缀。
  static String normalizeBaseUrl(String url) {
    var s = url.trim();
    if (s.isEmpty) return s;
    if (!_hasScheme(s)) {
      s = 'https://$s';
    }
    return s.replaceAll(RegExp(r'/+$'), '');
  }

  /// 是否带有 scheme（含 `://` 且 scheme 段无空白；大小写不敏感）。
  static bool _hasScheme(String s) {
    final i = s.indexOf('://');
    if (i <= 0) return false;
    if (s.substring(0, i).contains(RegExp(r'\s'))) return false;
    return true;
  }

  ApiClient({Dio? dio, FlutterSecureStorage? storage})
      : dio = dio ??
            Dio(BaseOptions(
              baseUrl: normalizeBaseUrl(_baseUrlEnv),
              connectTimeout: const Duration(seconds: 10),
              receiveTimeout: const Duration(seconds: 30),
            )),
        storage = storage ?? createSecureStorage() {
    this.dio.interceptors.add(TrafficDioInterceptor());
    this.dio.interceptors.add(InterceptorsWrapper(
      onRequest: (opts, h) async {
        final token = await getAccessToken();
        if (token != null && token.isNotEmpty) {
          opts.headers['Authorization'] = 'Bearer $token';
        }
        h.next(opts);
      },
      onError: (err, h) async {
        // 仅对会触发续签的请求（有 Bearer 头）且是 401 且带过期标记时续签
        final req = err.requestOptions;
        final hasToken = req.headers['Authorization'] != null;
        final expired = err.response?.headers.value('X-Token-Expired') == 'true';
        if (err.response?.statusCode == 401 && hasToken && expired) {
          try {
            final refreshed = await _refresh();
            if (refreshed) {
              final newToken = await getAccessToken();
              req.headers['Authorization'] = 'Bearer $newToken';
              final resp = await _retry(req);
              return h.resolve(resp);
            }
          } on SessionExpiredException {
            await clearTokens();
            onSessionExpired?.call();
          }
        }
        h.next(err);
      },
    ));
  }

  String get baseUrl => dio.options.baseUrl;

  bool _allowSelfSigned = false;

  /// 信任自签名证书开关（settings.md §3.3）：为 true 时本 dio 的 TLS 请求接受
  /// 任意证书（dart:io [HttpClient.badCertificateCallback]）。替换 adapter 仅对
  /// 之后发出的请求生效，适合在启动阶段按 [AppSettings.allowSelfSigned] 配置一次。
  void setSelfSignedPolicy(bool allow) {
    _allowSelfSigned = allow;
    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () => HttpClient()
        ..badCertificateCallback =
            (cert, host, port) => _allowSelfSigned,
    );
  }

  /// 运行时可改后端地址（规整为绝对 URL），空串表示未配置。
  void setBaseUrl(String url) {
    dio.options.baseUrl = normalizeBaseUrl(url);
  }

  // ---------- 凭据读取（内存缓存） ----------
  //
  // flutter_secure_storage 每次 read 都是一次平台通道 + KeyStore 解密，冷启动
  // 首读实测 ~2s；且每个 HTTP 请求的拦截器都要读 access token。凭据只会在本类
  // 写入（saveTokens/clearTokens），按 key 懒加载缓存并在写入时同步更新，读路径
  // 零通道开销。用 containsKey 区分「已加载为 null」与「未加载」。
  final Map<String, String?> _tokenCache = {};
  final Map<String, Future<String?>> _tokenLoading = {};

  Future<String?> _readToken(String key) {
    if (_tokenCache.containsKey(key)) {
      return Future<String?>.value(_tokenCache[key]);
    }
    final inflight = _tokenLoading[key];
    if (inflight != null) return inflight;
    final f = _loadToken(key);
    _tokenLoading[key] = f;
    return f;
  }

  /// 读取单个凭据。任何异常（keyring 未解锁/超时/平台异常）都按「未配对」
  /// 降级为 null 并缓存，不能让预热或 runApp 前的 await 把启动链打断。
  Future<String?> _loadToken(String key) async {
    try {
      final v = await storage.read(key: key);
      _tokenCache[key] = v;
      return v;
    } catch (e) {
      debugPrint('[api] 读取凭据失败（按未配对继续）: $e');
      _tokenCache[key] = null;
      return null;
    } finally {
      _tokenLoading.remove(key);
    }
  }

  Future<String?> getAccessToken() => _readToken(kAccess);
  Future<String?> getRefreshToken() => _readToken(kRefresh);
  Future<String?> getClientId() => _readToken(kClientId);
  Future<String?> getToken() => _readToken(kAccess);

  /// 已加载到内存的设备号（同步；未加载/未配对返回 null）。
  ///
  /// 冷启动同步前缀（容不得 await）要靠它按设备过滤深层列表的 local 条目，
  /// 因此 `main` 在 runApp 前先 await 过一次 [getClientId]。
  String? get cachedClientId =>
      _tokenCache.containsKey(kClientId) ? _tokenCache[kClientId] : null;

  Future<void> saveTokens({
    required String accessToken,
    required String refreshToken,
    required String clientId,
  }) async {
    _tokenCache[kAccess] = accessToken;
    _tokenCache[kRefresh] = refreshToken;
    _tokenCache[kClientId] = clientId;
    await storage.write(key: kAccess, value: accessToken);
    await storage.write(key: kRefresh, value: refreshToken);
    await storage.write(key: kClientId, value: clientId);
  }

  Future<void> clearTokens() async {
    _tokenCache[kAccess] = null;
    _tokenCache[kRefresh] = null;
    _tokenCache[kClientId] = null;
    await storage.delete(key: kAccess);
    await storage.delete(key: kRefresh);
    await storage.delete(key: kClientId);
  }

  // 原子化“单飞”刷新：并发请求共享同一次 refresh，避免重复轮换。
  Future<bool> _refresh() {
    final inflight = _inflightRefresh;
    if (inflight != null) return inflight;
    final f = _doRefresh();
    _inflightRefresh = f;
    return f.whenComplete(() => _inflightRefresh = null);
  }

  Future<bool> _doRefresh() async {
    final refreshToken = await getRefreshToken();
    if (refreshToken == null || refreshToken.isEmpty) {
      throw SessionExpiredException();
    }
    Response<dynamic> resp;
    try {
      resp = await dio.post('/api/v1/auth/refresh', data: {
        'refresh_token': refreshToken,
      });
    } catch (e) {
      // 刷新失败（refresh token 无效/过期等）一律视为会话过期，须重新配对。
      throw SessionExpiredException(e.toString());
    }
    final data = resp.data['data'] as Map<String, dynamic>;
    final access = data['access_token'] as String;
    final refresh = data['refresh_token'] as String;
    final clientId = (data['client_id'] ?? await getClientId()) as String;
    await saveTokens(accessToken: access, refreshToken: refresh, clientId: clientId);
    return true;
  }

  Future<Response<dynamic>> _retry(RequestOptions req) async {
    final dioForRetry =
        Dio(BaseOptions(baseUrl: dio.options.baseUrl, connectTimeout: dio.options.connectTimeout, receiveTimeout: dio.options.receiveTimeout));
    dioForRetry.interceptors.add(TrafficDioInterceptor());
    return dioForRetry.fetch(req);
  }

  // ---------- 配对密钥（settings.md §3.5） ----------

  /// 拉取当前配对密钥（DEVELOPER.md「身份与设备配对」）。
  Future<String?> fetchPairingToken() async {
    if (dio.options.baseUrl.isEmpty) return null;
    try {
      final resp = await dio.get('/api/v1/admin/pairing-token');
      return (resp.data['data'] as Map<String, dynamic>?)?['pairing_token'] as String?;
    } catch (_) {
      return null;
    }
  }

  // ---------- 管理闭环（阶段6）：缓存建议值 + 服务端元信息 ----------

  /// 拉取服务端缓存建议值（GET /admin/config）。失败抛错，由调用方 toast。
  Future<Map<String, dynamic>> fetchAdminConfig() async {
    final resp = await dio.get('/api/v1/admin/config');
    return (resp.data['data'] as Map<String, dynamic>?) ?? {};
  }

  /// 管理端改缓存建议值（PUT /admin/settings，仅 cache_* 两键）。
  Future<Map<String, dynamic>> updateAdminSettings(
      Map<String, dynamic> body) async {
    final resp = await dio.put('/api/v1/admin/settings', data: body);
    return (resp.data['data'] as Map<String, dynamic>?) ?? {};
  }

  /// 服务端流量统计（GET /admin/traffic?days=）：按日×类型×设备的汇总。
  Future<Map<String, dynamic>?> fetchServerTraffic({int days = 30}) async {
    if (dio.options.baseUrl.isEmpty) return null;
    try {
      final resp = await dio.get('/api/v1/admin/traffic',
          queryParameters: {'days': days});
      return resp.data['data'] as Map<String, dynamic>?;
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null;
      rethrow;
    }
  }

  /// 服务端元信息（GET /meta/server）：版本/ffmpeg/并发水位/设备数/cursor。
  /// 旧服务端 404 → null，调用方回退隐藏转码开关。
  Future<Map<String, dynamic>?> fetchServerMeta() async {
    if (dio.options.baseUrl.isEmpty) return null;
    try {
      final resp = await dio.get('/api/v1/meta/server');
      return resp.data['data'] as Map<String, dynamic>?;
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null;
      rethrow;
    }
  }

  // ---------- 服务端内嵌（默认关闭；作业轮询） ----------

  Future<Map<String, dynamic>?> createEmbedJob({
    required Map<String, dynamic> body,
    required Map<String, String> headers,
    String? idempotencyKey,
  }) async {
    if (dio.options.baseUrl.isEmpty) return null;
    final resp = await dio.post(
      '/api/v1/embed/jobs',
      data: body,
      options: Options(headers: {
        ...headers,
        if (idempotencyKey != null) 'Idempotency-Key': idempotencyKey,
      }),
    );
    return (resp.data['data'] as Map<String, dynamic>?);
  }

  Future<Map<String, dynamic>?> embedJob(String id) async {
    final resp = await dio.get('/api/v1/embed/jobs/$id');
    return (resp.data['data'] as Map<String, dynamic>?);
  }

  Future<Map<String, dynamic>?> cancelEmbedJob(String id) async {
    final resp = await dio.delete('/api/v1/embed/jobs/$id');
    return (resp.data['data'] as Map<String, dynamic>?);
  }

  // ---------- 服务端备用源备份作业（客户端「由服务端」触发） ----------

  Future<Map<String, dynamic>?> createBackupJob({
    required Map<String, dynamic> body,
    required Map<String, String> headers,
  }) async {
    if (dio.options.baseUrl.isEmpty) return null;
    final resp = await dio.post(
      '/api/v1/backup/jobs',
      data: body,
      options: Options(headers: headers),
    );
    return resp.data['data'] as Map<String, dynamic>?;
  }

  // ---------- 无状态转码（阶段6）：播放期 URL 构造 ----------

  /// 构造转码流 URL（不发请求，供 just_audio setUrl）。
  /// 调用方须把 WebDAV 鉴权经 headers 透传 X-Origin-Auth（见 player）。
  /// [format] 为 mp3/aac/opus/flac（默认 mp3，兼容旧服务端）；flac 忽略 bitrate。
  /// aac = AAC-LC ADTS（libfdk_aac，兼容鸿蒙 AVPlayer）；opus/m4a 为旧客户端兼容。
  /// [startSec] > 0 时带偏移重开流（seek 用；服务端输出端 -ss，见 S1）。
  /// 预载/首播一律 0（不拼参数）。
  String? transcodeStreamUrl(String originUrl, int bitrate,
      {String format = 'mp3', String loudnorm = 'off', double startSec = 0}) {
    if (dio.options.baseUrl.isEmpty) return null;
    final base = dio.options.baseUrl;
    final enc = Uri.encodeComponent(originUrl);
    var u = '$base/api/v1/transcode/stream'
        '?origin=$enc&bitrate=$bitrate&format=$format&loudnorm=$loudnorm';
    if (startSec > 0) u += '&start_sec=$startSec';
    return u;
  }

  // ---------- 多设备状态同步（阶段5，DEVELOPER.md「播放算法与同步协议」 / SyncEngine） ----------
  //
  // 与上面可空吞错的读取类方法不同：同步走引擎退避，Dio 异常直接上抛，
  // 由 SyncEngine 捕获记退避（未配对时返回 null 表示跳过）。

  /// 批量上推事件。返回 data（cursor/applied/duplicates/rejected/corrections）。
  Future<Map<String, dynamic>?> syncPush(
      String clientId, List<Map<String, dynamic>> events) async {
    if (dio.options.baseUrl.isEmpty) return null;
    final resp = await dio.post('/api/v1/sync/push', data: {
      'events': events,
    });
    return resp.data['data'] as Map<String, dynamic>?;
  }

  /// 手动强制同步整张歌单：以本机快照覆盖服务端，返回权威快照。
  Future<Map<String, dynamic>?> syncForcePlaylist(
      Map<String, dynamic> body) async {
    if (dio.options.baseUrl.isEmpty) return null;
    final resp =
        await dio.post('/api/v1/sync/playlists/force', data: body);
    return resp.data['data'] as Map<String, dynamic>?;
  }

  /// 增量拉取（since_cursor）。返回 data（cursor/has_more/songs/playlists/playstates）。
  ///
  /// [historyRevs]：本机已落镜像的历史版本（`uuid -> history_rev`），服务端据此在
  /// 历史未变时省略 `deep_list`；[settingsDelta] 声明按增量回设置（只回本页变更键）；
  /// [settingsFull] 强制回全量白名单（新设备/新开类目首拉）。
  Future<Map<String, dynamic>?> syncPull(
    int cursor, {
    Map<String, int>? historyRevs,
    bool settingsDelta = false,
    bool settingsFull = false,
  }) async {
    if (dio.options.baseUrl.isEmpty) return null;
    final query = <String, dynamic>{'since_cursor': cursor};
    _attachHistoryRevs(query, historyRevs);
    if (settingsDelta) query['settings_delta'] = true;
    if (settingsFull) query['settings_full'] = true;
    final resp = await dio.get('/api/v1/sync/pull', queryParameters: query);
    return resp.data['data'] as Map<String, dynamic>?;
  }

  void _attachHistoryRevs(
      Map<String, dynamic> query, Map<String, int>? historyRevs) {
    if (historyRevs == null || historyRevs.isEmpty) return;
    query['history_revs'] = historyRevs.entries
        .map((e) => '${e.key}:${e.value}')
        .join(',');
  }

  /// SSE 长连接（服务端 -> 客户端断点唤醒）。
  ///
  /// 单请求覆盖 receiveTimeout=0：默认 30s 会把长连接掐断。初始请求仍走
  /// 现有拦截器（Bearer / 401 续签重放）；流建立后的掉线由 SyncEngine 重连。
  Future<Response<ResponseBody>> openEventStream(String path) {
    return dio.get<ResponseBody>(
      path,
      options: Options(
        responseType: ResponseType.stream,
        receiveTimeout: Duration.zero,
        headers: {'Accept': 'text/event-stream'},
      ),
    );
  }

  /// 断点快路径：直接取服务端全局最新断点快照（1 RTT，不受 pull 的
  /// cursor backlog 分页影响）。data 为空/歌单不可同步 → null；
  /// 旧服务端无此端点（404）→ null，调用方回退到 pull 路径。
  Future<Map<String, dynamic>?> fetchLatestBreakpoint(
      {Map<String, int>? historyRevs}) async {
    if (dio.options.baseUrl.isEmpty) return null;
    final query = <String, dynamic>{};
    _attachHistoryRevs(query, historyRevs);
    try {
      final resp = await dio.get('/api/v1/playstates/latest',
          queryParameters: query.isEmpty ? null : query);
      return resp.data['data'] as Map<String, dynamic>?;
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null;
      rethrow;
    }
  }

  // ---------- 已配对设备管理（阶段5，设备管理页） ----------

  /// 设备列表（id/clientId/name/platform/revoked/pairedAt/lastSeenAt）。
  Future<List<dynamic>?> fetchDevices() async {
    if (dio.options.baseUrl.isEmpty) return null;
    final resp = await dio.get('/api/v1/admin/devices');
    return resp.data['data'] as List<dynamic>?;
  }

  /// 设备改名。
  Future<void> renameDevice(int id, String name) async {
    await dio.put('/api/v1/admin/devices/$id', data: {'name': name});
  }

  /// 吊销设备（服务端 revoked=true；被吊销设备 token 即刻失效）。
  Future<void> revokeDevice(int id) async {
    await dio.delete('/api/v1/admin/devices/$id');
  }

  /// 永久删除已吊销设备记录（服务端只允许 revoked=true 的记录）。
  Future<void> purgeDevice(int id) async {
    await dio.delete('/api/v1/admin/devices/$id/purge');
  }
}
