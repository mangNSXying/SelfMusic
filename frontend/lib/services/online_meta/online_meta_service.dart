import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import '../../data/local/app_settings.dart';
import '../../data/local/audio_metadata.dart';
import '../../data/local/local_index.dart';
import '../../data/sources/music_source.dart';
import '../../models/song.dart';
import '../../utils/cover_thumb.dart';
import '../../utils/source_ref.dart';
import 'lrclib_provider.dart';
import 'musicbrainz_cover_provider.dart';
import 'netease_provider.dart';
import 'online_meta_models.dart';
import 'qq_provider.dart';
import '../traffic_stats.dart';
import '../../utils/song_key.dart';
import 'string_sim.dart';

/// 在线元数据门面（纯前端）：歌词 LRCLIB/QQ/网易 ＋ 封面 MB-CAA/QQ/网易。
///
/// 来源由设置 `online_meta_lyric_source / online_meta_cover_source` 手动设定，
/// 无自动串源：所选源无结果/失败时报错并提示换源。
/// LRCLIB 搜索自带正文；QQ/网易搜索只回曲目（无正文），预览/保存前经
/// [ensureLyrics] 按 `onlineId` 懒取一次。
///
/// 保存口径（设置项 `online_meta_save_mode`，默认 `app_cache`）：
/// - `app_cache`：只写 `song_lyrics` / `covers/<md5>.jpg`（全源安全）；
/// - `sidecar`：额外写回源目录（P0：同名均覆盖）——歌词写同目录 `<stem>.lrc`
///   （自定义歌词目录仅本地有效），封面写同目录 `cover.jpg`（专辑级：同目录
///   多首歌共享一张，杂烩目录后写覆盖先写）；远端源经各源 `uploadFile`
///   直写（播放读链路同路，不经服务端代理，无多余流量）；无真路径
///   （服务端歌/远端未解析）时跳过，不报错；
/// - `embed`：DB/cache 照常必写；本服务不碰源文件，内嵌由“歌曲信息”
///   窗口点击保存时调用 `embedAfterSaveIfEnabled`（TagEmbedService）执行，
///   其它保存入口只存缓存。嵌入失败/条件不满足时保留缓存结果；
///   `deleteSidecars` 供嵌入成功后清理。
class OnlineMetaService {
  /// 专辑级封面 sidecar 文件名（与 `sibling_cover` 首个通用候选对齐）。
  static const String kCoverSidecarName = 'cover.jpg';
  final LocalIndex index;
  final AppSettings settings;
  final LrclibProvider lrclib;
  final MusicBrainzCoverProvider mbCover;
  final QqProvider qq;
  final NeteaseProvider netease;
  final Song? targetSong;

  TrafficContext _traffic(TrafficResource resource, [Song? song]) =>
      TrafficContext.root('onlineMeta', trigger: TrafficTrigger.user,
          songKey: (song ?? targetSong)?.uid ?? '',
          purpose: TrafficPurpose.metadata, resource: resource);

  OnlineMetaService({
    this.targetSong,
    required this.index,
    required this.settings,
    LrclibProvider? lrclibProvider,
    MusicBrainzCoverProvider? mbCoverProvider,
    QqProvider? qqProvider,
    NeteaseProvider? neteaseProvider,
    Dio? dio,
  })  : lrclib = lrclibProvider ?? LrclibProvider(dio: dio),
        mbCover = mbCoverProvider ?? MusicBrainzCoverProvider(),
        qq = qqProvider ?? QqProvider(dio: dio),
        netease = neteaseProvider ?? NeteaseProvider(dio: dio);

  // ---------- 搜索 ----------

