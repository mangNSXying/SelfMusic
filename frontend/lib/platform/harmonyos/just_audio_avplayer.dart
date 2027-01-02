import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

/// 鸿蒙 AVPlayer `audioInterrupt` 的 hint 类型。
enum AvPlayerFocusHint { pause, resume, stop, duck, unduck }

/// 一次原生音频焦点中断（由 `AvPlayerBridge.ets` 上报）。
class AvPlayerFocusEvent {
  final String playerId;
  final AvPlayerFocusHint hint;

  /// 系统已强制暂停/停止（`INTERRUPT_FORCE`）。
  final bool forced;

  /// 中断发生前 AVPlayer 是否处于 playing。系统强制暂停不会把 state 改成
  /// paused，该字段必须在调用 pause() 前采样。
  final bool wasPlaying;

  /// 中断时刻的原生位置（毫秒）；未知时为 null。
  final Duration? position;

  const AvPlayerFocusEvent({
    required this.playerId,
    required this.hint,
    required this.forced,
    required this.wasPlaying,
    this.position,
  });
}

final StreamController<AvPlayerFocusEvent> _focusEvents =
    StreamController<AvPlayerFocusEvent>.broadcast();

/// 全局焦点事件流：PlayerProvider 经 `AudioFocusPlatform` 消费。
Stream<AvPlayerFocusEvent> get avPlayerFocusEvents => _focusEvents.stream;

/// 鸿蒙系统 AVPlayer 的 just_audio 平台实现（ohos 播放后端）。
///
/// 与 PlayerProvider / just_audio 同契约：应用层不感知后端差异。
/// 差异只有两处：
/// - 位置/时长由 ArkTS 侧 AVPlayer 事件上报（timeUpdate 默认 100ms），
///   不再用 200ms Dart Timer 轮询；
/// - 错误经 `playbackEventMessageStream.addError` 冒泡（just_audio 0.9.46
///   只认流上的 error；PlaybackEventMessage.errorCode 不会被消费）。
///
/// 通道协议见 `frontend/ohos/entry/src/main/ets/media/AvPlayerBridge.ets`。
class AvPlayerJustAudio extends JustAudioPlatform {
  static const MethodChannel _channel = MethodChannel('selfmusic/avplayer');
  static const EventChannel _eventChannel =
      EventChannel('selfmusic/avplayer/events');

  final Map<String, AvPlayerHandle> _players = {};
  bool _listening = false;

  /// just_audio 事件通道全局只订阅一次（事件带 playerId 分发）。
  void _ensureListening() {
    if (_listening) return;
    _listening = true;
    _eventChannel.receiveBroadcastStream().listen(
      (dynamic event) {
        if (event is! Map) return;
        final id = event['playerId'];
        if (id is! String) return;
        _players[id]?.handleEvent(event);
      },
      onError: (Object e) {
        debugPrint('[AvPlayerJustAudio] 事件通道错误: $e');
      },
    );
  }

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    _ensureListening();
    final id = request.id;
    await _channel.invokeMethod<void>('createPlayer', {'playerId': id});
    final handle = AvPlayerHandle(id);
    _players[id] = handle;
    return handle;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(
      DisposePlayerRequest request) async {
    final handle = _players.remove(request.id);
    await handle?.release();
    return DisposePlayerResponse();
  }

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
      DisposeAllPlayersRequest request) async {
    try {
      await _channel.invokeMethod<void>('disposeAll');
    } catch (e) {
      debugPrint('[AvPlayerJustAudio] disposeAll 异常: $e');
    }
    for (final handle in _players.values) {
      await handle.release(notifyNative: false);
    }
    _players.clear();
    return DisposeAllPlayersResponse();
  }
}

/// 单个 just_audio 播放器句柄：命令转发 + 原生事件 → PlaybackEventMessage。
class AvPlayerHandle extends AudioPlayerPlatform {
  AvPlayerHandle(super.id);

  static const MethodChannel _channel = MethodChannel('selfmusic/avplayer');

  final StreamController<PlaybackEventMessage> _events =
      StreamController<PlaybackEventMessage>.broadcast();

