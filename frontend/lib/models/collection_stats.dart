import '../utils/play_stats.dart';
import 'song.dart';

/// 专辑 / 歌手排序用的歌曲统计中位数。
///
/// 口径与歌曲排序一致：权重缺失按 1.0、播放时长缺失按 0；播放次数由
/// 逐曲 `playCountOf(play_sec, duration)` 派生；时长未知的歌不参与中位数，
/// 整组都未知时为 null（排序时恒排最后）。
class CollectionStats {
  final double? weight;
  final double? playSec;
  final double? playCount;
  final double? duration;

  const CollectionStats({
    this.weight,
    this.playSec,
    this.playCount,
    this.duration,
  });

  /// 一组歌曲的四项中位数；[factorOf]/[playSecOf] 为空时对应项为 null。
  static CollectionStats? ofSongs(
    List<Song> songs, {
    double Function(Song)? factorOf,
    int Function(Song)? playSecOf,
  }) {
    if (songs.isEmpty) return null;
    final weights = factorOf == null ? null : <num>[];
    final playSecs = playSecOf == null ? null : <num>[];
    final playCounts = playSecOf == null ? null : <num>[];
    final durations = <num>[];
    for (final s in songs) {
      if (factorOf != null) weights!.add(factorOf(s));
      if (playSecOf != null) {
        final sec = playSecOf(s);
        playSecs!.add(sec);
        playCounts!.add(playCountOf(sec, s.duration));
      }
      final d = s.duration;
      if (d != null) durations.add(d);
    }
    return fromValues(
      weights: weights,
      playSecs: playSecs,
      playCounts: playCounts,
      durations: durations,
    );
  }

  /// 从各统计项的原始值聚合中位数（SQL 聚合路径用），全空时返回 null。
  static CollectionStats? fromValues({
    Iterable<num>? weights,
    Iterable<num>? playSecs,
    Iterable<num>? playCounts,
    Iterable<num>? durations,
  }) {
    final w = _median(weights);
    final p = _median(playSecs);
    final c = _median(playCounts);
    final d = _median(durations);
    if (w == null && p == null && c == null && d == null) return null;
    return CollectionStats(weight: w, playSec: p, playCount: c, duration: d);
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
