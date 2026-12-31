/// 服务端时钟估计。
///
/// 齐播时间线、续播提交和命令过期都使用服务端时间；如果只把 SSE/REST 里收到的
/// `serverTime` 直接当成“当前服务端时间”，会把网络单向延迟算进偏移，且每次
/// 事件/心跳都会重置基准，造成本地外推位置来回跳动。
///
/// 这里用 REST 往返做 NTP 风格的校准：
/// - `offset = serverTime - (monoStart + monoEnd) / 2`；
/// - 只保留采样窗口内往返时延最小的样本，避免网络抖动把偏移带偏；
/// - 时间推进只用单调时钟，不受设备墙钟跳变影响；
/// - 没有 REST 样本前用 SSE 时间兜底，已有校准样本后 SSE 不再覆盖校准结果。
class ServerClock {
  ServerClock({
    int Function()? monoMs,
    int Function()? wallMs,
    this.sampleWindowMs = 30000,
  })  : _monoMs = monoMs ?? _defaultMonoMs,
        _wallMs = wallMs ?? _defaultWallMs;

  static final Stopwatch _mono = Stopwatch()..start();
  static int _defaultMonoMs() => _mono.elapsedMilliseconds;
  static int _defaultWallMs() => DateTime.now().millisecondsSinceEpoch;

  final int Function() _monoMs;
  final int Function() _wallMs;
  final int sampleWindowMs;

  bool _hasSample = false;
  int _bestOffsetMs = 0;
  int _bestRttMs = 0;
  int _bestAtMonoMs = 0;

  bool _hasFallback = false;
  int _fallbackOffsetMs = 0;

  bool get calibrated => _hasSample;

  /// 当前生效的服务端时间偏移（server - mono）；没有任何样本时为 0。
  int get offsetMs =>
      _hasSample ? _bestOffsetMs : (_hasFallback ? _fallbackOffsetMs : 0);

  /// 当前最优样本的往返时延；尚未校准时为 0。
  int get rttMs => _hasSample ? _bestRttMs : 0;

  int nowMs({int? monoAt}) {
    final mono = monoAt ?? _monoMs();
    if (_hasSample || _hasFallback) return mono + offsetMs;
    return _wallMs();
  }

  /// 记录一次 REST 往返时间样本，返回是否更新了最优样本。
  bool observeRest(int? serverTimeMs, int monoStartMs, int monoEndMs) {
    if (serverTimeMs == null || serverTimeMs <= 0) return false;
    var rtt = monoEndMs - monoStartMs;
    if (rtt < 0) rtt = 0;
    final midpoint = monoStartMs + ((monoEndMs - monoStartMs) ~/ 2);
    final offset = serverTimeMs - midpoint;
    final stale = !_hasSample ||
        monoEndMs - _bestAtMonoMs > sampleWindowMs ||
        monoEndMs < _bestAtMonoMs;
    // 窗口内只接受 RTT 不大于当前最优的样本；窗口过期后强制换新，
    // 防止设备休眠/时钟环境变化后一直沿用旧样本。
    if (!_hasSample || stale || rtt <= _bestRttMs) {
      _hasSample = true;
      _bestOffsetMs = offset;
      _bestRttMs = rtt;
      _bestAtMonoMs = monoEndMs;
      return true;
    }
    return false;
  }

  /// 记录一次 SSE 单向下行时间。仅在没有 REST 样本时作为兜底。
  bool observeSse(int? serverTimeMs, {int? monoAt}) {
    if (serverTimeMs == null || serverTimeMs <= 0) return false;
    if (_hasSample) return false;
    _hasFallback = true;
    _fallbackOffsetMs = serverTimeMs - (monoAt ?? _monoMs());
    return true;
  }

  void reset() {
    _hasSample = false;
    _bestOffsetMs = 0;
    _bestRttMs = 0;
    _bestAtMonoMs = 0;
    _hasFallback = false;
    _fallbackOffsetMs = 0;
  }
}