  /// 歌词搜索：按设置来源路由（LRCLIB 精确+模糊；QQ/网易曲目搜索无正文），
  /// 按 MusicPlayer2 权重排序。QQ/网易候选预览/保存前调 [ensureLyrics] 懒取。
  Future<List<OnlineLyricCandidate>> searchLyrics(
    Song song, {
    String? titleOverride,
    String? artistOverride,
    String? albumOverride,
  }) => _traffic(TrafficResource.lyric, song).run(() async {
    final title = (titleOverride ?? song.title).trim();
    final artist = (artistOverride ?? (song.artist ?? '')).trim();
    final album = (albumOverride ?? (song.albumName ?? '')).trim();
    if (title.isEmpty) return const [];
    final filename = refStem(song.sourceRef);

    if (settings.onlineMetaLyricSource != OnlineMetaLyricSource.lrclib) {
      final tracks = await _searchTracks(
        settings.onlineMetaLyricSource,
        title: title,
        artist: artist,
        album: album,
      );
      return _weigh(song, title, artist, album, filename, tracks);
    }

    final merged = <String, OnlineLyricCandidate>{};
    // 精确优先（duration 辅助匹配）。
    try {
      final exact = await lrclib.fetchExact(
        artist: artist,
        track: title,
        album: album.isEmpty ? null : album,
        durationSec: song.duration,
      );
      if (exact != null && exact.hasContent) merged[exact.onlineId] = exact;
    } catch (_) {
      // 精确失败不阻断模糊搜索。
    }
    final kw = artist.isEmpty ? title : '$artist $title';
    try {
      final list = await lrclib.search(
        query: kw,
        track: title,
        artist: artist.isEmpty ? null : artist,
        album: album.isEmpty ? null : album,
      );
      for (final c in list) {
        merged.putIfAbsent(c.onlineId, () => c);
      }
    } catch (_) {
      if (merged.isEmpty) rethrow;
    }
    return _weigh(song, title, artist, album, filename, merged.values);
  });

  /// QQ/网易曲目搜索（设置来源路由；MB-CAA 不走这里，走 [searchRecordings]）。
  Future<List<OnlineLyricCandidate>> searchCoverTracks(
    Song song, {
    String? titleOverride,
    String? artistOverride,
    String? albumOverride,
  }) => _traffic(TrafficResource.cover, song).run(() async {
    final coverSource = settings.onlineMetaCoverSource;
    if (coverSource == OnlineMetaCoverSource.mbCaa) {
      throw StateError('MB→CAA 封面走录音搜索（searchRecordings）');
    }
    final title = (titleOverride ?? song.title).trim();
    final artist = (artistOverride ?? (song.artist ?? '')).trim();
    final album = (albumOverride ?? (song.albumName ?? '')).trim();
    if (title.isEmpty) return const [];
    final lyricSource = coverSource == OnlineMetaCoverSource.qq
        ? OnlineMetaLyricSource.qq
        : OnlineMetaLyricSource.netease;
    final tracks = await _searchTracks(
      lyricSource,
      title: title,
      artist: artist,
      album: album,
    );
    return _weigh(song, title, artist, album, refStem(song.sourceRef), tracks);
  });

  Future<List<OnlineLyricCandidate>> _searchTracks(
    OnlineMetaLyricSource source, {
    required String title,
    required String artist,
    required String album,
  }) async {
    switch (source) {
      case OnlineMetaLyricSource.qq:
        return qq.searchTracks(
            title: title,
            artist: artist.isEmpty ? null : artist,
            album: album.isEmpty ? null : album);
      case OnlineMetaLyricSource.netease:
        return netease.searchTracks(
            title: title,
            artist: artist.isEmpty ? null : artist,
            album: album.isEmpty ? null : album);
      case OnlineMetaLyricSource.lrclib:
        return const [];
    }
  }

  /// MusicPlayer2 权重 + 时长加成排序（各来源共用）。
  List<OnlineLyricCandidate> _weigh(
    Song song,
    String title,
    String artist,
    String album,
    String filename,
    Iterable<OnlineLyricCandidate> candidates,
  ) {
    final out = <OnlineLyricCandidate>[];
    var i = 0;
    for (final c in candidates) {
      final w = matchWeight(
        title: title,
        artist: artist,
        album: album,
        candidateTitle: c.trackName,
        candidateArtist: c.artistName,
        candidateAlbum: c.albumName,
        filename: filename,
        index: i++,
      );
      // 时长加成：来源自带 duration，与本地差 ≤2s 视为强信号。
      var bonus = 0.0;
      if (song.duration != null &&
          song.duration! > 0 &&
          c.durationSec != null &&
          c.durationSec! > 0) {
        final d = (song.duration! - c.durationSec!).abs();
        if (d <= 2) {
          bonus = 0.08;
        } else if (d <= 5) {
          bonus = 0.03;
        } else if (d > 30) {
          bonus = -0.05;
        }
      }
      out.add(c.withWeight(w + bonus));
    }
    out.sort((a, b) => b.matchWeight.compareTo(a.matchWeight));
    return out;
  }

