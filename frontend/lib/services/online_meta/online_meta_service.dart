import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import '../../data/local/app_settings.dart';
import '../../data/local/audio_metadata.dart';
import '../../data/local/local_index.dart';
import '../../data/local/sync_event_types.dart';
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
/// 拼接部分失败/跳过的说明（用于 toast 后缀，空表示全部成功）。
String formatSidecarProblems({
  Map<String, String> skipped = const {},
  Map<String, String> failed = const {},
}) {
  final parts = <String>[];
  for (final e in skipped.entries) {
    parts.add('${_metaItemLabel(e.key)}（${e.value}）');
  }
  for (final e in failed.entries) {
    parts.add('${_metaItemLabel(e.key)}（${e.value}）');
  }
  if (parts.isEmpty) return '';
  return '；未成功：${parts.join('、')}';
}

String _metaItemLabel(String key) {
  return switch (key) {
    'lyrics' => '标准歌词',
    'romaji' => '罗马音',
    'tokens' => '逐字歌词',
    'cover' => '封面',
    _ => key,
  };
}

/// 歌词保存结果（DB 必已写；sidecar/内嵌由调用方协调）。
class LyricSaveOutcome {
  final String? sidecarPath;
  final bool sidecarSkipped;
  final Map<String, String> written;
  final Map<String, String> skipped;
  final Map<String, String> failed;
  const LyricSaveOutcome({
    this.sidecarPath,
    this.sidecarSkipped = false,
    this.written = const {},
    this.skipped = const {},
    this.failed = const {},
  });
}

/// 封面保存结果。
class CoverSaveOutcome {
  final String? coverPath;
  final String? sidecarPath;
  final bool sidecarSkipped;
  final Map<String, String> written;
  final Map<String, String> skipped;
  final Map<String, String> failed;

  /// sidecar 已写入但会被更高优先级封面遮蔽时的提示（如内嵌封面/同名图片优先）。
  final String? warning;
  const CoverSaveOutcome({
    this.coverPath,
    this.sidecarPath,
    this.sidecarSkipped = false,
    this.written = const {},
    this.skipped = const {},
    this.failed = const {},
    this.warning,
  });
}

class OnlineMetaService {
  /// 专辑级封面 sidecar 文件名（与 `sibling_cover` 首个通用候选对齐）。
  static const String kCoverSidecarName = 'cover.jpg';
  static const List<String> kCoverSidecarCandidates = [
    'cover.jpg',
    'cover.jpeg',
    'cover.png',
    'cover.webp',
  ];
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

  /// 保存歌词：必写 DB；sidecar 模式下按独立文件写/删
  /// `<stem>.lrc`、`<stem>.romaji.lrc`、`<stem>.tokens.lrc`。
  /// [contentChanged] 为 false 时不触碰标准 `.lrc`（只改附加轨场景）。
  Future<LyricSaveOutcome> applyLyrics(
    Song song,
    String content, {
    MusicSource? src,
    String? romaji,
    bool replaceRomaji = false,
    String? tokens,
    bool replaceTokens = false,
    bool contentChanged = true,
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
      return const LyricSaveOutcome();
    }
    final written = <String, String>{};
    final skipped = <String, String>{};
    final failed = <String, String>{};
    var changed = false;
    Future<void> runTrack(
        String item, bool requested, String suffix, String? value) async {
      if (!requested) return;
      final v = (value ?? '').trim();
      try {
        if (v.isEmpty) {
          await _deleteSidecarTrack(song, src, suffix);
          changed = true;
          written[item] = '';
        } else {
          final path = await _writeSidecarFile(song, src, suffix, v);
          written[item] = path;
          changed = true;
        }
      } on _SidecarSkip catch (e) {
        skipped[item] = e.reason;
      } catch (e) {
        failed[item] = '$e';
      }
    }

    await runTrack('lyrics', contentChanged, '.lrc', content);
    // 标准歌词保存时同时对齐现有三轨 sidecar（写回/清理缺失轨）；
    // 仅改附加轨时只触碰对应轨，避免重写标准 .lrc。
    final syncAll = contentChanged;
    if (replaceRomaji || syncAll) {
      final v = replaceRomaji
          ? romaji
          : index.romajiOf(song.sourceKey, song.sourceRef);
      await runTrack('romaji', true, '.romaji.lrc', v);
    }
    if (replaceTokens || syncAll) {
      final v = replaceTokens
          ? tokens
          : index.tokensOf(song.sourceKey, song.sourceRef);
      await runTrack('tokens', true, '.tokens.lrc', v);
    }
    if (changed) await _notifyFileChanged(song, src);
    final contentPath = written['lyrics'];
    final hasProblem = skipped.isNotEmpty || failed.isNotEmpty;
    return LyricSaveOutcome(
      sidecarPath: contentPath != null && contentPath.isNotEmpty
          ? contentPath
          : null,
      sidecarSkipped: hasProblem,
      written: written,
      skipped: skipped,
      failed: failed,
    );
  }

