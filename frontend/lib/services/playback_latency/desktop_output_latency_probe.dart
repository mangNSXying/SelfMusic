import 'dart:async';

import 'package:ffi/ffi.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:media_kit/media_kit.dart';

import '../equalizer/mpv_af_chain.dart';
import 'monotonic_clock.dart';
import 'playback_latency_probe.dart';

/// 桌面 mpv 逐帧探针解析出的音频帧信息。
class MpvAshowinfoFrame {
  const MpvAshowinfoFrame({
    required this.startPtsMs,
    required this.endPtsMs,
    required this.monoMs,
    this.format,
    this.sampleRate,
    this.channels,
    this.nbSamples,
  });

  final double startPtsMs;

  /// 该帧提交数据的结束媒体 PTS（毫秒）。
  final double endPtsMs;
  final int monoMs;
  final String? format;
  final int? sampleRate;
  final int? channels;
  final int? nbSamples;
}

/// 解析一行 mpv 转发的 FFmpeg `ashowinfo` 日志。
///
/// 样例：`Parsed_ashowinfo_0: n:0 pts:0 pts_time:0 fmt:s16 channels:2
/// chlayout:stereo rate:48000 nb_samples:2400 checksum:...`
MpvAshowinfoFrame? parseMpvAshowinfoLog(String text, {int? monoMs}) {
  if (!text.contains('ashowinfo')) return null;
  final ptsRaw = RegExp(r'\bpts_time:(\S+)').firstMatch(text)?.group(1);
  final rateRaw = RegExp(r'\brate:(\d+)').firstMatch(text)?.group(1);
  final samplesRaw = RegExp(r'\bnb_samples:(\d+)').firstMatch(text)?.group(1);
  final pts = ptsRaw == null ? null : double.tryParse(ptsRaw);
  final rate = rateRaw == null ? null : int.tryParse(rateRaw);
  final samples = samplesRaw == null ? null : int.tryParse(samplesRaw);
  if (pts == null || !pts.isFinite || rate == null || rate <= 0) return null;
  if (samples == null || samples <= 0) return null;
  final startMs = pts * 1000.0;
  final endMs = (pts + samples / rate) * 1000.0;
  if (!startMs.isFinite || !endMs.isFinite) return null;
  return MpvAshowinfoFrame(
    startPtsMs: startMs,
    endPtsMs: endMs,
    monoMs: monoMs ?? PlaybackLatencyMonotonic.nowMs,
    format: RegExp(r'\bfmt:(\S+)').firstMatch(text)?.group(1),
    sampleRate: rate,
    channels: int.tryParse(
      RegExp(r'\bchannels:(\d+)').firstMatch(text)?.group(1) ?? '',
    ),
    nbSamples: samples,
  );
}

/// 解析 mpv `audio-pts` 属性（秒，浮点字符串）。
double? parseMpvAudioPtsSeconds(String raw) {
  final value = double.tryParse(raw.trim());
  if (value == null || !value.isFinite) return null;
  return value;
}

/// Windows/Linux 桌面探针：
/// - 在当前活跃 mpv 的 `af` 链尾追加 `lavfi=[ashowinfo]`（通过
///   [MpvAfChainCoordinator] 与均衡器链共存）；
/// - 仅诊断窗口内把 libmpv 客户端日志级别临时调到 v（运行期
///   `mpv_request_log_messages`），从日志流读取每帧的
///   `pts_time/rate/nb_samples` 得到最后提交帧结束 PTS；窗口外恢复 error，
///   逐帧日志不会进入 Dart 侧；
/// - 与 mpv `audio-pts`（已扣除 AO delay 的正在播放位置）相减得到估计的
///   已提交未播放间隔。
///
/// 采样失败（无帧、audio-pts 不可用、值明显不合理）一律返回 unknown。
class DesktopOutputLatencyProbe implements OutputLatencyProbe {
  static const String _method = 'mpv_filter_pts';
  static const Duration _frameWaitTimeout = Duration(milliseconds: 450);
  static const Duration _maxFrameAgeForFallback = Duration(milliseconds: 500);

  @override
  String get engine => 'mpv';

