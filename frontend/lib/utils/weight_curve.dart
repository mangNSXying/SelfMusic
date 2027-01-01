/// 时长增益曲线（原「时长削弱」）：加权抽样时的「权重-时长」分段一次函数。
///
/// 由设置 `设置 → 播放 → 随机权重 → 时长增益` 配置，本类只做读取期即时计算，
/// 不落库、不改 play_meta，服务端零改动。
///
/// 语义（线性轴 + 线性插值，所见即所得）：
/// - 控制点按 [sec] 升序、严格递增；[sec] 单位秒，取值 [minSec, maxSec]；
/// - [factor] 为倍率，钳制在 [minFactor, maxFactor]；
/// - 少于 2 点退化为常数：0 点 → 1.0（不削弱），1 点 → 该点倍率；
/// - 区间内按 **时长线性插值**（不是对数）：`t=(dur-a)/(b-a)`，`f=fa+(fb-fa)t`；
/// - 两端外推为常数（≤首点取首点、≥末点取末点）。
class WeightCurve {
  /// 横轴下限（秒）：0 = 从 0 秒起画，控制点也允许贴左缘。
  static const double minSec = 0;

  /// 横轴默认上限（秒）：1 小时。
  static const double defaultMaxSec = 3600;

  /// 横轴上限可选范围（秒）：5 分钟 ~ 2 小时，UI 按 5 分钟步进。
  static const double minMaxSec = 300;
  static const double maxMaxSec = 7200;

  /// 倍率上下限（与抽样权重的钳制区间一致）。
  static const double minFactor = 0.5;
  static const double maxFactor = 1.5;

  /// 未配置曲线时的中性倍率。
  static const double neutralFactor = 1.0;

  /// 控制点数量上限（下限 0 = 未设置）。
  static const int maxPoints = 8;

  /// 相邻控制点的最小时长间隔（秒）。拖动与插点都遵守，避免零宽区间。
  static const double minGapSec = 5;

  /// 内置预设曲线（削长力度从轻到强，阈轴集中在 8~15 分钟）。
  static const List<WeightCurvePreset> presets = [
    WeightCurvePreset('轻度削长', [
      WeightCurvePoint(sec: 480, factor: 1.0),
      WeightCurvePoint(sec: 600, factor: 0.85),
      WeightCurvePoint(sec: 900, factor: 0.7),
    ]),
    WeightCurvePreset('中等削长', [
      WeightCurvePoint(sec: 480, factor: 1.0),
      WeightCurvePoint(sec: 600, factor: 0.75),
      WeightCurvePoint(sec: 900, factor: 0.5),
    ]),
    WeightCurvePreset('强削长', [
      WeightCurvePoint(sec: 480, factor: 1.0),
      WeightCurvePoint(sec: 540, factor: 0.7),
      WeightCurvePoint(sec: 720, factor: 0.5),
    ]),
  ];

  /// 当前控制点与某个内置预设逐点相等时返回该预设，否则返回 null（自定义）。
  static WeightCurvePreset? matchingPreset(List<WeightCurvePoint> points) {
    for (final preset in presets) {
      if (preset.points.length != points.length) continue;
      var same = true;
      for (var i = 0; i < points.length; i++) {
        final a = preset.points[i];
        final b = points[i];
        if ((a.sec - b.sec).abs() > 1e-9 ||
            (a.factor - b.factor).abs() > 1e-9) {
          same = false;
          break;
        }
      }
      if (same) return preset;
    }
    return null;
  }

  final bool enabled;
  final List<WeightCurvePoint> points;

  /// 横轴时间上限（秒）：图只画到该时长，控制点也钳制在 `[minSec, maxSec]`。
  final double maxSec;

  const WeightCurve({
    this.enabled = false,
    this.points = const [],
    this.maxSec = defaultMaxSec,
  });

