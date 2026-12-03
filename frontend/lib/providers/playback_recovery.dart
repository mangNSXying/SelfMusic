import 'dart:async';

import 'playback_fault.dart';

/// 恢复流程的触发来源。仅用于日志归因，不改变阶梯行为。
enum RecoveryTrigger { platformError, stall, netRecovered, manualPlay }

/// 恢复流程当前所处阶段。
enum RecoveryStage {
  /// 没有恢复在跑。
  idle,

  /// 阶梯推进中（nudge / reseek / reopen）。
  recovering,

  /// 音源不可达，暂停在原位等网络恢复。
  suspended,

  /// 本曲恢复预算耗尽，已交棒给跳歌。
  exhausted,
}

/// 恢复阶梯的每一步。
enum RecoveryStep {
  /// 只调 play()：播放器被暂停但音源仍在，最常见也最便宜。
  nudge,

  /// 就当前音源重新 seek 到目标位置并等确认。
  reseek,

  /// 重建原生实例 + 重新装载 + seek + 等确认。
  reopen,
}

/// 阶梯的时间预算。所有默认值都来自真机取证，含义见各字段注释。
class RecoveryConfig {
  const RecoveryConfig({
    this.nudgeDeadline = const Duration(milliseconds: 1500),
    this.reseekDeadline = const Duration(seconds: 5),
    this.reopenLoadDeadline = const Duration(seconds: 15),
    this.reopenSeekDeadline = const Duration(seconds: 5),
    this.verifyWindow = const Duration(seconds: 3),
    this.verifyAdvance = const Duration(seconds: 1),
    this.probeInterval = const Duration(seconds: 4),
    this.probeTimeout = const Duration(seconds: 5),
    this.stallTimeout = const Duration(seconds: 12),
    this.stallCheckInterval = const Duration(seconds: 2),
    this.cyclesPerTrack = 2,
    this.skipLimit = 3,
  });

  /// nudge（裸 play）后等待位置前进的时长。播放器被暂停时恢复几乎瞬时，
  /// 超时说明不是「暂停」而是「流真断了」，升级到 reseek。
  final Duration nudgeDeadline;

  /// reseek 的确认截止期。需覆盖远端 FLAC 的 Range 重开耗时。
  final Duration reseekDeadline;

  /// reopen 中装载（load）的截止期，与 [_loadUrlTimeout] 同量级。
  final Duration reopenLoadDeadline;

  /// reopen 中 seek 的确认截止期。真机曾出现 seek 永不回调，必须能超时。
  final Duration reopenSeekDeadline;

  /// 一次恢复动作完成后，等待位置真正前进的窗口。
  final Duration verifyWindow;

  /// 判定「真的在播」所需的最小前进量：位置越过「目标 + 该值」才算验证成功。
  ///
  /// 用 1s 而不是 tick 级：原生 timeUpdate 有抖动，且 seek 到位后首帧位置
  /// 可能仍等于目标值。
  final Duration verifyAdvance;

  /// 挂起后探针间隔（1 字节 Range 可达性判定）。
  final Duration probeInterval;

  /// 单次探针超时。
  final Duration probeTimeout;

  /// 停滞判定阈值：位置连续该时长不前进即认为卡死。
  ///
  /// 这是**最慢**的探测器，只在平台不上报错误时兜底；正常错误应走
  /// [RecoveryTrigger.platformError] 立即恢复，不等这个超时。
  final Duration stallTimeout;

  /// 停滞检查周期。
  final Duration stallCheckInterval;

  /// 同一首允许的完整阶梯轮数。超过即判本曲不可播，交棒跳歌。
  ///
  /// 2 轮 = 最多两次 reopen。慢流上反复重载只会丢弃已缓冲数据、位置原地打转，
  /// 必须有个硬上限。
  final int cyclesPerTrack;

  /// 连续多少首恢复失败后停止播放（避免无限跳歌）。
  final int skipLimit;

