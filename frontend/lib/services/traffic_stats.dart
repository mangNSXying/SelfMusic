// 传输分段是唯一计量单位。scene/category 继续供旧版报表使用。
import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../utils/format_bytes.dart';
import '../utils/network_info.dart';
import '../utils/perf_log.dart';
import 'traffic_context.dart';

export 'traffic_context.dart';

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
const int kTrafficDetailDays = 30;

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
  int declared = 0;
  int estimated = 0;
  int ops = 0;
}

class _PendingDelta {
  _PendingDelta(
      this.day, this.scene, this.direction, this.sourceKey, this.songKey);
  final String day;
  final TrafficScene scene;
  final TrafficDirection direction;
  final String sourceKey;
  final String songKey;
  final List<Map<String, dynamic>> facts = [];
  int exact = 0;
  int estimated = 0;
  int ops = 0;
}

extension on TrafficScene {
  TrafficPurpose get purpose => switch (this) {
        TrafficScene.stream || TrafficScene.probe => TrafficPurpose.playback,
        TrafficScene.cache => TrafficPurpose.cache,
        TrafficScene.preload => TrafficPurpose.preload,
        TrafficScene.fallbackRepair => TrafficPurpose.repair,
        TrafficScene.auth => TrafficPurpose.auth,
        TrafficScene.admin => TrafficPurpose.admin,
        TrafficScene.uploadAudio => TrafficPurpose.upload,
        _ => switch (category) {
            TrafficCategory.sync => TrafficPurpose.sync,
            TrafficCategory.meta => TrafficPurpose.metadata,
            TrafficCategory.scan => TrafficPurpose.scan,
            TrafficCategory.embed => TrafficPurpose.embed,
            TrafficCategory.update => TrafficPurpose.update,
            _ => TrafficPurpose.other,
          },
      };

  TrafficResource get resource => switch (this) {
        TrafficScene.cover || TrafficScene.onlineCover => TrafficResource.cover,
        TrafficScene.lyric || TrafficScene.onlineLyric => TrafficResource.lyric,
        TrafficScene.onlineArtist => TrafficResource.artist,
        TrafficScene.metaRead => TrafficResource.tags,
        TrafficScene.propfind => TrafficResource.directory,
        TrafficScene.pull ||
        TrafficScene.push ||
        TrafficScene.latest ||
        TrafficScene.sse =>
          TrafficResource.sync,
        TrafficScene.clientReleaseCheck ||
        TrafficScene.serverImageCheck =>
          TrafficResource.release,
        TrafficScene.auth ||
        TrafficScene.admin ||
        TrafficScene.embedJob =>
          TrafficResource.api,
        TrafficScene.sidecar || TrafficScene.other => TrafficResource.unknown,
        _ => TrafficResource.audio,
      };

  TrafficOperation operation(TrafficDirection direction) => switch (this) {
        TrafficScene.probe => TrafficOperation.probe,
        TrafficScene.propfind => TrafficOperation.list,
        TrafficScene.embedVerify => TrafficOperation.verify,
        TrafficScene.embedRestore => TrafficOperation.restore,
        TrafficScene.sse => TrafficOperation.subscribe,
        TrafficScene.push => TrafficOperation.write,
        _ => direction == TrafficDirection.up
            ? TrafficOperation.write
            : TrafficOperation.read,
      };
}

/// 一个单向传输。一次请求的上、下行共享 ID；长连接在切日、网络采样或
/// flush 后继续累计，只在第一段增加 ops。网络探测不阻塞音频流。
class TrafficTransfer {
  TrafficTransfer(this.scene,
      {this.direction = TrafficDirection.down,
      this.sourceKey = '',
      String songKey = '',
      TrafficContext? context,
      this.measurement = TrafficMeasurement.observed,
      this.route = TrafficRoute.direct,
      this.provider = '',
      this.resource,
      this.operation,
      this.network,
      String? transferId,
      DateTime? startedAt})
      : id = transferId ?? nextTrafficId(),
        startedAt = startedAt ?? DateTime.now(),
        context = context ??
            TrafficContext.current ??
            TrafficContext.root(scene.name, songKey: songKey),
        songKey = songKey.isNotEmpty
            ? songKey
            : (context ?? TrafficContext.current)?.songKey ?? '';

