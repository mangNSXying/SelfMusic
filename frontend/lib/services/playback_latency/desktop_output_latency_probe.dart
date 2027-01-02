import 'dart:async';
import 'dart:io';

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

/// 解析 mpv WASAPI 驱动的 trace 日志 `Device delay: 12345.6 us`，返回毫秒。
///
/// Windows 随 media_kit 分发的精简 libmpv 没有编译 lavfi 的 FFmpeg 滤镜
/// （`ashowinfo` 会直接报 `No such filter`，甚至导致音轨初始化失败），改用
/// WASAPI 驱动延迟 + `audio-buffer` 估算 mpv 的 AO 提交领先量。
double? parseMpvDeviceDelayMs(String text) {
  if (!text.contains('Device delay:')) return null;
  final raw = RegExp(r'Device delay:\s*([-+]?\d+(?:\.\d+)?)\s*us')
      .firstMatch(text)
      ?.group(1);
  if (raw == null) return null;
  final us = double.tryParse(raw);
  if (us == null || !us.isFinite) return null;
  return us / 1000.0;
}

/// mpv `ao_get_delay` 估算（提交到 AO 的音频领先当前播放位置的时间，毫秒）。
///
/// `written_audio_pts - playing_audio_pts = speed * ao_get_delay`，
/// 其中 `ao_get_delay = soft buffer（audio-buffer） + WASAPI 驱动延迟`。
/// soft buffer 在稳定播放时按配置容量估算；仅用于诊断，不参与播放控制。
double? estimateMpvAoOutputLatencyMs({
  required double audioBufferSec,
  required double deviceDelayMs,
  required double speed,
}) {
  if (!audioBufferSec.isFinite || audioBufferSec < 0 || audioBufferSec > 30) {
    return null;
  }
  if (!deviceDelayMs.isFinite || deviceDelayMs < 0 || deviceDelayMs > 10000) {
    return null;
  }
  if (!speed.isFinite || speed <= 0 || speed > 16) return null;
  final outLatMs = (audioBufferSec + deviceDelayMs / 1000.0) * speed * 1000.0;
  if (!outLatMs.isFinite || outLatMs < -100 || outLatMs > 30000) return null;
  return outLatMs;
}

/// Windows/Linux 桌面探针：
/// - Linux 等完整 mpv 使用 `lavfi=[ashowinfo]` 尾过滤器读取每帧结束 PTS；
/// - Windows 的 media_kit 精简 libmpv 没有 lavfi 滤镜（`ashowinfo` 不存在，
///   挂上还会导致音轨初始化失败），改用 `ao/wasapi` trace 的 `Device delay`
///   加 `audio-buffer` 估算 mpv AO 提交领先量；
/// - 两种路径都读取 mpv `audio-pts`（已扣除 AO delay 的播放位置）计算
///   `outLatMs = submittedMs - playingMs`；
/// - 采样失败（无帧/无驱动延迟、audio-pts 不可用、值明显不合理）一律返回
///   unknown。
///
/// 注意：mpv `time-pos/audio-pts` 本身已经扣除了 AO delay，`outLatMs` 是
/// 缓冲领先量，不等同于“报告进度领先真实出声”的校准偏移。
class DesktopOutputLatencyProbe implements OutputLatencyProbe {
  static const String _method = 'mpv_filter_pts';
  static const String _methodWindowsAo = 'mpv_ao_delay';
  static const Duration _frameWaitTimeout = Duration(milliseconds: 450);
  static const Duration _maxFrameAgeForFallback = Duration(milliseconds: 500);
  static const Duration _delayWaitTimeout = Duration(milliseconds: 300);
  static const Duration _maxDeviceDelayAge = Duration(milliseconds: 1000);
  static const String _windowsMsgLevel = 'all=status,ao/wasapi=trace';

  @override
  String get engine => 'mpv';

