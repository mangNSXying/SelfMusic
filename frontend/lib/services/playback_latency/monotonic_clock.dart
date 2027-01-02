/// 应用内统一的单调时钟（毫秒）。
///
/// 播放器延迟日志、ServerClock 与齐播时间线必须使用同一个单调时间原点，
/// 否则日志里的 `monoMs` 与 `serverMs = monoMs + offsetMs` 无法相互校验。
/// 原控制层自己维护 Stopwatch，这里收口为进程级单例。
library;

class PlaybackLatencyMonotonic {
  PlaybackLatencyMonotonic._();

  static final Stopwatch _stopwatch = Stopwatch()..start();

  static int get nowMs => _stopwatch.elapsedMilliseconds;
}

/// 兼容原有 `_mono.elapsedMilliseconds` 调用点的轻量代理。
class MonotonicStopwatch {
  const MonotonicStopwatch();

  int get elapsedMilliseconds => PlaybackLatencyMonotonic.nowMs;
}
