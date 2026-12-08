/// 在线元数据模型（纯前端）：LRCLIB / QQ音乐 / 网易云歌词 + MB/CAA 封面。
library;

/// 在来源标识（候选 `source` 字段取值；设置页选择器与之对应）。
class OnlineMetaSource {
  static const String lrclib = 'LRCLIB';
  static const String qq = 'QQ音乐';
  static const String netease = '网易云';
  static const String mbCaa = 'MB→CAA';
}

/// 歌词候选（LRCLIB 精确+模糊 / QQ / 网易搜索共用；QQ/网易搜索不带正文，
/// 经 `ensureLyrics` 懒取后回填 [syncedLyrics]/[plainLyrics]）。
class OnlineLyricCandidate {
  /// 来源内唯一标识：LRCLIB 数字 id / QQ `songmid` / 网易数字 id（字符串化）。
  final String onlineId;

  /// 来源（[OnlineMetaSource] 之一，用于展示与取数路由）。
  final String source;
  final String trackName;
  final String artistName;
  final String albumName;
  final double? durationSec;

  /// 同步歌词（LRC，可空）；为空时用 [plainLyrics]。
  final String? syncedLyrics;
  final String? plainLyrics;

  /// 罗马音歌词（LRC，可空）。目前只有网易 `romalrc` 提供；QQ/LRCLIB 恒为 null。
  ///
  /// 单独字段而不是并入 [syncedLyrics]：罗马音要按时间轴对齐到行上单独展示，
  /// 且不能进 sidecar/内嵌（那会污染标准 LRC）。
  final String? romaLyrics;

  /// 逐字歌词（Enhanced LRC，可空）。来源：网易 `yrc`、QQ QRC 解密。
  ///
  /// 同样不能进 `content`——它是 sidecar/内嵌/鸿蒙系统歌词的唯一来源，
  /// 必须保持纯净标准 LRC。逐字只存 `song_lyrics.tokens` 列供歌词页用。
  final String? tokenLyrics;
  final bool instrumental;

  /// 来源内**数字** ID（仅 QQ 用）。
  ///
  /// QQ 的 `GetPlayLyricInfo` 要数字 `songID`，而 [onlineId] 存的是字符串
  /// `songmid`。搜索接口同时回了 `songid`，带上它可以省掉一次
  /// `fcg_play_single_song` 的查询。为空时取词链路会自己补查。
  final int? numericId;

  /// 匹配权重（调用方按 MusicPlayer2 权重公式填充，用于最佳匹配高亮）。
  final double matchWeight;

  const OnlineLyricCandidate({
    required this.onlineId,
    required this.source,
    required this.trackName,
    required this.artistName,
    required this.albumName,
    this.durationSec,
    this.syncedLyrics,
    this.plainLyrics,
    this.romaLyrics,
    this.tokenLyrics,
    this.numericId,
    this.instrumental = false,
    this.matchWeight = 0,
  });

  OnlineLyricCandidate withWeight(double w) => OnlineLyricCandidate(
        onlineId: onlineId,
        source: source,
        trackName: trackName,
        artistName: artistName,
        albumName: albumName,
        durationSec: durationSec,
        syncedLyrics: syncedLyrics,
        plainLyrics: plainLyrics,
        romaLyrics: romaLyrics,
        tokenLyrics: tokenLyrics,
        numericId: numericId,
        instrumental: instrumental,
        matchWeight: w,
      );

  /// 回填懒取到的歌词正文（QQ/网易搜索后按需取词用）。
  OnlineLyricCandidate withLyrics({
    String? syncedLyrics,
    String? plainLyrics,
    String? romaLyrics,
    String? tokenLyrics,
  }) =>
      OnlineLyricCandidate(
        onlineId: onlineId,
        source: source,
        trackName: trackName,
        artistName: artistName,
        albumName: albumName,
        durationSec: durationSec,
        syncedLyrics: syncedLyrics ?? this.syncedLyrics,
        plainLyrics: plainLyrics ?? this.plainLyrics,
        romaLyrics: romaLyrics ?? this.romaLyrics,
        tokenLyrics: tokenLyrics ?? this.tokenLyrics,
        numericId: numericId,
        instrumental: instrumental,
        matchWeight: matchWeight,
      );

  /// 保存用正文：同步优先（播放页可滚动），否则纯文本。
  String get saveContent {
    final s = (syncedLyrics ?? '').trim();
    if (s.isNotEmpty && s.contains('[')) return syncedLyrics!;
    return (plainLyrics ?? '').trim();
  }

  bool get hasContent => saveContent.isNotEmpty;

  /// 是否有可用罗马音（仅同步歌词才有意义）。
  bool get hasRomaji =>
      (romaLyrics ?? '').trim().isNotEmpty && saveContent.contains('[');
}

/// MB 录音候选（封面链用：recording -> release MBID）。
class MbRecordingCandidate {
  final String recordingId;
  final String title;
  final String artist;
  final String? releaseId;
  final String? releaseTitle;
  final int score;
  final double matchWeight;

  const MbRecordingCandidate({
    required this.recordingId,
    required this.title,
    required this.artist,
    this.releaseId,
    this.releaseTitle,
    this.score = 0,
    this.matchWeight = 0,
  });

  MbRecordingCandidate withWeight(double w) => MbRecordingCandidate(
        recordingId: recordingId,
        title: title,
        artist: artist,
        releaseId: releaseId,
        releaseTitle: releaseTitle,
        score: score,
        matchWeight: w,
      );
}

/// CAA 封面候选（已下载字节，用于预览+落盘）。
class OnlineCoverCandidate {
  final String? releaseMbid;
  final String label;

  /// 缩略图/原图字节（CAA `/front` 或 `-500` 变体）。
  final List<int> bytes;
  final double matchWeight;

  const OnlineCoverCandidate({
    this.releaseMbid,
    required this.label,
    required this.bytes,
    this.matchWeight = 0,
  });
}