  /// 原生播放态回传：鸿蒙系统强制暂停音频流时 AVPlayer.state 仍是 playing，
  /// 只有桥里的 audioInterrupt 回调能感知。把原生 paused/stopped 同步给
  /// just_audio，`playing`/进度条才不会继续假走。
  final StreamController<PlayerDataMessage> _playerData =
      StreamController<PlayerDataMessage>.broadcast();

  ProcessingStateMessage _processingState = ProcessingStateMessage.idle;
  Duration _position = Duration.zero;
  Duration _buffered = Duration.zero;
  Duration? _duration;
  bool _loading = false;
  bool _transcodeStream = false;
  bool _released = false;

  /// 适配层认为原生正在播放（用于 wasPlaying 缺失时仍能同步 UI）。
  bool _playing = false;

  /// 已发出但原生尚未回调 seekDone 的目标位置（null = 无未决 seek）。
  ///
  /// just_audio 的 `seek()` 依赖平台 `seek` Future 的完成来表示命令结束；
  /// 鸿蒙 AVPlayer 对远程源的 seek 可能永久挂起且不报错。这里让平台 seek
  /// Future 等到原生 `seekDone` / 超时 / 被新请求取代才完成，上层（恢复阶梯
  /// 与齐播闭环）才能真正把它当成“已定位到目标”使用。
  Duration? _pendingSeekTarget;
  DateTime? _pendingSeekAt;
  Completer<void>? _pendingSeekCompleter;
  Timer? _pendingSeekGuardTimer;

  /// 与原生 seek 看门狗（3s）错开，作为事件丢失时的最后兜底。
  static const Duration _seekFutureTimeout = Duration(milliseconds: 3500);

  /// 当前适配层记录的播放倍率（用于跳过重复下发）。
  double _speed = 1.0;

