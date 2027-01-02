import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import 'monotonic_clock.dart';
import 'playback_latency_context.dart';
import 'playback_latency_probe.dart';

/// 采样器每次读取的播放器状态（由 PlayerProvider 提供，只包含无敏感信息字段）。
class PlaybackLatencySampleState {
  const PlaybackLatencySampleState({
    required this.player,
    required this.generation,
    required this.nativePosMs,
    required this.nativeAgeMs,
    required this.syncPosMs,
    required this.routeKind,
    required this.engine,
    required this.speed,
    required this.state,
    required this.playing,
  });

  final AudioPlayer player;
  final int generation;

  /// 最近一次平台原生位置事件里的播放位置（已换算到绝对时间轴）。
  final int nativePosMs;

  /// 距最近一次原生位置事件的毫秒数；尚未收到时为 null。
  final int? nativeAgeMs;

  /// 齐播控制用的当前位置（原生位置 + 单调时钟外推，绝对时间轴）。
  final int syncPosMs;
  final String routeKind;
  final String engine;
  final double speed;
  final String state;
  final bool playing;
}

class _PendingCommand {
  _PendingCommand({
    required this.cmdId,
    required this.type,
    required this.startMonoMs,
    required this.targetMs,
    required this.startPosMs,
    required this.ackTimeoutMs,
  });

  final int cmdId;
  final String type;
  final int startMonoMs;
  final int? targetMs;
  final int? startPosMs;
  final int ackTimeoutMs;
  bool acked = false;
}

/// 播放输出延迟诊断日志器（Stage 1）。
///
/// 统一输出 `[latency] ev=cmd|firstpos|sample|summary key=value ...` 单行日志，
/// 经 `debugPrint` 进入 LogBuffer。日志字段只包含路由类别/引擎/格式/设备类别
/// 等诊断信息，不记录 URL、请求头、签名或凭据。
class PlaybackLatencyLogger {
  PlaybackLatencyLogger({
    required this.probe,
    required this.sampleStateReader,
    int Function()? monoMs,
    void Function(String line)? logSink,
    this.burstDurationMs = 2000,
    this.tickIntervalMs = 250,
    this.burstIntervalMs = 250,
    this.normalSampleIntervalMs = 5000,
    this.summaryIntervalMs = 30000,
    this.probeRefreshIntervalMs = 1000,
    this.defaultAckTimeoutMs = 1500,
    this.sampleBucketCapacity = 10,
    this.sampleRefillPerSecond = 0.5,
  })  : _monoMs = monoMs ?? (() => PlaybackLatencyMonotonic.nowMs),
        _logSink = logSink ?? ((line) => debugPrint(line)) {
    _sampleTokens = sampleBucketCapacity.toDouble();
    _lastTokenMono = _monoMs();
  }

  final OutputLatencyProbe probe;
  final PlaybackLatencySampleState? Function()? sampleStateReader;
  final int Function() _monoMs;
  final void Function(String line) _logSink;

  final int burstDurationMs;
  final int tickIntervalMs;
  final int burstIntervalMs;
  final int normalSampleIntervalMs;
  final int summaryIntervalMs;
  final int probeRefreshIntervalMs;
  final int defaultAckTimeoutMs;
  final int sampleBucketCapacity;
  final double sampleRefillPerSecond;

  PlaybackLatencyClockSnapshot Function()? _clockReader;
  PlaybackLatencyGroupContext? Function()? _groupReader;
  void Function(ProbeSnapshot snapshot, PlaybackLatencySampleState state)?
      _snapshotListener;

  int _cmdSeq = 0;
  int _lastCmdId = 0;

  _PendingCommand? _pending;
  Timer? _pendingTimeoutTimer;

  Timer? _tickTimer;
  bool _tickBusy = false;
  bool _samplingActive = false;

  Timer? _burstStopTimer;
  int _burstUntilMono = -1;
  int? _lastSampleEmitMono;
  int? _lastProbeSampleMono;
  int? _summaryWindowStartMono;

  double _sampleTokens = 0;
  int _lastTokenMono = 0;

