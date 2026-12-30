import '../models/collection_stats.dart';
import '../models/play_stat_metric.dart';
import '../models/song.dart';
import 'enum_parse.dart';
import 'play_stats.dart';
import 'toggle_cycle.dart';
import 'zh_variant.dart';

/// 内容页排序方式。
///
/// 改进.txt：新增「播放时长 / 播放次数 / 歌曲时长」（歌曲类内容页）与「曲数」
/// （歌单/播放源/专辑/歌手）。播放次数不落库，由累计播放秒数派生
/// （见 [play_stats.playCountOf]），所以排序口径与展示口径永远一致。
///
/// 专辑/歌手页另支持按成员歌曲的统计中位数排序（权重/播放时长/播放次数/时长），
/// 口径见 [CollectionStats]。
enum CollectionSort {
  defaultOrder,
  charAsc,
  charDesc,
  artistAsc,
  artistDesc,
  albumAsc,
  albumDesc,
  weightAsc,
  weightDesc,
  durationAsc,
  durationDesc,
  startCountAsc,
  startCountDesc,
  playCountAsc,
  playCountDesc,
  playTimeAsc,
  playTimeDesc,
  skipRateAsc,
  skipRateDesc,
  completeRateAsc,
  completeRateDesc,
  netCompleteRateAsc,
  netCompleteRateDesc,
  averageProgressAsc,
  averageProgressDesc,
  progressAsc,
  progressDesc,
  pointRateAsc,
  pointRateDesc,
  countAsc,
  countDesc,
}

/// 统一播放指标顺序 → 升序排序字段。
extension PlayStatMetricSort on PlayStatMetric {
  CollectionSort get sortAsc => switch (this) {
        PlayStatMetric.weight => CollectionSort.weightAsc,
        PlayStatMetric.startCount => CollectionSort.startCountAsc,
        PlayStatMetric.playCount => CollectionSort.playCountAsc,
        PlayStatMetric.playTime => CollectionSort.playTimeAsc,
        PlayStatMetric.avgProgress => CollectionSort.averageProgressAsc,
        PlayStatMetric.progress => CollectionSort.progressAsc,
        PlayStatMetric.skipRate => CollectionSort.skipRateAsc,
        PlayStatMetric.completeRate => CollectionSort.completeRateAsc,
        PlayStatMetric.pointRate => CollectionSort.pointRateAsc,
        PlayStatMetric.netCompleteRate => CollectionSort.netCompleteRateAsc,
        PlayStatMetric.duration => CollectionSort.durationAsc,
      };
}

/// 播放指标统一排序字段（升序代表项），排序菜单直接按此顺序生成。
final List<CollectionSort> playStatSortFieldsAsc = [
  for (final m in PlayStatMetric.values) m.sortAsc,
];

/// 排序菜单的可用范围（不同内容页能排的字段不同）。
enum SortScope {
  /// 歌曲类内容页（喜欢 / 歌曲 / 歌单详情）：标题/歌手/专辑字符、权重、
  /// 播放时长、播放次数、时长。
  songs,

  /// 无歌曲统计的集合页（歌单 / 播放源）：字符、曲数。
  collections,

  /// 有歌曲统计的集合页（专辑 / 歌手）：字符、曲数，以及成员歌曲的
  /// 权重/播放时长/播放次数/时长中位数。
  collectionsWithStats,
}

extension CollectionSortX on CollectionSort {
  /// 字段名（不含方向；方向由 UI 的箭头表达，单行标签用 [lineLabel]）。
  String get label => switch (this) {
        CollectionSort.defaultOrder => '默认排序',
        CollectionSort.charAsc || CollectionSort.charDesc => '字符',
        CollectionSort.artistAsc || CollectionSort.artistDesc => '歌手',
        CollectionSort.albumAsc || CollectionSort.albumDesc => '专辑',
        CollectionSort.weightAsc || CollectionSort.weightDesc => '权重',
        CollectionSort.playTimeAsc || CollectionSort.playTimeDesc => '播放时长',
        CollectionSort.playCountAsc || CollectionSort.playCountDesc => '播放次数',
        CollectionSort.durationAsc || CollectionSort.durationDesc => '时长',
        CollectionSort.averageProgressAsc ||
        CollectionSort.averageProgressDesc =>
          '平均进度',
        CollectionSort.progressAsc || CollectionSort.progressDesc => '中位进度',
        CollectionSort.startCountAsc || CollectionSort.startCountDesc => '开播次数',
        CollectionSort.skipRateAsc || CollectionSort.skipRateDesc => '跳过率',
        CollectionSort.completeRateAsc ||
        CollectionSort.completeRateDesc =>
          '完播率',
        CollectionSort.pointRateAsc || CollectionSort.pointRateDesc => '点播率',
        CollectionSort.netCompleteRateAsc ||
        CollectionSort.netCompleteRateDesc =>
          '净完播率',
        CollectionSort.countAsc || CollectionSort.countDesc => '曲数',
      };

