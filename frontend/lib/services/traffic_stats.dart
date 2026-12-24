// 流量统计：正交事实模型 + 按日分桶 + 日志/持久化输出。
//
// 维度（见 DEVELOPER.md「流量统计日志（traffic）」）：
// - day：本地日 YYYY-MM-DD（日桶）
// - category ⊃ scene：一级分类与二级场景（scene 归属唯一 category，互斥）
// - direction：下行 down / 上行 up
// - source_key：实际源 key / 伪来源 server、online / ''（未归属）
// - song_key：`sourceKey|ref` / ''（无歌曲上下文）
// 度量：exact_bytes（实际读写字节）、estimated_bytes（仅 WebDAV 原生直连按
// 文件大小估算）与 ops（操作次数）。页面总计含估算，并在概览单列「直连估算」。
//
// 保留策略：traffic_daily 仅保留最近 [kTrafficRetentionDays] 天（启动时裁剪）。

import 'dart:convert';

import 'package:dio/dio.dart';

import '../utils/format_bytes.dart';
import '../utils/perf_log.dart';

/// 一级分类（展示与日志汇总用；由 [TrafficScene] 派生，不单独写入）。
enum TrafficCategory {
  play('播放'),
  sync('同步'),
  meta('元数据'),
  scan('扫描'),
  embed('内嵌'),
  update('更新'),
  other('其他');

  const TrafficCategory(this.label);
  final String label;
}

/// 流量日桶保留天数（启动时裁剪更早记录）。
const int kTrafficRetentionDays = 180;

/// 方向：下行（下载/接收）与上行（上传/发送）。
enum TrafficDirection {
  down('down', '下行'),
  up('up', '上行');

  const TrafficDirection(this.dbValue, this.label);
  final String dbValue;
  final String label;

  static TrafficDirection parse(Object? v) =>
      v == 'up' ? TrafficDirection.up : TrafficDirection.down;
}

/// 二级场景：每个场景归属唯一一级分类（互斥、可加）。
enum TrafficScene {
  stream(TrafficCategory.play, '直连流'),
  cache(TrafficCategory.play, '整曲缓存'),
  preload(TrafficCategory.play, '预载'),
  probe(TrafficCategory.play, '探针'),
  fallbackRepair(TrafficCategory.play, '备用修复'),
  pull(TrafficCategory.sync, '拉取'),
  push(TrafficCategory.sync, '推送'),
  latest(TrafficCategory.sync, '断点快路径'),
  sse(TrafficCategory.sync, 'SSE 长连接'),
  metaRead(TrafficCategory.meta, '元数据补读'),
  cover(TrafficCategory.meta, '封面'),
  lyric(TrafficCategory.meta, '歌词'),
  onlineLyric(TrafficCategory.meta, '在线歌词'),
  onlineCover(TrafficCategory.meta, '在线封面'),
  onlineArtist(TrafficCategory.meta, '歌手解析'),
  sidecar(TrafficCategory.meta, 'sidecar 写回'),
  propfind(TrafficCategory.scan, '目录枚举'),
  embedDownload(TrafficCategory.embed, '内嵌取原文件'),
  embedUpload(TrafficCategory.embed, '内嵌写回'),
  embedVerify(TrafficCategory.embed, '内嵌复验'),
  embedRestore(TrafficCategory.embed, '内嵌还原'),
  embedJob(TrafficCategory.embed, '服务端内嵌'),
  clientReleaseCheck(TrafficCategory.update, '客户端更新检查'),
  serverImageCheck(TrafficCategory.update, '服务端镜像检查'),
  auth(TrafficCategory.other, '认证'),
  admin(TrafficCategory.other, '管理接口'),
  uploadAudio(TrafficCategory.other, '上传音频'),
  other(TrafficCategory.other, '其他');

  const TrafficScene(this.category, this.label);
  final TrafficCategory category;
  final String label;

  static TrafficScene parse(Object? v) {
    final name = v?.toString() ?? '';
    for (final s in TrafficScene.values) {
      if (s.name == name) return s;
    }
    return TrafficScene.other;
  }
}

class _Counter {
  int exact = 0;
  int estimated = 0;
  int ops = 0;
  int pendingExact = 0;
  int pendingEstimated = 0;
  int pendingOps = 0;
}

class _PendingDelta {
  _PendingDelta(
      this.day, this.scene, this.direction, this.sourceKey, this.songKey);
  final String day;
  final TrafficScene scene;
  final TrafficDirection direction;
  final String sourceKey;
  final String songKey;
  int exact = 0;
  int estimated = 0;
  int ops = 0;
}

/// 持久化落库回调：把待落库的增量行交给 LocalIndex.trafficUpsert。
typedef TrafficPersistSink = Future<void> Function(
    List<Map<String, dynamic>> rows);

