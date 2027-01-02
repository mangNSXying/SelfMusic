import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/control/playback_control_provider.dart';
import 'package:selfmusic/playback/playback_runtime.dart';

/// 按控制层真实节奏（250ms 采样一次、实际位置按倍率推进）模拟软对齐闭环。
class _SoftLoopResult {
  _SoftLoopResult(this.errors, this.rates);

  /// 每个周期推进 250ms 后的实际偏差（actual - expected）。
  final List<double> errors;

  /// 每个周期下发的倍率。
  final List<double> rates;

  double get finalErrorMs => errors.last;

  int settleTicks(double bandMs) {
    for (var i = 0; i < errors.length; i++) {
      if (errors.skip(i).every((e) => e.abs() <= bandMs)) return i + 1;
    }
    return errors.length;
  }

  double get maxRateDeviation =>
      rates.fold<double>(0, (m, r) => math.max(m, (r - 1.0).abs()));

  double get maxOvershootMs {
    final initial = errors.isEmpty ? 0.0 : errors.first;
    // 用初始偏差方向判断反向过冲；仅统计稳定前的反向幅度。
    final sign = initial >= 0 ? 1.0 : -1.0;
    var over = 0.0;
    for (final e in errors) {
      if (e * sign < 0) over = math.max(over, e.abs());
    }
    return over;
  }
}

_SoftLoopResult _simulateSoft({
  required double initialErrorMs,
  int ticks = 40,
  bool startup = false,
  double noiseMs = 0,
  int seed = 1,
}) {
  final controller = GroupSyncController();
  final rng = math.Random(seed);
  var error = initialErrorMs;
  var startupWindow = startup;
  final errors = <double>[];
  final rates = <double>[];
  for (var t = 0; t < ticks; t++) {
    final measured = noiseMs == 0
        ? error
        : error + (rng.nextDouble() * 2 - 1) * noiseMs;
    final rate = controller.update(
      errorMs: measured,
      dtSeconds: 0.25,
      maxRateDelta: startupWindow ? 0.12 : null,
    );
    if (startupWindow && measured.abs() <= 20) startupWindow = false;
    rates.add(rate);
    // 250ms 内原生按 rate 推进，时间线按 1.0 推进。
    error += (rate - 1.0) * 250.0;
    errors.add(error);
  }
  return _SoftLoopResult(errors, rates);
}