  final TrafficScene scene;
  final TrafficDirection direction;
  final String sourceKey, songKey, provider, id;
  final TrafficContext context;
  final TrafficMeasurement measurement;
  final TrafficRoute route;
  final TrafficResource? resource;
  final TrafficOperation? operation;
  final NetworkKind? network;
  final DateTime startedAt;
  bool _closed = false;
  bool _counted = false;
  int _generation = TrafficStats.instance._generation;
  int _batch = -1;
  DateTime? _sample;
  NetworkKind? _fixedNetwork;
  Map<String, dynamic>? _fact;
  _PendingDelta? _bucket;

  void add(int bytes, {int ops = 1, DateTime? at, NetworkKind? network}) {
    if (_closed ||
        bytes < 0 ||
        (bytes == 0 && measurement != TrafficMeasurement.unknown)) {
      return;
    }
    final stats = TrafficStats.instance;
    if (_generation != stats._generation) {
      _generation = stats._generation;
      _counted = false;
    }
    final now = at ?? DateTime.now();
    final sample = _sample;
    final kind = network ?? this.network;
    if (stats._batch != _batch ||
        sample == null ||
        now.day != sample.day ||
        now.month != sample.month ||
        now.year != sample.year ||
        now.difference(sample).abs() >= NetworkInfo.cacheTtl ||
        kind != _fixedNetwork) {
      _batch = stats._batch;
      _sample = now;
      _fixedNetwork = kind;
      final day = TrafficStats.dayOf(now);
      final key = (day, scene, direction, sourceKey, songKey);
      _bucket = stats._pending.putIfAbsent(
          key, () => _PendingDelta(day, scene, direction, sourceKey, songKey));
      final peerType = switch (sourceKey) {
        'online' => 'online',
        'server' => 'server',
        '' => '',
        _ => 'source',
      };
      final sep = songKey.indexOf('\u0000');
      final library = sep > 0
          ? songKey.substring(0, sep)
          : peerType == 'source'
              ? sourceKey
              : '';
      _fact = {
        'day': day,
        'scene': scene.name,
        'category': scene.category.name,
        'transfer_id': id,
        'direction': direction.dbValue,
        'source_key': sourceKey,
        'library_source': library,
        'peer_type': peerType,
        'provider': provider,
        'route': route.name,
        'protocol': peerType == 'source'
            ? sourceKey.split(':').first
            : sourceKey.isEmpty
                ? ''
                : 'http',
        'song_key': songKey,
        'trigger_song': context.root.songKey,
        'root_id': context.root.id,
        'root_action': context.root.action,
        'root_trigger': context.root.trigger.name,
        'action_id': context.id,
        'action': context.action,
        'parent_id': context.parent?.id ?? '',
        'trigger_type': context.trigger.name,
        'ancestors': [
          for (TrafficContext? c = context; c != null; c = c.parent) c.toRow()
        ],
        'purpose': (context.purpose ?? scene.purpose).name,
        'resource': (resource ?? context.resource ?? scene.resource).name,
        'operation': (operation ?? scene.operation(direction)).name,
        'device': 'local',
        'network': kind?.name ?? stats._networkSample(),
        'measurement': measurement.name,
        'status': TrafficStatus.active.name,
        'started_at': startedAt.millisecondsSinceEpoch,
        'bytes': 0,
        'ops': _counted ? 0 : ops,
      };
      _bucket!.facts.add(_fact!);
    }
    final fact = _fact!;
    fact['ended_at'] = now.millisecondsSinceEpoch;
    fact['bytes'] = (fact['bytes'] as int) + bytes;
    final c = stats._counters[scene.category]!;
    final b = _bucket!;
    if (measurement == TrafficMeasurement.estimated) {
      b.estimated += bytes;
      c.estimated += bytes;
    } else {
      b.exact += bytes;
      if (measurement == TrafficMeasurement.declared) {
        c.declared += bytes;
      } else {
        c.exact += bytes;
      }
    }
    if (!_counted) {
      b.ops += ops;
      c.ops += ops;
      _counted = true;
    }
  }

