import 'dart:math' as math;

import 'play_stats.dart';

/// 表现调权档位（设置→播放·随机权重）：只改同一套阶梯的力度，不改阈值。
enum WeightFeedbackTier {
  off('关'),
  weak('弱'),
  normal('正常'),
  strong('强');

  const WeightFeedbackTier(this.label);
  final String label;

  static WeightFeedbackTier parse(String? v) =>
      WeightFeedbackTier.values.asNameMap()[v] ?? WeightFeedbackTier.off;
}

/// 一次抽样对单曲算出的表现反馈结果。
class WeightFeedbackResult {
  /// 完播增益 × 点播增益 的合并结果（已封顶 [WeightFeedback.maxPositiveGain]）。
  final double positiveGain;

  /// 跳过率触发的负增益（未命中/关闭为 1.0）。
  final double skipGain;

  /// 跳过率触发的抽样权重上限锁；未命中/关闭为 null。
  final double? skipCap;

  const WeightFeedbackResult({
    this.positiveGain = 1.0,
    this.skipGain = 1.0,
    this.skipCap,
  });

  static const neutral = WeightFeedbackResult();

  WeightFeedbackResult withoutSkip() =>
      WeightFeedbackResult(positiveGain: positiveGain);
}

/// 基于开播/跳过/完播/点播计数的抽样侧权重反馈模型。
///
/// 每条规则内部有固定三阶阈值阶梯；设置项的三档（弱/正常/强）只改变
/// 各阶的增益/负增益/上限力度，不移动阈值。
abstract final class WeightFeedback {
  /// 样本闸门：开播次数不足视为中性（避免 1/1 就触发）。
  /// 跳过 / 完播要求达到该门槛；点播不设硬闸门，而是按 `startCount / minStarts`
  /// 折算增益（见 [evaluate]），达到该值后全额生效。
  static const int minStarts = 5;

  /// 完播增益与点播增益相乘后的总上限。
  static const double maxPositiveGain = 1.40;

  static const List<int> skipThresholds = [40, 60, 80];
  static const List<(int complete, int net)> completeThresholds = [
    (70, 60),
    (80, 75),
    (90, 90),
  ];
  static const List<int> pointThresholds = [30, 50, 80];

  static const Map<WeightFeedbackTier, List<double>> skipGains = {
    WeightFeedbackTier.weak: [0.95, 0.85, 0.75],
    WeightFeedbackTier.normal: [0.90, 0.75, 0.60],
    WeightFeedbackTier.strong: [0.85, 0.65, 0.50],
  };

  static const Map<WeightFeedbackTier, List<double>> skipCaps = {
    WeightFeedbackTier.weak: [1.10, 0.90, 0.70],
    WeightFeedbackTier.normal: [1.00, 0.80, 0.60],
    WeightFeedbackTier.strong: [0.90, 0.70, 0.50],
  };

  static const Map<WeightFeedbackTier, List<double>> completeGains = {
    WeightFeedbackTier.weak: [1.05, 1.10, 1.15],
    WeightFeedbackTier.normal: [1.10, 1.15, 1.20],
    WeightFeedbackTier.strong: [1.15, 1.25, 1.30],
  };

  static const Map<WeightFeedbackTier, List<double>> pointGains = {
    WeightFeedbackTier.weak: [1.05, 1.15, 1.20],
    WeightFeedbackTier.normal: [1.10, 1.20, 1.30],
    WeightFeedbackTier.strong: [1.15, 1.25, 1.40],
  };

  static int _matchLadder(double value, List<int> thresholds) {
    var matched = -1;
    for (var i = 0; i < thresholds.length; i++) {
      if (value + 1e-9 >= thresholds[i]) matched = i;
    }
    return matched;
  }

  static int _matchCompleteLadder(double completeRate, double netCompleteRate) {
    var matched = -1;
    for (var i = 0; i < completeThresholds.length; i++) {
      final t = completeThresholds[i];
      if (completeRate + 1e-9 >= t.$1 && netCompleteRate + 1e-9 >= t.$2) {
        matched = i;
      }
    }
    return matched;
  }

  /// 计算单曲反馈；`favorite` 豁免由调用方处理（见 [withoutSkip]）。
  static WeightFeedbackResult evaluate(
    PlayCounters counters, {
    WeightFeedbackTier skipTier = WeightFeedbackTier.off,
    WeightFeedbackTier completeTier = WeightFeedbackTier.off,
    WeightFeedbackTier pointTier = WeightFeedbackTier.off,
  }) {
    final enoughSamples = counters.startCount >= minStarts;

    var skipGain = 1.0;
    double? skipCap;
    final skipRate = counters.skipRate;
    if (enoughSamples &&
        skipTier != WeightFeedbackTier.off &&
        skipRate != null) {
      final idx = _matchLadder(skipRate, skipThresholds);
      if (idx >= 0) {
        skipGain = skipGains[skipTier]![idx];
        skipCap = skipCaps[skipTier]![idx];
      }
    }

    var completeGain = 1.0;
    final completeRate = counters.completeRate;
    final netCompleteRate = counters.netCompleteRate;
    if (enoughSamples &&
        completeTier != WeightFeedbackTier.off &&
        completeRate != null &&
        netCompleteRate != null) {
      final idx = _matchCompleteLadder(completeRate, netCompleteRate);
      if (idx >= 0) completeGain = completeGains[completeTier]![idx];
    }

    // 点播规则不设硬闸门：开播 ≥1 次即可参与，增益按 startCount / minStarts
    // 线性折算（1 次仅吃到一小部分，达到 minStarts 后全额生效），避免 1/1 满额。
    var pointGain = 1.0;
    final pointRate = counters.pointRate;
    if (pointTier != WeightFeedbackTier.off && pointRate != null) {
      final idx = _matchLadder(pointRate, pointThresholds);
      if (idx >= 0) {
        final raw = pointGains[pointTier]![idx];
        final confidence =
            math.min(1.0, counters.startCount / minStarts.toDouble());
        pointGain = 1.0 + (raw - 1.0) * confidence;
      }
    }

    final positiveGain = math.min(maxPositiveGain, completeGain * pointGain);
    return WeightFeedbackResult(
      positiveGain: positiveGain,
      skipGain: skipGain,
      skipCap: skipCap,
    );
  }
}