  final List<double> _outLatSamples = <double>[];
  final List<int> _firstPosAcks = <int>[];
  int _firstPosTimeouts = 0;
  int _droppedSamples = 0;

  bool _disposed = false;

  /// 注入控制层时钟与齐播上下文（控制代理构造时调用；不注入时日志仍可用，
  /// 但时钟来源为墙钟、没有 session 上下文）。
  void attachContext({
    PlaybackLatencyClockSnapshot Function()? clockReader,
    PlaybackLatencyGroupContext? Function()? groupReader,
  }) {
    if (clockReader != null) _clockReader = clockReader;
    if (groupReader != null) _groupReader = groupReader;
  }

  /// 只读订阅每次探针快照（复用采样器的 1Hz 探针，不额外发起探测）。
  /// 控制层用它做齐播输出延迟校准；回调异常不得影响日志与播放。
  void attachProbeSnapshotListener(
    void Function(ProbeSnapshot snapshot, PlaybackLatencySampleState state)?
        listener,
  ) {
    _snapshotListener = listener;
  }

  PlaybackLatencySampleState? _readState() {
    try {
      return sampleStateReader?.call();
    } catch (_) {
      return null;
    }
  }

  PlaybackLatencyGroupContext? _readGroup() {
    try {
      return _groupReader?.call();
    } catch (_) {
      return null;
    }
  }

  PlaybackLatencyClockSnapshot _readClock(int monoNow) {
    try {
      return _clockReader?.call() ??
          PlaybackLatencyClockSnapshot.wall(monoNow);
    } catch (_) {
      return PlaybackLatencyClockSnapshot.wall(monoNow);
    }
  }

  Future<void> _probeCall(Future<void> Function() action) async {
    try {
      await action();
    } catch (e) {
      debugPrint('[latency] probe op failed: ${e.runtimeType}');
    }
  }

  Future<ProbeSnapshot> _safeSnapshot(PlaybackLatencySampleState state) async {
    try {
      return await probe
          .snapshot(state.player)
          .timeout(const Duration(milliseconds: 1000));
    } catch (_) {
      return ProbeSnapshot.unknown(
        method: 'probe_exception',
        reason: 'probe_exception',
      );
    }
  }

  /// 记录一个命令入口，返回自增 cmdId。命令日志立即输出。
  int recordCommand({
    required String type,
    required String source,
    int? targetMs,
    double? rate,
    String? routeOverride,
    bool expectAck = true,
    bool startBurst = true,
    int? ackTimeoutMs,
  }) {
    if (_disposed) return _lastCmdId;
    final now = _monoMs();
    if (expectAck && _pending != null) {
      _finishPendingTimeout('superseded');
    }

    final cmdId = ++_cmdSeq;
    _lastCmdId = cmdId;
    final state = _readState();

    final fields = <String, Object?>{
      'ev': 'cmd',
      'cmdId': cmdId,
      'type': type,
      'src': source,
    };
    if (targetMs != null) fields['targetMs'] = targetMs;
    if (rate != null) fields['rate'] = rate;
    final route = routeOverride ?? state?.routeKind;
    if (route != null) fields['route'] = route;
    if (state != null) {
      fields['engine'] = state.engine;
      fields['gen'] = state.generation;
      fields['speed'] = state.speed;
      fields['state'] = state.state;
      fields['playing'] = state.playing ? 1 : 0;
    }
    _emit(fields, monoNow: now);

    if (expectAck) {
      final timeout = ackTimeoutMs ?? defaultAckTimeoutMs;
      final pending = _PendingCommand(
        cmdId: cmdId,
        type: type,
        startMonoMs: now,
        targetMs: targetMs,
        startPosMs: state?.nativePosMs ?? state?.syncPosMs,
        ackTimeoutMs: timeout,
      );
      _pending = pending;
      if (_samplingActive) _armPendingTimeout(pending);
    }

    if (startBurst && _samplingActive) {
      _beginBurst(now, openWindow: true);
    }
    return cmdId;
  }