  /// 单行标签（自带方向箭头，供弹窗菜单等一行到底的 UI 用）。
  String get lineLabel => '$label ${isDesc ? '↓' : '↑'}';

  /// 降序（曲数多的/时长长的在前）。
  bool get isDesc => switch (this) {
        CollectionSort.charDesc ||
        CollectionSort.artistDesc ||
        CollectionSort.albumDesc ||
        CollectionSort.weightDesc ||
        CollectionSort.playTimeDesc ||
        CollectionSort.playCountDesc ||
        CollectionSort.durationDesc ||
        CollectionSort.averageProgressDesc ||
        CollectionSort.progressDesc ||
        CollectionSort.startCountDesc ||
        CollectionSort.skipRateDesc ||
        CollectionSort.completeRateDesc ||
        CollectionSort.pointRateDesc ||
        CollectionSort.netCompleteRateDesc ||
        CollectionSort.countDesc =>
          true,
        _ => false,
      };

  /// 点击循环（表头列头与排序菜单共用）：升 → 降 → 默认；换字段时从升序开始。
  ///
  /// [current] 为当前生效的排序（可能是另一个字段）。
  CollectionSort nextOnClick(CollectionSort current) =>
      nextInCycle(current, [this, flipped, CollectionSort.defaultOrder]);

  /// 同一字段切换方向（弹窗/箭头点击用）。
  CollectionSort get flipped => switch (this) {
        CollectionSort.charAsc => CollectionSort.charDesc,
        CollectionSort.charDesc => CollectionSort.charAsc,
        CollectionSort.artistAsc => CollectionSort.artistDesc,
        CollectionSort.artistDesc => CollectionSort.artistAsc,
        CollectionSort.albumAsc => CollectionSort.albumDesc,
        CollectionSort.albumDesc => CollectionSort.albumAsc,
        CollectionSort.weightAsc => CollectionSort.weightDesc,
        CollectionSort.weightDesc => CollectionSort.weightAsc,
        CollectionSort.playTimeAsc => CollectionSort.playTimeDesc,
        CollectionSort.playTimeDesc => CollectionSort.playTimeAsc,
        CollectionSort.playCountAsc => CollectionSort.playCountDesc,
        CollectionSort.playCountDesc => CollectionSort.playCountAsc,
        CollectionSort.durationAsc => CollectionSort.durationDesc,
        CollectionSort.durationDesc => CollectionSort.durationAsc,
        CollectionSort.averageProgressAsc => CollectionSort.averageProgressDesc,
        CollectionSort.averageProgressDesc => CollectionSort.averageProgressAsc,
        CollectionSort.progressAsc => CollectionSort.progressDesc,
        CollectionSort.progressDesc => CollectionSort.progressAsc,
        CollectionSort.startCountAsc => CollectionSort.startCountDesc,
        CollectionSort.startCountDesc => CollectionSort.startCountAsc,
        CollectionSort.skipRateAsc => CollectionSort.skipRateDesc,
        CollectionSort.skipRateDesc => CollectionSort.skipRateAsc,
        CollectionSort.completeRateAsc => CollectionSort.completeRateDesc,
        CollectionSort.completeRateDesc => CollectionSort.completeRateAsc,
        CollectionSort.pointRateAsc => CollectionSort.pointRateDesc,
        CollectionSort.pointRateDesc => CollectionSort.pointRateAsc,
        CollectionSort.netCompleteRateAsc => CollectionSort.netCompleteRateDesc,
        CollectionSort.netCompleteRateDesc => CollectionSort.netCompleteRateAsc,
        CollectionSort.countAsc => CollectionSort.countDesc,
        CollectionSort.countDesc => CollectionSort.countAsc,
        CollectionSort.defaultOrder => CollectionSort.defaultOrder,
      };

  /// 是否权重排序（歌曲页按单曲权重，专辑/歌手页按组内中位数）。
  bool get isWeight =>
      this == CollectionSort.weightAsc || this == CollectionSort.weightDesc;