/// 全局流量统计单例。
class TrafficStats {
  TrafficStats._();

  static final TrafficStats instance = TrafficStats._();

  TrafficPersistSink? _persist;
  final Map<String, _PendingDelta> _pending = {};
  final Map<TrafficCategory, _Counter> _counters = {
    for (final c in TrafficCategory.values) c: _Counter(),
  };

  /// 本地日 YYYY-MM-DD。
  static String dayOf(DateTime t) =>
      '${t.year.toString().padLeft(4, '0')}-'
      '${t.month.toString().padLeft(2, '0')}-'
      '${t.day.toString().padLeft(2, '0')}';

  String? _cachedDay;
  DateTime? _cachedDayAt;

  String _today() {
    final now = DateTime.now();
    final cached = _cachedDay;
    final at = _cachedDayAt;
    if (cached != null &&
        at != null &&
        now.difference(at) < const Duration(seconds: 30)) {
      return cached;
    }
    final d = dayOf(now);
    _cachedDay = d;
    _cachedDayAt = now;
    return d;
  }

  /// 绑定持久化 sink（由 DirectSourceManager.init 注入）。
  void setPersistence(TrafficPersistSink? sink) => _persist = sink;

  /// 累计流量；[estimated] 为 true 时记入估算（仅 WebDAV 原生直连）。
  void add(
    TrafficScene scene,
    int bytes, {
    TrafficDirection direction = TrafficDirection.down,
    String sourceKey = '',
    String songKey = '',
    bool estimated = false,
    int ops = 1,
  }) {
    if (bytes <= 0) return;
    final day = _today();
    final key = '$day|${scene.name}|${direction.dbValue}|$sourceKey|$songKey';
    final d = _pending.putIfAbsent(
        key, () => _PendingDelta(day, scene, direction, sourceKey, songKey));
    final c = _counters[scene.category]!;
    if (estimated) {
      d.estimated += bytes;
      c.estimated += bytes;
      c.pendingEstimated += bytes;
    } else {
      d.exact += bytes;
      c.exact += bytes;
      c.pendingExact += bytes;
    }
    d.ops += ops;
    c.ops += ops;
    c.pendingOps += ops;
  }

  int exactBytes(TrafficCategory category) => _counters[category]!.exact;
  int estimatedBytes(TrafficCategory category) =>
      _counters[category]!.estimated;
  int totalBytes(TrafficCategory category) =>
      _counters[category]!.exact + _counters[category]!.estimated;
  int opsOf(TrafficCategory category) => _counters[category]!.ops;

  /// 输出自上次 flush 以来有增量的分类，落库待写行，并清零待输出计数。
  ///
  /// 返回值完成表示持久化 sink（若已绑定）已结束；无待写数据时立即完成。
  Future<void> flush({String reason = 'periodic'}) async {
    if (_pending.isEmpty) return;
    final snapshot = _pending.values.toList();
    _pending.clear();
    final byCategory = <TrafficCategory, _Counter>{};
    for (final d in snapshot) {
      final c = byCategory.putIfAbsent(d.scene.category, () => _Counter());
      c.exact += d.exact;
      c.estimated += d.estimated;
      c.ops += d.ops;
    }
    for (final entry in byCategory.entries) {
      final c = entry.value;
      if (c.exact == 0 && c.estimated == 0) continue;
      final total = _counters[entry.key]!;
      perfLog(
        'traffic.${entry.key.name}',
        'reason=$reason bytes=${c.exact}'
        '${c.estimated > 0 ? ' est=${c.estimated}' : ''}'
        ' ops=${c.ops} total=${total.exact}'
        '${total.estimated > 0 ? ' estTotal=${total.estimated}' : ''}'
        ' (${formatBytes(total.exact + total.estimated, minUnit: ByteUnit.b)})',
      );
    }
    for (final c in _counters.values) {
      c.pendingExact = 0;
      c.pendingEstimated = 0;
      c.pendingOps = 0;
    }
    final sink = _persist;
    if (sink == null) return;
    final rows = <Map<String, dynamic>>[
      for (final d in snapshot)
        {
          'day': d.day,
          'category': d.scene.category.name,
          'scene': d.scene.name,
          'direction': d.direction.dbValue,
          'source_key': d.sourceKey,
          'song_key': d.songKey,
          'exact_bytes': d.exact,
          'estimated_bytes': d.estimated,
          'ops': d.ops,
        },
    ];
    try {
      await sink(rows);
    } catch (e) {
      // 统计属旁路数据：落库失败不打断主流程，仅留日志可见。
      perfLog('traffic.persistFail', '$e');
    }
  }