  void _armPendingTimeout(_PendingCommand pending) {
    _pendingTimeoutTimer?.cancel();
    final elapsed = _monoMs() - pending.startMonoMs;
    var remaining = pending.ackTimeoutMs - elapsed;
    if (remaining < 0) remaining = 0;
    _pendingTimeoutTimer = Timer(Duration(milliseconds: remaining), () {
      if (_disposed || !identical(_pending, pending) || pending.acked) return;
      _pending = null;
      _pendingTimeoutTimer = null;
      _emitFirstPos(
        pending,
        posMs: null,
        timeout: true,
        reason: 'timeout',
        monoNow: _monoMs(),
      );
      _firstPosTimeouts++;
    });
  }

  /// 收到原生位置回调：完成当前命令的 firstpos 关联（每个命令至多一次）。
  void onNativePosition(int positionMs) {
    if (_disposed) return;
    final pending = _pending;
    if (pending == null || pending.acked) return;
    pending.acked = true;
    _pending = null;
    _pendingTimeoutTimer?.cancel();
    _pendingTimeoutTimer = null;
    final now = _monoMs();
    final ackMs = now - pending.startMonoMs;
    final deltaMs =
        pending.targetMs == null ? null : positionMs - pending.targetMs!;
    final advanced =
        pending.startPosMs == null ? null : positionMs > pending.startPosMs!;
    _emitFirstPos(
      pending,
      posMs: positionMs,
      ackMs: ackMs,
      deltaMs: deltaMs,
      advanced: advanced,
      timeout: false,
      monoNow: now,
    );
    _firstPosAcks.add(ackMs);
  }

  /// 会话切换：作废旧命令关联/探针与采样状态，输出 session 命令行；新会话
  /// 的采样由后续 [onSamplingChanged] 重新开启。
  void onSessionChanged({
    required int generation,
    String reason = 'switch',
  }) {
    if (_disposed) return;
    final now = _monoMs();
    if (_pending != null) _finishPendingTimeout('session_changed');
    final cmdId = ++_cmdSeq;
    _lastCmdId = cmdId;
    final state = _readState();
    final fields = <String, Object?>{
      'ev': 'cmd',
      'cmdId': cmdId,
      'type': 'session',
      'src': 'lifecycle',
      'reason': reason,
      'gen': generation,
      if (state != null) 'route': state.routeKind,
      if (state != null) 'engine': state.engine,
    };
    _emit(fields, monoNow: now);
    _stopSamplingInternal(resetProbe: true, resetStats: true);
  }

  /// 播放态变化：仅在「有曲目且实际播放」时采样；暂停/停止立即停表并作废探针。
  void onSamplingChanged({required bool active}) {
    if (_disposed) return;
    if (!active) {
      if (_samplingActive || _tickTimer != null) {
        _stopSamplingInternal(resetProbe: true, resetStats: true);
      }
      return;
    }
    if (_samplingActive && _tickTimer != null) return;
    _samplingActive = true;
    final now = _monoMs();
    _summaryWindowStartMono = now;
    _lastProbeSampleMono = null;
    _lastSampleEmitMono = now;
    _ensureTickTimer();
    _beginBurst(now, openWindow: true);
    final pending = _pending;
    if (pending != null && !pending.acked) _armPendingTimeout(pending);
  }

  void _ensureTickTimer() {
    _tickTimer ??= Timer.periodic(
      Duration(milliseconds: tickIntervalMs),
      (_) => unawaited(_tick()),
    );
  }

  void _beginBurst(int now, {required bool openWindow}) {
    _burstUntilMono = now + burstDurationMs;
    // 下一拍即满足突发输出间隔，尽快产出命令后的第一条样本。
    _lastSampleEmitMono = now - burstIntervalMs;
    _burstStopTimer?.cancel();
    _burstStopTimer = Timer(Duration(milliseconds: burstDurationMs), () {
      _burstStopTimer = null;
      _burstUntilMono = -1;
      unawaited(_probeCall(
        () => _samplingActive
            ? probe.stopDiagnosticWindow()
            : probe.resetSession(),
      ));
    });
    if (!openWindow) return;
    final state = _readState();
    if (state != null) {
      unawaited(_probeCall(() => probe.startDiagnosticWindow(state.player)));
    }
  }