  MediaKitPlayer? _attached;
  Player? _mpv;
  StreamSubscription<PlayerLog>? _logSub;
  MpvAshowinfoFrame? _lastFrame;
  double? _prevRawEndMs;
  int _frameVersion = 0;
  Completer<void>? _frameWaiter;
  bool _windowActive = false;
  bool _disposed = false;
  Future<void> _op = Future<void>.value();

  Future<T> _serialize<T>(Future<T> Function() body) {
    final completer = Completer<T>();
    _op = _op.then((_) async {
      try {
        completer.complete(await body());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    }).catchError((Object _) {});
    return completer.future;
  }

  Future<MediaKitPlayer?> _ensureAttached(AudioPlayer player) async {
    final platform = JustAudioMediaKit.instance;
    final target = platform?.playerById(player.platformId);
    if (target == null) {
      await _detach();
      return null;
    }
    if (identical(target, _attached)) return target;
    await _detach();
    final mpv = target.player;
    try {
      await MpvAfChainCoordinator.setProbeTail(mpv, true);
      _logSub = mpv.stream.log.listen(_onMpvLog);
      _attached = target;
      _mpv = mpv;
      _lastFrame = null;
      _prevRawEndMs = null;
      _frameVersion++;
      await _setVerbose(mpv, false);
      return target;
    } catch (_) {
      await _detach();
      return null;
    }
  }

  Future<void> _detach() async {
    _windowActive = false;
    final mpv = _mpv;
    final sub = _logSub;
    _logSub = null;
    _mpv = null;
    _attached = null;
    _lastFrame = null;
    _prevRawEndMs = null;
    _frameVersion++;
    final waiter = _frameWaiter;
    _frameWaiter = null;
    if (waiter != null && !waiter.isCompleted) waiter.complete();
    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
    if (mpv != null) {
      try {
        await _setVerbose(mpv, false);
      } catch (_) {}
      try {
        await MpvAfChainCoordinator.setProbeTail(mpv, false);
      } catch (_) {}
    }
  }

  Future<void> _setVerbose(Player mpv, bool enabled) async {
    final native = mpv.platform;
    if (native is! NativePlayer) return;
    // 运行期切换 libmpv 客户端日志级别：非诊断窗口只收 error，窗口内临时
    // 请求 v 级日志以拿到 FFmpeg ashowinfo 帧信息。用 libmpv 自身的
    // mpv_request_log_messages，而不是 msg-level（后者不控制 libmpv 客户端
    // 日志）。
    await native.handle;
    final level = (enabled ? 'v' : 'error').toNativeUtf8();
    try {
      native.mpv.mpv_request_log_messages(native.ctx, level.cast());
    } finally {
      malloc.free(level);
    }
  }

  void _onMpvLog(PlayerLog event) {
    if (!event.prefix.startsWith('ffmpeg')) return;
    final frame = parseMpvAshowinfoLog(event.text);
    if (frame == null) return;
    final prevEnd = _prevRawEndMs;
    _prevRawEndMs = frame.endPtsMs;
    if (prevEnd != null && (frame.startPtsMs - prevEnd).abs() > 400) {
      // seek/时间跳变后的过渡帧：丢弃该帧，等下一帧连续起来再作为样本。
      _lastFrame = null;
      return;
    }
    _lastFrame = frame;
    _frameVersion++;
    final waiter = _frameWaiter;
    if (waiter != null && !waiter.isCompleted) waiter.complete();
  }

  Future<void> _awaitNextFrame(int startVersion) async {
    final waiter = Completer<void>();
    _frameWaiter = waiter;
    try {
      if (_frameVersion == startVersion) {
        await waiter.future.timeout(_frameWaitTimeout, onTimeout: () {});
      } else {
        waiter.complete();
      }
    } finally {
      if (identical(_frameWaiter, waiter)) _frameWaiter = null;
    }
  }

  @override
  Future<void> startDiagnosticWindow(AudioPlayer player) {
    return _serialize(() async {
      if (_disposed) return;
      final target = await _ensureAttached(player);
      if (target == null) return;
      final mpv = target.player;
      // 新命令可能改变位置/线路/状态：作废旧帧，等窗口内新帧。
      _lastFrame = null;
      _prevRawEndMs = null;
      _frameVersion++;
      await _setVerbose(mpv, true);
      _windowActive = true;
    });
  }

  @override
  Future<void> stopDiagnosticWindow() {
    return _serialize(() async {
      if (!_windowActive) return;
      _windowActive = false;
      final mpv = _mpv;
      if (mpv == null) return;
      try {
        await _setVerbose(mpv, false);
      } catch (_) {}
    });
  }

  @override
  Future<ProbeSnapshot> snapshot(AudioPlayer player) {
    return _serialize(() async {
      if (_disposed) {
        return ProbeSnapshot.unknown(method: _method, reason: 'disposed');
      }
      final target = await _ensureAttached(player);
      if (target == null) {
        return ProbeSnapshot.unknown(
            method: _method, reason: 'player_not_found');
      }
      final mpv = target.player;
      final openedMicroWindow = !_windowActive;
      if (openedMicroWindow) {
        try {
          await _setVerbose(mpv, true);
        } catch (_) {
          return ProbeSnapshot.unknown(
            method: _method,
            reason: 'log_level_unavailable',
          );
        }
      }
      try {
        final startVersion = _frameVersion;
        await _awaitNextFrame(startVersion);
        final now = PlaybackLatencyMonotonic.nowMs;
        final frame = _lastFrame;
        final audioParams = mpv.state.audioParams;
        final deviceName = mpv.state.audioDevice.name.trim();
        final device = deviceName.isEmpty ? null : deviceName;
        final format = frame?.format ?? audioParams.format;
        final sampleRate = frame?.sampleRate ?? audioParams.sampleRate;
        final channels = frame?.channels ?? audioParams.channelCount;

        if (frame == null || now - frame.monoMs > 2000) {
          return ProbeSnapshot.unknown(
            method: _method,
            reason: 'no_fresh_frame',
            format: format,
            sampleRate: sampleRate,
            channels: channels,
            device: device,
          );
        }
        if (_frameVersion == startVersion &&
            now - frame.monoMs > _maxFrameAgeForFallback.inMilliseconds) {
          return ProbeSnapshot.unknown(
            method: _method,
            reason: 'stale_frame',
            format: format,
            sampleRate: sampleRate,
            channels: channels,
            device: device,
          );
        }

        final native = mpv.platform;
        if (native is! NativePlayer) {
          return ProbeSnapshot.unknown(
            method: _method,
            reason: 'native_player_unavailable',
            format: format,
            sampleRate: sampleRate,
            channels: channels,
            device: device,
          );
        }
        String rawPts;
        try {
          rawPts = await native.getProperty('audio-pts');
        } catch (_) {
          rawPts = '';
        }
        final playingSeconds = parseMpvAudioPtsSeconds(rawPts);
        if (playingSeconds == null) {
          return ProbeSnapshot.unknown(
            method: _method,
            reason: 'audio_pts_unavailable',
            format: format,
            sampleRate: sampleRate,
            channels: channels,
            device: device,
          );
        }
        final startMs = target.currentMediaStart.inMilliseconds.toDouble();
        final submittedMs = frame.endPtsMs - startMs;
        final playingMs = playingSeconds * 1000.0 - startMs;
        final outLatMs = submittedMs - playingMs;
        if (!outLatMs.isFinite || outLatMs < -100 || outLatMs > 30000) {
          return ProbeSnapshot.unknown(
            method: _method,
            reason: 'implausible_out_lat',
            format: format,
            sampleRate: sampleRate,
            channels: channels,
            device: device,
            submittedMs: submittedMs,
            playingMs: playingMs,
          );
        }
        return ProbeSnapshot(
          kind: OutputLatencyKind.estimated,
          method: _method,
          monoMs: now,
          submittedMs: submittedMs,
          playingMs: playingMs,
          outLatMs: outLatMs,
          format: format,
          sampleRate: sampleRate,
          channels: channels,
          device: device,
        );
      } finally {
        if (openedMicroWindow) {
          try {
            await _setVerbose(mpv, false);
          } catch (_) {}
        }
      }
    });
  }

  @override
  Future<void> resetSession() {
    return _serialize(() async {
      _windowActive = false;
      await _detach();
    });
  }

  @override
  Future<void> dispose() {
    return _serialize(() async {
      _disposed = true;
      _windowActive = false;
      await _detach();
    });
  }
}
