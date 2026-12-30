import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:sqlite3/sqlite3.dart' show Database;

import '../../utils/off_thread.dart';
import '../../utils/play_stats.dart';
import 'db_writer.dart' show openIsolateDatabase;
import 'play_meta_sql.dart';

/// 长活只读查询 isolate：把歌曲权重/播放统计的批量 SQL 从 UI isolate 移出。
///
/// 主读连接（`LocalIndex._db`）上的 `playMetasOf/playFactorsOf/playSecsOf`
/// 都是 **同步 FFI**，列表预热一次会扫数千行。这里让 worker 自己持有一条
/// sqlite 只读连接（复用 [openIsolateDatabase] 的 OHOS override 注入），
/// UI isolate 只收发批量结果。
///
/// 测试环境默认内联（见 [inline]），调用方应回退到本地同步查询。
class IndexReadWorker {
  IndexReadWorker._();

  static final IndexReadWorker instance = IndexReadWorker._();

  static const bool _forceInline = bool.fromEnvironment('OFF_THREAD_DIRECT');

  bool get inline =>
      _forceInline ||
      (!forceOffThreadIsolateInTests &&
          Platform.environment.containsKey('FLUTTER_TEST'));

  SendPort? _cmd;
  ReceivePort? _from;
  Isolate? _isolate;
  String? _path;
  Future<void>? _starting;
  int _seq = 0;
  final Map<int, Completer<Object?>> _pending = {};

  Future<Map<String, PlayMetaRow>> playMetas(
          String path, String sourceKey, Iterable<String> refs) async =>
      await _request(path, 'playMetas', sourceKey, refs.toSet().toList())
          as Map<String, PlayMetaRow>;

  Future<Map<String, double>> playFactors(
          String path, String sourceKey, Iterable<String> refs) async =>
      await _request(path, 'playFactors', sourceKey, refs.toSet().toList())
          as Map<String, double>;

  Future<Map<String, int>> playSecs(
          String path, String sourceKey, Iterable<String> refs) async =>
      await _request(path, 'playSecs', sourceKey, refs.toSet().toList())
          as Map<String, int>;

  /// 播放统计原始计数（开播/跳过/完播/点播完播）。
  Future<Map<String, PlayCounters>> playCounters(
          String path, String sourceKey, Iterable<String> refs) async =>
      await _request(path, 'playCounters', sourceKey, refs.toSet().toList())
          as Map<String, PlayCounters>;

  /// 长期平均/中位进度（百分比，只有有样本的歌在结果里）。
  Future<Map<String, PlayProgressPercents>> playProgressStats(
          String path, String sourceKey, Iterable<String> refs) async =>
      await _request(
              path, 'playProgressStats', sourceKey, refs.toSet().toList())
          as Map<String, PlayProgressPercents>;

  Future<Map<String, ({double factor, bool frozen})>> playWeightRows(
          String path, String sourceKey, Iterable<String> refs) async =>
      await _request(path, 'playWeightRows', sourceKey, refs.toSet().toList())
          as Map<String, ({double factor, bool frozen})>;

  /// 抽样权重行 + `play_sec` / 收藏 / 播放统计计数（未播增益 + 表现调权共用）。
  Future<
          Map<
              String,
              ({
                double factor,
                bool frozen,
                bool favorite,
                int playSec,
                PlayCounters counters,
              })>>
      playWeightStateRows(
              String path, String sourceKey, Iterable<String> refs) async =>
          await _request(
                  path, 'playWeightStateRows', sourceKey, refs.toSet().toList())
              as Map<
                  String,
                  ({
                    double factor,
                    bool frozen,
                    bool favorite,
                    int playSec,
                    PlayCounters counters,
                  })>;

