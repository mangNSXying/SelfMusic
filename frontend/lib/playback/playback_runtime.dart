import 'dart:async';

import 'package:just_audio/just_audio.dart';

import 'playback_session.dart';

const int _initialActiveSeekLatencyMs = 80;
const int _maxActiveSeekLatencyMs = 250;
const int _maxSeekLeadMarginMs = 30;

/// 根据活跃播放中成功 seek 延迟样本预测下一次定位的提前量。
///
/// - 没有任何样本时使用保守初值（80ms），避免启动后的首次定位按 0ms 提前量
///   天然落后一整跳；
/// - 取中位数并叠加有上限的 p75 余量，覆盖网络不佳时 seek 完成耗时向长尾偏移；
/// - 总提前量封顶（250ms），避免单个长样本把定位目标推过头。
int predictActiveSeekLatencyMsFromSamples(List<int> samples) {
  if (samples.isEmpty) return _initialActiveSeekLatencyMs;
  final sorted = List<int>.of(samples)..sort();
  final mid = sorted.length ~/ 2;
  final median = sorted.length.isOdd
      ? sorted[mid]
      : ((sorted[mid - 1] + sorted[mid]) / 2).round();
  final p75Index = ((sorted.length - 1) * 0.75).round();
  final p75 = sorted[p75Index];
  final margin = (p75 - median).clamp(0, _maxSeekLeadMarginMs).toInt();
  return (median + margin).clamp(0, _maxActiveSeekLatencyMs).toInt();
}

/// 期望状态的播放位置锚点：在本地单调时钟 [anchorMonoMs] 时刻应处于
/// [positionMs]，之后按 [timelineRate] 推进。
class PlaybackPositionTarget {
  const PlaybackPositionTarget({
    required this.positionMs,
    required this.anchorMonoMs,
    this.timelineRate = 1.0,
  });

  final int positionMs;
  final int anchorMonoMs;
  final double timelineRate;

  Duration positionAt(int monoNowMs) {
    final elapsed = monoNowMs - anchorMonoMs;
    final delta = (elapsed * timelineRate).round();
    final value = positionMs + delta;
    return Duration(milliseconds: value < 0 ? 0 : value);
  }
}

/// 上层提交给运行时的期望状态。运行时比较期望与实际后自行决定起播、等待、
/// seek、倍率或恢复，不再由外部拼装物理命令序列。
class PlaybackDesiredState {
  const PlaybackDesiredState({
    required this.revision,
    this.itemId,
    this.sessionId,
    this.timelineVersion,
    this.playing = false,
    this.target,
    this.rate,
    this.expectedEpoch,
    this.allowSeek = true,
    this.seekThresholdMs = 450,
    this.startupAlign = false,
    this.startupDelayMs = 150,
    this.minRate = 0.88,
    this.maxRate = 1.12,
  });

  final int revision;
  final String? itemId;
  final String? sessionId;
  final int? timelineVersion;
  final bool playing;
  final PlaybackPositionTarget? target;
  final double? rate;
  final int? expectedEpoch;
  final bool allowSeek;
  final int seekThresholdMs;
  final bool startupAlign;
  final int startupDelayMs;
  final double minRate;
  final double maxRate;
}

enum PlaybackRuntimePhase {
  idle,
  loading,
  ready,
  starting,
  playing,
  paused,
  seeking,
  recovering,
  failed,
}

class PlaybackRuntimeSnapshot {
  const PlaybackRuntimeSnapshot({
    required this.epoch,
    required this.instanceEpoch,
    required this.phase,
    required this.nativeAdvancing,
    required this.playing,
    required this.position,
    required this.rate,
    required this.health,
    required this.desiredRevision,
    this.reason,
  });

  final int epoch;
  final int instanceEpoch;
  final PlaybackRuntimePhase phase;
  final bool nativeAdvancing;
  final bool playing;
  final Duration position;
  final double rate;
  final String health;
  final int desiredRevision;
  final String? reason;
}