  void _stopSamplingInternal({
    required bool resetProbe,
    required bool resetStats,
  }) {
    _samplingActive = false;
    _tickTimer?.cancel();
    _tickTimer = null;
    _burstStopTimer?.cancel();
    _burstStopTimer = null;
    _pendingTimeoutTimer?.cancel();
    _pendingTimeoutTimer = null;
    _burstUntilMono = -1;
    _lastSampleEmitMono = null;
    _lastProbeSampleMono = null;
    _summaryWindowStartMono = null;
    if (resetStats) _resetStats();
    if (resetProbe) {
      unawaited(_probeCall(() => probe.resetSession()));
    }
  }

  void _resetStats() {
    _outLatSamples.clear();
    _firstPosAcks.clear();
    _firstPosTimeouts = 0;
    _droppedSamples = 0;
  }

  void _finishPendingTimeout(String reason) {
    final pending = _pending;
    if (pending == null) return;
    _pending = null;
    _pendingTimeoutTimer?.cancel();
    _pendingTimeoutTimer = null;
    if (pending.acked) return;
    _emitFirstPos(
      pending,
      posMs: null,
      timeout: true,
      reason: reason,
      monoNow: _monoMs(),
    );
    _firstPosTimeouts++;
  }

  Future<void> _tick() async {
    if (_disposed || !_samplingActive || _tickBusy) return;
    final initial = _readState();
    if (initial == null) {
      _stopSamplingInternal(resetProbe: true, resetStats: true);
      return;
    }
    _tickBusy = true;
    try {
      final now = _monoMs();
      final inBurst = _burstUntilMono >= 0 && now <= _burstUntilMono;
      final dueBurst = inBurst &&
          (_lastSampleEmitMono == null ||
              now - _lastSampleEmitMono! >= burstIntervalMs);
      final dueNormal = !inBurst &&
          (_lastSampleEmitMono == null ||
              now - _lastSampleEmitMono! >= normalSampleIntervalMs);
      final dueOutput = dueBurst || dueNormal;
      final summaryStart = _summaryWindowStartMono;
      final dueSummary =
          summaryStart != null && now - summaryStart >= summaryIntervalMs;
      final dueProbe = inBurst ||
          dueOutput ||
          dueSummary ||
          _lastProbeSampleMono == null ||
          now - _lastProbeSampleMono! >= probeRefreshIntervalMs;

      ProbeSnapshot? snapshot;
      if (dueProbe) {
        snapshot = await _safeSnapshot(initial);
        if (_disposed || !_samplingActive) return;
        final afterProbe = _readState();
        if (afterProbe == null || afterProbe.generation != initial.generation) {
          return;
        }
        _lastProbeSampleMono = now;
        final listener = _snapshotListener;
        if (listener != null) {
          try {
            listener(snapshot, initial);
          } catch (_) {
            // 控制层校准订阅异常不能影响日志与播放。
          }
        }
        if (snapshot.hasEstimate) {
          final lat = snapshot.outLatMs!;
          if (lat.isFinite && lat >= -250 && lat <= 30000) {
            _outLatSamples.add(lat);
          }
        }
      }

      if (_disposed || !_samplingActive) return;
      final state = _readState();
      if (state == null || state.generation != initial.generation) return;
      final nowAfter = _monoMs();

      if (dueOutput) {
        if (_consumeSampleToken(nowAfter)) {
          _emitSample(
            cmdId: _lastCmdId,
            state: state,
            snapshot: snapshot,
            monoNow: nowAfter,
          );
        } else {
          _droppedSamples++;
        }
        _lastSampleEmitMono = nowAfter;
      }

      if (dueSummary) {
        _emitSummary(monoNow: nowAfter);
        _summaryWindowStartMono = nowAfter;
        _outLatSamples.clear();
        _firstPosAcks.clear();
        _firstPosTimeouts = 0;
        _droppedSamples = 0;
      }
    } finally {
      _tickBusy = false;
    }
  }