  /// 保存封面：必写 `covers/` 并回填 `cover_path`；sidecar 模式下写正确
  /// 扩展名的 `cover.*`（目录级共享）。
  Future<CoverSaveOutcome> applyCover(Song song, List<int> bytes,
      {MusicSource? src}) async {
    if (bytes.isEmpty) throw StateError('封面字节为空');
    final u8 = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    final path = await index.persistCoverChunked(u8, song.sourceRef);
    if (path == null) throw StateError('封面校验失败（疑似截断/非图片）');
    unawaited(ensureCoverThumb(path));
    await index.enrichSong(song.sourceKey, song.sourceRef, coverPath: path);
    if (settings.onlineMetaSaveMode != OnlineMetaSaveMode.sidecar) {
      return CoverSaveOutcome(coverPath: path);
    }
    final written = <String, String>{};
    final skipped = <String, String>{};
    final failed = <String, String>{};
    String? sidecar;
    String? warning;
    try {
      final ext = _coverExtOf(u8);
      if (ext == null) {
        throw const _SidecarSkip('封面格式不支持写回 sidecar（仅 jpeg/png/webp）');
      }
      final leaf = 'cover.$ext';
      sidecar = await _writeCoverSidecar(song, u8, src, leaf);
      written['cover'] = sidecar;
      warning = await _coverSidecarShadowWarning(song, src);
      await _notifyFileChanged(song, src);
    } on _SidecarSkip catch (e) {
      skipped['cover'] = e.reason;
    } catch (e) {
      failed['cover'] = '$e';
    }
    return CoverSaveOutcome(
      coverPath: path,
      sidecarPath: sidecar,
      sidecarSkipped: skipped.isNotEmpty || failed.isNotEmpty,
      written: written,
      skipped: skipped,
      failed: failed,
      warning: warning,
    );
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

  static String? _coverExtOf(Uint8List bytes) {
    final mime = imageMimeOf(bytes);
    return switch (mime) {
      'image/png' => 'png',
      'image/webp' => 'webp',
      'image/jpeg' => 'jpg',
      _ => null,
    };
  }

  /// 写单个歌词 sidecar（独立文件）；不支持写返回 [_SidecarSkip]，其他异常为失败。
  Future<String> _writeSidecarFile(
    Song song,
    MusicSource? src,
    String suffix,
    String content,
  ) async {
    if (src == null) throw const _SidecarSkip('无可用播放源');
    if (!src.supportsWrite) throw const _SidecarSkip('该源不支持写回');
    final customDir = settings.onlineMetaLyricDir.trim();
    if (customDir.isNotEmpty && src.kind == SourceKind.local) {
      final dir = Directory(customDir);
      if (!dir.existsSync()) throw const _SidecarSkip('自定义歌词目录不存在');
      final leaf = '${_safeFileName(refStem(song.sourceRef))}$suffix';
      final f = File(p.join(dir.path, leaf));
      await f.writeAsString(content, flush: true);
      return f.path;
    }
    if (src.kind == SourceKind.local) {
      final audioPath = await src.localSandboxPath(song);
      if (audioPath == null || audioPath.isEmpty) {
        throw const _SidecarSkip('本地路径不可达');
      }
      final stem = p.basenameWithoutExtension(audioPath);
      if (stem.isEmpty) throw const _SidecarSkip('无法确定歌词文件名');
      final f = File(p.join(p.dirname(audioPath), '$stem$suffix'));
      await f.writeAsString(content, flush: true);
      return f.path;
    }
    final parent = refParent(song.sourceRef);
    final leaf = '${refStem(song.sourceRef)}$suffix';
    if (leaf == suffix) throw const _SidecarSkip('无法确定歌词文件名');
    final bytes = Uint8List.fromList(utf8.encode(content));
    await src.uploadSidecar(parent, leaf, Stream.value(bytes), bytes.length);
    TrafficStats.instance.add(TrafficScene.sidecar, bytes.length,
        resource: TrafficResource.lyric,
        direction: TrafficDirection.up,
        sourceKey: src.key,
        songKey: songKeyOf(src.key, song.sourceRef));
    return parent.isEmpty ? leaf : '$parent/$leaf';
  }

  Future<void> _deleteSidecarTrack(
      Song song, MusicSource? src, String suffix) async {
    if (src == null) throw const _SidecarSkip('无可用播放源');
    if (!src.supportsWrite) throw const _SidecarSkip('该源不支持写回');
    final customDir = settings.onlineMetaLyricDir.trim();
    if (customDir.isNotEmpty && src.kind == SourceKind.local) {
      final base = _safeFileName(refStem(song.sourceRef));
      for (final sfx in [suffix, suffix.toUpperCase()]) {
        final f = File(p.join(customDir, '$base$sfx'));
        if (await f.exists()) await f.delete();
      }
    }
    if (src.kind == SourceKind.local) {
      final audioPath = await src.localSandboxPath(song);
      if (audioPath == null || audioPath.isEmpty) return;
      final stem = p.basenameWithoutExtension(audioPath);
      if (stem.isEmpty) return;
      for (final ext in [suffix, suffix.toUpperCase()]) {
        final f = File(p.join(p.dirname(audioPath), '$stem$ext'));
        if (await f.exists()) await f.delete();
      }
      return;
    }
    final parent = refParent(song.sourceRef);
    final leaf = '${refStem(song.sourceRef)}$suffix';
    if (leaf == suffix) return;
    await src.deleteSidecar(parent, leaf);
    await src.deleteSidecar(
        parent, '${refStem(song.sourceRef)}${suffix.toUpperCase()}');
  }

  Future<String> _writeCoverSidecar(
      Song song, Uint8List bytes, MusicSource? src, String leaf) async {
    if (src == null) throw const _SidecarSkip('无可用播放源');
    if (!src.supportsWrite) throw const _SidecarSkip('该源不支持写回');
    if (src.kind == SourceKind.local) {
      final audioPath = await src.localSandboxPath(song);
      if (audioPath == null || audioPath.isEmpty) {
        throw const _SidecarSkip('本地路径不可达');
      }
      final dir = p.dirname(audioPath);
      final f = File(p.join(dir, leaf));
      await f.writeAsBytes(bytes, flush: true);
      // 新文件写入成功后再清理旧扩展名，避免写失败丢旧封面。
      for (final c in kCoverSidecarCandidates) {
        if (c == leaf) continue;
        try {
          final old = File(p.join(dir, c));
          if (await old.exists()) await old.delete();
        } catch (_) {}
      }
      return f.path;
    }
    final parent = refParent(song.sourceRef);
    await src.uploadSidecar(parent, leaf, Stream.value(bytes), bytes.length);
    TrafficStats.instance.add(TrafficScene.sidecar, bytes.length,
        resource: TrafficResource.cover,
        direction: TrafficDirection.up,
        sourceKey: src.key,
        songKey: songKeyOf(src.key, song.sourceRef));
    for (final c in kCoverSidecarCandidates) {
      if (c == leaf) continue;
      try {
        await src.deleteSidecar(parent, c);
      } catch (_) {}
    }
    return parent.isEmpty ? leaf : '$parent/$leaf';
  }

  /// 判断刚写入的 cover.* 是否会被更高优先级封面遮蔽。
  Future<String?> _coverSidecarShadowWarning(
      Song song, MusicSource? src) async {
    if (src == null) return null;
    try {
      if (await _audioHasEmbeddedCover(song, src)) {
        return '内嵌封面优先，刚写入的 cover.* 不会被本应用采用';
      }
      final stem = refStem(song.sourceRef);
      for (final ext in const ['.png', '.jpg', '.jpeg', '.webp', '.PNG', '.JPG']) {
        if (await _sidecarExists(song, src, '$stem$ext',
            custom: false, fullLeaf: true)) {
          return '同名图片优先，刚写入的 cover.* 不会被本应用采用';
        }
      }
    } catch (_) {}
    return null;
  }

  Future<bool> _audioHasEmbeddedCover(Song song, MusicSource src) async {
    Future<Uint8List> readRange(int start, int length) async {
      if (src.kind == SourceKind.local) {
        final path = await src.localSandboxPath(song);
        if (path == null) throw StateError('no path');
        final raf = await File(path).open();
        try {
          await raf.setPosition(start);
          final out = BytesBuilder();
          var rest = length;
          while (rest > 0) {
            final c = await raf.read(rest > 65536 ? 65536 : rest);
            if (c.isEmpty) break;
            out.add(c);
            rest -= c.length;
          }
          return out.takeBytes();
        } finally {
          await raf.close();
        }
      }
      final opened = await src.open(song,
          range: IntRange(start, length), scene: TrafficScene.cover);
      final out = BytesBuilder();
      await for (final chunk in opened.stream) {
        out.add(chunk);
        if (out.length >= length) break;
      }
      return out.takeBytes();
    }

    try {
      int fileSize = song.fileSize;
      if (src.kind == SourceKind.local) {
        final path = await src.localSandboxPath(song);
        if (path == null) return false;
        final f = File(path);
        if (!await f.exists()) return false;
        fileSize = await f.length();
      } else if (fileSize <= 0) {
        return false;
      }
      final ext = song.format?.toLowerCase().isNotEmpty == true
          ? song.format!.toLowerCase()
          : refStem(song.sourceRef).split('.').last.toLowerCase();
      final meta = await readAudioMeta(
          readRange: readRange, format: ext, fileSize: fileSize);
      return meta?.cover != null && meta!.cover!.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// sidecar 写入后复用现有 `file_rev` 唤醒其他设备重读（后端协议不变）。
  Future<void> _notifyFileChanged(Song song, MusicSource? src) async {
    if (!settings.syncEnabled || src == null || src.kind == SourceKind.local) {
      return;
    }
    final sid = index.sourceUuidOf(song.sourceKey);
    if (sid == null || sid.isEmpty) return;
    try {
      await index.enqueueOutbox(SyncEventTypes.songState, {
        'source': src.kind.name,
        'source_ref': song.sourceRef,
        'source_id': sid,
        'file_rev': DateTime.now().millisecondsSinceEpoch,
      });
    } catch (_) {}
  }

  /// 清理本曲 sidecar：三份独立歌词 `.lrc` + 与本曲封面字节匹配的 cover.*。
  Future<({List<String> deleted, Map<String, String> failed})>
      deleteSidecarsDetailed(Song song, MusicSource? src,
          {Uint8List? coverBytes}) async {
    final deleted = <String>[];
    final failed = <String, String>{};
    if (src == null || !src.supportsWrite) return (deleted: deleted, failed: failed);
    final suffixes = ['.lrc', '.romaji.lrc', '.tokens.lrc'];
    for (final suffix in suffixes) {
      for (final entry in [suffix, suffix.toUpperCase()]) {
        try {
          final before = await _sidecarExists(song, src, entry, custom: true);
          if (!before) {
            final localExists =
                await _sidecarExists(song, src, entry, custom: false);
            if (!localExists) continue;
          }
          await _deleteSidecarTrack(song, src, suffix);
          deleted.add(
              '${refParent(song.sourceRef)}/${refStem(song.sourceRef)}$entry');
          break;
        } catch (e) {
          if (e is! _SidecarSkip) failed[entry] = '$e';
          break;
        }
      }
    }
    if (coverBytes != null && coverBytes.isNotEmpty) {
      final ext = _coverExtOf(coverBytes);
      if (ext != null) {
        final leaf = 'cover.$ext';
        try {
          final got = await _readSidecarBytes(song, src, leaf, fullLeaf: true);
          if (got != null && _sameBytes(got, coverBytes)) {
            final parent = refParent(song.sourceRef);
            if (src.kind == SourceKind.local) {
              final audioPath = await src.localSandboxPath(song);
              if (audioPath != null) {
                final f = File(p.join(p.dirname(audioPath), leaf));
                if (await f.exists()) await f.delete();
              }
            } else {
              await src.deleteSidecar(parent, leaf);
            }
            deleted.add(parent.isEmpty ? leaf : '$parent/$leaf');
          }
        } catch (e) {
          failed[leaf] = '$e';
        }
      }
    }
    return (deleted: deleted, failed: failed);
  }

  /// 旧签名兼容（不带封面字节时只删三份歌词 sidecar）。
  Future<List<String>> deleteSidecars(Song song, MusicSource? src,
      {Uint8List? coverBytes}) async {
    final r = await deleteSidecarsDetailed(song, src, coverBytes: coverBytes);
    return r.deleted;
  }

  Future<bool> _sidecarExists(
      Song song, MusicSource src, String leaf,
      {required bool custom, bool fullLeaf = false}) async {
    if (src.kind == SourceKind.local) {
      if (custom) {
        if (fullLeaf || leaf.startsWith('cover.')) return false;
        final dir = settings.onlineMetaLyricDir.trim();
        if (dir.isEmpty) return false;
        final f = File(p.join(dir, _safeFileName(refStem(song.sourceRef)) + leaf));
        return f.exists();
      }
      final audioPath = await src.localSandboxPath(song);
      if (audioPath == null) return false;
      final name = fullLeaf
          ? leaf
          : () {
              final stem = p.basenameWithoutExtension(audioPath);
              return stem.isEmpty ? '' : '$stem$leaf';
            }();
      if (name.isEmpty) return false;
      return File(p.join(p.dirname(audioPath), name)).exists();
    }
    if (custom) return false;
    final parent = refParent(song.sourceRef);
    final stem = refStem(song.sourceRef);
    final name = fullLeaf ? leaf : '$stem$leaf';
    final ref = parent.isEmpty ? name : '$parent/$name';
    final probe = Song.direct(
      id: song.id,
      sourceKey: song.sourceKey,
      title: song.title,
      source: song.source,
      sourceRef: ref,
      fileSize: 0,
      format: leaf.endsWith('.lrc') ? 'lrc' : 'img',
    );
    try {
      final opened =
          await src.open(probe, range: const IntRange(0, 1), scene: TrafficScene.sidecar);
      await for (final _ in opened.stream) {
        break;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<Uint8List?> _readSidecarBytes(
      Song song, MusicSource src, String leaf,
      {required bool fullLeaf}) async {
    if (src.kind == SourceKind.local) {
      final audioPath = await src.localSandboxPath(song);
      if (audioPath == null) return null;
      final name = fullLeaf
          ? leaf
          : '${
              p.basenameWithoutExtension(audioPath)
            }$leaf';
      final f = File(p.join(p.dirname(audioPath), name));
      if (!await f.exists()) return null;
      return f.readAsBytes();
    }
    final parent = refParent(song.sourceRef);
    final stem = refStem(song.sourceRef);
    final name = fullLeaf ? leaf : '$stem$leaf';
    final ref = parent.isEmpty ? name : '$parent/$name';
    final probe = Song.direct(
      id: song.id,
      sourceKey: song.sourceKey,
      title: song.title,
      source: song.source,
      sourceRef: ref,
      fileSize: 0,
      format: 'img',
    );
    try {
      final opened = await src.open(
        probe,
        range: const IntRange(0, 16 * 1024 * 1024),
        scene: TrafficScene.sidecar,
      );
      final buf = <int>[];
      await for (final chunk in opened.stream) {
        buf.addAll(chunk);
        if (buf.length > 16 * 1024 * 1024) return null;
      }
      if (buf.isEmpty) return null;
      return Uint8List.fromList(buf);
    } catch (_) {
      return null;
    }
  }

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static String _safeFileName(String s) {
    final v = s.trim();
    if (v.isEmpty) return 'unknown';
    return v.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
  }
}

class _SidecarSkip implements Exception {
  final String reason;
  const _SidecarSkip(this.reason);
  @override
  String toString() => reason;
}