/// 运行时对原生会话的观察回调。策略和逻辑状态仍留在上层；运行时只负责
/// 物理会话的所有权、事件分发、看门狗与期望状态协调。
class PlaybackRuntimeHooks {
  const PlaybackRuntimeHooks({
    required this.buildPlayer,
    required this.onActiveState,
    required this.onActivePosition,
    required this.onActivePlaybackEvent,
    required this.onActiveError,
    required this.onStandbyState,
    required this.onStandbyProgress,
    required this.onStandbyPlaybackEvent,
    required this.onStandbyError,
    required this.onStageState,
    required this.onStagePlaybackEvent,
    required this.onStageError,
    required this.onPlayStuck,
  });

  final AudioPlayer Function({required bool standby}) buildPlayer;
  final void Function(PlaybackSession session, PlayerState state) onActiveState;
  final void Function(PlaybackSession session, Duration position)
      onActivePosition;
  final void Function(PlaybackSession session, PlaybackEvent event)
      onActivePlaybackEvent;
  final void Function(PlaybackSession session, Object error) onActiveError;
  final void Function(PlaybackSession session, PlayerState state)
      onStandbyState;
  final void Function(PlaybackSession session) onStandbyProgress;
  final void Function(PlaybackSession session, PlaybackEvent event)
      onStandbyPlaybackEvent;
  final void Function(PlaybackSession session, Object error) onStandbyError;
  final void Function(PreparedPlaybackStage stage, PlayerState state)
      onStageState;
  final void Function(PreparedPlaybackStage stage, PlaybackEvent event)
      onStagePlaybackEvent;
  final void Function(PreparedPlaybackStage stage, Object error) onStageError;
  final void Function(PlaybackSession session, Duration anchor, int epoch)
      onPlayStuck;
}

/// 物理播放运行时：唯一创建/替换/销毁原生播放器和监听原生事件的地方。
///
/// 活动、备用、预载三类会话以及原生推进确认、起播看门狗都集中在这里；
/// 上层只读会话快照或提交期望状态，不再直接管理物理实例生命周期。
class PlaybackRuntime {
  PlaybackRuntime(this._hooks);

  final PlaybackRuntimeHooks _hooks;

  PlaybackSession? _active;
  PlaybackSession? _standby;
  final Map<String, PreparedPlaybackStage> _stages = {};
  int _generation = 0;

  bool _nativeAdvancing = false;
  int _nativeAnchorMs = 0;
  int _epoch = 0;
  int _instanceEpoch = 0;
  int _desiredRevision = 0;
  PlaybackDesiredState? _desired;
  PlaybackRuntimePhase _phase = PlaybackRuntimePhase.idle;
  String _health = 'unknown';
  String? _reason;
  double _rate = 1.0;
  int _lastCompletedRevision = 0;
  final List<({int revision, Completer<void> completer})> _desireWaiters = [];
  int _advancingSinceMonoMs = 0;
  bool _disposed = false;

  Timer? _playStuckTimer;
  int _playStuckSeq = 0;
  bool _playStuckFired = false;

  // 播放中真实 seek 延迟样本（不含暂停/预载态），供期望状态定位预测。
  final List<int> _activeSeekLatencySamplesMs = <int>[];
  Completer<void>? _advanceWaiter;
  Future<void>? _reconcileFuture;
  bool _reconcileAgain = false;

  PlaybackSession? get active => _active;
  PlaybackSession? get standby => _standby;
  Iterable<PreparedPlaybackStage> get stages => _stages.values;
  Iterable<String> get stageKeys => _stages.keys;
  int get stageCount => _stages.length;
  PreparedPlaybackStage? stage(String key) => _stages[key];
  bool get hasStages => _stages.isNotEmpty;
  int get generation => _generation;

  bool get nativeAdvancing => _nativeAdvancing;
  int get epoch => _epoch;
  int get instanceEpoch => _instanceEpoch;
  int get desiredRevision => _desiredRevision;
  PlaybackRuntimePhase get phase => _phase;
  String get health => _health;
  String? get reason => _reason;
  double get rate => _rate;

  PlaybackRuntimeSnapshot get snapshot => PlaybackRuntimeSnapshot(
        epoch: _epoch,
        instanceEpoch: _instanceEpoch,
        phase: _phase,
        nativeAdvancing: _nativeAdvancing,
        playing: _active?.player.playing ?? false,
        position: _active?.player.position ?? Duration.zero,
        rate: _rate,
        health: _health,
        desiredRevision: _desiredRevision,
        reason: _reason,
      );