  /// 清空全部计数与待写增量（测试用）。
  void reset() {
    _pending.clear();
    for (final c in _counters.values) {
      c.exact = 0;
      c.estimated = 0;
      c.ops = 0;
      c.pendingExact = 0;
      c.pendingEstimated = 0;
      c.pendingOps = 0;
    }
    _cachedDay = null;
    _cachedDayAt = null;
  }
}

/// 把字节流包一层计数：每个 chunk 实际被下游消费时累计到 [scene]。
Stream<T> countTrafficStream<T extends List<int>>(
  Stream<T> stream,
  TrafficScene scene, {
  TrafficDirection direction = TrafficDirection.down,
  String sourceKey = '',
  String songKey = '',
  bool estimated = false,
}) {
  return stream.map((chunk) {
    TrafficStats.instance.add(
      scene,
      chunk.length,
      direction: direction,
      sourceKey: sourceKey,
      songKey: songKey,
      estimated: estimated,
    );
    return chunk;
  });
}

/// 按主后端接口路径归类二级场景。
TrafficScene classifyApiPath(String path) {
  if (path.contains('/sync/pull')) return TrafficScene.pull;
  if (path.contains('/sync/push')) return TrafficScene.push;
  if (path.contains('/sync/stream')) return TrafficScene.sse;
  if (path.contains('/playstates/latest')) return TrafficScene.latest;
  if (path.contains('/embed/')) return TrafficScene.embedJob;
  if (path.contains('/auth/')) return TrafficScene.auth;
  if (path.contains('/admin/') || path.contains('/meta/')) {
    return TrafficScene.admin;
  }
  return TrafficScene.other;
}

/// 请求体字节估算：Map/List 走 jsonEncode 后按 UTF-8 长度（与 dio 编码一致），
/// String/bytes/FormData 按实际长度。
int estimateTrafficRequestBodyBytes(Object? data) {
  if (data == null) return 0;
  if (data is List<int>) return data.length;
  if (data is String) return utf8.encode(data).length;
  if (data is FormData) {
    try {
      return data.length;
    } catch (_) {
      return 0;
    }
  }
  try {
    return utf8.encode(jsonEncode(data)).length;
  } catch (_) {
    return 0;
  }
}

/// 响应体字节：优先取 Content-Length，缺失时按 data 类型估算；
/// stream 响应（SSE）返回 0，由调用方包装流单独计数。
int estimateTrafficResponseBytes(Response<dynamic> resp) {
  final cl = resp.headers.value('content-length');
  if (cl != null) {
    final n = int.tryParse(cl);
    if (n != null && n >= 0) return n;
  }
  final data = resp.data;
  if (data == null) return 0;
  if (data is List<int>) return data.length;
  if (data is String) return utf8.encode(data).length;
  if (data is ResponseBody) return 0;
  try {
    return utf8.encode(jsonEncode(data)).length;
  } catch (_) {
    return 0;
  }
}

/// Dio 流量拦截器。
///
/// - 请求体在 onRequest 计入（direction=up），响应体在 onResponse/onError 计入
///   （direction=down）；
/// - [scene] 固定场景（第三方接口用）；为空时优先取 `options.extra['trafficScene']`，
///   否则按路径归类（[classifyApiPath]）；
/// - `ResponseType.stream`（SSE）在拦截器阶段拿不到字节数，由调用方用
///   [countTrafficStream] 包装响应流单独计数。
class TrafficDioInterceptor extends Interceptor {
  TrafficDioInterceptor({this.scene, this.sourceKey = 'server'});

  /// 固定场景；为空时自动归类。
  final TrafficScene? scene;

  /// 来源轴取值（主后端 `server`、第三方 `online`）。
  final String sourceKey;

  TrafficScene _sceneOf(RequestOptions options) {
    final fixed = scene;
    if (fixed != null) return fixed;
    final extra = options.extra['trafficScene'];
    if (extra is TrafficScene) return extra;
    return classifyApiPath(options.path);
  }

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    final n = estimateTrafficRequestBodyBytes(options.data);
    if (n > 0) {
      TrafficStats.instance.add(
        _sceneOf(options),
        n,
        direction: TrafficDirection.up,
        sourceKey: sourceKey,
      );
    }
    handler.next(options);
  }

  @override
  void onResponse(
      Response<dynamic> response, ResponseInterceptorHandler handler) {
    final n = estimateTrafficResponseBytes(response);
    if (n > 0) {
      TrafficStats.instance.add(
        _sceneOf(response.requestOptions),
        n,
        sourceKey: sourceKey,
      );
    }
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    final resp = err.response;
    if (resp != null) {
      final n = estimateTrafficResponseBytes(resp);
      if (n > 0) {
        TrafficStats.instance.add(
          _sceneOf(err.requestOptions),
          n,
          sourceKey: sourceKey,
        );
      }
    }
    handler.next(err);
  }
}