  void finish([TrafficStatus status = TrafficStatus.success]) {
    if (_closed) return;
    final stats = TrafficStats.instance;
    _closed = true;
    if (_generation != stats._generation) return;
    if (!_counted) {
      if (status == TrafficStatus.failed || status == TrafficStatus.cancelled) {
        stats.add(scene, 0,
            direction: direction,
            sourceKey: sourceKey,
            songKey: songKey,
            context: context,
            route: route,
            provider: provider,
            resource: resource,
            operation: operation,
            measurement: TrafficMeasurement.unknown,
            transferId: id,
            network: network,
            startedAt: startedAt,
            status: status);
      }
      return;
    }
    final now = DateTime.now();
    if (_batch == stats._batch) {
      _fact!['status'] = status.name;
      _fact!['ended_at'] = now.millisecondsSinceEpoch;
    }
    // 早先已写出的分段也要反映最终结果，不重发字节。
    if (_batch != stats._batch || _fact!['ops'] == 0) {
      final day = TrafficStats.dayOf(now);
      final bucket = stats._pending.putIfAbsent(
          (day, scene, direction, sourceKey, songKey),
          () => _PendingDelta(day, scene, direction, sourceKey, songKey));
      bucket.facts.add({
        'finish': true,
        'transfer_id': id,
        'status': status.name,
        'ended_at': now.millisecondsSinceEpoch,
        'ancestors': const []
      });
    }
  }
}

/// 持久化落库回调：把待落库的增量行交给 LocalIndex.trafficUpsert。
typedef TrafficPersistSink = Future<void> Function(
    List<Map<String, dynamic>> rows);

/// 全局流量统计单例。
class TrafficStats {
  TrafficStats._();

  static final TrafficStats instance = TrafficStats._();

  TrafficPersistSink? _persist;
  int _batch = 0;
  final Map<(String, TrafficScene, TrafficDirection, String, String),
      _PendingDelta> _pending = {};
  final Map<TrafficCategory, _Counter> _counters = {
    for (final c in TrafficCategory.values) c: _Counter(),
  };

  /// 本地日 YYYY-MM-DD。
  static String dayOf(DateTime t) => '${t.year.toString().padLeft(4, '0')}-'
      '${t.month.toString().padLeft(2, '0')}-'
      '${t.day.toString().padLeft(2, '0')}';

  Future<NetworkKind> Function() _detectNetwork = NetworkInfo.detect;
  Future<NetworkKind> _networkSample() async {
    try {
      return await _detectNetwork().timeout(const Duration(seconds: 2));
    } catch (_) {
      return NetworkKind.unknown;
    }
  }

  Future<void>? _writing;
  int _generation = 0;

  /// 绑定持久化 sink（由 DirectSourceManager.init 注入）。
  void setPersistence(TrafficPersistSink? sink,
      {Future<NetworkKind> Function()? detectNetwork}) {
    _persist = sink;
    _detectNetwork = detectNetwork ?? NetworkInfo.detect;
  }

  /// 一次性上报。分块流使用 TrafficTransfer，不按 chunk 累加操作次数。
  void add(
    TrafficScene scene,
    int bytes, {
    TrafficDirection direction = TrafficDirection.down,
    String sourceKey = '',
    String songKey = '',
    bool estimated = false,
    int ops = 1,
    TrafficContext? context,
    TrafficMeasurement measurement = TrafficMeasurement.observed,
    TrafficStatus status = TrafficStatus.success,
    TrafficResource? resource,
    TrafficOperation? operation,
    TrafficRoute route = TrafficRoute.direct,
    String provider = '',
    String? transferId,
    DateTime? startedAt,
    NetworkKind? network,
  }) {
    if (bytes < 0 ||
        (bytes == 0 && measurement != TrafficMeasurement.unknown)) {
      return;
    }
    TrafficTransfer(scene,
        direction: direction,
        sourceKey: sourceKey,
        songKey: songKey,
        context: context,
        resource: resource,
        operation: operation,
        measurement: estimated ? TrafficMeasurement.estimated : measurement,
        route: route,
        provider: provider,
        transferId: transferId,
        startedAt: startedAt,
        network: network)
      ..add(bytes, ops: ops)
      ..finish(status);
  }