  void updateLifecycleEpochs(int epoch, int instanceEpoch) {
    if (epoch != _epoch || instanceEpoch != _instanceEpoch) {
      _epoch = epoch;
      _instanceEpoch = instanceEpoch;
      _activeSeekLatencySamplesMs.clear();
    }
  }

  void setPhase(PlaybackRuntimePhase phase, {String? reason}) {
    _phase = phase;
    _reason = reason;
  }

  void setHealth(String health) {
    _health = health;
  }

  void resetNativePlaybackProgress({int? anchorMs}) {
    _nativeAdvancing = false;
    _nativeAnchorMs = anchorMs ?? _active?.player.position.inMilliseconds ?? 0;
    _advancingSinceMonoMs = 0;
    _playStuckFired = false;
    cancelPlayStuckWatchdog();
  }

  void noteNativePlaybackProgress(Duration nativePos) {
    if (_nativeAdvancing) return;
    if (nativePos.inMilliseconds > _nativeAnchorMs) {
      _nativeAdvancing = true;
      _advancingSinceMonoMs = DateTime.now().millisecondsSinceEpoch;
      cancelPlayStuckWatchdog();
      _phase = PlaybackRuntimePhase.playing;
      _health = 'ok';
      final waiter = _advanceWaiter;
      _advanceWaiter = null;
      if (waiter != null && !waiter.isCompleted) waiter.complete();
    }
  }

  void armPlayStuckWatchdog(
      PlaybackSession session, int epoch, Duration anchor) {
    if (_disposed) return;
    cancelPlayStuckWatchdog();
    if (_nativeAdvancing || _playStuckFired) return;
    if (!session.player.playing ||
        session.player.processingState != ProcessingState.ready) {
      return;
    }
    final seq = _playStuckSeq;
    final stalledAt = anchor;
    _playStuckTimer = Timer(const Duration(milliseconds: 1800), () {
      _playStuckTimer = null;
      if (_disposed || seq != _playStuckSeq) return;
      if (!identical(_active, session) || _epoch != epoch) return;
      if (_nativeAdvancing || !session.player.playing) return;
      _playStuckFired = true;
      _phase = PlaybackRuntimePhase.recovering;
      _reason = 'playStuck';
      _hooks.onPlayStuck(session, stalledAt, epoch);
    });
  }

  void cancelPlayStuckWatchdog() {
    _playStuckSeq++;
    _playStuckTimer?.cancel();
    _playStuckTimer = null;
  }

  void resetPlayStuckAttempt() {
    _playStuckFired = false;
  }

  // ---------- 会话所有权 ----------

  PlaybackSession spawnSession({bool standby = false}) {
    final player = _hooks.buildPlayer(standby: standby);
    final session = PlaybackSession(
      generation: ++_generation,
      player: player,
      standby: standby,
    );
    _wireSession(session);
    return session;
  }

  void _wireSession(PlaybackSession session) {
    final p = session.player;
    session.addSubscription(p.playerStateStream.listen((st) {
      if (session.disposed || _disposed) return;
      if (identical(_active, session)) {
        _onActiveState(session, st);
      } else if (identical(_standby, session)) {
        _hooks.onStandbyState(session, st);
      } else {
        final stage = _stageOfSession(session);
        if (stage != null) _hooks.onStageState(stage, st);
      }
    }));
    session.addSubscription(p.positionStream.listen((pos) {
      if (session.disposed || _disposed) return;
      if (identical(_standby, session)) {
        _hooks.onStandbyProgress(session);
        return;
      }
      if (!identical(_active, session)) return;
      _hooks.onActivePosition(session, pos);
    }));
    session.addSubscription(p.playbackEventStream.listen((e) {
      if (session.disposed || _disposed) return;
      if (identical(_active, session)) {
        _hooks.onActivePlaybackEvent(session, e);
      } else if (identical(_standby, session)) {
        _hooks.onStandbyPlaybackEvent(session, e);
      } else {
        final stage = _stageOfSession(session);
        if (stage != null) _hooks.onStagePlaybackEvent(stage, e);
      }
    }, onError: (Object e, StackTrace st) {
      if (session.disposed || _disposed) return;
      if (identical(_active, session)) {
        _hooks.onActiveError(session, e);
      } else if (identical(_standby, session)) {
        _hooks.onStandbyError(session, e);
      } else {
        final stage = _stageOfSession(session);
        if (stage != null) _hooks.onStageError(stage, e);
      }
    }));
  }