void main() {
  test('齐播控制器方向约束与积分泄放：在前不得加速、落后不得减速', () {
    final c = GroupSyncController();

    // 先制造一段“落后”学习到负积分（加速）。
    for (var i = 0; i < 8; i++) {
      c.update(errorMs: -25, dtSeconds: 0.25);
    }
    // 反转到“本机在前”：旧负积分必须泄放，倍率不能仍 >1。
    for (var i = 0; i < 8; i++) {
      final rate = c.update(errorMs: 25, dtSeconds: 0.25);
      expect(rate, lessThanOrEqualTo(1.0));
    }

    // 对称：先前学习到正积分（减速）后变为落后，倍率不得 <1。
    c.reset();
    for (var i = 0; i < 8; i++) {
      c.update(errorMs: 25, dtSeconds: 0.25);
    }
    for (var i = 0; i < 8; i++) {
      final rate = c.update(errorMs: -25, dtSeconds: 0.25);
      expect(rate, greaterThanOrEqualTo(1.0));
    }
  });

  test('小幅交替抖动不驱动倍率打摆，死区内倍率回到 1.0', () {
    final c = GroupSyncController();
    c.reset();
    for (var i = 0; i < 80; i++) {
      final rate = c.update(
        errorMs: i.isEven ? 7 : -7,
        dtSeconds: 0.25,
      );
      expect(rate, 1.0,
          reason: '±7ms 采样噪声不应产生 4Hz 倍率来回变化，实际 $rate');
    }

    c.reset();
    c.update(errorMs: 60, dtSeconds: 0.25);
    expect(c.update(errorMs: 3, dtSeconds: 0.25), 1.0);
  });

  test('持续真实偏差才平滑修正', () {
    final c = GroupSyncController();
    var r1 = c.update(errorMs: 15, dtSeconds: 0.25);
    expect(r1, 1.0);
    var r2 = c.update(errorMs: 15, dtSeconds: 0.25);
    expect(r2, lessThan(1.0));
    expect(r2, greaterThanOrEqualTo(0.95));
  });

  test('硬对齐门槛全平台统一为 100ms', () {
    expect(PlaybackControlProvider.groupHardDriftMs, 100);
    expect(PlaybackControlProvider.groupHardDriftUrgentMs,
        greaterThan(PlaybackControlProvider.groupHardDriftMs));
    final gate = GroupHardDriftGate(
      thresholdMs: PlaybackControlProvider.groupHardDriftMs,
      urgentMs: PlaybackControlProvider.groupHardDriftUrgentMs,
    );
    expect(
        gate.shouldCorrect(
            signedErrorMs: 99, nowMonoMs: 1000, clockReliable: true),
        isFalse);
    expect(
        gate.shouldCorrect(
            signedErrorMs: 100, nowMonoMs: 1250, clockReliable: true),
        isFalse,
        reason: '刚过 100ms 的单次采样先确认，不立即硬定位');
    expect(
        gate.shouldCorrect(
            signedErrorMs: 100, nowMonoMs: 1500, clockReliable: true),
        isTrue);
  });

  test('硬定位门：连续同向确认、方向反转/超时重置、大偏差时钟可靠时立即触发', () {
    final gate = GroupHardDriftGate();
    // 方向反转重新计数。
    expect(
        gate.shouldCorrect(
            signedErrorMs: 120, nowMonoMs: 2000, clockReliable: true),
        isFalse);
    expect(
        gate.shouldCorrect(
            signedErrorMs: -120, nowMonoMs: 2250, clockReliable: true),
        isFalse);
    expect(
        gate.shouldCorrect(
            signedErrorMs: 120, nowMonoMs: 2500, clockReliable: true),
        isFalse);
    expect(
        gate.shouldCorrect(
            signedErrorMs: 120, nowMonoMs: 2750, clockReliable: true),
        isTrue);

    // 明显大偏差且时钟可靠时立即触发。
    gate.reset();
    expect(
        gate.shouldCorrect(
            signedErrorMs: -200, nowMonoMs: 3000, clockReliable: true),
        isTrue);
    // 时钟不可靠时即使大偏差也需连续确认。
    gate.reset();
    expect(
        gate.shouldCorrect(
            signedErrorMs: 200, nowMonoMs: 3500, clockReliable: false),
        isFalse);
    expect(
        gate.shouldCorrect(
            signedErrorMs: 200, nowMonoMs: 3750, clockReliable: false),
        isTrue);

    // 超过确认窗口的旧采样不累计。
    gate.reset();
    expect(
        gate.shouldCorrect(
            signedErrorMs: 150, nowMonoMs: 4000, clockReliable: true),
        isFalse);
    expect(
        gate.shouldCorrect(
            signedErrorMs: 150, nowMonoMs: 5000, clockReliable: true),
        isFalse);
    expect(
        gate.shouldCorrect(
            signedErrorMs: 150, nowMonoMs: 5250, clockReliable: true),
        isTrue);
  });

  test('活跃 seek 提前量：默认 80ms，p75 余量最多 30ms，总提前量封顶 250ms', () {
    expect(predictActiveSeekLatencyMsFromSamples(const []), 80);
    expect(predictActiveSeekLatencyMsFromSamples(const [70]), 70);
    expect(
        predictActiveSeekLatencyMsFromSamples(const [70, 75, 80, 85, 90]), 85);
    expect(predictActiveSeekLatencyMsFromSamples(const [60, 70, 75, 120, 150]),
        105);
    expect(
        predictActiveSeekLatencyMsFromSamples(
            const [600, 700, 800, 900, 1000]),
        250);
  });

  test('连续两次硬定位无效后进入退避，指数退避封顶且成功后清零', () {
    final guard = GroupHardSeekGuard(
      thresholdMs: 100,
      ineffectiveLimit: 2,
      baseBackoffMs: 3000,
      maxBackoffMs: 12000,
    );
    guard.beginCorrection(signedBeforeMs: -215);
    expect(
      guard.observe(signedErrorMs: -163, nowMonoMs: 1000),
      GroupHardGuardOutcome.ineffective,
    );
    expect(guard.ineffectiveStreak, 1);
    expect(guard.blocksHard(1000), isFalse);

    guard.beginCorrection(signedBeforeMs: -160);
    expect(
      guard.observe(signedErrorMs: -159, nowMonoMs: 2000),
      GroupHardGuardOutcome.backoff,
    );
    expect(guard.backoffMs, 3000);
    expect(guard.blocksHard(2000), isTrue);
    expect(guard.blocksHard(4999), isTrue);
    expect(guard.blocksHard(5000), isFalse,
        reason: '退避到期后仍允许试探一次，不是永久停用');

    guard.beginCorrection(signedBeforeMs: -150);
    expect(
      guard.observe(signedErrorMs: -145, nowMonoMs: 5100),
      GroupHardGuardOutcome.backoff,
    );
    expect(guard.backoffMs, 6000);

    guard.beginCorrection(signedBeforeMs: -150);
    expect(
      guard.observe(signedErrorMs: -145, nowMonoMs: 12000),
      GroupHardGuardOutcome.backoff,
    );
    expect(guard.backoffMs, 12000);

    guard.beginCorrection(signedBeforeMs: -150);
    expect(
      guard.observe(signedErrorMs: -145, nowMonoMs: 25000),
      GroupHardGuardOutcome.backoff,
    );
    expect(guard.backoffMs, 12000, reason: '退避上限为 12s');

    guard.beginCorrection(signedBeforeMs: -150);
    expect(
      guard.observe(signedErrorMs: -40, nowMonoMs: 40000),
      GroupHardGuardOutcome.succeeded,
    );
    expect(guard.ineffectiveStreak, 0);
    expect(guard.backoffMs, 0);
    expect(guard.blocksHard(40000), isFalse);
  });

  test('硬定位过冲触发退避并标记 overshoot，偏差回到阈值内自动恢复', () {
    final guard = GroupHardSeekGuard(
      thresholdMs: 100,
      baseBackoffMs: 3000,
      maxBackoffMs: 12000,
    );
    guard.beginCorrection(signedBeforeMs: -150);
    expect(
      guard.observe(signedErrorMs: 140, nowMonoMs: 1000),
      GroupHardGuardOutcome.overshoot,
    );
    expect(guard.backoffMs, 3000);
    expect(guard.blocksHard(3999), isTrue);
    expect(guard.blocksHard(4000), isFalse);
    expect(guard.hasPending, isFalse);

    // 退避期间软对齐把偏差压回 100ms 内：解除退避并清零。
    expect(
      guard.observe(signedErrorMs: 30, nowMonoMs: 2500),
      GroupHardGuardOutcome.none,
    );
    expect(guard.blocksHard(2500), isFalse);
    expect(guard.backoffMs, 0);
  });

  test('单次硬定位无效后偏差回到阈值内即视为恢复，不进入退避', () {
    final guard = GroupHardSeekGuard();
    guard.beginCorrection(signedBeforeMs: -180);
    expect(
      guard.observe(signedErrorMs: -130, nowMonoMs: 1000),
      GroupHardGuardOutcome.ineffective,
    );
    expect(guard.ineffectiveStreak, 1);
    expect(
      guard.observe(signedErrorMs: -90, nowMonoMs: 1500),
      GroupHardGuardOutcome.none,
    );
    expect(guard.ineffectiveStreak, 0);
    expect(guard.backoffMs, 0);
  });

  test('guard.reset 清除待定残余、失败计数和退避状态', () {
    final guard = GroupHardSeekGuard();
    guard.beginCorrection(signedBeforeMs: -200);
    guard.observe(signedErrorMs: -150, nowMonoMs: 1000);
    guard.beginCorrection(signedBeforeMs: -150);
    guard.observe(signedErrorMs: -150, nowMonoMs: 2000);
    expect(guard.blocksHard(2500), isTrue);
    guard.beginCorrection(signedBeforeMs: -150);
    expect(guard.hasPending, isTrue);
    guard.reset();
    expect(guard.hasPending, isFalse);
    expect(guard.blocksHard(2500), isFalse);
    expect(guard.ineffectiveStreak, 0);
    expect(guard.backoffMs, 0);
  });

  test('硬定位退避后软对齐可从 160ms 残余收敛，不再依赖连续硬 seek', () {
    final r = _simulateSoft(initialErrorMs: -160, ticks: 32);
    expect(r.settleTicks(10), lessThanOrEqualTo(20));
    expect(r.maxRateDeviation, lessThanOrEqualTo(0.05 + 1e-9));
    expect(r.finalErrorMs.abs(), lessThanOrEqualTo(6));
    expect(r.rates.last, 1.0);
  });

  test('软对齐闭环性能：90ms 偏差普通模式 2 秒内收敛，无过冲且不超 5% 限幅', () {
    final normal = _simulateSoft(initialErrorMs: 90);
    expect(normal.settleTicks(10), lessThanOrEqualTo(8));
    expect(normal.maxOvershootMs, lessThanOrEqualTo(6));
    expect(normal.maxRateDeviation, lessThanOrEqualTo(0.05 + 1e-9));
    expect(normal.finalErrorMs.abs(), lessThanOrEqualTo(6));
    expect(normal.rates.last, 1.0);

    final negative = _simulateSoft(initialErrorMs: -90);
    expect(negative.settleTicks(10), normal.settleTicks(10));
    expect(negative.maxRateDeviation, closeTo(normal.maxRateDeviation, 1e-9));
    expect(negative.finalErrorMs.abs(), lessThanOrEqualTo(6));
  });

  test('启动快速收敛：90ms 偏差约 1.25 秒收敛，限幅不超 12% 且快于普通模式', () {
    final startup = _simulateSoft(initialErrorMs: 90, startup: true);
    final normal = _simulateSoft(initialErrorMs: 90);
    expect(startup.settleTicks(10), lessThanOrEqualTo(6));
    expect(startup.settleTicks(10), lessThan(normal.settleTicks(10)));
    expect(startup.maxRateDeviation, lessThanOrEqualTo(0.12 + 1e-9));
    expect(startup.maxRateDeviation, greaterThan(0.05));
    expect(startup.finalErrorMs.abs(), lessThanOrEqualTo(6));
  });

  test('50ms/20ms 偏差约 1 秒内收敛，进入死区后倍率稳定在 1.0', () {
    final r50 = _simulateSoft(initialErrorMs: 50);
    final r20 = _simulateSoft(initialErrorMs: 20);
    expect(r50.settleTicks(10), lessThanOrEqualTo(5));
    expect(r20.settleTicks(10), lessThanOrEqualTo(3));
    for (final r in [r50, r20]) {
      expect(r.finalErrorMs.abs(), lessThanOrEqualTo(6));
      final tail = r.rates.sublist(r.rates.length - 20);
      expect(tail.every((v) => v == 1.0), isTrue,
          reason: '收敛进入死区后倍率不应再摆动：$tail');
    }
  });

  test('稳态 ±7ms 随机测量噪声下仅偶发微调，不持续 4Hz 打摆', () {
    final r = _simulateSoft(initialErrorMs: 0, ticks: 80, noiseMs: 7);
    final tail = r.rates.sublist(15);
    var changes = 0;
    var maxDev = 0.0;
    for (var i = 0; i < tail.length; i++) {
      maxDev = math.max(maxDev, (tail[i] - 1.0).abs());
      if (i > 0 && (tail[i] - tail[i - 1]).abs() >= 0.00005) changes++;
    }
    expect(maxDev, lessThanOrEqualTo(0.012));
    expect(changes, lessThanOrEqualTo(8));
    expect(r.finalErrorMs.abs(), lessThanOrEqualTo(10));
  });
}
