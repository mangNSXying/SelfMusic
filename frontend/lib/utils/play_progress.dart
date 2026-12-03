/// 播放进度统计（长期中位进度）：101 桶直方图 + 升权资格线。
///
/// 进度 = 本轮实播秒数 ÷ 歌曲时长，不取播放条位置。一轮播放（跨暂停/冷启动/
/// 同曲切歌单累计，切歌时结束）在离开曲目时记一个本轮进度样本（0..100%）。
/// 直方图只保存每桶次数，不保存逐条明细；跨设备同步时按桶取 max（服务端为
/// 事件累加的权威值，客户端快照合并不会重复计数）。
library;

import 'dart:convert';

class PlayProgressHistogram {
  /// 0..100 共 101 桶，1% 粒度。
  static const int bucketCount = 101;

  /// 少于 3 条样本时中位线不可评比，升权闸门视为不满足。
  static const int minSamples = 3;

  final List<int> _counts;

  PlayProgressHistogram._(this._counts);

  factory PlayProgressHistogram.empty() =>
      PlayProgressHistogram._(List<int>.filled(bucketCount, 0));

  factory PlayProgressHistogram.fromJson(Object? raw) {
    Object? decoded = raw;
    if (decoded is String) {
      if (decoded.trim().isEmpty) return PlayProgressHistogram.empty();
      try {
        decoded = jsonDecode(decoded);
      } catch (_) {
        return PlayProgressHistogram.empty();
      }
    }
    if (decoded is! List) return PlayProgressHistogram.empty();
    final counts = List<int>.filled(bucketCount, 0);
    final n = decoded.length < bucketCount ? decoded.length : bucketCount;
    for (var i = 0; i < n; i++) {
      final v = decoded[i];
      if (v is num) {
        final c = v.toInt();
        counts[i] = c < 0 ? 0 : c;
      }
    }
    return PlayProgressHistogram._(counts);
  }

  int get total {
    var n = 0;
    for (final c in _counts) {
      n += c;
    }
    return n;
  }

  bool get isEmpty => total == 0;

  PlayProgressHistogram record(int percent) {
    final next = List<int>.of(_counts);
    next[clampProgressPercent(percent)]++;
    return PlayProgressHistogram._(next);
  }

  /// 快照/基线合并：按桶取 max。服务端事件累加值 >= 本地已确认值，
  /// 因此不会把本地未确认样本抹小，也不会把同一事件重复相加。
  PlayProgressHistogram mergeMax(PlayProgressHistogram other) {
    final next = List<int>.of(_counts);
    for (var i = 0; i < bucketCount; i++) {
      if (other._counts[i] > next[i]) next[i] = other._counts[i];
    }
    return PlayProgressHistogram._(next);
  }

  /// 全历史中位数：偶数样本取中间两桶的均值；无样本返回 null。
  double? get medianPercent {
    final n = total;
    if (n == 0) return null;
    final lowerRank = (n - 1) ~/ 2;
    final upperRank = n ~/ 2;
    int? lower;
    int? upper;
    var cumulative = 0;
    for (var i = 0; i < bucketCount; i++) {
      cumulative += _counts[i];
      if (lower == null && cumulative > lowerRank) lower = i;
      if (upper == null && cumulative > upperRank) {
        upper = i;
        break;
      }
    }
    return (lower! + upper!) / 2.0;
  }

  String? toJsonOrNull() => isEmpty ? null : jsonEncode(_counts);

  List<int> toList() => List<int>.unmodifiable(_counts);
}

int clampProgressPercent(int percent) => percent.clamp(0, 100).toInt();

/// 本轮进度百分比：本轮实播秒数 ÷ 歌曲时长。
///
/// 进度与播放条位置无关：seek 跳过的部分不计，暂停/冷启动后继续累计到同一轮。
/// 时长未知返回 null（无法采样）。与 [judgeProgressRatio] 同口径：
/// 调用方优先传播放器实际时长，缺失时回退歌曲元数据。
int? progressPercentOf(Duration? duration, int playedSec) {
  if (duration == null || duration.inMilliseconds <= 0) return null;
  final pct = (playedSec * 100000) ~/ duration.inMilliseconds;
  return clampProgressPercent(pct);
}

/// 本轮进度对一次播放的完播/跳过分档：
/// - >95% 记一次完播；<30% 记一次跳过；30%~95% 不记；
/// - 时长无效（null 或 0）无法判定，不记录任何事件。
enum WeightJudgement { complete, skip, none }

const double kCompleteProgressRatio = 0.95;
const double kSkipProgressRatio = 0.3;

/// 按本轮进度判定完播/跳过（临界严格按「大于 95% / 小于 30%」）。
WeightJudgement judgeProgressRatio(Duration? duration, int playedSec) {
  if (duration == null || duration.inMilliseconds <= 0) {
    return WeightJudgement.none;
  }
  final ratio = playedSec * 1000 / duration.inMilliseconds;
  if (ratio > kCompleteProgressRatio) return WeightJudgement.complete;
  if (ratio < kSkipProgressRatio) return WeightJudgement.skip;
  return WeightJudgement.none;
}

/// 目标权重对应的升权中位门槛；目标 <= 1.0 不设闸门（返回 null）。
///
/// 1.1 → 50%，1.2 → 60%，…，1.5 → 90%；离群档位按线性公式外推。
double? requiredMedianPercent(double targetFactor) {
  if (targetFactor <= 1.0 + 1e-9) return null;
  final v = (50 + (targetFactor - 1.1) * 100).clamp(0.0, 100.0).toDouble();
  return (v * 100).roundToDouble() / 100;
}

/// 长期中位能支撑的最高权重（资格档）；样本不足 3 条返回 null（不设上限）。
///
/// 与 [requiredMedianPercent] 共用同一条门槛曲线：50% → 1.1，60% → 1.2，…，
/// 90% → 1.5；低于 50% 只支撑 1.0。权重只能按资格档下调，不能据它上调。
double? maxSupportedFactor(PlayProgressHistogram hist) {
  if (hist.total < PlayProgressHistogram.minSamples) return null;
  final median = hist.medianPercent;
  if (median == null) return null;
  var cap = 1.0;
  for (var i = 11; i <= 15; i++) {
    final factor = i / 10.0;
    final required = requiredMedianPercent(factor);
    if (required != null && median + 1e-9 >= required) cap = factor;
  }
  return (cap * 10).roundToDouble() / 10;
}

/// 中位线是否放行升权：目标 <= 1.0 放行；样本不足 3 条拒绝；否则中位数 >= 门槛。
bool allowsUpgrade(PlayProgressHistogram hist, double targetFactor) {
  final required = requiredMedianPercent(targetFactor);
  if (required == null) return true;
  if (hist.total < PlayProgressHistogram.minSamples) return false;
  final median = hist.medianPercent;
  return median != null && median + 1e-9 >= required;
}

/// 界面展示：整数不带小数点，无样本显示 `—`。
String formatMedianProgress(double? percent) {
  if (percent == null) return '—';
  return percent % 1 == 0
      ? '${percent.toInt()}%'
      : '${percent.toStringAsFixed(1)}%';
}