  bool _consumeSampleToken(int now) {
    final elapsed = now - _lastTokenMono;
    if (elapsed > 0) {
      _sampleTokens = math.min(
        sampleBucketCapacity.toDouble(),
        _sampleTokens + elapsed / 1000.0 * sampleRefillPerSecond,
      );
      _lastTokenMono = now;
    }
    if (_sampleTokens >= 1.0) {
      _sampleTokens -= 1.0;
      return true;
    }
    return false;
  }

  void _emitFirstPos(
    _PendingCommand pending, {
    required int? posMs,
    int? ackMs,
    int? deltaMs,
    bool? advanced,
    required bool timeout,
    String? reason,
    required int monoNow,
  }) {
    final fields = <String, Object?>{
      'ev': 'firstpos',
      'cmdId': pending.cmdId,
      'type': pending.type,
      'ackMs': ackMs ?? (monoNow - pending.startMonoMs),
      'timeout': timeout ? 1 : 0,
    };
    if (posMs != null) fields['posMs'] = posMs;
    if (pending.targetMs != null) fields['targetMs'] = pending.targetMs;
    if (deltaMs != null) fields['deltaMs'] = deltaMs;
    if (advanced != null) fields['advanced'] = advanced ? 1 : 0;
    if (reason != null) fields['reason'] = reason;
    _emit(fields, monoNow: monoNow);
  }

  void _emitSample({
    required int cmdId,
    required PlaybackLatencySampleState state,
    required ProbeSnapshot? snapshot,
    required int monoNow,
  }) {
    final fields = <String, Object?>{
      'ev': 'sample',
      'cmdId': cmdId,
      'natPosMs': state.nativePosMs,
      if (state.nativeAgeMs != null) 'natAgeMs': state.nativeAgeMs,
      'syncPosMs': state.syncPosMs,
      'route': state.routeKind,
      'engine': state.engine,
      'gen': state.generation,
      'speed': state.speed,
      'state': state.state,
      'playing': state.playing ? 1 : 0,
    };
    final snap = snapshot;
    if (snap != null) {
      fields['submittedMs'] = snap.submittedMs;
      fields['playingPosMs'] = snap.playingMs;
      fields['outLatMs'] = snap.outLatMs;
      fields['outKind'] = snap.kind.name;
      fields['outMethod'] = snap.method;
      fields['outReason'] = snap.reason ?? '-';
      fields['format'] = snap.format ?? '-';
      fields['sampleRate'] = snap.sampleRate ?? '-';
      fields['channels'] = snap.channels ?? '-';
      fields['device'] = snap.device ?? '-';
      fields['offload'] =
          snap.offload == null ? '-' : (snap.offload! ? '1' : '0');
    } else {
      fields['outKind'] = 'unknown';
      fields['outMethod'] = 'none';
      fields['outReason'] = 'no_snapshot';
    }
    final group = _readGroup();
    if (group != null) {
      fields['calMs'] = group.calMs;
      fields['calSrc'] = group.calSource;
      fields['calValid'] = group.calResolved ? 1 : 0;
      fields['calSamples'] = group.calSamples;
      if (group.calAgeMs != null) fields['calAgeMs'] = group.calAgeMs;
    }
    if (group?.expectedPosMs != null) {
      fields['grpExpectedMs'] = group!.expectedPosMs;
      fields['grpDriftMs'] = state.syncPosMs - group.expectedPosMs!;
      fields['grpCalDriftMs'] =
          (state.syncPosMs - group.calMs - group.expectedPosMs!).round();
    }
    _emit(fields, monoNow: monoNow);
  }

  void _emitSummary({required int monoNow}) {
    final fields = <String, Object?>{
      'ev': 'summary',
      'windowMs': _summaryWindowStartMono != null
          ? monoNow - _summaryWindowStartMono!
          : 0,
    };
    _appendStats(fields, 'out', _outLatSamples);
    _appendStats(
      fields,
      'fp',
      _firstPosAcks.map((e) => e.toDouble()).toList(growable: false),
    );
    fields['fpTimeout'] = _firstPosTimeouts;
    fields['sampleDrop'] = _droppedSamples;
    final group = _readGroup();
    if (group != null) {
      fields['calMs'] = group.calMs;
      fields['calSrc'] = group.calSource;
      fields['calValid'] = group.calResolved ? 1 : 0;
    }
    _emit(fields, monoNow: monoNow);
  }