  void _abortPendingSeek(PlatformException error) {
    _pendingSeekGuardTimer?.cancel();
    _pendingSeekGuardTimer = null;
    final completer = _pendingSeekCompleter;
    _pendingSeekCompleter = null;
    _pendingSeekTarget = null;
    _pendingSeekAt = null;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(error);
    }
  }

  void _completePendingSeek() {
    _pendingSeekGuardTimer?.cancel();
    _pendingSeekGuardTimer = null;
    final completer = _pendingSeekCompleter;
    _pendingSeekCompleter = null;
    _pendingSeekTarget = null;
    _pendingSeekAt = null;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }

  /// 当前未决 seek 的目标与已等待时长（null = 无未决 seek）。
  Duration? get pendingSeekTarget => _pendingSeekTarget;
  Duration? get pendingSeekAge => _pendingSeekAt == null
      ? null
      : DateTime.now().difference(_pendingSeekAt!);

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  @override
  Stream<PlayerDataMessage> get playerDataMessageStream => _playerData.stream;

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    final source = request.audioSourceMessage;
    if (source is! UriAudioSourceMessage) {
      throw UnsupportedError(
          '[AvPlayerHandle] 不支持的音源类型: ${source.runtimeType}');
    }
    final uri = source.uri;
    _loading = true;
    _transcodeStream = uri.contains('/transcode/stream');
    _duration = null;
    _buffered = Duration.zero;
    _position = request.initialPosition ?? Duration.zero;
    _processingState = ProcessingStateMessage.loading;
    // 新装载会 reset 原生实例，上一个 seek 的 pending 状态随实例一起失效。
    _abortPendingSeek(PlatformException(
      code: 'seekSuperseded',
      message: '装载开始，旧 seek 不再等待',
    ));
    _emit();

    String? filePath;
    var playUrl = uri;
    if (uri.startsWith('file://')) {
      filePath = Uri.parse(uri).toFilePath();
      playUrl = '';
    }
    final args = <String, dynamic>{
      'playerId': id,
      if (filePath != null) 'filePath': filePath else 'url': playUrl,
      'headersJson': jsonEncode(source.headers ?? const <String, String>{}),
      'initialPositionMs': request.initialPosition?.inMilliseconds ?? 0,
    };
    // 原生 load 会 reset+prepare（位置归零后按 initialPositionMs seek）：任何
    // 播中重载都从这里开始，导出日志必须能对上「为什么声音回到开头」。
    debugPrint('[avplayer] load id=$id file=${filePath ?? playUrl} '
        'initialMs=${request.initialPosition?.inMilliseconds ?? 0}');
    try {
      Map<dynamic, dynamic>? result;
      try {
        result =
            await _channel.invokeMethod<Map<dynamic, dynamic>>('load', args);
      } on PlatformException catch (e) {
        if (_released || !_isNativeMissing(e)) rethrow;
        // 原生实例已不在，而 just_audio 仍认为平台处于激活态、不会自行重建
        // （见 AvPlayerBridge.detachEntry 注释的竞态）。不在这里兜底就只能
        // 重启应用：重建一次原生实例后重试本次装载。
        await _channel.invokeMethod<void>('createPlayer', {'playerId': id});
        result =
            await _channel.invokeMethod<Map<dynamic, dynamic>>('load', args);
      }
      final ms = result?['durationMs'];
      _duration = (!_transcodeStream && ms is num && ms > 0)
          ? Duration(milliseconds: ms.toInt())
          : null;
      _processingState = ProcessingStateMessage.ready;
      debugPrint('[avplayer] load ok id=$id '
          'durationMs=${ms is num ? ms.toInt() : -1}');
      return LoadResponse(duration: _duration);
    } finally {
      _loading = false;
      _emit();
    }
  }

  /// 原生按 playerId 找不到实例（load 之外的错误消息不带 id）。
  static bool _isNativeMissing(PlatformException e) =>
      e.code == '404' && (e.message?.contains('播放器不存在') ?? false);

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    if (_released) return PlayResponse();
    debugPrint('[avplayer] play id=$id pos=${_position.inMilliseconds}ms '
        'state=${_processingState.name}');
    try {
      await _channel.invokeMethod<void>('play', {'playerId': id});
      debugPrint('[avplayer] play ok id=$id state=${_processingState.name}');
    } catch (e) {
      debugPrint('[avplayer] play failed id=$id: $e');
      rethrow;
    }
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    if (_released) return PauseResponse();
    debugPrint('[avplayer] pause id=$id pos=${_position.inMilliseconds}ms '
        'state=${_processingState.name}');
    await _channel.invokeMethod<void>('pause', {'playerId': id});
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    if (_released) return SeekResponse();
    final pos = request.position ?? Duration.zero;
    debugPrint('[avplayer] seek id=$id target=${pos.inMilliseconds}ms '
        'before=${_position.inMilliseconds}ms');
    // 新的 seek 覆盖旧未决请求：旧 Future 必须显式失败，不能让它误以为到位。
    final previous = _pendingSeekCompleter;
    if (previous != null) {
      _pendingSeekGuardTimer?.cancel();
      _pendingSeekGuardTimer = null;
      _pendingSeekCompleter = null;
      _pendingSeekTarget = null;
      _pendingSeekAt = null;
      if (!previous.isCompleted) {
        previous.completeError(PlatformException(
          code: 'seekSuperseded',
          message: 'seek 被新的请求取代',
        ));
      }
    }
    final completer = Completer<void>();
    _pendingSeekCompleter = completer;
    _pendingSeekTarget = pos;
    _pendingSeekAt = DateTime.now();
    _pendingSeekGuardTimer = Timer(_seekFutureTimeout, () {
      if (!identical(_pendingSeekCompleter, completer)) return;
      _pendingSeekTarget = null;
      _pendingSeekAt = null;
      _pendingSeekCompleter = null;
      _pendingSeekGuardTimer = null;
      if (!completer.isCompleted) {
        completer.completeError(PlatformException(
          code: 'seekTimeout',
          message: 'seek 未在预期时间内完成',
        ));
      }
    });
    _position = pos;
    _emit();
    try {
      await _channel.invokeMethod<void>('seek', {
        'playerId': id,
        'positionMs': pos.inMilliseconds,
      });
    } catch (e) {
      if (identical(_pendingSeekCompleter, completer)) {
        _pendingSeekGuardTimer?.cancel();
        _pendingSeekGuardTimer = null;
        _pendingSeekCompleter = null;
        _pendingSeekTarget = null;
        _pendingSeekAt = null;
      }
      rethrow;
    }
    await completer.future;
    return SeekResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async {
    if (_released) return SetVolumeResponse();
    try {
      await _channel.invokeMethod<void>('setVolume', {
        'playerId': id,
        'volume': request.volume,
      });
    } catch (e) {
      // 音量异常不影响播放主链路（与平台侧静默口径一致）。
      debugPrint('[AvPlayerHandle] setVolume 忽略异常: $e');
    }
    return SetVolumeResponse();
  }

  // ---- 应用未使用的能力：保持 just_audio 内部调用不炸 ----

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async {
    if (_released) return SetSpeedResponse();
    final rate = request.speed;
    if ((rate - _speed).abs() < 1e-9) return SetSpeedResponse();
    try {
      await _channel.invokeMethod<void>('setPlaybackRate', {
        'playerId': id,
        'rate': rate,
      });
      _speed = rate;
      return SetSpeedResponse();
    } on PlatformException catch (e) {
      debugPrint('[avplayer] setPlaybackRate 失败 id=$id rate=$rate: '
          '${e.code} ${e.message}');
      rethrow;
    } catch (e) {
      throw PlatformException(
        code: 'setPlaybackRate',
        message: 'AVPlayer 不支持连续倍率: $e',
      );
    }
  }

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async =>
      SetLoopModeResponse();

  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest request) async =>
      SetPitchResponse();

  @override
  Future<SetShuffleModeResponse> setShuffleMode(
          SetShuffleModeRequest request) async =>
      SetShuffleModeResponse();

  @override
  Future<SetSkipSilenceResponse> setSkipSilence(
          SetSkipSilenceRequest request) async =>
      SetSkipSilenceResponse();

  // ---------- 原生事件 → just_audio ----------

  void handleEvent(Map<dynamic, dynamic> event) {
    if (_released) return;
    final type = event['type'];
    switch (type) {
      case 'state':
        final state = event['state'];
        if (state is String) {
          // paused 状态自带原生真实停顿位置：先刷新 _position 再 _emit，
          // 防止手动暂停后进度条回跳到上一次 timeUpdate。
          final positionMs = event['positionMs'];
          if (positionMs is num && positionMs >= 0) {
            _position = Duration(milliseconds: positionMs.toInt());
          }
          debugPrint('[avplayer] state id=$id $state pos='
              '${positionMs is num ? positionMs.toInt() : _position.inMilliseconds}ms');
          _onNativeState(state);
        }
        break;
      case 'position':
        final value = event['value'];
        if (value is num) {
          final nextMs = value.toInt();
          final prevMs = _position.inMilliseconds;
          // 原生位置异常回退/前跳：播中「回到开头」或未记日志的 seek 会在这里。
          if (prevMs - nextMs > 1000) {
            debugPrint('[avplayer] pos regress id=$id prev=${prevMs}ms '
                'next=${nextMs}ms state=${_processingState.name}');
          } else if (nextMs - prevMs > 3000) {
            debugPrint('[avplayer] pos jump id=$id prev=${prevMs}ms '
                'next=${nextMs}ms state=${_processingState.name}');
          }
          _position = Duration(milliseconds: nextMs);
          _emit();
        }
        break;
      case 'duration':
        final value = event['value'];
        if (!_transcodeStream && value is num) {
          final ms = value.toInt();
          final next = ms > 0 ? Duration(milliseconds: ms) : null;
          if (next != _duration) {
            _duration = next;
            _emit();
          }
        }
        break;
      case 'buffered':
        final infoType = event['infoType'];
        final value = event['value'];
        if (infoType is! num) break;
        // BufferingInfoType：START=1 / END=2 / PERCENT=3 / CACHED_DURATION=4。
        switch (infoType.toInt()) {
          case 1: // BUFFERING_START：原生开始等数据 → buffering 态。
            if (_processingState == ProcessingStateMessage.ready ||
                _processingState == ProcessingStateMessage.buffering) {
              _processingState = ProcessingStateMessage.buffering;
              _emit();
            }
            break;
          case 2: // BUFFERING_END：数据到位 → 回 ready。
            if (_processingState == ProcessingStateMessage.buffering) {
              _processingState = ProcessingStateMessage.ready;
              _emit();
            }
            break;
          case 4: // CACHED_DURATION：已缓存时长（ms）→ bufferedPosition。
            if (value is num) {
              _buffered = Duration(milliseconds: value.toInt());
              _emit();
            }
            break;
        }
        break;
      case 'seekDone':
        final value = event['value'];
        if (value is num) {
          debugPrint('[avplayer] seekDone id=$id pos=${value.toInt()}ms');
          _position = Duration(milliseconds: value.toInt());
          // 只在确认位置与目标相符时清除；原生若回了别的位置（被新 seek 覆盖、
          // 或被服务端重定向到起点），保留未决状态让上层按超时处理。
          final target = _pendingSeekTarget;
          if (target == null ||
              (_position - target).abs() <= const Duration(seconds: 2)) {
            _completePendingSeek();
          }
          _emit();
        }
        break;
      case 'seekTimeout':
        // 原生 seek 看门狗到期：AVPlayer 对远程源的 seek 可能永不回调且不报错。
        // 保留 _pendingSeekTarget（不当作成功），并把错误投出去让恢复阶梯
        // 立刻升级到「重建实例」，而不是继续等位置前进。
        final target = event['targetMs'];
        final waited = _pendingSeekAt == null
            ? Duration.zero
            : DateTime.now().difference(_pendingSeekAt!);
        debugPrint('[avplayer] seekTimeout id=$id '
            'target=${target is num ? target.toInt() : -1}ms '
            'waited=${waited.inMilliseconds}ms');
        final timeoutError = PlatformException(
          code: 'seekTimeout',
          message: '原生 seek 未在预期时间内完成'
              '${target is num ? '（目标 ${target.toInt()}ms）' : ''}',
        );
        final pending = _pendingSeekCompleter;
        _pendingSeekGuardTimer?.cancel();
        _pendingSeekGuardTimer = null;
        _pendingSeekCompleter = null;
        _pendingSeekTarget = null;
        _pendingSeekAt = null;
        if (pending != null && !pending.isCompleted) {
          pending.completeError(timeoutError);
        }
        _events.addError(timeoutError);
        break;
      case 'audioInterrupt':
        _onAudioInterrupt(event);
        break;
      case 'diag':
        final message = event['message'];
        if (message is String) {
          debugPrint('[avplayer:native] id=$id $message');
        }
        break;
      case 'error':
        final code = event['code'];
        final message = event['message'];
        debugPrint('[avplayer] error id=$id code=$code msg=$message');
        // 顺序关键：必须先投错误、后发 idle。
        //
        // just_audio 收到 processingState=idle 会在同一拍同步调用
        // `_setPlatformActive(false)`（just_audio.dart `_playbackEventSubject`
        // 监听器），它开头就 `_playbackEventSubscription?.cancel()`——紧随其后
        // 排队的 addError 因订阅已取消而永久丢失。真机表现：AVPlayer 报错后
        // PlayerProvider 的 `_onPlaybackError` 一次都没被调用，只能等 12s 看门狗
        // 兜底（2026-12-03 日志 07:05:40 → 07:05:54，13.9s 无声）。
        //
        // 这里不再改 idle：错误本身已足以让上层重新装载，而 idle 会触发平台
        // 停用、dispose 原生实例，把「可恢复的错误」变成「必须重建」。
        final err = PlatformException(
          code: '$code',
          message: message is String ? message : 'AVPlayer 错误',
        );
        _abortPendingSeek(err);
        _events.addError(err);
        break;
    }
  }

  void _onNativeState(String state) {
    switch (state) {
      case 'prepared':
        _processingState = ProcessingStateMessage.ready;
        _emit();
        break;
      case 'playing':
        _processingState = ProcessingStateMessage.ready;
        _emit();
        _setPlaying(true);
        break;
      case 'paused':
        _processingState = ProcessingStateMessage.ready;
        _emit();
        _setPlaying(false);
        break;
      case 'completed':
        _processingState = ProcessingStateMessage.completed;
        _position = _duration ?? _position;
        _emit();
        // 不在这里翻 playing=false：PlayerProvider 依赖 st.playing 为 true
        // 处理自动续播；完成态由 processingState=completed 表达。
        break;
      case 'stopped':
      case 'idle':
        // load 期间 reset 产生的 idle/stopped 归 load 内部状态机，不外泄成
        // ProcessingState.idle（会触发 just_audio 停用平台实例）。
        if (_loading) return;
        _processingState = ProcessingStateMessage.idle;
        _emit();
        _setPlaying(false);
        break;
    }
  }

  /// 原生 audioInterrupt → Dart。
  ///
  /// 关键顺序：
  /// 1. 先投递焦点事件，让 PlayerProvider 置「焦点暂停」标记；
  /// 2. 再用中断时刻的原生位置刷新 _position 并翻转 playing=false。
  ///    这样 just_audio 的 position getter 从墙钟插值立刻退回停顿点 T1，
  ///    Provider 收口时保存的断点也是 T1，而不是假走的 T2。
  void _onAudioInterrupt(Map<dynamic, dynamic> event) {
    final hint = _focusHintOf(event['hint']);
    if (hint == null) return;
    final forced = event['forced'] == true || event['forced'] == 1;
    final wasPlaying = event['wasPlaying'] == true || event['wasPlaying'] == 1;
    final rawPosition = event['positionMs'];
    final position = rawPosition is num && rawPosition >= 0
        ? Duration(milliseconds: rawPosition.toInt())
        : null;

    debugPrint('[avplayer] interrupt id=$id hint=${hint.name} '
        'forced=$forced wasPlaying=$wasPlaying '
        'pos=${position?.inMilliseconds ?? -1}ms playing=$_playing');

    _focusEvents.add(AvPlayerFocusEvent(
      playerId: id,
      hint: hint,
      forced: forced,
      wasPlaying: wasPlaying,
      position: position,
    ));

    if ((hint == AvPlayerFocusHint.pause || hint == AvPlayerFocusHint.stop) &&
        (wasPlaying || _playing)) {
      if (position != null) _position = position;
      _emit();
      _setPlaying(false);
    }
  }

  static AvPlayerFocusHint? _focusHintOf(dynamic raw) {
    switch (raw) {
      case 'pause':
        return AvPlayerFocusHint.pause;
      case 'resume':
        return AvPlayerFocusHint.resume;
      case 'stop':
        return AvPlayerFocusHint.stop;
      case 'duck':
        return AvPlayerFocusHint.duck;
      case 'unduck':
        return AvPlayerFocusHint.unduck;
    }
    return null;
  }

  void _setPlaying(bool value) {
    _playing = value;
    _emitPlaying(value);
  }

  void _emitPlaying(bool value) {
    if (_released || _playerData.isClosed) return;
    _playerData.add(PlayerDataMessage(playing: value));
  }

  Future<void> release({bool notifyNative = true}) async {
    if (_released) return;
    _released = true;
    _abortPendingSeek(PlatformException(
      code: 'released',
      message: '播放器已释放',
    ));
    if (notifyNative) {
      try {
        await _channel.invokeMethod<void>('dispose', {'playerId': id});
      } catch (e) {
        debugPrint('[AvPlayerHandle] dispose 异常: $e');
      }
    }
    await _events.close();
    await _playerData.close();
  }

  void _emit() {
    if (_released || _events.isClosed) return;
    _events.add(PlaybackEventMessage(
      processingState: _processingState,
      updateTime: DateTime.now(),
      updatePosition: _position,
      bufferedPosition: _buffered,
      duration: _duration,
      icyMetadata: null,
      currentIndex: 0,
      androidAudioSessionId: null,
    ));
  }
}