  void _onActiveState(PlaybackSession session, PlayerState st) {
    if (st.playing) {
      _phase = st.processingState == ProcessingState.ready
          ? PlaybackRuntimePhase.playing
          : PlaybackRuntimePhase.starting;
    } else {
      _phase = PlaybackRuntimePhase.paused;
      _nativeAdvancing = false;
      cancelPlayStuckWatchdog();
      _phase = PlaybackRuntimePhase.paused;
    }
    if (st.playing && st.processingState == ProcessingState.ready) {
      if (!_nativeAdvancing) {
        _playStuckFired = false;
        // 由上层回调负责调用 reset/arm 以保持既有逻辑一致；这里只修正阶段。
      }
    }
    _hooks.onActiveState(session, st);
  }

  PreparedPlaybackStage? _stageOfSession(PlaybackSession session) {
    for (final stage in _stages.values) {
      if (identical(stage.session, session)) return stage;
    }
    return null;
  }

  void setActive(PlaybackSession? session) {
    _active = session;
    if (session != null) {
      session.standby = false;
      _phase = PlaybackRuntimePhase.loading;
    }
  }

  PlaybackSession? takeActive() {
    final old = _active;
    _active = null;
    return old;
  }

  void setStandby(PlaybackSession? session) {
    _standby = session;
  }

  PlaybackSession? takeStandby() {
    final old = _standby;
    _standby = null;
    return old;
  }

  void putStage(PreparedPlaybackStage stage) {
    _stages[stage.key] = stage;
  }

  PreparedPlaybackStage? removeStage(String key,
      {PreparedPlaybackStage? only}) {
    final current = _stages[key];
    if (current == null) return null;
    if (only != null && !identical(current, only)) return null;
    _stages.remove(key);
    return current;
  }

  List<PreparedPlaybackStage> removeStagesWhere(
      bool Function(String key, PreparedPlaybackStage stage) test) {
    final removed = <PreparedPlaybackStage>[];
    final keys = _stages.keys.where((k) => test(k, _stages[k]!)).toList();
    for (final key in keys) {
      final stage = _stages.remove(key);
      if (stage != null) removed.add(stage);
    }
    return removed;
  }

  bool stageAlive(PreparedPlaybackStage stage) =>
      !stage.cancelled &&
      !stage.consumed &&
      !stage.session.disposed &&
      identical(_stages[stage.key], stage);

  PlaybackSession? stageSession(PreparedPlaybackStage stage) {
    if (!identical(_stages[stage.key], stage)) return null;
    _stages.remove(stage.key);
    stage.consumed = true;
    return stage.session;
  }

  List<PlaybackSession> get allSessions {
    final out = <PlaybackSession>[];
    if (_active != null) out.add(_active!);
    if (_standby != null) out.add(_standby!);
    for (final stage in _stages.values) {
      out.add(stage.session);
    }
    return out;
  }

  Future<void> disposeSession(PlaybackSession? session) {
    if (session == null) return Future<void>.value();
    return session.cleanupFuture ??= _disposeSessionNow(session);
  }

  Future<void> _disposeSessionNow(PlaybackSession session) async {
    session.disposed = true;
    if (identical(_active, session)) _active = null;
    if (identical(_standby, session)) _standby = null;
    await session.cancelSubscriptions();
    try {
      await session.player.dispose();
    } catch (_) {}
  }

  Future<void> disposeAll() async {
    _disposed = true;
    cancelPlayStuckWatchdog();
    final sessions = allSessions;
    _active = null;
    _standby = null;
    _stages.clear();
    for (final session in sessions) {
      await disposeSession(session);
    }
  }

  // ---------- 物理传输命令 ----------

  Future<void> play(PlaybackSession session) => session.player.play();
  Future<void> pause(PlaybackSession session) => session.player.pause();
  Future<void> seek(PlaybackSession session, Duration target) =>
      session.player.seek(target);
  Future<void> setSpeed(PlaybackSession session, double rate) =>
      session.player.setSpeed(rate);
  Future<void> stop(PlaybackSession session) => session.player.stop();