  void _appendStats(
    Map<String, Object?> fields,
    String prefix,
    List<double> values,
  ) {
    final n = values.length;
    fields['${prefix}N'] = n;
    if (n == 0) {
      fields['${prefix}Min'] = '-';
      fields['${prefix}P50'] = '-';
      fields['${prefix}P95'] = '-';
      fields['${prefix}Max'] = '-';
      return;
    }
    final sorted = List<double>.of(values)..sort();
    double pct(double p) {
      final idx = ((sorted.length - 1) * p).round().clamp(0, sorted.length - 1);
      return sorted[idx];
    }

    fields['${prefix}Min'] = sorted.first;
    fields['${prefix}P50'] = pct(0.50);
    fields['${prefix}P95'] = pct(0.95);
    fields['${prefix}Max'] = sorted.last;
  }

  void _emit(Map<String, Object?> fields, {required int monoNow}) {
    _appendCommon(fields, monoNow);
    final parts = <String>[];
    for (final entry in fields.entries) {
      final value = entry.value;
      if (value == null) continue;
      parts.add('${entry.key}=${_sanitize(value)}');
    }
    _logSink('[latency] ${parts.join(' ')}');
  }

  void _appendCommon(Map<String, Object?> fields, int monoNow) {
    final clock = _readClock(monoNow);
    fields['monoMs'] = clock.monoMs;
    fields['serverMs'] = clock.serverMs;
    fields['clockOffMs'] = clock.offsetMs;
    fields['clockRttMs'] = clock.rttMs;
    fields['clockCal'] = clock.calibrated ? 1 : 0;
    fields['clockSrc'] = clock.source;
    final group = _readGroup();
    if (group == null) return;
    if (group.sessionId != null && group.sessionId!.isNotEmpty) {
      fields['sid'] = group.sessionId;
    }
    if (group.sessionKind != null && group.sessionKind!.isNotEmpty) {
      fields['sidKind'] = group.sessionKind;
    }
    if (group.timelineVersion != null) {
      fields['tlVersion'] = group.timelineVersion;
    }
    if (group.itemId != null && group.itemId!.isNotEmpty) {
      fields['item'] = group.itemId;
    }
    if (group.anchorMs != null) fields['anchorMs'] = group.anchorMs;
    if (group.phase != null && group.phase!.isNotEmpty) {
      fields['tlPhase'] = group.phase;
    }
    if (group.timelinePlaying != null) {
      fields['tlPlaying'] = group.timelinePlaying! ? 1 : 0;
    }
  }

  static String _sanitize(Object value) {
    if (value is double) return _fmtDouble(value);
    if (value is int || value is bool) return value.toString();
    final text = value.toString();
    if (text.isEmpty) return '-';
    return text.replaceAll(RegExp(r'\s+'), '_');
  }

  static String _fmtDouble(double value) {
    if (!value.isFinite) return '-';
    if ((value - value.roundToDouble()).abs() < 1e-9) {
      return value.round().toString();
    }
    var out = value.toStringAsFixed(2);
    out = out.replaceFirst(RegExp(r'0+$'), '');
    out = out.replaceFirst(RegExp(r'\.$'), '');
    return out;
  }

  /// 测试入口：立即执行一拍内部采样。
  @visibleForTesting
  Future<void> debugTickNow() => _tick();

  /// 当前待确认命令 id（测试/诊断用）。
  @visibleForTesting
  int? get debugPendingCmdId => _pending?.cmdId;

  /// 同步取消全部定时器并释放探针（可重复调用）。
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _pending = null;
    _pendingTimeoutTimer?.cancel();
    _pendingTimeoutTimer = null;
    _tickTimer?.cancel();
    _tickTimer = null;
    _burstStopTimer?.cancel();
    _burstStopTimer = null;
    _samplingActive = false;
    _snapshotListener = null;
    unawaited(_probeCall(() => probe.dispose()));
  }
}
