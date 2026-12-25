import 'dart:async';
import 'dart:isolate';

import '../../services/traffic_stats.dart';

/// 扫描 worker 通过进度口回传的流量增量（PROPFIND 响应体等），
/// 由主 isolate 的 [runScan] 计入流量统计。
class ScanTraffic {
  final int bytes;
  final String sourceKey;
  final TrafficStatus status;
  const ScanTraffic(this.bytes, this.sourceKey, this.status);
}

/// 扫描进度事件（worker → 主 isolate）。
class ScanProgress {
  /// 已处理（探测）数量；[listing] 阶段为 0。
  final int done;

  /// 本阶段总数；未知（列表阶段）为 0。
  final int total;

  /// 是否仍在枚举（本地目录 / PROPFIND 树），探测尚未开始。
  final bool listing;
  const ScanProgress(
      {required this.done, required this.total, this.listing = false});

  /// 进度比例；枚举阶段或未知总量时 null（UI 转不确定态）。
  double? get value => listing || total <= 0 ? null : done / total;
}

/// 取消令牌：主 isolate 持有，`cancel()` 后把信号转发给扫描 worker。
class ScanToken {
  final ReceivePort _wire = ReceivePort();
  bool _cancelled = false;

  bool get cancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    try {
      _wire.sendPort.send(null);
    } catch (_) {}
  }

  /// 主 isolate 侧收到的底层事件（供 runScan 转发到 worker）。
  Stream get events => _wire;

  void close() => _wire.close();
}

/// 在独立 [Isolate.spawn] 中运行 [entry]，支持流式进度上报与取消。
///
/// [entry] 收到 `Map<String, Object?>`，含 `params`（调用方参数）、`send`（SendPort，
/// 结果）、`progress`（SendPort，进度）。worker 契约：
/// 1. 先向 `send` 回发握手 `{'__cancel__': SendPort}`（worker 的取消监听口）；
/// 2. 探测期间可向 `progress` 发 [ScanProgress]；
/// 3. 结束向 `send` 发最终结果 `R`；
/// 4. 失败向 `send` 发 `{'__error__': <异常 toString>}`，主 isolate 侧转抛
///    [ScanWorkerException]——worker 必须自行 catch，否则带 uncaught error
///    死掉后主 isolate 只能干等 [timeout] 超时（曾实测挂 10 分钟）。
///
/// 主 isolate 在握手后把 [ScanToken] 的取消事件转发到 worker；扫描超时抛
/// [TimeoutException]。worker 结束或超时后必定 kill，不留孤儿 isolate。
Future<R> runScan<R>({
  required void Function(Map<String, Object?> msg) entry,
  required Map<String, Object?> params,
  ScanToken? token,
  void Function(ScanProgress)? onProgress,
  Duration timeout = const Duration(minutes: 10),
}) async {
  final resultPort = ReceivePort();
  final progressPort = ReceivePort();
  final isolate = await Isolate.spawn(entry, <String, Object?>{
    'params': params,
    'send': resultPort.sendPort,
    'progress': progressPort.sendPort,
  });

  SendPort? workerCancel;
  final done = Completer<(bool, Object?)>();
  resultPort.listen((msg) {
    if (msg is Map && msg['__cancel__'] is SendPort) {
      workerCancel = msg['__cancel__'] as SendPort;
      if (token != null && token.cancelled) {
        // 握手前已取消：立即转发。
        try {
          workerCancel!.send(null);
        } catch (_) {}
      }
      return;
    }
    // worker 侧异常以 {'__error__'} 回传：转抛 ScanWorkerException，避免
    // worker 带 uncaught error 死掉后这里干等 10 分钟超时。
    if (msg is Map && msg['__error__'] is String) {
      if (!done.isCompleted) done.complete((false, msg['__error__']));
      return;
    }
    if (!done.isCompleted) done.complete((true, msg));
  });

  StreamSubscription<dynamic>? tokenSub;
  if (token != null) {
    tokenSub = token.events.listen((_) {
      final wc = workerCancel;
      if (wc != null) {
        try {
          wc.send(null);
        } catch (_) {}
      }
    });
  }

  final scan = TrafficContext.current ?? TrafficContext.root('scan', purpose: TrafficPurpose.scan);
  final progressSub = progressPort.listen((p) {
    if (p is ScanTraffic) {
      TrafficStats.instance.add(TrafficScene.propfind, p.bytes,
          sourceKey: p.sourceKey, context: scan, status: p.status,
          measurement: p.bytes > 0 ? TrafficMeasurement.observed : TrafficMeasurement.unknown);
      return;
    }
    if (p is ScanProgress && onProgress != null) onProgress(p);
  });

  try {
    final res = await done.future.timeout(timeout);
    if (!res.$1) throw ScanWorkerException(res.$2 as String);
    return res.$2 as R;
  } finally {
    await tokenSub?.cancel();
    await progressSub.cancel();
    resultPort.close();
    progressPort.close();
    token?.close();
    isolate.kill(priority: Isolate.immediate);
  }
}

/// worker 入口骨架的扫描体：参数 + 进度出口 + 取消检查。
typedef ScanWalkBody<T> = Future<List<T>> Function(
  Map<String, Object?> params,
  void Function(ScanProgress) progress,
  bool Function() isCancelled,
);

/// worker 入口骨架：取消握手 → 执行 [body] → 结果/错误回传 → 关闭取消口。
///
/// [body] 在 worker isolate 内创建（不跨 isolate 传递），入口本身仍是顶层函数，
/// 满足 `Isolate.spawn` 的要求。
void runScanEntry<T>(Map<String, Object?> msg, ScanWalkBody<T> body) async {
  final params = msg['params']! as Map<String, Object?>;
  final send = msg['send']! as SendPort;
  final progress = msg['progress']! as SendPort;
  final cancelReq = ReceivePort();
  send.send({'__cancel__': cancelReq.sendPort});
  var cancelled = false;
  cancelReq.listen((_) => cancelled = true);
  try {
    final out = await body(params, (p) => progress.send(p), () => cancelled);
    send.send(out);
  } catch (e) {
    // 隔离内异常以 {'__error__'} 回传主 isolate 转抛：worker 必须自行 catch，
    // 否则带 uncaught error 死掉后 runScan 干等 10 分钟超时。
    send.send({'__error__': e.toString()});
  } finally {
    cancelReq.close();
  }
}

/// worker isolate 内抛出的异常以字符串回传后在主 isolate 侧重建的载体：
/// toString 只含原始消息（UI 直接展示，不带 StateError/Exception 前缀）。
class ScanWorkerException implements Exception {
  final String message;
  const ScanWorkerException(this.message);

  @override
  String toString() => message;
}