  /// 懒取歌词正文（QQ/网易候选）：已有正文直接返回；否则按 `onlineId`
  /// 取一次并回填。取不到时原样返回（调用方判 `hasContent` 提示）。
  Future<OnlineLyricCandidate> ensureLyrics(
      OnlineLyricCandidate candidate) => _traffic(TrafficResource.lyric).run(() async {
    if (candidate.hasContent) return candidate;
    switch (candidate.source) {
      case OnlineMetaSource.qq:
        final r = await qq.fetchLyric(candidate.onlineId, candidate: candidate);
        return candidate.withLyrics(
            syncedLyrics: r.syncedLyrics,
            plainLyrics: r.plainLyrics,
            romaLyrics: r.romaLyrics,
            tokenLyrics: r.tokenLyrics);
      case OnlineMetaSource.netease:
        final r = await netease.fetchLyric(candidate.onlineId);
        return candidate.withLyrics(
            syncedLyrics: r.syncedLyrics,
            plainLyrics: r.plainLyrics,
            romaLyrics: r.romaLyrics,
            tokenLyrics: r.tokenLyrics);
      default:
        return candidate;
    }
  });

  /// 录音搜索（封面链第一步）：返回带权重的 MB 候选。
  Future<List<MbRecordingCandidate>> searchRecordings(
    Song song, {
    String? titleOverride,
    String? artistOverride,
  }) async {
    final title = (titleOverride ?? song.title).trim();
    final artist = (artistOverride ?? (song.artist ?? '')).trim();
    if (title.isEmpty) return const [];
    final filename = refStem(song.sourceRef);
    final list = await _traffic(TrafficResource.cover, song).run(() =>
        mbCover.searchRecording(title: title, artist: artist.isEmpty ? null : artist));
    final out = <MbRecordingCandidate>[];
    for (var i = 0; i < list.length; i++) {
      final c = list[i];
      final w = matchWeight(
        title: title,
        artist: artist,
        album: song.albumName ?? '',
        candidateTitle: c.title,
        candidateArtist: c.artist,
        candidateAlbum: c.releaseTitle ?? '',
        filename: filename,
        index: i,
      );
      // MB 自带检索分（0-100）折 0-0.05 加成。
      final mbBonus = (c.score.clamp(0, 100)) / 100 * 0.05;
      out.add(c.withWeight(w + mbBonus));
    }
    out.sort((a, b) => b.matchWeight.compareTo(a.matchWeight));
    return out;
  }

  /// 按 MB 候选取封面字节（CAA front-500 优先），校验完整性后返回。
  /// 无封面返回 null（CAA 404 常见，不抛错）。
  Future<OnlineCoverCandidate?> fetchCover(MbRecordingCandidate rec) async {
    final mbid = rec.releaseId;
    if (mbid == null || mbid.isEmpty) return null;
    final bytes = await _traffic(TrafficResource.cover).run(() => mbCover.fetchFrontBytes(mbid));
    if (bytes == null || bytes.isEmpty) return null;
    if (!isCompleteImageBytes(bytes)) return null;
    return OnlineCoverCandidate(
      releaseMbid: mbid,
      label: rec.releaseTitle ?? rec.title,
      bytes: bytes.toList(),
      matchWeight: rec.matchWeight,
    );
  }

  /// 按 QQ/网易曲目候选取封面字节，校验完整性后返回。
  /// 无封面返回 null（不抛错，由调用方提示换候选/换源）。
  Future<OnlineCoverCandidate?> fetchTrackCover(
      OnlineLyricCandidate candidate) async {
    Uint8List? bytes;
    switch (candidate.source) {
      case OnlineMetaSource.qq:
        bytes = await _traffic(TrafficResource.cover).run(() => qq.fetchCoverBytes(candidate.onlineId));
      case OnlineMetaSource.netease:
        bytes = await _traffic(TrafficResource.cover).run(() => netease.fetchCoverBytes(candidate.onlineId));
      default:
        return null;
    }
    if (bytes == null || bytes.isEmpty) return null;
    if (!isCompleteImageBytes(bytes)) return null;
    final label = candidate.albumName.isNotEmpty
        ? candidate.albumName
        : candidate.trackName;
    return OnlineCoverCandidate(
      releaseMbid: candidate.onlineId,
      label: label,
      bytes: bytes.toList(),
      matchWeight: candidate.matchWeight,
    );
  }

  // ---------- 应用（保存） ----------

