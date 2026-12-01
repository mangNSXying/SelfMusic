import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../../utils/off_thread.dart';
import 'audio_metadata.dart';

/// 长活元数据解析 worker：把音频标签解析与内嵌封面解码移出 UI isolate。
///
/// 背景：`parseAudioHead/parseAudioTail` 是纯 Dart 同步解析，大内嵌封面时
/// 单次同步块可达数百毫秒到数秒（历史上 6.1s）。这里复用长活 isolate + 请求
/// 应答模式，主 isolate 只负责按范围读字节（异步 IO），解析全部在 worker。
///
/// 注意：
/// - 只传输 `Uint8List` / `AudioMeta`；不涉及插件与 `dart:ui`；
/// - 测试环境默认内联（与 [runOffThread] 同口径），避免 FakeAsync 下等不到回包；
/// - 请求带超时；worker 失联后自动重建。
class MetaParseWorker implements AudioMetaParser {
  MetaParseWorker._();

  static final MetaParseWorker instance = MetaParseWorker._();

  static const bool _forceInline = bool.fromEnvironment('OFF_THREAD_DIRECT');

  bool get _inline =>
      _forceInline ||
      (!forceOffThreadIsolateInTests &&
          Platform.environment.containsKey('FLUTTER_TEST'));

  SendPort? _cmd;
  ReceivePort? _from;
  Isolate? _isolate;
  Future<void>? _starting;
  int _seq = 0;
  final Map<int, Completer<Object?>> _pending = {};

  @override
  bool get defersCoverDecode => false;

  @override
  Future<AudioMeta?> parseHead(Uint8List head, String format, int fileSize,
      {required bool deferCoverDecode}) async {
    return await _request('parseHead', {
      'head': head,
      'format': format,
      'fileSize': fileSize,
      'defer': deferCoverDecode,
    }) as AudioMeta?;
  }

  @override
  Future<int?> coverHint(Uint8List head, String format) async {
    return await _request('coverHint', {
      'head': head,
      'format': format,
    }) as int?;
  }

  @override
  Future<AudioMeta?> parseTail(
      Uint8List tail, String format, int fileSize, AudioMeta? headMeta) async {
    return await _request('parseTail', {
      'tail': tail,
      'format': format,
      'fileSize': fileSize,
      'headMeta': headMeta,
    }) as AudioMeta?;
  }

  /// worker 不延迟封面解码，此方法仅为接口完整性保留。
  @override
  Future<void> finalizeCover(AudioMeta meta) async {
    finalizePendingCover(meta);
  }

  Future<Object?> _request(String op, Map<String, Object?> args) async {
    if (_inline) return _handleOp(op, args);
    try {
      await _ensureStarted();
    } catch (_) {
      // worker 起不来：退化为同步解析（宁慢不挂）。
      return _handleOp(op, args);
    }
    final port = _cmd;
    if (port == null) return _handleOp(op, args);
    final id = ++_seq;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    port.send({'id': id, 'op': op, ...args});
    try {
      return await completer.future.timeout(const Duration(seconds: 20));
    } on TimeoutException {
      _pending.remove(id);
      _reset();
      rethrow;
    }
  }

  Future<void> _ensureStarted() {
    final existing = _starting;
    if (existing != null) return existing;
    final starting = _start();
    _starting = starting;
    starting.whenComplete(() {
      if (identical(_starting, starting)) _starting = null;
    });
    return starting;
  }

  Future<void> _start() async {
    _reset();
    final from = ReceivePort();
    _from = from;
    final isolate = await Isolate.spawn(
      _metaWorkerEntry,
      from.sendPort,
      debugName: 'lyrics-meta-parse-worker',
    );
    _isolate = isolate;
    final ready = Completer<SendPort>();
    from.listen((message) {
      if (message is SendPort) {
        if (!ready.isCompleted) ready.complete(message);
        return;
      }
      if (message is! Map) return;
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
    }, onDone: () {
      _reset();
    });
    _cmd = await ready.future.timeout(const Duration(seconds: 5));
  }

  void _failAll(Object error) {
    for (final completer in _pending.values) {
      if (!completer.isCompleted) completer.completeError(error);
    }
    _pending.clear();
  }

  void _reset() {
    _cmd = null;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _from?.close();
    _from = null;
  }
}

void _metaWorkerEntry(SendPort main) {
  final receive = ReceivePort();
  main.send(receive.sendPort);
  receive.listen((message) {
    if (message is! Map) return;
    final id = message['id'];
    final reply = <String, Object?>{'id': id};
    try {
      reply['result'] =
          _handleOp(message['op'] as String? ?? '', message.cast<String, Object?>());
      reply['ok'] = true;
    } catch (e) {
      reply['ok'] = false;
      reply['error'] = '$e';
    }
    main.send(reply);
  });
}

Object? _handleOp(String op, Map<String, Object?> args) {
  switch (op) {
    case 'parseHead':
      return parseAudioHead(
        args['head'] as Uint8List,
        args['format'] as String,
        args['fileSize'] as int,
        deferCoverDecode: args['defer'] as bool? ?? false,
      );
    case 'coverHint':
      return coverReadHint(args['head'] as Uint8List, args['format'] as String);
    case 'parseTail':
      return parseAudioTail(
        args['tail'] as Uint8List,
        args['format'] as String,
        args['fileSize'] as int,
        headMeta: args['headMeta'] as AudioMeta?,
      );
    default:
      return null;
  }
}
