/// `play_meta` 行的唯一映射 / 读写入口（主连接与写隔离共用）。
library;

import 'package:sqlite3/sqlite3.dart';

import '../../utils/play_progress.dart';
import '../../utils/play_stats.dart';
import 'sql_util.dart' as sql_util;

/// 列的**固定顺序**（INSERT 的值顺序与 SELECT 映射共用）。
const String kPlayMetaColumns =
    'source_key, song_ref, like_streak, dislike_streak, factor, frozen, '
    'is_favorite, song_json, play_sec, progress_hist, '
    'start_count, skip_count, complete_count, manual_complete_count';

const String _kInsertSql =
    'INSERT INTO play_meta($kPlayMetaColumns) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)';

/// 一首歌的播放元数据（权重 / 收藏 / 播放统计）。
class PlayMetaRow {
  final String sourceKey;
  final String songRef;
  final int likeStreak;
  final int dislikeStreak;
  final double factor;
  final bool frozen;
  final bool favorite;
  final String? songJson;

  /// 累计播放时长（秒，整数）。播放次数由它派生：playSec / 歌曲时长（1 位小数）。
  final int playSec;

  /// 播放进度直方图原始 JSON（至少 101 桶，高进度动态扩展至 1000%）；无样本为 null。
  final String? progressHist;

  /// 播放统计原始计数：开播 / 跳过 / 完播 / 点播完播。
  final int startCount;
  final int skipCount;
  final int completeCount;
  final int manualCompleteCount;

  const PlayMetaRow({
    required this.sourceKey,
    required this.songRef,
    required this.likeStreak,
    required this.dislikeStreak,
    required this.factor,
    required this.frozen,
    required this.favorite,
    this.songJson,
    this.playSec = 0,
    this.progressHist,
    this.startCount = 0,
    this.skipCount = 0,
    this.completeCount = 0,
    this.manualCompleteCount = 0,
  });

  /// 空行默认值（权重 1.0、无收藏/样本）。
  factory PlayMetaRow.empty(String sourceKey, String songRef,
          {double factor = 1.0}) =>
      PlayMetaRow(
        sourceKey: sourceKey,
        songRef: songRef,
        likeStreak: 0,
        dislikeStreak: 0,
        factor: factor,
        frozen: false,
        favorite: false,
      );

  PlayMetaRow copyWith({
    int? likeStreak,
    int? dislikeStreak,
    double? factor,
    bool? frozen,
    bool? favorite,
    Object? songJson = _unset,
    int? playSec,
    Object? progressHist = _unset,
    int? startCount,
    int? skipCount,
    int? completeCount,
    int? manualCompleteCount,
  }) =>
      PlayMetaRow(
        sourceKey: sourceKey,
        songRef: songRef,
        likeStreak: likeStreak ?? this.likeStreak,
        dislikeStreak: dislikeStreak ?? this.dislikeStreak,
        factor: factor ?? this.factor,
        frozen: frozen ?? this.frozen,
        favorite: favorite ?? this.favorite,
        songJson:
            identical(songJson, _unset) ? this.songJson : songJson as String?,
        playSec: playSec ?? this.playSec,
        progressHist: identical(progressHist, _unset)
            ? this.progressHist
            : progressHist as String?,
        startCount: startCount ?? this.startCount,
        skipCount: skipCount ?? this.skipCount,
        completeCount: completeCount ?? this.completeCount,
        manualCompleteCount: manualCompleteCount ?? this.manualCompleteCount,
      );
}

const Object _unset = Object();

/// 行 → 模型（列顺序与 [kPlayMetaColumns] 一致）。
PlayMetaRow playMetaRowFromRow(Row r) => PlayMetaRow(
      sourceKey: r['source_key'] as String,
      songRef: r['song_ref'] as String,
      likeStreak: r['like_streak'] as int,
      dislikeStreak: r['dislike_streak'] as int,
      factor: (r['factor'] as num).toDouble(),
      frozen: (r['frozen'] as int) != 0,
      favorite: (r['is_favorite'] as int) != 0,
      songJson: r['song_json'] as String?,
      playSec: (r['play_sec'] as int?) ?? 0,
      progressHist: r['progress_hist'] as String?,
      startCount: (r['start_count'] as int?) ?? 0,
      skipCount: (r['skip_count'] as int?) ?? 0,
      completeCount: (r['complete_count'] as int?) ?? 0,
      manualCompleteCount: (r['manual_complete_count'] as int?) ?? 0,
    );

/// 读一行；不存在返回默认行（不建行）。
PlayMetaRow readPlayMetaOrDefault(
    Database db, String sourceKey, String songRef) {
  return readPlayMetaOrNull(db, sourceKey, songRef) ??
      PlayMetaRow.empty(sourceKey, songRef);
}

/// 读一行；不存在返回 null（用于区分「默认行」与「没有行」）。
PlayMetaRow? readPlayMetaOrNull(Database db, String sourceKey, String songRef) {
  final rs = db.select(
      'SELECT $kPlayMetaColumns FROM play_meta WHERE source_key=? AND song_ref=?',
      [sourceKey, songRef]);
  return rs.isEmpty ? null : playMetaRowFromRow(rs.first);
}