  RecoveryConfig copyWith({
    Duration? nudgeDeadline,
    Duration? reseekDeadline,
    Duration? reopenLoadDeadline,
    Duration? reopenSeekDeadline,
    Duration? verifyWindow,
    Duration? verifyAdvance,
    Duration? probeInterval,
    Duration? probeTimeout,
    Duration? stallTimeout,
    Duration? stallCheckInterval,
    int? cyclesPerTrack,
    int? skipLimit,
  }) {
    return RecoveryConfig(
      nudgeDeadline: nudgeDeadline ?? this.nudgeDeadline,
      reseekDeadline: reseekDeadline ?? this.reseekDeadline,
      reopenLoadDeadline: reopenLoadDeadline ?? this.reopenLoadDeadline,
      reopenSeekDeadline: reopenSeekDeadline ?? this.reopenSeekDeadline,
      verifyWindow: verifyWindow ?? this.verifyWindow,
      verifyAdvance: verifyAdvance ?? this.verifyAdvance,
      probeInterval: probeInterval ?? this.probeInterval,
      probeTimeout: probeTimeout ?? this.probeTimeout,
      stallTimeout: stallTimeout ?? this.stallTimeout,
      stallCheckInterval: stallCheckInterval ?? this.stallCheckInterval,
      cyclesPerTrack: cyclesPerTrack ?? this.cyclesPerTrack,
      skipLimit: skipLimit ?? this.skipLimit,
    );
  }
}

/// 恢复流程需要宿主（[PlayerProvider]）提供的能力。
///
/// 刻意只暴露 6 个方法：协调器只管「何时做哪一步、做完怎么判」，
/// 不碰队列、断点、UI 通知等播放器内部状态。
abstract class RecoveryHost {
  /// 只下发 play()，不重新装载。返回是否成功发出。
  Future<bool> nudge();

  /// 在当前音源上 seek 到 [at] 并等待平台确认，超时返回 false。
  Future<bool> seekAndConfirm(Duration at, Duration deadline);

  /// 重建原生实例并重新装载，落到 [at]。成功仅代表装载+seek 已发出。
  Future<bool> reopen(Duration at, {required bool forceRecreate});

  /// 1 字节 Range 可达性探测。异常视为不可达。
  Future<bool> probe();

  /// 网络不可达：暂停在原位并进入挂起等待（由探针驱动恢复）。
  Future<void> suspend(Duration at, String reason);

  /// 本曲预算耗尽：跳下一首；连败到 [RecoveryConfig.skipLimit] 则停播。
  Future<void> skip(String reason);

  /// 当前是否仍在播放（用于 nudge 前判断是否真的需要 play）。
  bool get isPlaying;
}

/// 一次恢复尝试的结论，供宿主决定后续副作用（toast / 断点写入等）。
class RecoveryOutcome {
  const RecoveryOutcome({
    required this.stage,
    required this.success,
    this.step,
    this.position = Duration.zero,
    this.message,
  });

  final RecoveryStage stage;
  final bool success;
  final RecoveryStep? step;

  /// 成功时的落点；失败时为尝试的目标位置。
  final Duration position;
  final String? message;

  @override
  String toString() => 'RecoveryOutcome(${stage.name}, success=$success, '
      'step=${step?.name}, pos=${position.inMilliseconds}ms)';
}

/// 播放恢复协调器：把「错误 / 停滞 / 网络恢复 / 手动播放」四个入口
/// 收敛成一条有截止期的阶梯。
///
/// 设计要点：
/// - **single-flight**：任何时候至多一个恢复流程在跑，重复触发只会更新目标位置。
/// - **每步都有截止期**：超时即升级到下一步，不依赖外部定时器二次判定。
/// - **成功由位置验证定义**：`onProgress` 观察到位置越过 `目标 + verifyAdvance`
///   才判成功，而不是「装载函数返回 true」。这样「恢复中」与「恢复卡死」
///   才可区分（真机事故：seek 挂 16s 无人察觉，触发第二次重载）。
/// - **每曲预算**：同一首最多 [RecoveryConfig.cyclesPerTrack] 轮，耗尽即跳歌。
class RecoveryCoordinator {
  RecoveryCoordinator({
    required this.config,
    required this.host,
    this.log,
  });

