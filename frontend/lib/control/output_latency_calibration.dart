import '../services/playback_latency/monotonic_clock.dart';
import '../services/playback_latency/playback_latency_probe.dart';

/// 控制闭环内“播放器报告位置”换算为可听位置。
double controlAudiblePositionMs(num reportedPosMs, double calOffsetMs) =>
    reportedPosMs - calOffsetMs;

/// 控制闭环内“期望可听位置”换算为 seek 时应传给播放器的报告位置。
///
/// 可选 [maxMs]（曲目时长）用于把目标钳在合法范围内，避免尾部加上偏移后
/// 越过曲终触发提前结束。
int controlReportedTargetMs(num expectedAudibleMs, double calOffsetMs,
    {int? maxMs}) {
  var target = (expectedAudibleMs + calOffsetMs).round();
  if (target < 0) target = 0;
  if (maxMs != null && maxMs > 0 && target > maxMs) target = maxMs;
  return target;
}

/// 控制层输出延迟校准快照（只用于多设备齐播闭环）。
///
/// [offsetMs] 是“播放器报告位置领先可听位置”的控制偏移 `L`：
/// - 鸿蒙按当前假设恒为 0ms，来源 [sourceAssumedZeroOhos]；
/// - 其他平台取探针 `outLatMs` 的锁定中位数，来源 [sourceProbeEstimated]；
/// - 尚未取得稳定样本时为 0ms，来源 [sourceUnmeasured]。
class ControlOutputLatencySnapshot {
  const ControlOutputLatencySnapshot({
    required this.offsetMs,
    required this.source,
    required this.resolved,
    required this.samples,
    required this.revision,
    this.updatedMonoMs,
    this.method,
    this.scopeKey,
    this.routeKey,
    this.deviceKey,
  });

  static const String sourceAssumedZeroOhos = 'assumed_zero_ohos';
  static const String sourceProbeEstimated = 'probe_estimated';
  static const String sourceUnmeasured = 'unmeasured';

  static const ControlOutputLatencySnapshot unmeasured =
      ControlOutputLatencySnapshot(
    offsetMs: 0,
    source: sourceUnmeasured,
    resolved: false,
    samples: 0,
    revision: 0,
  );

  final double offsetMs;
  final String source;

  /// 是否已经有明确口径（平台假设 0 或探针已锁定）。
  final bool resolved;

  /// 锁定时使用的有效样本数。
  final int samples;

  /// 每次锁定/失效/重置递增，控制层据此感知切换瞬间。
  final int revision;

  final int? updatedMonoMs;
  final String? method;
  final String? scopeKey;
  final String? routeKey;
  final String? deviceKey;

  bool get isAssumedZero => source == sourceAssumedZeroOhos;
}

/// 齐播控制层的输出延迟校准器。
///
/// 输入复用延迟日志器的探针快照：只接受 `estimated` 且位于合理范围的值，
/// 在速率接近 1.0、正在播放且未处于 seek/硬定位稳定期时，取连续
/// [samplesRequired] 个有效样本；窗口极差不超过 [maxSpreadMs] 才取中位数
/// 锁定。锁定后同一齐播会话/输出路由内不再变化，避免 seek 反馈导致抖动；
/// 探针瞬时 `unknown` 不会清掉已锁定值。会话切换时失效重测；路由/设备/格式
/// 变化时保留旧值过渡并按新 key 重新采样，新值稳定后切换。
class ControlOutputLatencyCalibrator {
  ControlOutputLatencyCalibrator({
    required this.assumedZero,
    this.samplesRequired = 3,
    this.maxSpreadMs = 60.0,
    this.minOffsetMs = 0.0,
    this.maxOffsetMs = 1000.0,
    this.maxSpeedDeviation = 0.002,
    int Function()? monoMs,
  }) : _monoMs = monoMs ?? (() => PlaybackLatencyMonotonic.nowMs) {
    if (assumedZero) {
      _current = ControlOutputLatencySnapshot(
        offsetMs: 0,
        source: ControlOutputLatencySnapshot.sourceAssumedZeroOhos,
        resolved: true,
        samples: 0,
        revision: ++_revision,
        updatedMonoMs: _monoMs(),
      );
    }
  }

  final bool assumedZero;
  final int samplesRequired;
  final double maxSpreadMs;
  final double minOffsetMs;
  final double maxOffsetMs;
  final double maxSpeedDeviation;
  final int Function() _monoMs;

  ControlOutputLatencySnapshot _current =
      ControlOutputLatencySnapshot.unmeasured;
  final List<double> _window = <double>[];
  int _revision = 0;
  String? _scopeKey;
  String? _routeKey;
  String? _deviceKey;

  ControlOutputLatencySnapshot get current => _current;