/// 批量读整行 play_meta（主连接与只读 worker 共用）。
Map<String, PlayMetaRow> playMetasOfDb(
    Database db, String sourceKey, Iterable<String> refs) {
  final refsList = refs.toSet().toList();
  if (refsList.isEmpty) return const {};
  final result = <String, PlayMetaRow>{};
  final rows = sql_util.selectInChunks(
    db,
    refsList,
    leadingArgs: [sourceKey],
    sql: (ph) => 'SELECT $kPlayMetaColumns '
        'FROM play_meta WHERE source_key=? AND song_ref IN ($ph)',
  );
  for (final r in rows) {
    result[r['song_ref'] as String] = playMetaRowFromRow(r);
  }
  return result;
}

Map<String, double> playFactorsOfDb(
    Database db, String sourceKey, Iterable<String> refs) {
  final refsList = refs.toSet().toList();
  if (refsList.isEmpty) return const {};
  final result = <String, double>{};
  final rows = sql_util.selectInChunks(
    db,
    refsList,
    leadingArgs: [sourceKey],
    sql: (ph) => 'SELECT song_ref, factor FROM play_meta '
        'WHERE source_key=? AND song_ref IN ($ph)',
  );
  for (final r in rows) {
    result[r['song_ref'] as String] = (r['factor'] as num).toDouble();
  }
  return result;
}

Map<String, int> playSecsOfDb(
    Database db, String sourceKey, Iterable<String> refs) {
  final refsList = refs.toSet().toList();
  if (refsList.isEmpty) return const {};
  final result = <String, int>{};
  final rows = sql_util.selectInChunks(
    db,
    refsList,
    leadingArgs: [sourceKey],
    sql: (ph) => 'SELECT song_ref, play_sec FROM play_meta '
        'WHERE source_key=? AND song_ref IN ($ph)',
  );
  for (final r in rows) {
    final v = r['play_sec'];
    if (v is int) result[r['song_ref'] as String] = v;
  }
  return result;
}

/// 一首歌的长期进度统计（由 `progress_hist` 读时计算，不落库）。
class PlayProgressPercents {
  /// 长期平均进度（百分比）；无样本为 null。
  final double? average;

  /// 长期中位进度（百分比）；无样本为 null。
  final double? median;

  const PlayProgressPercents({this.average, this.median});
}

/// 批量读长期平均/中位进度（百分比）：解析 `progress_hist` 直方图一次算两者。
///
/// 只返回有样本的歌曲；无行/空直方图的歌不出现在结果里（调用方按 null 处理）。
Map<String, PlayProgressPercents> playProgressStatsOfDb(
    Database db, String sourceKey, Iterable<String> refs) {
  final refsList = refs.toSet().toList();
  if (refsList.isEmpty) return const {};
  final result = <String, PlayProgressPercents>{};
  final rows = sql_util.selectInChunks(
    db,
    refsList,
    leadingArgs: [sourceKey],
    sql: (ph) => 'SELECT song_ref, progress_hist FROM play_meta '
        'WHERE source_key=? AND song_ref IN ($ph)',
  );
  for (final r in rows) {
    final hist = PlayProgressHistogram.fromJson(r['progress_hist']);
    if (!hist.isEmpty) {
      result[r['song_ref'] as String] = PlayProgressPercents(
        average: hist.meanPercent,
        median: hist.medianPercent,
      );
    }
  }
  return result;
}

/// 批量读播放统计原始计数（开播/跳过/完播/点播完播）。无行歌曲不出现在结果里。
Map<String, PlayCounters> playCountersOfDb(
    Database db, String sourceKey, Iterable<String> refs) {
  final refsList = refs.toSet().toList();
  if (refsList.isEmpty) return const {};
  final result = <String, PlayCounters>{};
  final rows = sql_util.selectInChunks(
    db,
    refsList,
    leadingArgs: [sourceKey],
    sql: (ph) => 'SELECT song_ref, start_count, skip_count, complete_count, '
        'manual_complete_count FROM play_meta '
        'WHERE source_key=? AND song_ref IN ($ph)',
  );
  for (final r in rows) {
    result[r['song_ref'] as String] = PlayCounters(
      startCount: (r['start_count'] as int?) ?? 0,
      skipCount: (r['skip_count'] as int?) ?? 0,
      completeCount: (r['complete_count'] as int?) ?? 0,
      manualCompleteCount: (r['manual_complete_count'] as int?) ?? 0,
    );
  }
  return result;
}

Map<String, ({double factor, bool frozen})> playWeightRowsOfDb(
    Database db, String sourceKey, Iterable<String> refs) {
  final refsList = refs.toSet().toList();
  if (refsList.isEmpty) return const {};
  final result = <String, ({double factor, bool frozen})>{};
  final rows = sql_util.selectInChunks(
    db,
    refsList,
    leadingArgs: [sourceKey],
    sql: (ph) => 'SELECT song_ref, factor, frozen FROM play_meta '
        'WHERE source_key=? AND song_ref IN ($ph)',
  );
  for (final r in rows) {
    result[r['song_ref'] as String] = (
      factor: (r['factor'] as num).toDouble(),
      frozen: (r['frozen'] as int) == 1,
    );
  }
  return result;
}