  RecoveryConfig config;
  final RecoveryHost host;
  final void Function(String line)? log;

  /// 恢复进行中的目标位置（单一事实）。
  Duration _target = Duration.zero;
  RecoveryStage _stage = RecoveryStage.idle;
  RecoveryStep? _step;
  Future<RecoveryOutcome>? _inFlight;

  /// 本次验证窗口的观察状态。
  bool _verified = false;
  Duration _verifiedFloor = Duration.zero;

  /// 中止标记：切歌/退出后置位，让在途阶梯在下一个检查点立刻收手。
  bool _aborted = false;

  /// 中止原因（日志用）。
  String? _abortReason;

  /// 每曲预算。key = 曲目身份；换曲时由 [resetTrackBudget] 清理。
  String? _budgetKey;
  int _cycles = 0;
  int _skipStreak = 0;

  RecoveryStage get stage => _stage;
  RecoveryStep? get currentStep => _step;
  Duration get target => _target;
  bool get inFlight => _inFlight != null;

  /// 恢复流程是否应冻结断点写入：挂起中或阶梯在跑都算。
  bool get freezesBreakpointWrites =>
      _stage == RecoveryStage.recovering || _stage == RecoveryStage.suspended;

  /// 切换曲目时重置本曲预算（连败计数不重置，它跨曲累计）。
  void resetTrackBudget(String trackKey) {
    if (_budgetKey == trackKey) return;
    _budgetKey = trackKey;
    _cycles = 0;
  }

  /// 装载成功后清零连败计数。
  void noteLoadSuccess() => _skipStreak = 0;

  /// 位置前进通知：用于验证「恢复真的成功了」。
  void onProgress(Duration pos) {
    // 记录当前位置：动作可能在 _verify 开始前就已推进（seek 到位后原生立刻
    // 上报），只靠订阅会漏掉这一拍，导致明明恢复了却判超时。
    if (pos > _lastSeenPos) _lastSeenPos = pos;
    if (_stage != RecoveryStage.recovering) return;
    if (pos > _verifiedFloor) _verified = true;
  }

  /// 最近一次上报的位置（验证起点用）。
  Duration _lastSeenPos = Duration.zero;

  /// 切歌接管/退出：静默中止当前恢复，不产生任何副作用。
  ///
  /// 只置标记，不等待：在途阶梯会在下一个检查点自行退出，避免 abort 本身
  /// 被 await 卡住。新一次 [trigger] 会清掉标记。
  void abort() {
    if (_inFlight == null && _stage == RecoveryStage.idle) return;
    _log('abort');
    _aborted = true;
    _abortReason = '切歌接管';
    _inFlight = null;
    _stage = RecoveryStage.idle;
    _step = null;
  }

  /// 是否仍在恢复中且未被中止。
  bool get _alive => !_aborted;

  /// 清除挂起态（手动切歌/停止时）。
  void clearSuspension() {
    if (_stage == RecoveryStage.suspended) _stage = RecoveryStage.idle;
  }

  /// 触发一次恢复。重复调用复用同一个 in-flight 流程（只更新目标位置）。
  Future<RecoveryOutcome> trigger({
    required RecoveryTrigger trigger,
    required PlaybackFault fault,
    required Duration at,
  }) {
    final running = _inFlight;
    if (running != null) {
      // 已有恢复在跑：更新落点即可，不叠加第二条阶梯。
      if (at > _target) _target = at;
      _log('join trigger=${trigger.name} at=${at.inMilliseconds}ms');
      return running;
    }
    final f = _run(trigger: trigger, fault: fault, at: at);
    _inFlight = f;
    return f.whenComplete(() => _inFlight = null);
  }