  Future<Object?> _request(
      String path, String op, String sourceKey, List<String> refs) async {
    if (refs.isEmpty) return const {};
    await _ensureStarted(path);
    final port = _cmd;
    if (port == null) throw StateError('read worker unavailable');
    final id = ++_seq;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    port.send({'id': id, 'op': op, 'sourceKey': sourceKey, 'refs': refs});
    try {
      return await completer.future.timeout(const Duration(seconds: 15));
    } on TimeoutException {
      _pending.remove(id);
      _reset();
      rethrow;
    }
  }

  Future<void> _ensureStarted(String path) {
    if (_cmd != null && _path == path) return Future<void>.value();
    final existing = _starting;
    if (existing != null && _path == path) return existing;
    final starting = _start(path);
    _starting = starting;
    starting.whenComplete(() {
      if (identical(_starting, starting)) _starting = null;
    });
    return starting;
  }

  Future<void> _start(String path) async {
    _reset();
    _path = path;
    final from = ReceivePort();
    _from = from;
    final isolate = await Isolate.spawn(
      _readWorkerEntry,
      [from.sendPort, path],
      debugName: 'local-index-read-worker',
    );
    _isolate = isolate;
    final ready = Completer<SendPort>();
    from.listen((message) {
      if (message is SendPort) {
        if (!ready.isCompleted) ready.complete(message);
        return;
      }
      if (message is! Map) return;
      if (message['type'] == 'ready') {
        if (message['ok'] == true) {
          // ready 只表示订阅建立成功；SendPort 已在上一条消息给出。
        } else if (!ready.isCompleted) {
          ready.completeError(StateError('${message['error']}'));
        }
        return;
      }
      final id = message['id'];
      if (id is! int) return;
      final completer = _pending.remove(id);
      if (completer == null) return;
      if (message['ok'] == true) {
        completer.complete(message['result']);
      } else {
        completer.completeError(StateError('${message['error']}'));
      }
    }, onError: (Object error) {
      if (!ready.isCompleted) ready.completeError(error);
      _failAll(error);
    }, onDone: _reset);
    _cmd = await ready.future.timeout(const Duration(seconds: 10));
  }

  void _failAll(Object error) {
    for (final completer in _pending.values) {
      if (!completer.isCompleted) completer.completeError(error);
    }
    _pending.clear();
  }

  void _reset() {
    _cmd = null;
    _path = null;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _from?.close();
    _from = null;
  }
}

void _readWorkerEntry(List<Object?> args) {
  final main = args[0] as SendPort;
  final path = args[1] as String;
  final receive = ReceivePort();
  main.send(receive.sendPort);

  Database? db;
  try {
    db = openIsolateDatabase(path);
    main.send({'type': 'ready', 'ok': true});
  } catch (e) {
    main.send({'type': 'ready', 'ok': false, 'error': '$e'});
    receive.close();
    return;
  }

  receive.listen((message) {
    if (message is! Map) return;
    final id = message['id'];
    final reply = <String, Object?>{'id': id};
    try {
      final sourceKey = message['sourceKey'] as String;
      final refs = (message['refs'] as List).cast<String>();
      switch (message['op']) {
        case 'playMetas':
          reply['result'] = playMetasOfDb(db!, sourceKey, refs);
        case 'playFactors':
          reply['result'] = playFactorsOfDb(db!, sourceKey, refs);
        case 'playSecs':
          reply['result'] = playSecsOfDb(db!, sourceKey, refs);
        case 'playCounters':
          reply['result'] = playCountersOfDb(db!, sourceKey, refs);
        case 'playProgressStats':
          reply['result'] = playProgressStatsOfDb(db!, sourceKey, refs);
        case 'playWeightRows':
          reply['result'] = playWeightRowsOfDb(db!, sourceKey, refs);
        case 'playWeightStateRows':
          reply['result'] = playWeightStateRowsOfDb(db!, sourceKey, refs);
        default:
          reply['result'] = null;
      }
      reply['ok'] = true;
    } catch (e) {
      reply['ok'] = false;
      reply['error'] = '$e';
    }
    main.send(reply);
  });
}