  // ---------- 期望状态协调 ----------

  int recordActiveSeekLatency(int elapsedMs) {
    if (elapsedMs <= 0 || elapsedMs >= 2000) {
      return predictedActiveSeekLatencyMs;
    }
    _activeSeekLatencySamplesMs.add(elapsedMs);
    if (_activeSeekLatencySamplesMs.length > 5) {
      _activeSeekLatencySamplesMs.removeAt(0);
    }
    return predictedActiveSeekLatencyMs;
  }

  int get predictedActiveSeekLatencyMs =>
      predictActiveSeekLatencyMsFromSamples(_activeSeekLatencySamplesMs);

  void clearSeekLatency() => _activeSeekLatencySamplesMs.clear();

  /// 提交期望状态并触发串行协调。物理动作只在这里按状态机顺序执行：
  /// 起播未确认推进前不 seek；等待期间新状态到来会自动作废旧意图。
  void submitDesiredState(
    PlaybackDesiredState desired, {
    required Future<({bool confirmed, int elapsedMs, int epoch, bool timeout})>
            Function(Duration target)
        seekSync,
    required Future<bool> Function(double rate) applyRate,
    required Future<void> Function() startPlayback,
    required Future<void> Function() pausePlayback,
    required Future<void> Function(Duration target) recoverStuck,
  }) {
    if (_disposed) return;
    if (desired.revision < _desiredRevision) return;
    _desired = desired;
    _desiredRevision = desired.revision;
    _runReconcile(desired.revision, seekSync, applyRate, startPlayback,
        pausePlayback, recoverStuck);
  }

  Future<void> waitForDesired(int revision,
      {Duration timeout = const Duration(seconds: 4)}) {
    if (_lastCompletedRevision >= revision) return Future<void>.value();
    final completer = Completer<void>();
    _desireWaiters.add((revision: revision, completer: completer));
    return completer.future.timeout(timeout, onTimeout: () {});
  }

  void _completeDesiredRevision(int revision) {
    if (revision > _lastCompletedRevision) {
      _lastCompletedRevision = revision;
    }
    final done = _desireWaiters
        .where((w) => w.revision <= _lastCompletedRevision)
        .toList();
    for (final w in done) {
      _desireWaiters.remove(w);
      if (!w.completer.isCompleted) w.completer.complete();
    }
  }

  void _runReconcile(
    int revision,
    Future<({bool confirmed, int elapsedMs, int epoch, bool timeout})> Function(
            Duration target)
        seekSync,
    Future<bool> Function(double rate) applyRate,
    Future<void> Function() startPlayback,
    Future<void> Function() pausePlayback,
    Future<void> Function(Duration target) recoverStuck,
  ) {
    if (_reconcileFuture != null) {
      _reconcileAgain = true;
      return;
    }
    late final Future<void> future;
    future = _reconcileLoop(
            seekSync, applyRate, startPlayback, pausePlayback, recoverStuck)
        .whenComplete(() {
      _completeDesiredRevision(revision);
      if (identical(_reconcileFuture, future)) {
        _reconcileFuture = null;
      }
      if (_reconcileAgain && !_disposed && _desired != null) {
        _reconcileAgain = false;
        final latest = _desired!;
        _runReconcile(latest.revision, seekSync, applyRate, startPlayback,
            pausePlayback, recoverStuck);
      }
    });
    _reconcileFuture = future;
  }