  Future<RecoveryOutcome> _run({
    required RecoveryTrigger trigger,
    required PlaybackFault fault,
    required Duration at,
  }) async {
    _aborted = false;
    _abortReason = null;
    _target = at;
    _stage = RecoveryStage.recovering;
    _log('start trigger=${trigger.name} fault=${fault.kind.name}'
        '${fault.code == null ? '' : ' code=${fault.code}'}'
        ' at=${at.inMilliseconds}ms budget=${_cycles + 1}/${config.cyclesPerTrack}');

    // 不可重试的故障（鉴权/资源不存在）径直跳歌，不进阶梯。
    if (!fault.retryable) {
      _log('unrecoverable fault=${fault.kind.name} action=skip');
      _stage = RecoveryStage.exhausted;
      _step = null;
      await host.skip(fault.message);
      return RecoveryOutcome(
        stage: RecoveryStage.exhausted,
        success: false,
        position: at,
        message: fault.message,
      );
    }

    // 预算耗尽：不再重载，保持原位交棒跳歌。
    if (_cycles >= config.cyclesPerTrack) {
      _log('budget exhausted cycles=$_cycles action=skip');
      _stage = RecoveryStage.exhausted;
      _step = null;
      await host.skip('恢复预算耗尽');
      return RecoveryOutcome(
        stage: RecoveryStage.exhausted,
        success: false,
        position: at,
        message: '恢复预算耗尽',
      );
    }
    _cycles++;

    // 中止检查：前面可能有 await，切歌可能已发生。
    if (!_alive) return _abortedOutcome(at);

    // ---- 先探可达性（仅瞬态故障）----
    // 网络真断时，seek/reopen 都要等满各自截止期才失败，用户会先经历几十秒
    // 无反应。探针是 1 字节 Range，几秒内就能给出结论：
    //   - 不可达 → 直接挂起，一个动作都不试（试也必然失败，还掩盖真实原因）
    //   - 可达   → 才值得走阶梯（说明是连接/原生状态坏了，不是网络没了）
    if (fault.waitForNetwork && !await _probeSafe()) {
      _log('suspend reason=probeUnreachable at=${at.inMilliseconds}ms');
      _stage = RecoveryStage.suspended;
      _step = null;
      await host.suspend(at, '音源不可达');
      return RecoveryOutcome(
        stage: RecoveryStage.suspended,
        success: false,
        position: at,
        message: '音源不可达，已挂起等待恢复',
      );
    }

    // ---- 阶梯 ----
    // 触发源决定起步方式：
    // - 停滞（位置冻住）/ 网络恢复后：旧连接已死，对同一连接再 seek 或裸 play
    //   都没有意义（真机事故里首次恢复正是 seek 挂了 16s）。直接 reopen。
    // - 平台错误：音源可能只是被打断（如暂停/瞬时 IO），先试便宜的 nudge/reseek。
    final cheapStepsOk =
        trigger != RecoveryTrigger.stall && trigger != RecoveryTrigger.netRecovered;

    // 1) nudge：仅当播放器处于「暂停但音源还在」时才值得试，最便宜。
    if (cheapStepsOk && !host.isPlaying) {
      final ok = await _attempt(RecoveryStep.nudge, () async {
        final sent = await host.nudge();
        if (!sent) return false;
        return _verify(at);
      });
      if (ok != null) return ok;
    } else if (cheapStepsOk) {
      _log('step=nudge skip reason=alreadyPlaying');
    }

    // 2) reseek：音源仍在，就当前连接重新定位。
    if (cheapStepsOk) {
      final reseekOk = await _attempt(RecoveryStep.reseek, () async {
        final ok = await host.seekAndConfirm(at, config.reseekDeadline);
        if (!ok) return false;
        return _verify(at);
      });
      if (reseekOk != null) return reseekOk;
    }
    // 3) reopen：重建实例 + 新连接（唯一能治「连接本身坏了」的手段）。
    final reopenOk = await _attempt(RecoveryStep.reopen, () async {
      final ok = await host.reopen(at, forceRecreate: true);
      if (!ok) return false;
      return _verify(at);
    });
    if (reopenOk != null) return reopenOk;

    // 阶梯走完仍失败：到这里说明音源**可达但播不了**（不可达的已在入口处
    // 挂起了）。这不是网络问题，再挂起只会无限期卡住，直接交棒跳歌。
    _step = null;
    _stage = RecoveryStage.exhausted;
    _skipStreak++;
    _log('exhaust attempts=$_cycles streak=$_skipStreak action=skip');
    await host.skip('恢复阶梯耗尽');
    return RecoveryOutcome(
      stage: RecoveryStage.exhausted,
      success: false,
      position: at,
      message: '恢复阶梯耗尽',
    );
  }

