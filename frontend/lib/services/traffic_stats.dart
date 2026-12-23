// 流量统计：按分类累计网络读写字节，周期性/事件驱动写入日志。
//
// 口径：
// - 精确值来自实际读取/写出的字节（响应体、流 chunk、代理转发字节等）；
// - 估算值只在原生播放器直连（WebDAV directStream / 服务端转码直播流）时
//   使用，按文件大小或码率×时长推算，日志里单独以 est= 标出。

import 'dart:convert';

import 'package:dio/dio.dart';

import '../utils/format_bytes.dart';
import '../utils/perf_log.dart';

/// 流量分类。
enum TrafficCategory {
  /// 播放音频：直连流、MediaProxy、转码预载、整曲缓存、探针。
  play('play'),

  /// 状态同步：sync pull/push、断点快路径、SSE 长连接。
  sync('sync'),

  /// 元数据/封面/歌词：直读 Range、在线歌词/封面/歌手解析。
  meta('meta'),

  /// 目录扫描：WebDAV PROPFIND 等。
  scan('scan'),

  /// 标签内嵌：读取原文件与写回。
  embed('embed'),

  /// 更新检查（客户端/服务端镜像）。
  update('update'),

  /// 其他：认证、管理接口、用户直写上传等。
  other('other');

  const TrafficCategory(this.label);
  final String label;
}

/// `play` 分类的二级明细标签。
abstract final class TrafficDetail {
  /// 直连流 / MediaProxy / 转码流实际读出的字节。
  static const String stream = 'stream';

  /// 转码直播估算（码率 × 剩余时长，estimated）。
  static const String transcodeEst = 'transcode_est';

  /// 原生直连估算（按文件大小，estimated）。
  static const String directEst = 'direct_est';

  /// 整曲离线缓存下载。
  static const String cache = 'cache';

  /// 下一首转码变体预载。
  static const String preload = 'preload';

  /// 播前探针。
  static const String probe = 'probe';

  /// 主源歌曲复制到备用源。
  static const String backup = 'backup';
}

const List<String> _detailOrder = [
  TrafficDetail.stream,
  TrafficDetail.cache,
  TrafficDetail.preload,
  TrafficDetail.probe,
  TrafficDetail.backup,
  TrafficDetail.transcodeEst,
  TrafficDetail.directEst,
];

class _Counter {
  int exact = 0;
  int estimated = 0;
  int pendingExact = 0;
  int pendingEstimated = 0;
  final Map<String, int> detailExact = <String, int>{};
  final Map<String, int> detailEstimated = <String, int>{};
  final Map<String, int> pendingDetailExact = <String, int>{};
  final Map<String, int> pendingDetailEstimated = <String, int>{};
}

/// 全局流量统计单例（仅内存累计，不落库）。
class TrafficStats {
  TrafficStats._();

  static final TrafficStats instance = TrafficStats._();

  final Map<TrafficCategory, _Counter> _counters = {
    for (final c in TrafficCategory.values) c: _Counter(),
  };

  /// 累计流量；[estimated] 为 true 时记为估算值（与精确值分开统计）。
  /// [detail] 为二级明细标签（play 分类使用，如 [TrafficDetail.stream]）。
  void add(TrafficCategory category, int bytes,
      {bool estimated = false, String? detail}) {
    if (bytes <= 0) return;
    final c = _counters[category]!;
    if (estimated) {
      c.estimated += bytes;
      c.pendingEstimated += bytes;
      if (detail != null && detail.isNotEmpty) {
        c.detailEstimated[detail] = (c.detailEstimated[detail] ?? 0) + bytes;
        c.pendingDetailEstimated[detail] =
            (c.pendingDetailEstimated[detail] ?? 0) + bytes;
      }
    } else {
      c.exact += bytes;
      c.pendingExact += bytes;
      if (detail != null && detail.isNotEmpty) {
        c.detailExact[detail] = (c.detailExact[detail] ?? 0) + bytes;
        c.pendingDetailExact[detail] =
            (c.pendingDetailExact[detail] ?? 0) + bytes;
      }
    }
  }

  int exactBytes(TrafficCategory category) => _counters[category]!.exact;
  int estimatedBytes(TrafficCategory category) => _counters[category]!.estimated;
  int totalBytes(TrafficCategory category) =>
      _counters[category]!.exact + _counters[category]!.estimated;

  int detailExactBytes(TrafficCategory category, String detail) =>
      _counters[category]!.detailExact[detail] ?? 0;
  int detailEstimatedBytes(TrafficCategory category, String detail) =>
      _counters[category]!.detailEstimated[detail] ?? 0;

