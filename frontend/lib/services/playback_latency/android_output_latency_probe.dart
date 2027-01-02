import 'dart:async';

import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';

import 'monotonic_clock.dart';
import 'playback_latency_probe.dart';

/// Android 侧探针：经 vendored just_audio 的 per-player 方法通道读取
/// `OutputLatencyTracker`（包装的 Media3 AudioSink 记录的最后提交缓冲结束 PTS
/// 与 ExoPlayer 当前位置之差）。
///
/// 方法通道只在对应原生播放器存活时存在；未激活/已销毁/超时一律降级为
/// unknown，绝不阻塞或影响播放。
class AndroidOutputLatencyProbe implements OutputLatencyProbe {
  static const String _method = 'android_audiosink_buffer';
  static const Duration _timeout = Duration(milliseconds: 600);

  @override
  String get engine => 'exoplayer';

  @override
  Future<void> startDiagnosticWindow(AudioPlayer player) async {}

  @override
  Future<void> stopDiagnosticWindow() async {}

  @override
  Future<void> resetSession() async {}

  @override
  Future<void> dispose() async {}

  @override
  Future<ProbeSnapshot> snapshot(AudioPlayer player) async {
    final channel = MethodChannel(
      'com.ryanheise.just_audio.methods.${player.platformId}',
    );
    try {
      final res = await channel
          .invokeMapMethod<String, dynamic>('getOutputLatencyProbe')
          .timeout(_timeout);
      return _fromChannelMap(res);
    } on MissingPluginException {
      return ProbeSnapshot.unknown(
        method: _method,
        reason: 'method_channel_missing',
      );
    } on PlatformException {
      return ProbeSnapshot.unknown(
        method: _method,
        reason: 'platform_error',
      );
    } on TimeoutException {
      return ProbeSnapshot.unknown(
        method: _method,
        reason: 'probe_timeout',
      );
    } catch (_) {
      return ProbeSnapshot.unknown(
        method: _method,
        reason: 'probe_error',
      );
    }
  }

  ProbeSnapshot _fromChannelMap(Map<String, dynamic>? res) {
    if (res == null) {
      return ProbeSnapshot.unknown(
        method: _method,
        reason: 'no_result',
      );
    }
    final submitted = _asDouble(res['submittedEndMs']);
    final playing = _asDouble(res['playingPosMs']);
    final format = res['format'] as String?;
    final sampleRate = _asInt(res['sampleRate']);
    final channels = _asInt(res['channels']);
    final offload = res['offload'] is bool ? res['offload'] as bool : null;
    final device = _trackDevice(res);

    if (res['valid'] != true) {
      return ProbeSnapshot.unknown(
        method: _method,
        reason: (res['reason'] as String?) ?? 'invalid',
        format: format,
        sampleRate: sampleRate,
        channels: channels,
        device: device,
        offload: offload,
        submittedMs: submitted,
        playingMs: playing,
      );
    }
    var outLat = _asDouble(res['outLatMs']);
    if (submitted != null && playing != null) {
      outLat ??= submitted - playing;
    }
    if (submitted == null || playing == null || outLat == null) {
      return ProbeSnapshot.unknown(
        method: _method,
        reason: 'missing_fields',
        format: format,
        sampleRate: sampleRate,
        channels: channels,
        device: device,
        offload: offload,
      );
    }
    if (!submitted.isFinite || !playing.isFinite || !outLat.isFinite) {
      return ProbeSnapshot.unknown(
        method: _method,
        reason: 'non_finite',
        format: format,
        sampleRate: sampleRate,
        channels: channels,
        device: device,
        offload: offload,
      );
    }
    // 同一播放器时间轴上 0~30s 之外视为测量/时序异常（seek/重置滞后等）。
    if (outLat < -250 || outLat > 30000) {
      return ProbeSnapshot.unknown(
        method: _method,
        reason: 'out_of_range',
        format: format,
        sampleRate: sampleRate,
        channels: channels,
        device: device,
        offload: offload,
        submittedMs: submitted,
        playingMs: playing,
      );
    }
    return ProbeSnapshot(
      kind: OutputLatencyKind.estimated,
      method: _method,
      monoMs: PlaybackLatencyMonotonic.nowMs,
      submittedMs: submitted,
      playingMs: playing,
      outLatMs: outLat,
      format: format,
      sampleRate: sampleRate,
      channels: channels,
      device: device,
      offload: offload,
    );
  }

  static double? _asDouble(dynamic v) {
    if (v is num) return v.toDouble();
    return null;
  }

  static int? _asInt(dynamic v) {
    if (v is num) return v.toInt();
    return null;
  }

  static String? _trackDevice(Map<String, dynamic> res) {
    final sr = _asInt(res['trackSampleRate']);
    final ch = _asInt(res['trackChannels']);
    final enc = _asInt(res['trackEncoding']);
    final tunnel = res['trackTunneling'];
    final offload = res['trackOffload'];
    if (sr == null && ch == null && enc == null) return null;
    return 'audiotrack(sr=$sr,ch=$ch,enc=$enc,'
        'tunnel=${tunnel == true ? 1 : 0},offload=${offload == true ? 1 : 0})';
  }
}
