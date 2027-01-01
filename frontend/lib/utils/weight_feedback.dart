import 'dart:convert';
import 'dart:math' as math;

import 'play_stats.dart';

/// 表现调权档位（设置→播放·随机权重）：既是历史存储值，也是内置预设名。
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

/// 三项表现调权规则：跳过惩罚 / 完播增益 / 点播增益。
enum WeightFeedbackRuleKind {
  skip,
  complete,
  point;

  String get title => switch (this) {
        WeightFeedbackRuleKind.skip => '跳过惩罚',
        WeightFeedbackRuleKind.complete => '完播增益',
        WeightFeedbackRuleKind.point => '点播增益',
      };

  String get description => switch (this) {
        WeightFeedbackRuleKind.skip => '跳过率高时压低权重并限制上限',
        WeightFeedbackRuleKind.complete => '完播率和净完播率都高时提高权重',
        WeightFeedbackRuleKind.point => '点播率高时提高权重',
      };
}

/// 阶梯规则的一档。
///
/// 各规则使用的字段：
/// - 跳过：`at`（跳过率%）、`gain`（负增益）、`cap`（抽样权重上限锁）；
/// - 完播：`at`（完播率%）、`net`（净完播率%）、`gain`（正增益）；
/// - 点播：`at`（点播率%）、`gain`（正增益）。
class WeightFeedbackStep {
  const WeightFeedbackStep({
    required this.at,
    this.net,
    required this.gain,
    this.cap,
  });

  final int at;
  final int? net;
  final double gain;
  final double? cap;
}

/// 单条表现调权规则的完整配置。
class WeightFeedbackRule {
  const WeightFeedbackRule({
    required this.kind,
    required this.enabled,
    required this.steps,
  });

  final WeightFeedbackRuleKind kind;
  final bool enabled;
  final List<WeightFeedbackStep> steps;

  WeightFeedbackRule copyWith({
    bool? enabled,
    List<WeightFeedbackStep>? steps,
  }) =>
      WeightFeedbackRule(
        kind: kind,
        enabled: enabled ?? this.enabled,
        steps: steps ?? this.steps,
      );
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
/// 三条规则各自维护一张「阈值 → 增益」阶梯表，档位参数来自设置
/// （见 `AppSettings.feedbackRule`）；旧版三档（弱/正常/强）保留为预设。
/// 样本门槛固定 5 次、正增益合计封顶 1.40 仍为硬规则，不开放配置。
abstract final class WeightFeedback {
  /// 样本闸门：开播次数不足视为中性（避免 1/1 就触发）。
  /// 跳过 / 完播要求达到该门槛；点播不设硬门槛，而是按 `startCount / minStarts`
  /// 折算增益（见 [evaluate]），达到该值后全额生效。
  static const int minStarts = 5;

  /// 完播增益与点播增益相乘后的总上限。
  static const double maxPositiveGain = 1.40;

  /// 每条规则最多档位数（现有预设 3 档，允许用户增删到 1~5 档）。
  static const int maxSteps = 5;

  /// 阈值档位：5~100%，步进 5%（下限 5 避免 0% 也命中"恒生效"档）。
  static const int thresholdStep = 5;
  static const int minThreshold = 5;
  static const int maxThreshold = 100;

  /// 增益/上限锁档位：步进 5%。
  static const int gainStep = 5;

  static const double minCap = 0.5;
  static const double maxCap = 1.5;
  static const double minSkipGain = 0.5;
  static const double maxSkipGain = 1.0;
  static const double minPositiveStepGain = 1.0;
  static const double maxPositiveStepGain = 1.5;

  static const List<WeightFeedbackTier> _presetTiers = [
    WeightFeedbackTier.weak,
    WeightFeedbackTier.normal,
    WeightFeedbackTier.strong,
  ];

