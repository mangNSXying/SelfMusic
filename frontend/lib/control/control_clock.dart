import 'dart:math' as math;

/// 服务端时钟估计。
///
/// 齐播时间线、续播提交和命令过期都使用服务端时间；如果只把 SSE/REST 里收到的
/// `serverTime` 直接当成“当前服务端时间”，会把网络单向延迟算进偏移，且每次
/// 事件/心跳都会重置基准，造成本地外推位置来回跳动。
///
/// 这里用 REST 往返做 NTP 风格的校准：
/// - `offset = serverTime - (monoStart + monoEnd) / 2`；
/// - 只保留采样窗口内往返时延最小的一簇样本，避免网络抖动把偏移带偏；
/// - 时间推进只用单调时钟，不受设备墙钟跳变影响；
/// - 没有 REST 样本前用 SSE 时间兜底，已有校准样本后 SSE 不再覆盖校准结果。
///
/// 相比只保存单个最优样本，这里在窗口内保留多个样本并在「最小 RTT 附近」取
/// 中位数：既不会被 100ms 级的大抖动样本覆盖 5ms 级样本，也能把同 RTT 下
/// 由服务端取整/调度抖动带来的 ±几毫秒噪声压下去。
class ServerClock {
  ServerClock({
    int Function()? monoMs,
    int Function()? wallMs,
    this.sampleWindowMs = 60000,
  })  : _monoMs = monoMs ?? _defaultMonoMs,
        _wallMs = wallMs ?? _defaultWallMs;

  static final Stopwatch _mono = Stopwatch()..start();
  static int _defaultMonoMs() => _mono.elapsedMilliseconds;
  static int _defaultWallMs() => DateTime.now().millisecondsSinceEpoch;

  final int Function() _monoMs;
  final int Function() _wallMs;
  final int sampleWindowMs;

  static const int _maxSamples = 48;

  final List<_ClockSample> _samples = [];
  _ClockSample? _selected;
  bool _hasFallback = false;
  int _fallbackOffsetMs = 0;

  bool get calibrated => _selected != null;

  /// 是否已有 SSE 兜底偏移（尚未 REST 校准）。
  bool get hasFallback => _hasFallback;

  /// 当前生效的服务端时间偏移（server - mono）；没有任何样本时为 0。
  int get offsetMs =>
      _selected?.offsetMs ?? (_hasFallback ? _fallbackOffsetMs : 0);

  /// 当前最优样本的往返时延；尚未校准时为 0。
  int get rttMs => _selected?.rttMs ?? 0;

  int nowMs({int? monoAt}) {
    final mono = monoAt ?? _monoMs();
    if (_selected != null || _hasFallback) return mono + offsetMs;
    return _wallMs();
  }

  /// 记录一次 REST 往返时间样本，返回校准结果是否发生实质变化。
  bool observeRest(int? serverTimeMs, int monoStartMs, int monoEndMs) {
    if (serverTimeMs == null || serverTimeMs <= 0) return false;
    var rtt = monoEndMs - monoStartMs;
    if (rtt < 0) rtt = 0;
    final midpoint = monoStartMs + ((monoEndMs - monoStartMs) ~/ 2);
    final offset = serverTimeMs - midpoint;

    _samples.removeWhere((s) =>
        monoEndMs < s.monoEndMs || monoEndMs - s.monoEndMs > sampleWindowMs);
    final previous = _selected;
    _samples.add(_ClockSample(
      offsetMs: offset,
      rttMs: rtt,
      monoEndMs: monoEndMs,
    ));
    if (_samples.length > _maxSamples) {
      _samples.removeRange(0, _samples.length - _maxSamples);
    }
    _selected = _selectBest();
    final next = _selected;
    if (next == null) return false;
    return previous == null ||
        previous.offsetMs != next.offsetMs ||
        previous.rttMs != next.rttMs;
  }

  /// 取窗口内 RTT 最小的一簇样本，对偏移取中位数。
  _ClockSample? _selectBest() {
    if (_samples.isEmpty) return null;
    var minRtt = _samples.first.rttMs;
    for (final s in _samples) {
      if (s.rttMs < minRtt) minRtt = s.rttMs;
    }
    // 允许最小 RTT 附近 ±15%（至少 1ms）的样本参与，平抑单样本抖动。
    final tolerance = math.max(1, (minRtt * 0.15).round());
    final cluster = _samples
        .where((s) => s.rttMs <= minRtt + tolerance)
        .toList()
      ..sort((a, b) => a.offsetMs.compareTo(b.offsetMs));
    final mid = cluster.length ~/ 2;
    final offset = cluster.length.isOdd
        ? cluster[mid].offsetMs
        : ((cluster[mid - 1].offsetMs + cluster[mid].offsetMs) / 2).round();
    return _ClockSample(
      offsetMs: offset,
      rttMs: minRtt,
      monoEndMs: cluster.last.monoEndMs,
    );
  }

  /// 记录一次 SSE 单向下行时间。仅在没有 REST 样本时作为兜底。
  bool observeSse(int? serverTimeMs, {int? monoAt}) {
    if (serverTimeMs == null || serverTimeMs <= 0) return false;
    if (calibrated) return false;
    _hasFallback = true;
    _fallbackOffsetMs = serverTimeMs - (monoAt ?? _monoMs());
    return true;
  }

