import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../platform/harmonyos/ohos_bootstrap.dart' show isOhos;
import 'android_output_latency_probe.dart';
import 'desktop_output_latency_probe.dart';
import 'playback_latency_probe.dart';

/// 按平台选择 Stage 2 输出延迟探针。
///
/// - Android：ExoPlayer AudioSink 提交位置（estimated）
/// - Windows：mpv AO 延迟（WASAPI Device delay + audio-buffer，estimated）
/// - Linux：mpv ashowinfo 帧 PTS 与 audio-pts（estimated）
/// - HarmonyOS：AVPlayer 桥暂无输出端 timestamp API（unknown）
OutputLatencyProbe createOutputLatencyProbe() {
  if (kIsWeb) {
    return UnknownOutputLatencyProbe(
      engine: 'unknown',
      method: 'web_no_output_latency',
      reason: 'web_unsupported',
    );
  }
  if (isOhos) {
    return UnknownOutputLatencyProbe(
      engine: 'ohos_avplayer',
      method: 'avplayer_no_output_latency',
      reason: 'avplayer_no_output_latency',
    );
  }
  if (Platform.isAndroid) return AndroidOutputLatencyProbe();
  if (Platform.isWindows || Platform.isLinux) {
    return DesktopOutputLatencyProbe();
  }
  return UnknownOutputLatencyProbe(
    engine: 'unknown',
    method: 'native_no_output_latency',
    reason: 'unsupported_platform',
  );
}