  /// 输出自上次 flush 以来有增量的分类，并清零待输出计数（累计总数保留）。
  void flush({String reason = 'periodic'}) {
    for (final entry in _counters.entries) {
      final c = entry.value;
      if (c.pendingExact == 0 && c.pendingEstimated == 0) continue;
      final pe = c.pendingExact;
      final pes = c.pendingEstimated;
      final pendingDetailExact = _formatDetailMap(c.pendingDetailExact);
      final pendingDetailEstimated = _formatDetailMap(c.pendingDetailEstimated);
      final totalDetailExact = _formatDetailMap(c.detailExact);
      final totalDetailEstimated = _formatDetailMap(c.detailEstimated);
      c.pendingExact = 0;
      c.pendingEstimated = 0;
      c.pendingDetailExact.clear();
      c.pendingDetailEstimated.clear();
      final total = c.exact + c.estimated;
      perfLog(
        'traffic.${entry.key.label}',
        'reason=$reason bytes=$pe'
        '${pes > 0 ? ' est=$pes' : ''}'
        ' total=${c.exact}'
        '${c.estimated > 0 ? ' estTotal=${c.estimated}' : ''}'
        ' (${formatBytes(total, minUnit: ByteUnit.b)})'
        '${pendingDetailExact.isNotEmpty ? ' detail=$pendingDetailExact' : ''}'
        '${pendingDetailEstimated.isNotEmpty ? ' detailEst=$pendingDetailEstimated' : ''}'
        '${totalDetailExact.isNotEmpty ? ' detailTotal=$totalDetailExact' : ''}'
        '${totalDetailEstimated.isNotEmpty ? ' detailEstTotal=$totalDetailEstimated' : ''}',
      );
    }
  }

  /// 清空全部计数（测试用）。
  void reset() {
    for (final c in _counters.values) {
      c.exact = 0;
      c.estimated = 0;
      c.pendingExact = 0;
      c.pendingEstimated = 0;
      c.detailExact.clear();
      c.detailEstimated.clear();
      c.pendingDetailExact.clear();
      c.pendingDetailEstimated.clear();
    }
  }
}

String _formatDetailMap(Map<String, int> m) {
  final keys = m.keys.where((k) => (m[k] ?? 0) > 0).toList()
    ..sort((a, b) {
      final ia = _detailOrder.indexOf(a);
      final ib = _detailOrder.indexOf(b);
      if (ia != ib) {
        if (ia < 0) return 1;
        if (ib < 0) return -1;
        return ia.compareTo(ib);
      }
      return a.compareTo(b);
    });
  return keys.map((k) => '$k:${m[k]}').join(',');
}

/// 把字节流包一层计数：每个 chunk 实际被下游消费时累计到 [category]。
Stream<T> countTrafficStream<T extends List<int>>(
  Stream<T> stream,
  TrafficCategory category, {
  bool estimated = false,
  String? detail,
}) {
  return stream.map((chunk) {
    TrafficStats.instance.add(category, chunk.length,
        estimated: estimated, detail: detail);
    return chunk;
  });
}

/// 按请求路径归类主后端接口：同步（sync/playstates）/ 内嵌 / 其他。
TrafficCategory classifyApiPath(String path) {
  if (path.contains('/sync/') || path.contains('/playstates/')) {
    return TrafficCategory.sync;
  }
  if (path.contains('/embed/')) return TrafficCategory.embed;
  return TrafficCategory.other;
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
/// - 请求体按实际编码字节估算（Map 走 jsonEncode 后 UTF-8 长度，与 dio 编码一致）；
/// - 响应体优先取 `Content-Length` 头，缺失时按 data 类型估算；
/// - `ResponseType.stream`（SSE）在拦截器阶段拿不到字节数，由调用方用
///   [countTrafficStream] 包装响应流单独计数。
class TrafficDioInterceptor extends Interceptor {
  TrafficDioInterceptor({this.category});

  /// 固定分类；为空时按路径自动归类（[classifyApiPath]）。
  final TrafficCategory? category;

  TrafficCategory _categoryOf(String path) =>
      category ?? classifyApiPath(path);

  int _bodyBytes(Object? data) => estimateTrafficRequestBodyBytes(data);

  int _responseBytes(Response<dynamic> resp) =>
      estimateTrafficResponseBytes(resp);

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    final n = _bodyBytes(options.data);
    if (n > 0) {
      TrafficStats.instance.add(_categoryOf(options.path), n);
    }
    handler.next(options);
  }

  @override
  void onResponse(
      Response<dynamic> response, ResponseInterceptorHandler handler) {
    final n = _responseBytes(response);
    if (n > 0) {
      TrafficStats.instance.add(
          _categoryOf(response.requestOptions.path), n);
    }
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    final resp = err.response;
    if (resp != null) {
      final n = _responseBytes(resp);
      if (n > 0) {
        TrafficStats.instance.add(_categoryOf(err.requestOptions.path), n);
      }
    }
    handler.next(err);
  }
}