  static const Map<WeightFeedbackTier, List<WeightFeedbackStep>>
      _skipPresetSteps = {
    WeightFeedbackTier.weak: [
      WeightFeedbackStep(at: 40, gain: 0.95, cap: 1.10),
      WeightFeedbackStep(at: 60, gain: 0.85, cap: 0.90),
      WeightFeedbackStep(at: 80, gain: 0.75, cap: 0.70),
    ],
    WeightFeedbackTier.normal: [
      WeightFeedbackStep(at: 40, gain: 0.90, cap: 1.00),
      WeightFeedbackStep(at: 60, gain: 0.75, cap: 0.80),
      WeightFeedbackStep(at: 80, gain: 0.60, cap: 0.60),
    ],
    WeightFeedbackTier.strong: [
      WeightFeedbackStep(at: 40, gain: 0.85, cap: 0.90),
      WeightFeedbackStep(at: 60, gain: 0.65, cap: 0.70),
      WeightFeedbackStep(at: 80, gain: 0.50, cap: 0.50),
    ],
  };

  static const Map<WeightFeedbackTier, List<WeightFeedbackStep>>
      _completePresetSteps = {
    WeightFeedbackTier.weak: [
      WeightFeedbackStep(at: 70, net: 60, gain: 1.05),
      WeightFeedbackStep(at: 80, net: 75, gain: 1.10),
      WeightFeedbackStep(at: 90, net: 90, gain: 1.15),
    ],
    WeightFeedbackTier.normal: [
      WeightFeedbackStep(at: 70, net: 60, gain: 1.10),
      WeightFeedbackStep(at: 80, net: 75, gain: 1.15),
      WeightFeedbackStep(at: 90, net: 90, gain: 1.20),
    ],
    WeightFeedbackTier.strong: [
      WeightFeedbackStep(at: 70, net: 60, gain: 1.15),
      WeightFeedbackStep(at: 80, net: 75, gain: 1.25),
      WeightFeedbackStep(at: 90, net: 90, gain: 1.30),
    ],
  };

  static const Map<WeightFeedbackTier, List<WeightFeedbackStep>>
      _pointPresetSteps = {
    WeightFeedbackTier.weak: [
      WeightFeedbackStep(at: 30, gain: 1.05),
      WeightFeedbackStep(at: 50, gain: 1.15),
      WeightFeedbackStep(at: 80, gain: 1.20),
    ],
    WeightFeedbackTier.normal: [
      WeightFeedbackStep(at: 30, gain: 1.10),
      WeightFeedbackStep(at: 50, gain: 1.20),
      WeightFeedbackStep(at: 80, gain: 1.30),
    ],
    WeightFeedbackTier.strong: [
      WeightFeedbackStep(at: 30, gain: 1.15),
      WeightFeedbackStep(at: 50, gain: 1.25),
      WeightFeedbackStep(at: 80, gain: 1.40),
    ],
  };

  /// 某规则内置预设的阶梯表；`off` 或未知档位返回空表。
  static List<WeightFeedbackStep> presetSteps(
      WeightFeedbackRuleKind kind, WeightFeedbackTier tier) {
    final map = switch (kind) {
      WeightFeedbackRuleKind.skip => _skipPresetSteps,
      WeightFeedbackRuleKind.complete => _completePresetSteps,
      WeightFeedbackRuleKind.point => _pointPresetSteps,
    };
    return map[tier] ?? const <WeightFeedbackStep>[];
  }

  /// 可选的预设档位（关由弹窗开关表达，预设只含弱/正常/强）。
  static List<WeightFeedbackTier> get presetTiers => _presetTiers;

  /// 默认规则：启用 + 正常预设阶梯（首次安装/未配置时的默认状态）。
  static WeightFeedbackRule defaultRule(WeightFeedbackRuleKind kind) =>
      WeightFeedbackRule(
        kind: kind,
        enabled: true,
        steps: presetSteps(kind, WeightFeedbackTier.normal),
      );

  /// 关闭态规则：保留正常预设阶梯作为编辑模板，但不参与抽样计算。
  static WeightFeedbackRule offRule(WeightFeedbackRuleKind kind) =>
      WeightFeedbackRule(
        kind: kind,
        enabled: false,
        steps: presetSteps(kind, WeightFeedbackTier.normal),
      );