  int exactBytes(TrafficCategory category) => _counters[category]!.exact;
  int declaredBytes(TrafficCategory category) => _counters[category]!.declared;
  int estimatedBytes(TrafficCategory category) =>
      _counters[category]!.estimated;
  int totalBytes(TrafficCategory category) =>
      exactBytes(category) + declaredBytes(category) + estimatedBytes(category);
  int opsOf(TrafficCategory category) => _counters[category]!.ops;

  /// 输出自上次 flush 以来有增量的分类，落库待写行，并清零待输出计数。
  ///
  /// 返回值完成表示持久化 sink（若已绑定）已结束；无新增量时等待在途写入。
  Future<void> flush({String reason = 'periodic'}) {
    if (_pending.isEmpty) return _writing ?? Future.value();
    final snapshot = _pending.values.toList();
    _pending.clear();
    _batch++;
    final generation = _generation;
    final sink = _persist;
    final previous = _writing;
    Future<void> persist() async {
      if (previous != null) await previous;
      if (generation != _generation) return;
      try {
        await _write(snapshot, reason, sink, generation);
      } catch (e) {
        perfLog('traffic.persistFail', '$e');
      }
    }

    final writing = persist();
    _writing = writing;
    return writing.whenComplete(() {
      if (identical(_writing, writing)) _writing = null;
    });
  }

  Future<void> _write(List<_PendingDelta> snapshot, String reason,
      TrafficPersistSink? sink, int generation) async {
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
            ' ops=${c.ops} total=${total.exact + total.declared}'
            '${total.estimated > 0 ? ' estTotal=${total.estimated}' : ''}'
            ' (${formatBytes(totalBytes(entry.key), minUnit: ByteUnit.b)})',
      );
    }
    if (sink == null) return;
    for (final bucket in snapshot) {
      for (final f in bucket.facts) {
        final network = f['network'];
        if (network is Future<NetworkKind>) {
          f['network'] = (await network).name;
        }
      }
    }
    if (generation != _generation) return;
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
          'facts': d.facts,
        },
    ];
    await sink(rows);
  }

  /// 清空全部计数与待写增量（测试用）。
  void reset() {
    _generation++;
    _batch++;
    _pending.clear();
    for (final c in _counters.values) {
      c.exact = 0;
      c.declared = 0;
      c.estimated = 0;
      c.ops = 0;
    }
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
  TrafficRoute route = TrafficRoute.direct,
  TrafficStatus completed = TrafficStatus.success,
  void Function()? onClosed,
}) {
  final transfer = TrafficTransfer(scene,
      direction: direction,
      sourceKey: sourceKey,
      songKey: songKey,
      route: route,
      measurement: estimated
          ? TrafficMeasurement.estimated
          : TrafficMeasurement.observed);
  // async* 在 await for 等待下一块时不能及时响应取消，尤其是 SSE。
  late StreamSubscription<T> upstream;
  late StreamController<T> output;
  var failed = false;
  output = StreamController<T>(
      sync: true,
      onListen: () {
        upstream = stream.listen((chunk) {
          transfer.add(chunk.length);
          output.add(chunk);
        }, onError: (Object error, StackTrace stack) {
          failed = true;
          output.addError(error, stack);
        }, onDone: () {
          transfer.finish(failed ? TrafficStatus.failed : completed);
          output.close();
        });
      },
      onPause: () => upstream.pause(),
      onResume: () => upstream.resume(),
      onCancel: () {
        transfer
            .finish(failed ? TrafficStatus.failed : TrafficStatus.cancelled);
        try {
          return upstream.cancel();
        } finally {
          onClosed?.call();
        }
      });
  return output.stream;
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
  if (resp.data is ResponseBody) return 0;
  final cl = resp.headers['content-length']?.firstOrNull;
  if (cl != null) {
    final n = int.tryParse(cl);
    if (n != null && n >= 0) return n;
  }
  final data = resp.data;
  if (data == null) return 0;
  if (data is List<int>) return data.length;
  if (data is String) return utf8.encode(data).length;
  try {
    return utf8.encode(jsonEncode(data)).length;
  } catch (_) {
    return 0;
  }
}

