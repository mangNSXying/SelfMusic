import 'dart:async';

/// 恢复流程当前所处阶段。
enum RecoveryStage {
  /// 没有恢复在跑。
  idle,

  /// 阶梯推进中（nudge / reseek / reopen）。
  recovering,

  /// 本曲恢复预算耗尽，交棒给上层策略（缓存/跳过）。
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
    this.cyclesPerTrack = 2,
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

  /// 同一首允许的完整阶梯轮数。超过即判本曲机制恢复失败，交棒上层。
  ///
  /// 2 轮 = 最多两次 reopen。慢流上反复重载只会丢弃已缓冲数据、位置原地打转，
  /// 必须有个硬上限。
  final int cyclesPerTrack;

  RecoveryConfig copyWith({
    Duration? nudgeDeadline,
    Duration? reseekDeadline,
    Duration? reopenLoadDeadline,
    Duration? reopenSeekDeadline,
    Duration? verifyWindow,
    Duration? verifyAdvance,
    int? cyclesPerTrack,
  }) {
    return RecoveryConfig(
      nudgeDeadline: nudgeDeadline ?? this.nudgeDeadline,
      reseekDeadline: reseekDeadline ?? this.reseekDeadline,
      reopenLoadDeadline: reopenLoadDeadline ?? this.reopenLoadDeadline,
      reopenSeekDeadline: reopenSeekDeadline ?? this.reopenSeekDeadline,
      verifyWindow: verifyWindow ?? this.verifyWindow,
      verifyAdvance: verifyAdvance ?? this.verifyAdvance,
      cyclesPerTrack: cyclesPerTrack ?? this.cyclesPerTrack,
    );
  }
}

/// 恢复流程需要宿主（[PlayerProvider]）提供的能力。
///
/// 只保留机制恢复原语：协调器只管「何时做哪一步、做完怎么判」；
/// 探测分诊、换线、缓存、挂起、跳歌等策略由上层统一决策。
abstract class RecoveryHost {
  /// 只下发 play()，不重新装载。返回是否成功发出。
  Future<bool> nudge();

  /// 在当前音源上 seek 到 [at] 并等待平台确认，超时返回 false。
  Future<bool> seekAndConfirm(Duration at, Duration deadline);

  /// 重建原生实例并重新装载，落到 [at]。成功仅代表装载+seek 已发出。
  Future<bool> reopen(Duration at, {required bool forceRecreate});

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

/// 播放恢复协调器：只负责「机制/流问题」的恢复阶梯。
///
/// 设计要点：
/// - **single-flight**：任何时候至多一个恢复流程在跑，重复触发只会更新目标位置。
/// - **每步都有截止期**：超时即升级到下一步，不依赖外部定时器二次判定。
/// - **成功由位置验证定义**：`onProgress` 观察到位置越过 `目标 + verifyAdvance`
///   才判成功，而不是「装载函数返回 true」。
/// - **故障周期预算**：同一条线路在一次故障周期内最多
///   [RecoveryConfig.cyclesPerTrack] 轮，耗尽即交棒；只有确认稳定播放后
///   才开启新周期（[resetEpisodeBudget]）。不得切回已耗尽线路由上层记录
///   已试线路保证，协调器只按传入的“曲目#线路”key 计账。
///
/// 失败后是重试、换线、缓存还是跳过，由调用方（PlayerProvider）基于探测
/// 诊断统一决策，不在这里分支。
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

  /// 预算 key：同一故障周期内按「曲目身份#线路」计账，换线才有独立预算。
  String? _budgetKey;
  int _cycles = 0;

  RecoveryStage get stage => _stage;
  RecoveryStep? get currentStep => _step;
  Duration get target => _target;
  bool get inFlight => _inFlight != null;

  /// 恢复流程是否应冻结断点写入：阶梯在跑都算。
  bool get freezesBreakpointWrites => _stage == RecoveryStage.recovering;

  /// 切换到新的预算 key（曲目#线路）时重置本线路预算。
  void resetTrackBudget(String trackKey) {
    if (_budgetKey == trackKey) return;
    _budgetKey = trackKey;
    _cycles = 0;
  }

  /// 开启新的故障周期：确认稳定播放或换曲后清空预算。
  ///
  /// 不能在每次失败入口无条件调用，否则同一轮故障里会无限重开；
  /// 只有真正播稳一段窗口后才代表上一次故障已经结束。
  void resetEpisodeBudget() {
    _budgetKey = null;
    _cycles = 0;
  }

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
  /// 被 await 卡住。新一次 [runLadder] 会清掉标记。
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

  /// 对当前音源执行一次机制恢复阶梯。
  ///
  /// [skipCheapSteps] 为 true 时跳过 nudge / reseek 直接 reopen：
  /// 位置停滞或网络刚恢复时旧连接已死，在旧连接上做廉价动作没有意义。
  Future<RecoveryOutcome> runLadder({
    required Duration at,
    bool skipCheapSteps = false,
  }) {
    final running = _inFlight;
    if (running != null) {
      // 已有恢复在跑：更新落点即可，不叠加第二条阶梯。
      if (at > _target) _target = at;
      _log('join at=${at.inMilliseconds}ms');
      return running;
    }
    final f = _run(at: at, skipCheapSteps: skipCheapSteps);
    _inFlight = f;
    return f.whenComplete(() => _inFlight = null);
  }

  Future<RecoveryOutcome> _run({
    required Duration at,
    required bool skipCheapSteps,
  }) async {
    _aborted = false;
    _abortReason = null;
    _target = at;
    _stage = RecoveryStage.recovering;
    _log('start at=${at.inMilliseconds}ms '
        'budget=${_cycles + 1}/${config.cyclesPerTrack}');

    // 预算耗尽：不再重载，交棒上层策略。
    if (_cycles >= config.cyclesPerTrack) {
      _log('budget exhausted cycles=$_cycles');
      _stage = RecoveryStage.exhausted;
      _step = null;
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

    // 1) nudge：仅当播放器处于「暂停但音源还在」时才值得试，最便宜。
    if (!skipCheapSteps && !host.isPlaying) {
      final ok = await _attempt(RecoveryStep.nudge, () async {
        final sent = await host.nudge();
        if (!sent) return false;
        return _verify(at);
      });
      if (ok != null) return ok;
    } else if (!skipCheapSteps) {
      _log('step=nudge skip reason=alreadyPlaying');
    }

    // 2) reseek：音源仍在，就当前连接重新定位。
    if (!skipCheapSteps) {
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

    // 阶梯走完仍失败：机制恢复耗尽，交棒上层（换线/缓存/跳过）。
    _step = null;
    _stage = RecoveryStage.exhausted;
    _log('exhaust attempts=$_cycles');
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

  void _log(String line) => log?.call('[rec] $line');
}
