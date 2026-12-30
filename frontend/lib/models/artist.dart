import '../utils/play_stats.dart';
import 'collection_stats.dart';
import 'song.dart';

/// 歌手身份解析态：决定歌手页点击行为（未解析一律不进歌曲列表）。
enum ArtistResolveState {
  /// 已解析 / 非 identity 模式：正常查看歌曲。
  normal,

  /// 待解析 / 未命中（pending / local）：点开弹「重试解析」确认。
  retry,

  /// 同名多真人待人工确认（ambiguous）：点开弹候选表。
  confirm,
}

/// 歌手（客户端分组聚合，非后端实体）。
///
/// 歌手页恒按身份聚合（歌手处理.txt）：[identityKey] 为
/// artist_song_map 关联的艺术家身份键，歌曲列表走映射（含别名/角色合并）；
/// [canonicalKey] 为归一化键，解析服务（candidatesFor/bindManual/retryOne）
/// 均按它取身份行；[status]/[mbid] 供「待确认/已解析」徽标与人工绑定决策。
class Artist {
  final String name;
  final int songCount;
  final int albumCount;
  final String? coverPath;

  /// identity 模式下的身份键（null=普通字符串分组）。
  final String? identityKey;

  /// identity 模式下的归一化键（解析服务入口使用，null=普通字符串分组）。
  final String? canonicalKey;

  /// 身份状态：resolved / local / pending / ambiguous（仅 identity 模式）。
  final String status;
  final String? mbid;

  /// 名下歌曲统计中位数（歌手页排序用；无统计源时为 null）。
  final CollectionStats? stats;

  const Artist({
    required this.name,
    required this.songCount,
    required this.albumCount,
    this.coverPath,
    this.identityKey,
    this.canonicalKey,
    this.status = '',
    this.mbid,
    this.stats,
  });

  /// 歌手页点击分流三态；未解析（retry/confirm）一律不进歌曲列表。
  ArtistResolveState get resolveState {
    if (status == 'ambiguous') return ArtistResolveState.confirm;
    // retry 需要 canonicalKey 可寻址（否则弹了重试框也无处下手）。
    if ((status == 'local' || status == 'pending') && canonicalKey != null) {
      return ArtistResolveState.retry;
    }
    return ArtistResolveState.normal;
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'songCount': songCount,
        'albumCount': albumCount,
        'coverPath': coverPath,
        if (identityKey != null) 'identityKey': identityKey,
        if (canonicalKey != null) 'canonicalKey': canonicalKey,
        if (status.isNotEmpty) 'status': status,
        if (mbid != null) 'mbid': mbid,
      };

  /// 序列化/反序列化保持身份字段（restoreCache 用）。
  factory Artist.fromJson(Map<String, dynamic> j) => Artist(
        name: j['name'] as String,
        songCount: j['songCount'] as int? ?? 0,
        albumCount: j['albumCount'] as int? ?? 0,
        coverPath: j['coverPath'] as String?,
        identityKey: j['identityKey'] as String?,
        canonicalKey: j['canonicalKey'] as String?,
        status: j['status'] as String? ?? '',
        mbid: j['mbid'] as String?,
      );

  /// 从歌曲列表按歌手名分组聚合（非 identity 模式）。
  ///
  /// [factorOf]/[playSecOf]/[averageProgressOf]/[progressOf] 提供歌曲权重、
  /// 累计播放秒数、长期平均/中位进度，用于聚合排序用的统计中位数；不传时
  /// 对应项为 null。
  static List<Artist> fromSongs(List<Song> songs,
      {double Function(Song)? factorOf,
      int Function(Song)? playSecOf,
      double? Function(Song)? averageProgressOf,
      double? Function(Song)? progressOf,
      PlayCounters Function(Song)? countersOf}) {
    final map = <String, List<Song>>{};
    for (final s in songs) {
      final artist =
          (s.artist == null || s.artist!.isEmpty) ? 'Unknown' : s.artist!;
      map.putIfAbsent(artist, () => []).add(s);
    }
    final list = map.entries.map((e) {
      final group = e.value;
      final albumNames = group.map((s) => s.albumName ?? 'Unknown').toSet();
      final coverSong = group.where((s) => s.coverPath != null).firstOrNull;
      return Artist(
        name: e.key,
        songCount: group.length,
        albumCount: albumNames.length,
        coverPath: coverSong?.coverPath,
        stats: CollectionStats.ofSongs(group,
            factorOf: factorOf,
            playSecOf: playSecOf,
            averageProgressOf: averageProgressOf,
            progressOf: progressOf,
            countersOf: countersOf),
      );
    }).toList();
    list.sort((a, b) => a.name.compareTo(b.name));
    return list;
  }
}