/// Dio 流量拦截器。
///
/// - 请求发出时捕获上下文和请求体大小，收到结果时统一标记两方向的状态。
/// - 请求级场景优先，其次为第三方默认场景和路径推断。
/// - `ResponseType.stream`（SSE）在拦截器阶段拿不到字节数，由调用方用
///   [countTrafficStream] 包装响应流单独计数。
class TrafficDioInterceptor extends Interceptor {
  TrafficDioInterceptor(
      {this.scene, this.sourceKey = 'server', this.provider = ''});
  final String provider;
  final _requests =
      Expando<({TrafficContext context, String id, int bytes, DateTime at})>();

  /// 固定场景；为空时自动归类。
  final TrafficScene? scene;

  /// 来源轴取值（主后端 `server`、第三方 `online`）。
  final String sourceKey;

  TrafficScene _sceneOf(RequestOptions options) {
    final extra = options.extra['trafficScene'];
    if (extra is TrafficScene) return extra;
    if (scene == TrafficScene.onlineLyric &&
        TrafficContext.current?.resource == TrafficResource.cover) {
      return TrafficScene.onlineCover;
    }
    return scene ?? classifyApiPath(options.path);
  }

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    _requests[options] = (
      context:
          TrafficContext.current ?? TrafficContext.root(_sceneOf(options).name),
      id: nextTrafficId(),
      bytes: estimateTrafficRequestBodyBytes(options.data),
      at: DateTime.now()
    );
    handler.next(options);
  }

  void _record(
      RequestOptions req, Response<dynamic>? resp, TrafficStatus status) {
    final info = _requests[req];
    if (info == null) return;
    _requests[req] = null;
    final scene = info.context.run(() => _sceneOf(req));
    final op = switch (req.method.toUpperCase()) {
      'GET' => TrafficOperation.read,
      'HEAD' => TrafficOperation.probe,
      _ => TrafficOperation.write,
    };
    void record(int n, TrafficDirection dir, TrafficMeasurement method) {
      TrafficStats.instance.add(scene, n,
          direction: dir,
          sourceKey: sourceKey,
          context: info.context,
          provider: provider,
          operation: op,
          transferId: info.id,
          startedAt: info.at,
          measurement: method,
          status: status);
    }

    if (info.bytes > 0) {
      record(
          info.bytes,
          TrafficDirection.up,
          req.data is FormData
              ? TrafficMeasurement.declared
              : TrafficMeasurement.estimated);
    }
    if (resp?.data is ResponseBody || req.method == 'HEAD') return;
    final n = resp == null ? 0 : estimateTrafficResponseBytes(resp);
    if (n > 0) {
      record(
          n,
          TrafficDirection.down,
          int.tryParse(resp!.headers['content-length']?.firstOrNull ?? '') == n
              ? TrafficMeasurement.declared
              : resp.data is List<int>
                  ? TrafficMeasurement.observed
                  : TrafficMeasurement.estimated);
    } else if (info.bytes == 0 && status != TrafficStatus.success) {
      record(0, TrafficDirection.down, TrafficMeasurement.unknown);
    }
  }

  @override
  void onResponse(
      Response<dynamic> response, ResponseInterceptorHandler handler) {
    _record(
        response.requestOptions,
        response,
        (response.statusCode ?? 0) >= 400
            ? TrafficStatus.failed
            : TrafficStatus.success);
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    _record(
        err.requestOptions,
        err.response,
        err.type == DioExceptionType.cancel
            ? TrafficStatus.cancelled
            : TrafficStatus.failed);
    handler.next(err);
  }
}
