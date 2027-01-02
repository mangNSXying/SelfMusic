import 'dart:async';

import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';

import 'monotonic_clock.dart';
import 'playback_latency_probe.dart';

/// 鸿蒙位置探针：经 `selfmusic/avplayer` 通道读取 AVPlayer 原生位置。
///
/// 原生侧优先使用 API 23 的 `getCurrentPresentationTimestamp()`（微秒），
/// 不可用时依次回退 `getPlaybackPosition()`（API 18，毫秒）和 `currentTime`。
/// 这条路径只提供诊断用位置快照：AVPlayer 不暴露输出缓冲/硬件时间戳，
/// 因此 `outKind` 仍为 unknown，`playingMs` 携带探针位置，不伪造 `outLatMs`。
class OhosPositionProbe implements OutputLatencyProbe {
  static const String _channelName = 'selfmusic/avplayer';
  static const String _defaultMethod = 'ohos_avplayer_position';
  static const Duration _timeout = Duration(milliseconds: 600);

  @override
  String get engine => 'ohos_avplayer';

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
    const channel = MethodChannel(_channelName);
    try {
      final res = await channel.invokeMapMethod<String, dynamic>(
        'getPlaybackPositionProbe',
        <String, dynamic>{'playerId': player.platformId},
      ).timeout(_timeout);
      return _fromChannelMap(res);
    } on MissingPluginException {
      return ProbeSnapshot.unknown(
        method: _defaultMethod,
        reason: 'method_channel_missing',
      );
    } on PlatformException {
      return ProbeSnapshot.unknown(
        method: _defaultMethod,
        reason: 'platform_error',
      );
    } on TimeoutException {
      return ProbeSnapshot.unknown(
        method: _defaultMethod,
        reason: 'probe_timeout',
      );
    } catch (_) {
      return ProbeSnapshot.unknown(
        method: _defaultMethod,
        reason: 'probe_error',
      );
    }
  }

  ProbeSnapshot _fromChannelMap(Map<String, dynamic>? res) {
    if (res == null) {
      return ProbeSnapshot.unknown(
        method: _defaultMethod,
        reason: 'no_result',
      );
    }
    final methodRaw = res['method'];
    final method = methodRaw is String && methodRaw.isNotEmpty
        ? methodRaw
        : _defaultMethod;
    final position = _asDouble(res['positionMs']);
    if (res['valid'] != true) {
      return ProbeSnapshot.unknown(
        method: method,
        reason: (res['reason'] as String?) ?? 'invalid',
        playingMs: position,
      );
    }
    if (position == null || !position.isFinite || position < 0) {
      return ProbeSnapshot.unknown(
        method: method,
        reason: 'invalid_position',
        playingMs: position,
      );
    }
    return ProbeSnapshot(
      kind: OutputLatencyKind.unknown,
      method: method,
      monoMs: PlaybackLatencyMonotonic.nowMs,
      reason: 'position_only_no_output_latency',
      playingMs: position,
    );
  }

  static double? _asDouble(dynamic v) {
    if (v is num) return v.toDouble();
    return null;
  }
}
