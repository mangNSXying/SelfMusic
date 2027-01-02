/// 延迟日志附带的时钟/齐播上下文（由控制层提供，播放器层只读）。
library;

/// 当前服务端时钟快照。`monoMs` 与日志使用同一单调时钟原点。
class PlaybackLatencyClockSnapshot {
  const PlaybackLatencyClockSnapshot({
    required this.monoMs,
    required this.serverMs,
    required this.offsetMs,
    required this.rttMs,
    required this.calibrated,
    required this.source,
  });

  /// 尚未接入控制层时的兜底：只能给墙钟，不代表服务端时间。
  factory PlaybackLatencyClockSnapshot.wall(int monoMs) {
    return PlaybackLatencyClockSnapshot(
      monoMs: monoMs,
      serverMs: DateTime.now().millisecondsSinceEpoch,
      offsetMs: 0,
      rttMs: 0,
      calibrated: false,
      source: 'wall',
    );
  }

  final int monoMs;
  final int serverMs;
  final int offsetMs;
  final int rttMs;
  final bool calibrated;

  /// `server`（REST 校准）、`sse`（仅 SSE 兜底）或 `wall`（未接入）。
  final String source;
}

/// 当前控制/齐播会话的只读上下文。字段全部是标识/时间数字，不含 URL、请求头。
class PlaybackLatencyGroupContext {
  const PlaybackLatencyGroupContext({
    required this.sessionId,
    required this.sessionKind,
    required this.timelineVersion,
    required this.itemId,
    required this.anchorMs,
    required this.expectedPosMs,
    required this.phase,
    required this.timelinePlaying,
    this.calMs = 0,
    this.calSource = 'unmeasured',
    this.calResolved = false,
    this.calSamples = 0,
    this.calAgeMs,
  });

  final String? sessionId;
  final String? sessionKind;
  final int? timelineVersion;
  final String? itemId;
  final int? anchorMs;

  /// 按当前服务端时间外推的时间线期望位置（仅正式播放时间线有值）。
  final int? expectedPosMs;
  final String? phase;
  final bool? timelinePlaying;

  /// 齐播控制闭环当前使用的输出延迟校准 `L`（毫秒，只读诊断）。
  final double calMs;
  final String calSource;
  final bool calResolved;
  final int calSamples;
  final int? calAgeMs;

  bool get isGroup => sessionKind == 'group';
}