  void reset() {
    _samples.clear();
    _selected = null;
    _hasFallback = false;
    _fallbackOffsetMs = 0;
  }
}

class _ClockSample {
  const _ClockSample({
    required this.offsetMs,
    required this.rttMs,
    required this.monoEndMs,
  });

  final int offsetMs;
  final int rttMs;
  final int monoEndMs;
}

/// 本地播放位置估计器（齐播闭环控制专用）。
///
/// `just_audio` 的 `player.position` 会在原生事件之间按墙钟外推，但每次原生
/// 位置事件又直接把基准拉回原始值：桌面/Android 的播放事件节奏与鸿蒙
/// AVPlayer 的 `timeUpdate` 粒度不同，直接用会引入几十毫秒的锯齿，也无法消除
/// 主线程调度对 `DateTime.now()` 的影响。这里改为：
/// - 只用单调时钟 `monoUs` 外推位置；
/// - seek/起播/暂停/变速由 `PlayerProvider` 显式重设基准；
/// - 原生位置事件只作为带限幅的低通校正（大幅跳变才直接重设），避免把
///   平台上报的量化噪声重新灌回控制环。
class PlaybackSyncClock {
  PlaybackSyncClock({int Function()? monoUs})
      : _monoUs = monoUs ?? _defaultMonoUs;

  static final Stopwatch _mono = Stopwatch()..start();
  static int _defaultMonoUs() => _mono.elapsedMicroseconds;

  /// 原生位置与模型偏差超过该值时认为发生了跳变/外部 seek，直接重设基准。
  static const int hardResyncUs = 250000;

  /// 小偏差低通增益与单次最大修正步长（防止原生量化噪声拖动控制环）。
  static const double filterGain = 0.25;
  static const int maxStepUs = 3000;

  final int Function() _monoUs;

  bool _anchored = false;
  bool _playing = false;
  double _rate = 1.0;
  int _anchorPosUs = 0;
  int _anchorMonoUs = 0;

  bool get anchored => _anchored;
  bool get playing => _playing;
  double get rate => _rate;

  int _nowUs([int? monoUs]) => monoUs ?? _monoUs();

  void clear() {
    _anchored = false;
    _playing = false;
    _rate = 1.0;
    _anchorPosUs = 0;
    _anchorMonoUs = 0;
  }

  /// 当前估计的媒体位置。
  Duration position({int? monoUs}) {
    if (!_anchored) return Duration.zero;
    var us = _anchorPosUs;
    if (_playing) {
      final elapsed = _nowUs(monoUs) - _anchorMonoUs;
      if (elapsed > 0) us += (elapsed * _rate).round();
    }
    if (us < 0) us = 0;
    return Duration(microseconds: us);
  }

  void _rebase(
    Duration pos, {
    required bool playing,
    double? rate,
    int? monoUs,
  }) {
    final us = pos.inMicroseconds < 0 ? 0 : pos.inMicroseconds;
    _anchored = true;
    _anchorPosUs = us;
    _anchorMonoUs = _nowUs(monoUs);
    _playing = playing;
    final nextRate = rate ?? _rate;
    _rate = (nextRate > 0 && nextRate.isFinite) ? nextRate : 1.0;
  }

  /// 显式 seek/起播定位：目标位置在调用时刻生效。
  void seekTo(Duration target,
      {required bool playing, double? rate, int? monoUs}) {
    _rebase(target, playing: playing, rate: rate, monoUs: monoUs);
  }

  void setPlaying(bool playing, {int? monoUs}) {
    if (!_anchored) {
      _playing = playing;
      return;
    }
    final p = position(monoUs: monoUs);
    _rebase(p, playing: playing, monoUs: monoUs);
  }

  void setRate(double rate, {int? monoUs}) {
    if (!_anchored) {
      _rate = (rate > 0 && rate.isFinite) ? rate : 1.0;
      return;
    }
    final p = position(monoUs: monoUs);
    _rebase(p, playing: _playing, rate: rate, monoUs: monoUs);
  }

  /// 原生位置事件。播放中做带限幅的低通校正；暂停/起播/大幅跳变直接对齐。
  void observeNative(
    Duration nativePos, {
    required bool playing,
    double? rate,
    int? monoUs,
  }) {
    final now = _nowUs(monoUs);
    if (!_anchored) {
      _rebase(nativePos, playing: playing, rate: rate, monoUs: now);
      return;
    }
    if (!playing || !_playing) {
      _rebase(nativePos, playing: playing, rate: rate, monoUs: now);
      return;
    }
    final predicted = position(monoUs: now);
    final errUs = nativePos.inMicroseconds - predicted.inMicroseconds;
    if (errUs.abs() > hardResyncUs) {
      _rebase(nativePos, playing: true, rate: rate, monoUs: now);
      return;
    }
    var step = (errUs * filterGain).round();
    if (step > maxStepUs) step = maxStepUs;
    if (step < -maxStepUs) step = -maxStepUs;
    _anchorPosUs = predicted.inMicroseconds + step;
    _anchorMonoUs = now;
    _playing = true;
    final nextRate = rate ?? _rate;
    _rate = (nextRate > 0 && nextRate.isFinite) ? nextRate : 1.0;
  }
}