  /// 新的齐播会话/退出齐播时调用：清空已锁定值与采样窗口。
  void reset({String? scopeKey}) {
    if (assumedZero) {
      _scopeKey = scopeKey;
      return;
    }
    _window.clear();
    _scopeKey = scopeKey;
    _routeKey = null;
    _deviceKey = null;
    if (_current.resolved ||
        _current.source != ControlOutputLatencySnapshot.sourceUnmeasured ||
        _current.scopeKey != scopeKey) {
      _current = ControlOutputLatencySnapshot(
        offsetMs: 0,
        source: ControlOutputLatencySnapshot.sourceUnmeasured,
        resolved: false,
        samples: 0,
        revision: ++_revision,
        scopeKey: scopeKey,
      );
    }
  }

  /// 消费一次探针快照，返回当前校准状态。
  ///
  /// [holdOff] 为 true 时（seek/硬定位稳定期内）暂停采样并清空未完成窗口，
  /// 但不影响已锁定值。
  ControlOutputLatencySnapshot onSnapshot(
    ProbeSnapshot snapshot, {
    required String scopeKey,
    required String routeKey,
    required double speed,
    required bool playing,
    bool holdOff = false,
    int? monoMs,
  }) {
    if (assumedZero) {
      if (_scopeKey != scopeKey) {
        _scopeKey = scopeKey;
        _current = ControlOutputLatencySnapshot(
          offsetMs: 0,
          source: _current.source,
          resolved: true,
          samples: 0,
          revision: _current.revision,
          updatedMonoMs: _current.updatedMonoMs,
          method: _current.method,
          scopeKey: scopeKey,
          routeKey: routeKey,
          deviceKey: _current.deviceKey,
        );
      }
      return _current;
    }

    final now = monoMs ?? _monoMs();
    final deviceKey = _deviceKeyOf(snapshot);
    if (_scopeKey != scopeKey) {
      final hadData = _current.resolved || _window.isNotEmpty;
      _scopeKey = scopeKey;
      _routeKey = routeKey;
      _deviceKey = deviceKey;
      _window.clear();
      if (hadData) {
        _current = ControlOutputLatencySnapshot(
          offsetMs: 0,
          source: ControlOutputLatencySnapshot.sourceUnmeasured,
          resolved: false,
          samples: 0,
          revision: ++_revision,
          scopeKey: scopeKey,
          routeKey: routeKey,
          deviceKey: deviceKey,
        );
        return _current;
      }
      // 初次绑定会话：继续消费本次样本，不额外丢一拍。
    } else if (_routeKey != routeKey || _deviceKey != deviceKey) {
      // 路由/设备/格式变化：保留旧锁定值作为过渡（避免瞬间掉回 0 引发
      // 反向硬定位），同时清空窗口、按新 key 重新采样；新值锁定后切换。
      _routeKey = routeKey;
      _deviceKey = deviceKey;
      _window.clear();
    }

    final needsMeasure = !_current.resolved ||
        _current.routeKey != routeKey ||
        _current.deviceKey != deviceKey;
    if (!needsMeasure) return _current;

    if (holdOff || !playing) {
      _window.clear();
      return _current;
    }
    final speedOk = speed.isFinite && (speed - 1.0).abs() <= maxSpeedDeviation;
    if (!speedOk) {
      _window.clear();
      return _current;
    }

    final lat = snapshot.outLatMs;
    if (snapshot.kind != OutputLatencyKind.estimated ||
        lat == null ||
        !lat.isFinite ||
        lat < minOffsetMs ||
        lat > maxOffsetMs) {
      return _current;
    }

    _window.add(lat);
    while (_window.length > samplesRequired) {
      _window.removeAt(0);
    }
    if (_window.length < samplesRequired) return _current;

    final sorted = List<double>.of(_window)..sort();
    final spread = sorted.last - sorted.first;
    if (spread > maxSpreadMs) {
      _window.removeAt(0);
      return _current;
    }
    final mid = sorted.length ~/ 2;
    final median = sorted.length.isOdd
        ? sorted[mid]
        : (sorted[mid - 1] + sorted[mid]) / 2.0;
    _current = ControlOutputLatencySnapshot(
      offsetMs: median,
      source: ControlOutputLatencySnapshot.sourceProbeEstimated,
      resolved: true,
      samples: sorted.length,
      revision: ++_revision,
      updatedMonoMs: now,
      method: snapshot.method,
      scopeKey: scopeKey,
      routeKey: routeKey,
      deviceKey: deviceKey,
    );
    return _current;
  }

  static String _deviceKeyOf(ProbeSnapshot s) => <String>[
        s.method,
        s.format ?? '-',
        '${s.sampleRate ?? '-'}',
        '${s.channels ?? '-'}',
        s.device ?? '-',
        s.offload == null ? '-' : (s.offload! ? '1' : '0'),
      ].join('|');
}
