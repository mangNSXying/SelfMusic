import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// 桌面歌词埋点输出。
///
/// 用于分析「点击后要等一会儿」这类卡顿：Dart 侧记录操作分发、帧调度、
/// 光栅化与通道往返；原生侧（Windows/Linux）记录点击/悬停与原生方法耗时，
/// 两边都用 epoch 微秒时间戳，便于对齐到同一条时间线。
///
/// 默认关闭。开启方式（运行时环境变量，Dart 与原生都会读取）：
///   PowerShell:  $env:SELFMUSIC_LYRICS_TRACE=1
///   bash:        SELFMUSIC_LYRICS_TRACE=1 ./selfmusic
/// 也可在构建时传 `--dart-define=LYRICS_TRACE=true`（仅 Dart 侧）。
///
/// 输出位置：
/// - Dart：系统临时目录下的 `selfmusic-lyrics-trace.log`（同时 debugPrint）
/// - 原生：系统临时目录下的 `selfmusic-lyrics-native-trace.log`
class LyricsTrace {
  LyricsTrace._();

  /// 是否启用埋点。环境变量优先在运行时决定，便于线上包直接采集。
  static final bool enabled = _resolveEnabled();

  static bool _resolveEnabled() {
    if (const bool.fromEnvironment('LYRICS_TRACE', defaultValue: false)) {
      return true;
    }
    try {
      return Platform.environment['SELFMUSIC_LYRICS_TRACE'] == '1';
    } catch (_) {
      return false;
    }
  }

  static IOSink? _sink;
  static Timer? _flushTimer;
  static bool _sinkFailed = false;

  /// 当前 epoch 微秒（与原生 `system_clock` 同口径）。
  static int nowUs() => DateTime.now().microsecondsSinceEpoch;

  /// 记录一个瞬时事件。
  static void event(String name, {Map<String, Object?>? fields, int? epochUs}) {
    if (!enabled) return;
    _write(epochUs ?? nowUs(), name, fields);
  }

  /// 记录一个耗时事件；[startUs] 由 [nowUs] 取得。
  static void elapsed(
    String name,
    int startUs, {
    Map<String, Object?>? fields,
  }) {
    if (!enabled) return;
    final now = nowUs();
    final merged = <String, Object?>{'dur_us': now - startUs};
    if (fields != null) merged.addAll(fields);
    _write(now, name, merged);
  }

  static void _write(int epochUs, String name, Map<String, Object?>? fields) {
    final buffer = StringBuffer('[lyrics-trace] ')
      ..write(epochUs)
      ..write(' ')
      ..write(name);
    if (fields != null) {
      fields.forEach((key, value) {
        if (value == null) return;
        buffer
          ..write(' ')
          ..write(key)
          ..write('=')
          ..write(value);
      });
    }
    final line = buffer.toString();
    debugPrint(line);
    _writeFile(line);
  }

  static void _writeFile(String line) {
    if (_sinkFailed) return;
    try {
      final sink = _sink ??= _openSink();
      if (sink == null) return;
      sink.writeln(line);
      _flushTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        final current = _sink;
        if (current != null) unawaited(current.flush());
      });
    } catch (_) {
      _sinkFailed = true;
    }
  }

  static IOSink? _openSink() {
    try {
      final file = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}'
        'selfmusic-lyrics-trace.log',
      );
      final sink = file.openWrite(mode: FileMode.append);
      sink.writeln(
        '# selfmusic lyrics dart trace start ${nowUs()} '
        '(pid=$pid)',
      );
      sink.flush();
      return sink;
    } catch (_) {
      _sinkFailed = true;
      return null;
    }
  }
}
