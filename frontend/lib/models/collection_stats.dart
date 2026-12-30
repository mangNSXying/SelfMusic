import '../utils/play_stats.dart';
import 'song.dart';

/// 专辑 / 歌手排序用的歌曲统计中位数。
///
/// 口径与歌曲排序一致：权重缺失按 1.0、播放时长缺失按 0；播放次数由
/// 逐曲 `playCountOf(play_sec, duration)` 派生；时长未知的歌不参与中位数，
/// 整组都未知时为 null（排序时恒排最后）。平均/中位进度分别取每首歌长期
/// 平均进度/中位进度的中位数，无样本的歌不参与。播放统计计数/比率同样按
/// 组内中位：开播次数缺失按 0，比率无开播（null）的歌不参与。
class CollectionStats {
  final double? weight;
  final double? playSec;
  final double? playCount;
  final double? duration;
  final double? avgProgress;
  final double? progress;
  final double? startCount;
  final double? skipRate;
  final double? completeRate;
  final double? pointRate;
  final double? netCompleteRate;

  const CollectionStats({
    this.weight,
    this.playSec,
    this.playCount,
    this.duration,
    this.avgProgress,
    this.progress,
    this.startCount,
    this.skipRate,
    this.completeRate,
    this.pointRate,
    this.netCompleteRate,
  });

  /// 一组歌曲的中位数；对应回调为空时对应项为 null。
  static CollectionStats? ofSongs(
    List<Song> songs, {
    double Function(Song)? factorOf,
    int Function(Song)? playSecOf,
    double? Function(Song)? averageProgressOf,
    double? Function(Song)? progressOf,
    PlayCounters Function(Song)? countersOf,
  }) {
    if (songs.isEmpty) return null;
    final weights = factorOf == null ? null : <num>[];
    final playSecs = playSecOf == null ? null : <num>[];
    final playCounts = playSecOf == null ? null : <num>[];
    final durations = <num>[];
    final averageProgresses = averageProgressOf == null ? null : <num>[];
    final progresses = progressOf == null ? null : <num>[];
    final startCounts = countersOf == null ? null : <num>[];
    final skipRates = countersOf == null ? null : <num>[];
    final completeRates = countersOf == null ? null : <num>[];
    final pointRates = countersOf == null ? null : <num>[];
    final netCompleteRates = countersOf == null ? null : <num>[];
    for (final s in songs) {
      if (factorOf != null) weights!.add(factorOf(s));
      if (playSecOf != null) {
        final sec = playSecOf(s);
        playSecs!.add(sec);
        playCounts!.add(playCountOf(sec, s.duration));
      }
      final d = s.duration;
      if (d != null) durations.add(d);
      if (averageProgressOf != null) {
        final p = averageProgressOf(s);
        if (p != null) averageProgresses!.add(p);
      }
      if (progressOf != null) {
        final p = progressOf(s);
        if (p != null) progresses!.add(p);
      }
      if (countersOf != null) {
        final c = countersOf(s);
        startCounts!.add(c.startCount);
        if (c.skipRate != null) skipRates!.add(c.skipRate!);
        if (c.completeRate != null) completeRates!.add(c.completeRate!);
        if (c.pointRate != null) pointRates!.add(c.pointRate!);
        if (c.netCompleteRate != null) {
          netCompleteRates!.add(c.netCompleteRate!);
        }
      }
    }
    return fromValues(
      weights: weights,
      playSecs: playSecs,
      playCounts: playCounts,
      durations: durations,
      averageProgresses: averageProgresses,
      progresses: progresses,
      startCounts: startCounts,
      skipRates: skipRates,
      completeRates: completeRates,
      pointRates: pointRates,
      netCompleteRates: netCompleteRates,
    );
  }

  /// 从各统计项的原始值聚合中位数（SQL 聚合路径用），全空时返回 null。
  static CollectionStats? fromValues({
    Iterable<num>? weights,
    Iterable<num>? playSecs,
    Iterable<num>? playCounts,
    Iterable<num>? durations,
    Iterable<num>? averageProgresses,
    Iterable<num>? progresses,
    Iterable<num>? startCounts,
    Iterable<num>? skipRates,
    Iterable<num>? completeRates,
    Iterable<num>? pointRates,
    Iterable<num>? netCompleteRates,
  }) {
    final w = _median(weights);
    final p = _median(playSecs);
    final c = _median(playCounts);
    final d = _median(durations);
    final a = _median(averageProgresses);
    final g = _median(progresses);
    final sc = _median(startCounts);
    final sr = _median(skipRates);
    final cr = _median(completeRates);
    final pr = _median(pointRates);
    final nr = _median(netCompleteRates);
    if (w == null &&
        p == null &&
        c == null &&
        d == null &&
        a == null &&
        g == null &&
        sc == null &&
        sr == null &&
        cr == null &&
        pr == null &&
        nr == null) {
      return null;
    }
    return CollectionStats(
      weight: w,
      playSec: p,
      playCount: c,
      duration: d,
      avgProgress: a,
      progress: g,
      startCount: sc,
      skipRate: sr,
      completeRate: cr,
      pointRate: pr,
      netCompleteRate: nr,
    );
  }

  /// 中位数：奇数取正中，偶数取中间两个的平均；空集合返回 null。
  static double? _median(Iterable<num>? values) {
    if (values == null) return null;
    final list = values.toList()..sort();
    if (list.isEmpty) return null;
    final mid = list.length ~/ 2;
    if (list.length.isOdd) return list[mid].toDouble();
    return (list[mid - 1] + list[mid]) / 2;
  }
}