  /// 预设对应的规则；`off` 返回关闭态（保留正常预设阶梯便于再启用）。
  static WeightFeedbackRule presetRule(
      WeightFeedbackRuleKind kind, WeightFeedbackTier tier) {
    if (tier == WeightFeedbackTier.off) return offRule(kind);
    return WeightFeedbackRule(
      kind: kind,
      enabled: true,
      steps: presetSteps(kind, tier),
    );
  }

  /// 旧版 `*_feedback_tier` 枚举值换算为规则配置。
  static WeightFeedbackRule ruleFromLegacyTier(
          WeightFeedbackRuleKind kind, WeightFeedbackTier tier) =>
      presetRule(kind, tier);

  /// 规则阶梯与某个内置预设逐值相等时返回该预设，否则返回 null（自定义）。
  static WeightFeedbackTier? matchingPresetTier(
      WeightFeedbackRuleKind kind, List<WeightFeedbackStep> steps) {
    final normalized = normalizeSteps(kind, steps);
    for (final tier in _presetTiers) {
      if (_sameSteps(normalized, presetSteps(kind, tier))) return tier;
    }
    return null;
  }

  /// 规范化阶梯：钳制取值 → 按阈值升序 → 合并同阈值档 → 截断到 [maxSteps]。
  static List<WeightFeedbackStep> normalizeSteps(
      WeightFeedbackRuleKind kind, List<WeightFeedbackStep> input) {
    // 先按输入顺序去重（同一阈值保留靠后的一行，结果确定），再排序。
    final byKey = <(int, int), WeightFeedbackStep>{};
    for (final s in input) {
      final at = s.at.clamp(minThreshold, maxThreshold).toInt();
      final net = kind == WeightFeedbackRuleKind.complete
          ? (s.net ?? 0).clamp(minThreshold, maxThreshold).toInt()
          : null;
      final gain = kind == WeightFeedbackRuleKind.skip
          ? s.gain.clamp(minSkipGain, maxSkipGain).toDouble()
          : s.gain.clamp(minPositiveStepGain, maxPositiveStepGain).toDouble();
      final cap = kind == WeightFeedbackRuleKind.skip
          ? (s.cap ?? 1.0).clamp(minCap, maxCap).toDouble()
          : null;
      byKey[(at, net ?? 0)] =
          WeightFeedbackStep(at: at, net: net, gain: gain, cap: cap);
    }
    final out = byKey.values.toList()
      ..sort((a, b) {
        final c = a.at.compareTo(b.at);
        return c != 0 ? c : (a.net ?? 0).compareTo(b.net ?? 0);
      });
    if (out.length > maxSteps) out.removeRange(maxSteps, out.length);
    return out;
  }

  static WeightFeedbackRule normalizeRule(WeightFeedbackRule rule) {
    var steps = normalizeSteps(rule.kind, rule.steps);
    if (steps.isEmpty) {
      steps = presetSteps(rule.kind, WeightFeedbackTier.normal);
    }
    return WeightFeedbackRule(
      kind: rule.kind,
      enabled: rule.enabled,
      steps: steps,
    );
  }

  static String encodeRule(WeightFeedbackRule rule) {
    final n = normalizeRule(rule);
    return jsonEncode({
      'enabled': n.enabled,
      'steps': [
        for (final s in n.steps)
          {
            'at': s.at,
            if (n.kind == WeightFeedbackRuleKind.complete) 'net': s.net,
            'gain': s.gain,
            if (n.kind == WeightFeedbackRuleKind.skip && s.cap != null)
              'cap': s.cap,
          },
      ],
    });
  }