  /// 是否播放统计类排序（播放时长/播放次数/时长；歌曲页按单曲，
  /// 专辑/歌手页按组内中位数）。
  bool get isPlayStat => switch (this) {
        CollectionSort.playTimeAsc ||
        CollectionSort.playTimeDesc ||
        CollectionSort.playCountAsc ||
        CollectionSort.playCountDesc ||
        CollectionSort.durationAsc ||
        CollectionSort.durationDesc =>
          true,
        _ => false,
      };

  /// 是否长期平均/中位进度排序（歌曲页按单曲，专辑/歌手页按组内中位数）。
  bool get isProgress =>
      this == CollectionSort.averageProgressAsc ||
      this == CollectionSort.averageProgressDesc ||
      this == CollectionSort.progressAsc ||
      this == CollectionSort.progressDesc;

  /// 是否播放统计计数/比率排序（开播次数/跳过率/完播率/点播率/净完播率）。
  bool get isCounter => switch (this) {
        CollectionSort.startCountAsc ||
        CollectionSort.startCountDesc ||
        CollectionSort.skipRateAsc ||
        CollectionSort.skipRateDesc ||
        CollectionSort.completeRateAsc ||
        CollectionSort.completeRateDesc ||
        CollectionSort.pointRateAsc ||
        CollectionSort.pointRateDesc ||
        CollectionSort.netCompleteRateAsc ||
        CollectionSort.netCompleteRateDesc =>
          true,
        _ => false,
      };

  /// 是否曲数排序（仅集合类内容页）。
  bool get isCount =>
      this == CollectionSort.countAsc || this == CollectionSort.countDesc;

  /// 本排序在 [scope] 页面是否可用。
  bool availableIn(SortScope scope) => switch (scope) {
        SortScope.songs => !isCount,
        SortScope.collections => this == CollectionSort.defaultOrder ||
            this == CollectionSort.charAsc ||
            this == CollectionSort.charDesc ||
            isCount,
        SortScope.collectionsWithStats => this == CollectionSort.defaultOrder ||
            this == CollectionSort.charAsc ||
            this == CollectionSort.charDesc ||
            isWeight ||
            isPlayStat ||
            isProgress ||
            isCounter ||
            isCount,
      };

  static CollectionSort parse(String? v) =>
      enumByNameOr(CollectionSort.values, v, CollectionSort.defaultOrder);
}

/// 数值比较：null（未知）恒排最后——升序时「没时长」的歌不该霸占榜首，
/// 降序时同理沉底。
int _cmpNum(num? a, num? b, bool desc) {
  if (a == null && b == null) return 0;
  if (a == null) return 1;
  if (b == null) return -1;
  return desc ? b.compareTo(a) : a.compareTo(b);
}

/// 文本比较：先按简繁显示口径转换，再去空白、小写；空值（未知歌手/专辑）
/// 恒排最后，与 [_cmpNum] 同口径。
int _cmpText(String? a, String? b, bool desc) {
  final x = a == null ? '' : zhDisplay(a).trim().toLowerCase();
  final y = b == null ? '' : zhDisplay(b).trim().toLowerCase();
  if (x.isEmpty && y.isEmpty) return 0;
  if (x.isEmpty) return 1;
  if (y.isEmpty) return -1;
  return desc ? y.compareTo(x) : x.compareTo(y);
}

/// 按字符排序（名称先按简繁显示口径转换，再取小写比较；[desc] 反转）。
///
/// [zhAware] 为 false 时按原文比较（歌单名/播放源名等不转换显示的用户内容）。
List<T> sortByChars<T>(List<T> items, String Function(T) nameOf, bool desc,
    {bool zhAware = true}) {
  final list = List<T>.of(items);
  String keyOf(T e) {
    final raw = nameOf(e);
    return (zhAware ? zhDisplay(raw) : raw).toLowerCase();
  }

  list.sort((a, b) {
    final c = keyOf(a).compareTo(keyOf(b));
    return desc ? -c : c;
  });
  return list;
}