  /// 执行一步并等待验证。成功返回 outcome；失败返回 null 让调用方升级下一步。
  Future<RecoveryOutcome?> _attempt(
    RecoveryStep step,
    Future<bool> Function() action,
  ) async {
    _step = step;
    final sw = Stopwatch()..start();
    _log('step=${step.name} target=${_target.inMilliseconds}ms'
        ' deadlineMs=${_deadlineOf(step).inMilliseconds}');
    bool ok;
    try {
      ok = await action();
    } catch (e) {
      _log('step=${step.name} outcome=error $e');
      return null;
    }
    if (!_alive) return _abortedOutcome(_target);
    if (!ok) {
      _log('step=${step.name} outcome=timeout'
          ' elapsedMs=${sw.elapsedMilliseconds} -> next');
      return null;
    }
    _stage = RecoveryStage.idle;
    _step = null;
    _log('step=${step.name} outcome=verified'
        ' elapsedMs=${sw.elapsedMilliseconds}');
    return RecoveryOutcome(
      stage: RecoveryStage.idle,
      success: true,
      step: step,
      position: _target,
    );
  }

  RecoveryOutcome _abortedOutcome(Duration at) {
    _log('outcome=aborted reason=${_abortReason ?? '-'}');
    _stage = RecoveryStage.idle;
    _step = null;
    return RecoveryOutcome(
      stage: RecoveryStage.idle,
      success: false,
      position: at,
      message: '恢复已中止',
    );
  }

  Duration _deadlineOf(RecoveryStep step) => switch (step) {
        RecoveryStep.nudge => config.nudgeDeadline,
        RecoveryStep.reseek => config.reseekDeadline,
        RecoveryStep.reopen =>
          config.reopenLoadDeadline + config.reopenSeekDeadline,
      };

  /// 等待位置真正越过「目标 + verifyAdvance」。
  ///
  /// 这是整套恢复机制的判据核心：动作返回 true 只说明指令发出去了，
  /// 只有位置真的走了才算恢复成功。
  Future<bool> _verify(Duration at) async {
    _verified = false;
    _verifiedFloor = at + config.verifyAdvance;
    // 动作可能在调用本方法前就已上报了新位置：先补判一次，避免漏掉那一拍。
    if (_lastSeenPos > _verifiedFloor) return true;
    final deadline = DateTime.now().add(config.verifyWindow);
    while (DateTime.now().isBefore(deadline)) {
      if (_verified) return true;
      // 中止（切歌/退出）后不得继续轮询：否则会跨测试/跨曲目残留一个定时器，
      // 在新场景里误触发恢复。
      if (_aborted) return false;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return _verified;
  }

  Future<bool> _probeSafe() async {
    try {
      return await host.probe().timeout(config.probeTimeout);
    } catch (_) {
      return false;
    }
  }

  /// 挂起态下探针成功：重新从挂起位置走阶梯。
  Future<RecoveryOutcome> resumeFromSuspension({
    required PlaybackFault fault,
    required Duration at,
  }) async {
    _log('resume probeOk at=${at.inMilliseconds}ms');
    _stage = RecoveryStage.idle;
    return trigger(trigger: RecoveryTrigger.netRecovered, fault: fault, at: at);
  }

  void _log(String line) => log?.call('[rec] $line');
}