  Future<void> _reconcileLoop(
    Future<({bool confirmed, int elapsedMs, int epoch, bool timeout})> Function(
            Duration target)
        seekSync,
    Future<bool> Function(double rate) applyRate,
    Future<void> Function() startPlayback,
    Future<void> Function() pausePlayback,
    Future<void> Function(Duration target) recoverStuck,
  ) async {
    final desired = _desired;
    if (desired == null || _disposed) return;
    final expectedEpoch = desired.expectedEpoch;
    if (expectedEpoch != null && expectedEpoch != _epoch) {
      _reason = 'staleEpoch';
      return;
    }
    final startEpoch = _epoch;
    final session = _active;
    if (session == null || session.disposed) return;

    if (desired.playing && !session.player.playing) {
      await startPlayback();
      if (_disposed || !identical(_desired, desired)) return;
      if (!identical(_active, session) || _epoch != startEpoch) return;
    }
    if (!desired.playing && session.player.playing) {
      await pausePlayback();
      if (_disposed || !identical(_desired, desired)) return;
      if (!identical(_active, session) || _epoch != startEpoch) return;
    }

    if (desired.playing && !_nativeAdvancing) {
      // 等原生 playing 且位置真正推进；期间绝不 seek，避免卡死过渡态。
      final deadline = DateTime.now().add(const Duration(milliseconds: 2200));
      while (!_disposed &&
          identical(_desired, desired) &&
          identical(_active, session) &&
          _epoch == startEpoch &&
          !_nativeAdvancing &&
          DateTime.now().isBefore(deadline)) {
        _advanceWaiter ??= Completer<void>();
        await _advanceWaiter!.future
            .timeout(const Duration(milliseconds: 100), onTimeout: () {});
      }
      if (_disposed || !identical(_desired, desired)) return;
      if (!identical(_active, session) || _epoch != startEpoch) return;
      if (!_nativeAdvancing) {
        if (!_playStuckFired && desired.playing) {
          _playStuckFired = true;
          _phase = PlaybackRuntimePhase.recovering;
          _reason = 'playStuck';
          final target = desired.target
                  ?.positionAt(DateTime.now().millisecondsSinceEpoch) ??
              session.player.position;
          await recoverStuck(target);
        }
        return;
      }
    }

    if (desired.target != null && desired.allowSeek) {
      if (desired.startupAlign && _advancingSinceMonoMs > 0) {
        final waitMs = desired.startupDelayMs -
            (DateTime.now().millisecondsSinceEpoch - _advancingSinceMonoMs);
        if (waitMs > 0) {
          await Future<void>.delayed(Duration(milliseconds: waitMs));
        }
        if (_disposed || !identical(_desired, desired)) return;
        if (!identical(_active, session) || _epoch != startEpoch) return;
      }
      final canSeek = desired.playing
          ? _nativeAdvancing
          : session.player.processingState == ProcessingState.ready;
      if (canSeek) {
        final nowMono = DateTime.now().millisecondsSinceEpoch;
        final target = desired.target!.positionAt(nowMono);
        final current = session.player.position;
        final drift = (current.inMilliseconds - target.inMilliseconds).abs();
        if (drift > desired.seekThresholdMs) {
          final wasActiveSeek = desired.playing && _nativeAdvancing;
          _phase = PlaybackRuntimePhase.seeking;
          final predicted = desired.target!.positionAt(
              DateTime.now().millisecondsSinceEpoch +
                  (desired.playing ? predictedActiveSeekLatencyMs : 0));
          final res = await seekSync(predicted);
          if (_disposed || !identical(_desired, desired)) return;
          if (!identical(_active, session) || _epoch != startEpoch) return;
          if (res.confirmed &&
              wasActiveSeek &&
              identical(_active, session) &&
              res.epoch == _epoch) {
            recordActiveSeekLatency(res.elapsedMs);
          }
          // seek 会复位运行时推进确认，需要下一轮期望状态再继续倍率微调。
          if (!_nativeAdvancing) return;
        }
        if (_disposed || !identical(_desired, desired)) return;
      }
    }

    if (desired.rate != null && _nativeAdvancing) {
      final clamped =
          desired.rate!.clamp(desired.minRate, desired.maxRate).toDouble();
      if ((clamped - session.player.speed).abs() >= 0.00005) {
        final ok = await applyRate(clamped);
        if (_disposed || !identical(_desired, desired)) return;
        if (!identical(_active, session) || _epoch != startEpoch) return;
        if (ok) {
          _rate = clamped;
        }
      } else {
        _rate = clamped;
      }
    }
    if (!_disposed &&
        identical(_desired, desired) &&
        identical(_active, session)) {
      _phase = desired.playing
          ? (_nativeAdvancing
              ? PlaybackRuntimePhase.playing
              : PlaybackRuntimePhase.starting)
          : PlaybackRuntimePhase.paused;
    }
  }
}