  /// 该曲时长对应的倍率。关闭 / 时长未知（null/0）→ 1.0（不变）。
  double multiplierFor(double? durationSec) {
    if (!enabled || durationSec == null || durationSec <= 0) {
      return neutralFactor;
    }
    if (points.isEmpty) return neutralFactor;
    if (points.length == 1) return points.first.factor;
    if (durationSec <= points.first.sec) return points.first.factor;
    final last = points.last;
    if (durationSec >= last.sec) return last.factor;
    for (var i = 1; i < points.length; i++) {
      final b = points[i];
      if (durationSec > b.sec) continue;
      final a = points[i - 1];
      final span = b.sec - a.sec;
      if (span <= 0) return b.factor;
      final t = (durationSec - a.sec) / span;
      return (a.factor + (b.factor - a.factor) * t)
          .clamp(minFactor, maxFactor)
          .toDouble();
    }
    return last.factor;
  }

  /// 从设置原始 JSON 列表构建：坏点静默丢弃、按时长排序合并过近点、数量截断。
  factory WeightCurve.fromSettings(
    bool enabled,
    List<Map<String, Object?>> raw, {
    double maxSec = defaultMaxSec,
  }) {
    final limit = clampMaxSec(maxSec);
    final out = <WeightCurvePoint>[];
    for (final m in raw) {
      final sec = _num(m['sec']);
      final f = _num(m['factor']);
      if (sec == null || f == null) continue;
      if (sec.isNaN || f.isNaN) continue;
      out.add(WeightCurvePoint(
        sec: sec.clamp(minSec, limit).toDouble(),
        factor: f.clamp(minFactor, maxFactor).toDouble(),
      ));
    }
    out.sort((a, b) => a.sec.compareTo(b.sec));
    return WeightCurve(
      enabled: enabled,
      points: normalizePoints(out, maxSec: limit),
      maxSec: limit,
    );
  }

  /// 规范化控制点：排序 → 钳制到 `[minSec, maxSec]` → 去掉与左侧过近的点
  /// （保留先出现者）→ 截断到上限。
  ///
  /// 编辑期（拖动、插点、改时间上限）与读取期共用，保证「任何时候的列表都是
  /// 合法曲线」。
  static List<WeightCurvePoint> normalizePoints(
    List<WeightCurvePoint> input, {
    double maxSec = defaultMaxSec,
  }) {
    final limit = clampMaxSec(maxSec);
    final sorted = [...input]..sort((a, b) => a.sec.compareTo(b.sec));
    final out = <WeightCurvePoint>[];
    for (final p in sorted) {
      final clamped = WeightCurvePoint(
        sec: p.sec.clamp(minSec, limit).toDouble(),
        factor: p.factor.clamp(minFactor, maxFactor).toDouble(),
      );
      if (out.isNotEmpty && clamped.sec - out.last.sec < minGapSec) continue;
      out.add(clamped);
      if (out.length >= maxPoints) break;
    }
    return out;
  }

  /// 时间上限的有效域钳制（非法值回退默认）。
  static double clampMaxSec(double v) {
    if (v.isNaN || v <= 0) return defaultMaxSec;
    return v.clamp(minMaxSec, maxMaxSec).toDouble();
  }

  static double? _num(Object? v) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v);
    return null;
  }
}

/// 一条内置预设曲线：名称 + 控制点（编辑器与设置页摘要共用）。
class WeightCurvePreset {
  final String name;
  final List<WeightCurvePoint> points;

  const WeightCurvePreset(this.name, this.points);
}

/// 一个控制点：`(时长秒, 倍率)`。
class WeightCurvePoint {
  final double sec;
  final double factor;

  const WeightCurvePoint({required this.sec, required this.factor});

  WeightCurvePoint copyWith({double? sec, double? factor}) =>
      WeightCurvePoint(sec: sec ?? this.sec, factor: factor ?? this.factor);

  Map<String, Object?> toJson() => {'sec': sec, 'factor': factor};

  @override
  bool operator ==(Object other) =>
      other is WeightCurvePoint && other.sec == sec && other.factor == factor;

  @override
  int get hashCode => Object.hash(sec, factor);

  @override
  String toString() => 'WeightCurvePoint(${sec}s, x$factor)';
}