  MediaKitPlayer? _attached;
  Player? _mpv;
  StreamSubscription<PlayerLog>? _logSub;
  MpvAshowinfoFrame? _lastFrame;
  double? _prevRawEndMs;
  int _frameVersion = 0;
  Completer<void>? _frameWaiter;
  double? _deviceDelayMs;
  int? _deviceDelayMonoMs;
  int _deviceDelayVersion = 0;
  Completer<void>? _delayWaiter;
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
      // Windows 精简版 libmpv 未编译 lavfi 滤镜，挂 ashowinfo 会失败并可能让
      // 音轨初始化失败，因此 Windows 不再修改 af 链，改用 AO 延迟日志。
      if (!Platform.isWindows) {
        await MpvAfChainCoordinator.setProbeTail(mpv, true);
      }
      _logSub = mpv.stream.log.listen(_onMpvLog);
      _attached = target;
      _mpv = mpv;
      _lastFrame = null;
      _prevRawEndMs = null;
      _frameVersion++;
      _deviceDelayMs = null;
      _deviceDelayMonoMs = null;
      _deviceDelayVersion++;
      await _setLogWindow(mpv, false);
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
    _deviceDelayMs = null;
    _deviceDelayMonoMs = null;
    _deviceDelayVersion++;
    final waiter = _frameWaiter;
    _frameWaiter = null;
    if (waiter != null && !waiter.isCompleted) waiter.complete();
    final delayWaiter = _delayWaiter;
    _delayWaiter = null;
    if (delayWaiter != null && !delayWaiter.isCompleted) {
      delayWaiter.complete();
    }
    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
    if (mpv != null) {
      try {
        await _setLogWindow(mpv, false);
      } catch (_) {}
      if (!Platform.isWindows) {
        try {
          await MpvAfChainCoordinator.setProbeTail(mpv, false);
        } catch (_) {}
      }
    }
  }

  Future<void> _setLogWindow(Player mpv, bool enabled) async {
    final native = mpv.platform;
    if (native is! NativePlayer) return;
    await native.handle;
    if (Platform.isWindows) {
      // Windows：临时只让 ao/wasapi 输出 trace 日志，读取 `Device delay`；
      // msg-level 过滤掉 FFmpeg/解封装 trace，避免诊断窗口把日志流打爆。
      if (enabled) {
        try {
          await native.setProperty('msg-level', _windowsMsgLevel);
        } catch (_) {}
      }
      final level = (enabled ? 'trace' : 'error').toNativeUtf8();
      try {
        native.mpv.mpv_request_log_messages(native.ctx, level.cast());
      } finally {
        malloc.free(level);
      }
      if (!enabled) {
        try {
          await native.setProperty('msg-level', 'all=status');
        } catch (_) {}
      }
      return;
    }
    // 桌面非 Windows：运行期切换 libmpv 客户端日志级别：非诊断窗口只收 error，
    // 窗口内临时请求 v 级日志以拿到 FFmpeg ashowinfo 帧信息。
    final level = (enabled ? 'v' : 'error').toNativeUtf8();
    try {
      native.mpv.mpv_request_log_messages(native.ctx, level.cast());
    } finally {
      malloc.free(level);
    }
  }

  void _onMpvLog(PlayerLog event) {
    if (event.prefix.startsWith('ao/wasapi')) {
      final delayMs = parseMpvDeviceDelayMs(event.text);
      if (delayMs == null) return;
      _deviceDelayMs = delayMs;
      _deviceDelayMonoMs = PlaybackLatencyMonotonic.nowMs;
      _deviceDelayVersion++;
      final waiter = _delayWaiter;
      if (waiter != null && !waiter.isCompleted) waiter.complete();
      return;
    }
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

  Future<void> _awaitNextDeviceDelay(int startVersion) async {
    final waiter = Completer<void>();
    _delayWaiter = waiter;
    try {
      if (_deviceDelayVersion == startVersion) {
        await waiter.future.timeout(_delayWaitTimeout, onTimeout: () {});
      } else {
        waiter.complete();
      }
    } finally {
      if (identical(_delayWaiter, waiter)) _delayWaiter = null;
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
      await _setLogWindow(mpv, true);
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
        await _setLogWindow(mpv, false);
      } catch (_) {}
    });
  }

  @override
  Future<ProbeSnapshot> snapshot(AudioPlayer player) {
    return _serialize(() async {
      if (_disposed) {
        return ProbeSnapshot.unknown(
          method: Platform.isWindows ? _methodWindowsAo : _method,
          reason: 'disposed',
        );
      }
      final target = await _ensureAttached(player);
      if (target == null) {
        return ProbeSnapshot.unknown(
          method: Platform.isWindows ? _methodWindowsAo : _method,
          reason: 'player_not_found',
        );
      }
      final mpv = target.player;
      final openedMicroWindow = !_windowActive;
      if (openedMicroWindow) {
        try {
          await _setLogWindow(mpv, true);
        } catch (_) {
          return ProbeSnapshot.unknown(
            method: Platform.isWindows ? _methodWindowsAo : _method,
            reason: 'log_level_unavailable',
          );
        }
      }
      try {
        if (Platform.isWindows) {
          return await _snapshotWindowsAoDelay(target, mpv);
        }
        return await _snapshotMpvFilterPts(target, mpv);
      } finally {
        if (openedMicroWindow) {
          try {
            await _setLogWindow(mpv, false);
          } catch (_) {}
        }
      }
    });
  }

  Future<ProbeSnapshot> _snapshotWindowsAoDelay(
    MediaKitPlayer target,
    Player mpv,
  ) async {
    final audioParams = mpv.state.audioParams;
    final deviceName = mpv.state.audioDevice.name.trim();
    final device = deviceName.isEmpty ? null : deviceName;
    final format = audioParams.format;
    final sampleRate = audioParams.sampleRate;
    final channels = audioParams.channelCount;

    final now = PlaybackLatencyMonotonic.nowMs;
    final lastDelayMono = _deviceDelayMonoMs;
    final fresh = _deviceDelayMs != null &&
        lastDelayMono != null &&
        now - lastDelayMono <= _maxDeviceDelayAge.inMilliseconds;
    if (!fresh) {
      await _awaitNextDeviceDelay(_deviceDelayVersion);
    }
    final monoNow = PlaybackLatencyMonotonic.nowMs;
    final delayMs = _deviceDelayMs;
    final delayMono = _deviceDelayMonoMs;
    if (delayMs == null ||
        delayMono == null ||
        monoNow - delayMono > _maxDeviceDelayAge.inMilliseconds) {
      return ProbeSnapshot.unknown(
        method: _methodWindowsAo,
        reason: 'no_device_delay',
        format: format,
        sampleRate: sampleRate,
        channels: channels,
        device: device,
      );
    }
    if (!delayMs.isFinite || delayMs < 0) {
      return ProbeSnapshot.unknown(
        method: _methodWindowsAo,
        reason: 'implausible_device_delay',
        format: format,
        sampleRate: sampleRate,
        channels: channels,
        device: device,
      );
    }

    final native = mpv.platform;
    if (native is! NativePlayer) {
      return ProbeSnapshot.unknown(
        method: _methodWindowsAo,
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
        method: _methodWindowsAo,
        reason: 'audio_pts_unavailable',
        format: format,
        sampleRate: sampleRate,
        channels: channels,
        device: device,
      );
    }
    String rawBuffer;
    try {
      rawBuffer = await native.getProperty('audio-buffer');
    } catch (_) {
      rawBuffer = '';
    }
    final audioBufferSec = parseMpvAudioPtsSeconds(rawBuffer);
    if (audioBufferSec == null) {
      return ProbeSnapshot.unknown(
        method: _methodWindowsAo,
        reason: 'audio_buffer_unavailable',
        format: format,
        sampleRate: sampleRate,
        channels: channels,
        device: device,
      );
    }
    String rawSpeed;
    try {
      rawSpeed = await native.getProperty('speed');
    } catch (_) {
      rawSpeed = '';
    }
    final speed = parseMpvAudioPtsSeconds(rawSpeed) ?? 1.0;
    final outLatMs = estimateMpvAoOutputLatencyMs(
      audioBufferSec: audioBufferSec,
      deviceDelayMs: delayMs,
      speed: speed,
    );
    final startMs = target.currentMediaStart.inMilliseconds.toDouble();
    final playingMs = playingSeconds * 1000.0 - startMs;
    final submittedMs = playingMs + (outLatMs ?? 0.0);
    if (outLatMs == null) {
      return ProbeSnapshot.unknown(
        method: _methodWindowsAo,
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
      method: _methodWindowsAo,
      monoMs: monoNow,
      submittedMs: submittedMs,
      playingMs: playingMs,
      outLatMs: outLatMs,
      format: format,
      sampleRate: sampleRate,
      channels: channels,
      device: device,
    );
  }

  Future<ProbeSnapshot> _snapshotMpvFilterPts(
    MediaKitPlayer target,
    Player mpv,
  ) async {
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