  /// 保存歌词：必写 DB；sidecar 模式下额外写 `.lrc`（embed 模式不在本层
  /// 触碰源文件，由“歌曲信息”保存时统一内嵌）。
  /// 返回 sidecar 实际落盘路径（未写时为 null）。
  ///
  /// [romaji] 为网易 `romalrc` 原文，单独写 `song_lyrics.romaji` 列：它不进
  /// `content`（content 是 sidecar/内嵌/鸿蒙系统歌词的唯一来源，必须保持
  /// 纯净 LRC）。
  ///
  /// [replaceRomaji] 决定是否动罗马音列：只有「在线获取」路径显式传 true
  /// （换候选时 `romaji` 为 null 即清除旧值）；手工编辑歌词、时间轴平移等
  /// 路径不传，避免把已存的罗马音顺手抹掉。
  ///
  /// [tokens] / [replaceTokens] 同理，对应逐字列（Enhanced LRC）。**手工编辑
  /// 歌词必须传 `replaceTokens: true` 且 `tokens: null` 清空**——文本一改，
  /// 旧的字符索引全部失效，留着会让逐字高亮错位到不相干的文字上。
  Future<({String? sidecarPath, bool sidecarSkipped})> applyLyrics(
    Song song,
    String content, {
    MusicSource? src,
    String? romaji,
    bool replaceRomaji = false,
    String? tokens,
    bool replaceTokens = false,
  }) async {
    final text = content.trim();
    if (text.isEmpty) throw StateError('歌词内容为空');
    await index.setLyrics(song.sourceKey, song.sourceRef, content);
    if (replaceRomaji) {
      await index.setRomaji(song.sourceKey, song.sourceRef, romaji);
    }
    if (replaceTokens) {
      await index.setTokens(song.sourceKey, song.sourceRef, tokens);
    }
    if (settings.onlineMetaSaveMode != OnlineMetaSaveMode.sidecar) {
      return (sidecarPath: null, sidecarSkipped: false);
    }
    final path = await _writeSidecarLrc(song, content, src);
    if (path == null) return (sidecarPath: null, sidecarSkipped: true);
    return (sidecarPath: path, sidecarSkipped: false);
  }

  /// 保存封面：必写 `covers/` 并回填 `cover_path`；sidecar 模式下额外
  /// 写回源目录 `cover.jpg`（专辑级，同名覆盖）；embed 模式由“歌曲信息”
  /// 保存时统一内嵌（本层不碰源文件）。
  /// [src] 为空（服务端歌）或源不支持写时 sidecar 跳过。
  Future<({String? coverPath, String? sidecarPath, bool sidecarSkipped})>
      applyCover(Song song, List<int> bytes, {MusicSource? src}) async {
    if (bytes.isEmpty) throw StateError('封面字节为空');
    final u8 = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    final path = await index.persistCoverChunked(u8, song.sourceRef);
    if (path == null) throw StateError('封面校验失败（疑似截断/非图片）');
    // 与补读链路同口径：新封面落盘即重建缩略图（persistCover 会删旧缩略图）。
    unawaited(ensureCoverThumb(path));
    await index.enrichSong(song.sourceKey, song.sourceRef, coverPath: path);
    if (settings.onlineMetaSaveMode != OnlineMetaSaveMode.sidecar) {
      return (coverPath: path, sidecarPath: null, sidecarSkipped: false);
    }
    final sidecar = await _writeSidecarCover(song, u8, src);
    if (sidecar == null) {
      return (coverPath: path, sidecarPath: null, sidecarSkipped: true);
    }
    return (coverPath: path, sidecarPath: sidecar, sidecarSkipped: false);
  }

  /// 在线标签回填：只写标题/歌手/专辑（null=不改，''=清空），复用扫描保护语义。
  Future<Song?> applyTags(
    Song song, {
    String? title,
    String? artist,
    String? album,
  }) async {
    if (title == null && artist == null && album == null) return null;
    await index.updateSongUserMeta(
      song.sourceKey,
      song.sourceRef,
      title: title,
      artist: artist,
      album: album,
    );
    return index.songByRef(song.sourceKey, song.sourceRef);
  }

  // ---------- sidecar ----------