/// 非歌曲列表的排序入口（歌单/播放源/专辑/歌手：字符、曲数、
/// 专辑/歌手的歌曲统计中位数；默认排序保持原序）。
///
/// [countOf] 提供曲数（界面显示的曲数口径）；[statsOf] 提供组内歌曲统计的
/// 中位数（[CollectionStats]）。未提供对应回调时该排序退化为原序。
/// 统计项空值恒排最后（与歌曲排序同口径），同值按名称；
/// [zhAware] 同 [sortByChars]：元数据集合（专辑/歌手）按显示字形排序，
/// 用户内容（歌单/播放源）保持原文。
List<T> sortByCollection<T>(
    List<T> items, CollectionSort sort, String Function(T) nameOf,
    {int Function(T)? countOf,
    CollectionStats? Function(T)? statsOf,
    bool zhAware = true}) {
  switch (sort) {
    case CollectionSort.charAsc:
      return sortByChars(items, nameOf, false, zhAware: zhAware);
    case CollectionSort.charDesc:
      return sortByChars(items, nameOf, true, zhAware: zhAware);
    case CollectionSort.countAsc:
    case CollectionSort.countDesc:
      if (countOf == null) return items;
      final desc = sort.isDesc;
      final list = List<T>.of(items);
      String keyOf(T e) {
        final raw = nameOf(e);
        return (zhAware ? zhDisplay(raw) : raw).toLowerCase();
      }

      list.sort((a, b) {
        final c = desc
            ? countOf(b).compareTo(countOf(a))
            : countOf(a).compareTo(countOf(b));
        if (c != 0) return c;
        return keyOf(a).compareTo(keyOf(b));
      });
      return list;
    case CollectionSort.weightAsc:
    case CollectionSort.weightDesc:
    case CollectionSort.playTimeAsc:
    case CollectionSort.playTimeDesc:
    case CollectionSort.playCountAsc:
    case CollectionSort.playCountDesc:
    case CollectionSort.durationAsc:
    case CollectionSort.durationDesc:
    case CollectionSort.averageProgressAsc:
    case CollectionSort.averageProgressDesc:
    case CollectionSort.progressAsc:
    case CollectionSort.progressDesc:
    case CollectionSort.startCountAsc:
    case CollectionSort.startCountDesc:
    case CollectionSort.skipRateAsc:
    case CollectionSort.skipRateDesc:
    case CollectionSort.completeRateAsc:
    case CollectionSort.completeRateDesc:
    case CollectionSort.pointRateAsc:
    case CollectionSort.pointRateDesc:
    case CollectionSort.netCompleteRateAsc:
    case CollectionSort.netCompleteRateDesc:
      if (statsOf == null) return items;
      final list = List<T>.of(items);
      String keyOf(T e) {
        final raw = nameOf(e);
        return (zhAware ? zhDisplay(raw) : raw).toLowerCase();
      }

      num? valueOf(T e) {
        final s = statsOf(e);
        if (s == null) return null;
        return switch (sort) {
          CollectionSort.weightAsc || CollectionSort.weightDesc => s.weight,
          CollectionSort.playTimeAsc ||
          CollectionSort.playTimeDesc =>
            s.playSec,
          CollectionSort.playCountAsc ||
          CollectionSort.playCountDesc =>
            s.playCount,
          CollectionSort.averageProgressAsc ||
          CollectionSort.averageProgressDesc =>
            s.avgProgress,
          CollectionSort.progressAsc ||
          CollectionSort.progressDesc =>
            s.progress,
          CollectionSort.startCountAsc ||
          CollectionSort.startCountDesc =>
            s.startCount,
          CollectionSort.skipRateAsc ||
          CollectionSort.skipRateDesc =>
            s.skipRate,
          CollectionSort.completeRateAsc ||
          CollectionSort.completeRateDesc =>
            s.completeRate,
          CollectionSort.pointRateAsc ||
          CollectionSort.pointRateDesc =>
            s.pointRate,
          CollectionSort.netCompleteRateAsc ||
          CollectionSort.netCompleteRateDesc =>
            s.netCompleteRate,
          _ => s.duration,
        };
      }

      list.sort((a, b) {
        final c = _cmpNum(valueOf(a), valueOf(b), sort.isDesc);
        if (c != 0) return c;
        return keyOf(a).compareTo(keyOf(b));
      });
      return list;
    default:
      return items;
  }
}

