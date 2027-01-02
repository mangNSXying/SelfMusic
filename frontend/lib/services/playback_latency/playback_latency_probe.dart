import 'package:just_audio/just_audio.dart';

import 'monotonic_clock.dart';

/// 输出延迟数据来源/可信度。
///
/// - [estimated]：平台公开扩展点可观测的软件估算（Android AudioSink 提交
///   位置与 ExoPlayer 当前位置之差 / Windows mpv WASAPI 驱动延迟 + soft
///   buffer / Linux 桌面 mpv 滤镜帧 PTS 与 audio-pts 之差）。
/// - [unknown]：当前平台/状态无法观测，或样本不合法；不输出伪造值。
///   鸿蒙位置探针会带 `playingMs`，但 `outLatMs` 为空。
///
/// 两类都不包含扬声器/DAC/蓝牙编解码等物理声学延迟。
enum OutputLatencyKind { estimated, unknown }

/// 一次输出延迟探针快照。
class ProbeSnapshot {
  const ProbeSnapshot({
    required this.kind,
    required this.method,
    required this.monoMs,
    this.reason,
    this.submittedMs,
    this.playingMs,
    this.outLatMs,
    this.format,
    this.sampleRate,
    this.channels,
    this.device,
    this.offload,
  });

  factory ProbeSnapshot.unknown({
    required String method,
    required String reason,
    int? monoMs,
    String? format,
    int? sampleRate,
    int? channels,
    String? device,
    bool? offload,
    double? submittedMs,
    double? playingMs,
  }) {
    return ProbeSnapshot(
      kind: OutputLatencyKind.unknown,
      method: method,
      monoMs: monoMs ?? PlaybackLatencyMonotonic.nowMs,
      reason: reason,
      submittedMs: submittedMs,
      playingMs: playingMs,
      format: format,
      sampleRate: sampleRate,
      channels: channels,
      device: device,
      offload: offload,
    );
  }

  final OutputLatencyKind kind;
  final String method;
  final int monoMs;
  final String? reason;

  /// 媒体时间轴上最后提交音频的结束位置（毫秒，同一播放器时间轴）。
  final double? submittedMs;

  /// 同一时刻播放器报告的正在播放位置（毫秒，同一播放器时间轴）。
  final double? playingMs;

  /// `submittedMs - playingMs`，仅 [kind] == estimated 且合法时非空。
  final double? outLatMs;

  final String? format;
  final int? sampleRate;
  final int? channels;
  final String? device;
  final bool? offload;

  bool get hasEstimate =>
      kind == OutputLatencyKind.estimated && outLatMs != null;
}

/// 平台输出延迟探针。实现不得抛出影响播放的异常，失败时返回 unknown。
abstract class OutputLatencyProbe {
  /// 平台/引擎标签：`exoplayer` / `mpv` / `ohos_avplayer` / `unknown`。
  String get engine;

  /// 打开诊断窗口（命令后 2 秒突发采样）。桌面端会在此窗口内开启逐帧日志。
  Future<void> startDiagnosticWindow(AudioPlayer player);

  /// 关闭逐帧日志窗口（保留当前会话的轻量滤镜挂接，暂停/切会话时再解除）。
  Future<void> stopDiagnosticWindow();

  /// 读取当前播放器的提交/播放位置差。失败必须返回 unknown。
  Future<ProbeSnapshot> snapshot(AudioPlayer player);

  /// 暂停/切会话/销毁时调用：清掉旧播放器的缓存订阅、滤镜尾与诊断窗口。
  Future<void> resetSession();

  Future<void> dispose();
}

/// 没有平台探针时使用：永远返回 unknown，但仍参与 Stage 1 命令/位置日志。
class UnknownOutputLatencyProbe implements OutputLatencyProbe {
  UnknownOutputLatencyProbe({
    required this.engine,
    required this.reason,
    this.method = 'unknown',
  });

  @override
  final String engine;
  final String reason;
  final String method;

  @override
  Future<void> startDiagnosticWindow(AudioPlayer player) async {}

  @override
  Future<void> stopDiagnosticWindow() async {}

  @override
  Future<ProbeSnapshot> snapshot(AudioPlayer player) async {
    return ProbeSnapshot.unknown(method: method, reason: reason);
  }

  @override
  Future<void> resetSession() async {}

  @override
  Future<void> dispose() async {}
}