  /// 解析设置 JSON；结构非法返回 null（远端非法值忽略、本地损坏回退旧键）。
  static WeightFeedbackRule? parseRule(
      WeightFeedbackRuleKind kind, String raw) {
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;
    final enabled = decoded['enabled'];
    final rawSteps = decoded['steps'];
    if (enabled is! bool || rawSteps is! List || rawSteps.isEmpty) return null;
    final steps = <WeightFeedbackStep>[];
    for (final item in rawSteps) {
      if (item is! Map) return null;
      final at = _intOf(item['at']);
      final gain = _doubleOf(item['gain']);
      if (at == null || gain == null) return null;
      int? net;
      if (kind == WeightFeedbackRuleKind.complete) {
        net = _intOf(item['net']);
        if (net == null) return null;
      }
      double? cap;
      if (kind == WeightFeedbackRuleKind.skip && item['cap'] != null) {
        cap = _doubleOf(item['cap']);
        if (cap == null) return null;
      }
      steps.add(WeightFeedbackStep(at: at, net: net, gain: gain, cap: cap));
    }
    return normalizeRule(
        WeightFeedbackRule(kind: kind, enabled: enabled, steps: steps));
  }

  static int? _intOf(Object? v) {
    if (v is num) return v.toInt();
    return null;
  }

  static double? _doubleOf(Object? v) {
    if (v is num) return v.toDouble();
    return null;
  }

  static bool _sameSteps(
      List<WeightFeedbackStep> a, List<WeightFeedbackStep> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i];
      final y = b[i];
      if (x.at != y.at || x.net != y.net) return false;
      if ((x.gain - y.gain).abs() > 1e-9) return false;
      if (x.cap == null || y.cap == null) {
        if (x.cap != y.cap) return false;
      } else if ((x.cap! - y.cap!).abs() > 1e-9) {
        return false;
      }
    }
    return true;
  }

  static WeightFeedbackStep? _matchSteps(
      List<WeightFeedbackStep> steps, double rate) {
    WeightFeedbackStep? matched;
    for (final s in steps) {
      if (rate + 1e-9 >= s.at) matched = s;
    }
    return matched;
  }

  static WeightFeedbackStep? _matchCompleteSteps(
      List<WeightFeedbackStep> steps, double completeRate, double netRate) {
    WeightFeedbackStep? matched;
    for (final s in steps) {
      if (completeRate + 1e-9 >= s.at && netRate + 1e-9 >= (s.net ?? 0)) {
        matched = s;
      }
    }
    return matched;
  }

  /// 计算单曲反馈；`favorite` 豁免由调用方处理（见 [withoutSkip]）。
  static WeightFeedbackResult evaluate(
    PlayCounters counters, {
    WeightFeedbackRule? skipRule,
    WeightFeedbackRule? completeRule,
    WeightFeedbackRule? pointRule,
  }) {
    final skip = skipRule ?? offRule(WeightFeedbackRuleKind.skip);
    final complete =
        completeRule ?? offRule(WeightFeedbackRuleKind.complete);
    final point = pointRule ?? offRule(WeightFeedbackRuleKind.point);

    final enoughSamples = counters.startCount >= minStarts;

    var skipGain = 1.0;
    double? skipCap;
    final skipRate = counters.skipRate;
    if (skip.enabled && enoughSamples && skipRate != null) {
      final step = _matchSteps(skip.steps, skipRate);
      if (step != null) {
        skipGain = step.gain;
        skipCap = step.cap;
      }
    }

    var completeGain = 1.0;
    final completeRate = counters.completeRate;
    final netCompleteRate = counters.netCompleteRate;
    if (complete.enabled &&
        enoughSamples &&
        completeRate != null &&
        netCompleteRate != null) {
      final step =
          _matchCompleteSteps(complete.steps, completeRate, netCompleteRate);
      if (step != null) completeGain = step.gain;
    }

    // 点播规则不设硬闸门：开播 ≥1 次即可参与，增益按 startCount / minStarts
    // 线性折算（1 次仅吃到一小部分，达到 minStarts 后全额生效），避免 1/1 满额。
    var pointGain = 1.0;
    final pointRate = counters.pointRate;
    if (point.enabled && pointRate != null) {
      final step = _matchSteps(point.steps, pointRate);
      if (step != null) {
        final confidence =
            math.min(1.0, counters.startCount / minStarts.toDouble());
        pointGain = 1.0 + (step.gain - 1.0) * confidence;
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