  /// 歌词 sidecar 写回源目录：自定义歌词目录（仅本地）优先，否则歌曲同目录
  /// `<stem>.lrc`。同名覆盖（P0）。返回展示用路径；不可写返回 null。
  Future<String?> _writeSidecarLrc(
      Song song, String content, MusicSource? src) async {
    if (src == null || !src.supportsWrite) return null;
    try {
      // 自定义歌词目录仅本地有效（远端无意义）。
      final customDir = settings.onlineMetaLyricDir.trim();
      if (customDir.isNotEmpty && src.kind == SourceKind.local) {
        final dir = Directory(customDir);
        if (!dir.existsSync()) return null;
        final leaf = '${_safeFileName(refStem(song.sourceRef))}.lrc';
        final audioPath = await src.localSandboxPath(song);
        if (audioPath == null || audioPath.isEmpty) return null;
        final f = File(p.join(dir.path, leaf));
        await f.writeAsString(content, flush: true);
        return f.path;
      }
      if (src.kind == SourceKind.local) {
        final audioPath = await src.localSandboxPath(song);
        if (audioPath == null || audioPath.isEmpty) return null;
        final dir = p.dirname(audioPath);
        final stem = p.basenameWithoutExtension(audioPath);
        if (stem.isEmpty) return null;
        final f = File(p.join(dir, '$stem.lrc'));
        await f.writeAsString(content, flush: true);
        return f.path;
      }
      // 远端：经源上传口直写同目录（覆盖语义由各源 PUT/截断保证）。
      final parent = refParent(song.sourceRef);
      final leaf = '${refStem(song.sourceRef)}.lrc';
      if (leaf == '.lrc') return null;
      final bytes = Uint8List.fromList(utf8.encode(content));
      await src.uploadSidecar(
          parent, leaf, Stream.value(bytes), bytes.length);
      TrafficStats.instance.add(TrafficScene.sidecar, bytes.length,
          resource: TrafficResource.lyric,
          direction: TrafficDirection.up,
          sourceKey: src.key,
          songKey: songKeyOf(src.key, song.sourceRef));
      return parent.isEmpty ? leaf : '$parent/$leaf';
    } catch (_) {
      return null;
    }
  }

  /// 封面 sidecar 写回源目录 `cover.jpg`（专辑级，同名覆盖）。
  /// 返回展示用路径；不可写返回 null。
  Future<String?> _writeSidecarCover(
      Song song, Uint8List bytes, MusicSource? src) async {
    if (src == null || !src.supportsWrite) return null;
    try {
      if (src.kind == SourceKind.local) {
        final audioPath = await src.localSandboxPath(song);
        if (audioPath == null || audioPath.isEmpty) return null;
        final f = File(p.join(p.dirname(audioPath), kCoverSidecarName));
        await f.writeAsBytes(bytes, flush: true);
        return f.path;
      }
      final parent = refParent(song.sourceRef);
      await src.uploadSidecar(parent, kCoverSidecarName,
          Stream.value(bytes), bytes.length);
      TrafficStats.instance.add(TrafficScene.sidecar, bytes.length,
          resource: TrafficResource.cover,
          direction: TrafficDirection.up,
          sourceKey: src.key,
          songKey: songKeyOf(src.key, song.sourceRef));
      return parent.isEmpty
          ? kCoverSidecarName
          : '$parent/$kCoverSidecarName';
    } catch (_) {
      return null;
    }
  }

  /// 嵌入后删除 sidecar（嵌入引擎调用点；P4）。
  ///
  /// 删歌曲同目录 `<stem>.lrc` + `cover.jpg`（`.LRC` 大写变体一并尝试），
  /// 不存在按幂等成功。DB（`song_lyrics`/`covers/`）与 `user_edited` 保留。
  /// 返回实际删掉的展示路径。
  Future<List<String>> deleteSidecars(Song song, MusicSource? src) async {
    if (src == null || !src.supportsWrite) return const [];
    final parent = refParent(song.sourceRef);
    final stem = refStem(song.sourceRef);
    final deleted = <String>[];
    for (final leaf in ['$stem.lrc', '$stem.LRC', kCoverSidecarName]) {
      if (leaf == '.lrc' || leaf == '.LRC') continue;
      try {
        await src.deleteSidecar(parent, leaf);
        deleted.add(parent.isEmpty ? leaf : '$parent/$leaf');
      } catch (_) {
        // 幂等删除已在各源实现（404/不存在即成功）；其余错误跳过该文件。
      }
    }
    return deleted;
  }

  static String _safeFileName(String s) {
    final v = s.trim();
    if (v.isEmpty) return 'unknown';
    return v.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
  }
}