/// 歌曲排序下标序列：返回重排后的原下标列表，供平行数组（行数据 + 歌曲）同步重排。
///
/// [factorOf]/[playSecOf]/[averageProgressOf]/[progressOf] 都只查一次：排序前
/// 预取成长度与歌曲数相同的数组，比较阶段零查询。
List<int> songSortOrder(List<Song> songs, CollectionSort sort,
    {double Function(Song)? factorOf,
    int Function(Song)? playSecOf,
    double? Function(Song)? averageProgressOf,
    double? Function(Song)? progressOf,
    PlayCounters Function(Song)? countersOf}) {
  final order = List<int>.generate(songs.length, (i) => i);
  if (songs.length < 2 || sort == CollectionSort.defaultOrder) return order;
  int byTitle(int a, int b) => zhDisplay(songs[a].title)
      .toLowerCase()
      .compareTo(zhDisplay(songs[b].title).toLowerCase());

  // 预取排序键：null 表示该排序缺数据源，退化为标题序。
  List<num?>? keys;
  List<String?>? textKeys;
  switch (sort) {
    case CollectionSort.artistAsc:
    case CollectionSort.artistDesc:
      textKeys = [for (final s in songs) s.artist];
    case CollectionSort.albumAsc:
    case CollectionSort.albumDesc:
      textKeys = [for (final s in songs) s.albumName];
    case CollectionSort.weightAsc:
    case CollectionSort.weightDesc:
      if (factorOf != null) {
        keys = List<double?>.generate(songs.length, (i) => factorOf(songs[i]));
      }
    case CollectionSort.playTimeAsc:
    case CollectionSort.playTimeDesc:
      if (playSecOf != null) {
        keys = List<int?>.generate(songs.length, (i) => playSecOf(songs[i]));
      }
    case CollectionSort.playCountAsc:
    case CollectionSort.playCountDesc:
      if (playSecOf != null) {
        keys = List<double?>.generate(
          songs.length,
          (i) => playCountOf(playSecOf(songs[i]), songs[i].duration),
        );
      }
    case CollectionSort.durationAsc:
    case CollectionSort.durationDesc:
      keys = List<int?>.generate(songs.length, (i) => songs[i].duration);
    case CollectionSort.averageProgressAsc:
    case CollectionSort.averageProgressDesc:
      if (averageProgressOf != null) {
        keys = List<double?>.generate(
            songs.length, (i) => averageProgressOf(songs[i]));
      }
    case CollectionSort.progressAsc:
    case CollectionSort.progressDesc:
      if (progressOf != null) {
        keys =
            List<double?>.generate(songs.length, (i) => progressOf(songs[i]));
      }
    case CollectionSort.startCountAsc:
    case CollectionSort.startCountDesc:
      if (countersOf != null) {
        keys = List<int?>.generate(
            songs.length, (i) => countersOf(songs[i]).startCount);
      }
    case CollectionSort.skipRateAsc:
    case CollectionSort.skipRateDesc:
      if (countersOf != null) {
        keys = List<double?>.generate(
            songs.length, (i) => countersOf(songs[i]).skipRate);
      }
    case CollectionSort.completeRateAsc:
    case CollectionSort.completeRateDesc:
      if (countersOf != null) {
        keys = List<double?>.generate(
            songs.length, (i) => countersOf(songs[i]).completeRate);
      }
    case CollectionSort.pointRateAsc:
    case CollectionSort.pointRateDesc:
      if (countersOf != null) {
        keys = List<double?>.generate(
            songs.length, (i) => countersOf(songs[i]).pointRate);
      }
    case CollectionSort.netCompleteRateAsc:
    case CollectionSort.netCompleteRateDesc:
      if (countersOf != null) {
        keys = List<double?>.generate(
            songs.length, (i) => countersOf(songs[i]).netCompleteRate);
      }
    default:
      break;
  }
  final desc = sort.isDesc;
  order.sort((a, b) {
    if (sort == CollectionSort.charAsc || sort == CollectionSort.charDesc) {
      final c = byTitle(a, b);
      return desc ? -c : c;
    }
    if (textKeys != null) {
      final c = _cmpText(textKeys[a], textKeys[b], desc);
      return c != 0 ? c : byTitle(a, b);
    }
    if (keys == null) {
      // 缺数据源（如未注入权重库）时保持稳定的标题序，不做无意义抖动。
      return byTitle(a, b);
    }
    final c = _cmpNum(keys[a], keys[b], desc);
    return c != 0 ? c : byTitle(a, b);
  });
  return order;
}

/// 歌曲列表排序入口（字符按标题；权重/播放统计/进度排序需提供对应回调）。
List<Song> sortSongs(List<Song> songs, CollectionSort sort,
        {double Function(Song)? factorOf,
        int Function(Song)? playSecOf,
        double? Function(Song)? averageProgressOf,
        double? Function(Song)? progressOf,
        PlayCounters Function(Song)? countersOf}) =>
    sort == CollectionSort.defaultOrder
        ? songs
        : [
            for (final i in songSortOrder(songs, sort,
                factorOf: factorOf,
                playSecOf: playSecOf,
                averageProgressOf: averageProgressOf,
                progressOf: progressOf,
                countersOf: countersOf))
              songs[i]
          ];