/// 抽样权重行 + `play_sec` / 收藏 / 播放统计计数（未播增益 + 表现调权共用）。
///
/// 与 [playWeightRowsOfDb] 同一条 SQL，仅多取统计列——判定若另起一次查询，
/// 等于每次抽样多一轮 IN，故合并在这里。
Map<
        String,
        ({
          double factor,
          bool frozen,
          bool favorite,
          int playSec,
          PlayCounters counters,
        })>
    playWeightStateRowsOfDb(
        Database db, String sourceKey, Iterable<String> refs) {
  final refsList = refs.toSet().toList();
  if (refsList.isEmpty) return const {};
  final result = <String,
      ({
    double factor,
    bool frozen,
    bool favorite,
    int playSec,
    PlayCounters counters,
  })>{};
  final rows = sql_util.selectInChunks(
    db,
    refsList,
    leadingArgs: [sourceKey],
    sql: (ph) => 'SELECT song_ref, factor, frozen, is_favorite, play_sec, '
        'start_count, skip_count, complete_count, manual_complete_count '
        'FROM play_meta WHERE source_key=? AND song_ref IN ($ph)',
  );
  for (final r in rows) {
    result[r['song_ref'] as String] = (
      factor: (r['factor'] as num).toDouble(),
      frozen: (r['frozen'] as int) == 1,
      favorite: (r['is_favorite'] as int) == 1,
      playSec: (r['play_sec'] as int?) ?? 0,
      counters: PlayCounters(
        startCount: (r['start_count'] as int?) ?? 0,
        skipCount: (r['skip_count'] as int?) ?? 0,
        completeCount: (r['complete_count'] as int?) ?? 0,
        manualCompleteCount: (r['manual_complete_count'] as int?) ?? 0,
      ),
    );
  }
  return result;
}

/// 冲突时要覆盖的列。
enum PlayMetaField {
  likeStreak,
  dislikeStreak,
  factor,
  frozen,
  favorite,
  songJson,
  playSec,
  progressHist,
  startCount,
  skipCount,
  completeCount,
  manualCompleteCount,
}

/// Upsert：INSERT 始终写全 14 列（新行与旧默认值一致），冲突时只覆盖
/// [update] 指定的列。`songJson` 恒用 COALESCE（null 不覆盖旧值）。
///
/// [addPlaySec] 非空时 `play_sec` 改为增量：`COALESCE(play_meta.play_sec,0)+?`。
void upsertPlayMetaRow(
  Database db,
  PlayMetaRow row, {
  required Set<PlayMetaField> update,
  int? addPlaySec,
}) {
  final sets = <String>[];
  final extraArgs = <Object?>[];
  for (final f in PlayMetaField.values) {
    if (!update.contains(f)) continue;
    switch (f) {
      case PlayMetaField.likeStreak:
        sets.add('like_streak=excluded.like_streak');
      case PlayMetaField.dislikeStreak:
        sets.add('dislike_streak=excluded.dislike_streak');
      case PlayMetaField.factor:
        sets.add('factor=excluded.factor');
      case PlayMetaField.frozen:
        sets.add('frozen=excluded.frozen');
      case PlayMetaField.favorite:
        sets.add('is_favorite=excluded.is_favorite');
      case PlayMetaField.songJson:
        sets.add('song_json=COALESCE(excluded.song_json, play_meta.song_json)');
      case PlayMetaField.playSec:
        if (addPlaySec != null) {
          sets.add('play_sec=COALESCE(play_meta.play_sec,0)+?');
          extraArgs.add(addPlaySec);
        } else {
          sets.add('play_sec=excluded.play_sec');
        }
      case PlayMetaField.progressHist:
        sets.add('progress_hist=excluded.progress_hist');
      case PlayMetaField.startCount:
        sets.add('start_count=excluded.start_count');
      case PlayMetaField.skipCount:
        sets.add('skip_count=excluded.skip_count');
      case PlayMetaField.completeCount:
        sets.add('complete_count=excluded.complete_count');
      case PlayMetaField.manualCompleteCount:
        sets.add('manual_complete_count=excluded.manual_complete_count');
    }
  }
  final conflict = sets.isEmpty
      ? 'ON CONFLICT(source_key, song_ref) DO NOTHING'
      : 'ON CONFLICT(source_key, song_ref) DO UPDATE SET ${sets.join(', ')}';
  db.execute('$_kInsertSql $conflict', [
    row.sourceKey,
    row.songRef,
    row.likeStreak,
    row.dislikeStreak,
    row.factor,
    row.frozen ? 1 : 0,
    row.favorite ? 1 : 0,
    row.songJson,
    // 增量模式下新行也要落本次增量（冲突时走 SET 的「旧值 + ?」）。
    addPlaySec ?? row.playSec,
    row.progressHist,
    row.startCount,
    row.skipCount,
    row.completeCount,
    row.manualCompleteCount,
    ...extraArgs,
  ]);
}
