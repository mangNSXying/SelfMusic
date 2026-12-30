/// 内嵌编排器（纯前端直连源，不经服务端）：远端 GET 整首→本地改→验签→
/// PUT 覆盖→复验→清 sidecar→刷指纹；本地同目录 tmp+rename 原子替换。
///
/// 前置：直连歌 + 源 supportsWrite + DB 有歌词或封面；同曲在播由调用方经
/// [embedSong] 的 `beforeWrite` 钩子在写盘前自动暂停（写完后恢复）。失败
/// 一律抛错（调用方 toast），源文件只在“改完且验签通过”后才被触碰；
/// PUT 失败/复验失败用本地 .bak 还原。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../data/local/app_settings.dart';
import '../data/local/cache_manager.dart';
import '../data/local/audio_metadata.dart';
import '../data/local/audio_tag_writer.dart' show TagTextMeta, embedAudioTags;
import '../data/local/local_index.dart';
import '../data/local/sync_event_types.dart';
import '../data/sources/music_source.dart';
import '../models/song.dart';
import '../utils/media_kinds.dart';
import '../utils/source_ref.dart';
import '../utils/song_key.dart';
import 'api_client.dart';
import 'online_meta/online_meta_service.dart';
import 'traffic_stats.dart';

/// 嵌入阶段（进度对话框展示用）。
enum EmbedPhase {
  downloading('下载原文件'),
  embedding('写入标签'),
  verifying('验签'),
  uploading('上传回源'),
  verifyingRemote('复验'),
  cleaning('清理');

  const EmbedPhase(this.label);
  final String label;
}

/// 进度回调：[fraction] 为 0~1（改/验阶段为 null，表示不定）。
typedef EmbedProgressCallback = void Function(
    EmbedPhase phase, double? fraction);

/// 可嵌入的歌词/封面快照（DB 当前状态）。
class EmbedPayload {
  final String? lyrics;
  final String? romaji;
  final String? tokens;
  final Uint8List? coverBytes;
  const EmbedPayload({
    this.lyrics,
    this.romaji,
    this.tokens,
    this.coverBytes,
  });
  bool get isEmpty =>
      lyrics == null && romaji == null && tokens == null && coverBytes == null;
}

/// 内嵌执行结果。
class EmbedResult {
  final bool noOp;
  final Map<String, String> cleanupFailed;
  const EmbedResult({this.noOp = false, this.cleanupFailed = const {}});
}

class TagEmbedService {
  final LocalIndex index;
  final AppSettings settings;
  final ApiClient? api;
  final CacheManager? cache;

  TagEmbedService({
    required this.index,
    required this.settings,
    this.api,
    this.cache,
  });

  /// 该歌是否有可嵌入内容（DB 三份歌词非空，或封面文件存在且完整）。
  /// 返回 null 表示无内容。
  Future<EmbedPayload?> embeddableContent(Song song) async {
    String? norm(String? v) {
      final s = v?.trim();
      return (s == null || s.isEmpty) ? null : s;
    }

    final lyrics = norm(index.lyricsOf(song.sourceKey, song.sourceRef));
    final romaji = norm(index.romajiOf(song.sourceKey, song.sourceRef));
    final tokens = norm(index.tokensOf(song.sourceKey, song.sourceRef));
    Uint8List? cover;
    final path = index.songByRef(song.sourceKey, song.sourceRef)?.coverPath ??
        song.coverPath;
    if (path != null && path.isNotEmpty) {
      try {
        final f = File(path);
        if (await f.exists()) {
          final bytes = await f.readAsBytes();
          if (isCompleteImageBytes(bytes)) cover = bytes;
        }
      } catch (_) {}
    }
    final p = EmbedPayload(
        lyrics: lyrics, romaji: romaji, tokens: tokens, coverBytes: cover);
    return p.isEmpty ? null : p;
  }

  /// 启动清理：进程被杀留下的 `.selfmusic-embed-*` 超过 1 小时即删。
  static Future<void> cleanupTempFiles() async {
    try {
      final dir = Directory.systemTemp;
      final cutoff = DateTime.now().subtract(const Duration(hours: 1));
      await for (final e in dir.list(followLinks: false)) {
        final name = p.basename(e.path);
        if (!name.startsWith('.selfmusic-embed-')) continue;
        try {
          final stat = await e.stat();
          if (stat.modified.isBefore(cutoff)) {
            if (e is File) {
              await e.delete();
            } else if (e is Directory) {
              await e.delete(recursive: true);
            }
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 用户手改过的文本元数据（仅非空字段；未手改返回 null）。
  TagTextMeta? editableText(Song song) {
    if (!index.isUserEdited(song.sourceKey, song.sourceRef)) return null;
    final fresh =
        index.songByRef(song.sourceKey, song.sourceRef) ?? song;
    final text = TagTextMeta(
      title: fresh.title,
      artist: fresh.artist,
      album: fresh.albumName,
      albumArtist: fresh.albumArtist,
      year: fresh.year,
    );
    return text.isEmpty ? null : text;
  }

  static String parentOf(String ref) => refParent(ref);

  static String leafOf(String ref) => refLeaf(ref);

  /// 执行嵌入（见文件头流程）。[shouldAbort] 在下载循环与落盘前轮询
  /// （PUT 一旦发起不再中断，取消在整传完成后还原处理）。
  /// [beforeWrite] 在**触碰源文件之前**（本地 rename / 远端 PUT 前）等待，
  /// 供调用方暂停正在播放的同曲；恢复由调用方在流程结束后自行处理。
  static final Map<String, Future<void>> _running = {};

  /// 同曲串行：两次保存/两个入口同时改同一文件时，后一次等前一次收尾。
  Future<EmbedResult> embedSong(
    Song song,
    MusicSource src, {
    EmbedProgressCallback? onProgress,
    bool Function()? shouldAbort,
    Future<void> Function()? beforeWrite,
    void Function()? onServerFallback,
  }) {
    final key = '${song.sourceKey}|${song.sourceRef}';
    final previous = _running[key];
    final gate = Completer<void>();
    _running[key] = gate.future;
    Future<EmbedResult> run() async {
      try {
        if (previous != null) await previous;
        return await _embedSongUnlocked(song, src,
            onProgress: onProgress,
            shouldAbort: shouldAbort,
            beforeWrite: beforeWrite,
            onServerFallback: onServerFallback);
      } finally {
        gate.complete();
        if (identical(_running[key], gate.future)) {
          _running.remove(key);
        }
      }
    }
    return TrafficContext.root('embed', songKey: song.uid,
        purpose: TrafficPurpose.embed).run(run);
  }

  Future<EmbedResult> _embedSongUnlocked(
    Song song,
    MusicSource src, {
    EmbedProgressCallback? onProgress,
    bool Function()? shouldAbort,
    Future<void> Function()? beforeWrite,
    void Function()? onServerFallback,
  }) async {
    void checkAborted() {
      if (shouldAbort?.call() ?? false) {
        throw const PreloadAbortedException();
      }
    }

    if (!song.isDirect) throw StateError('服务端歌曲没有文件，无法嵌入');
    if (!src.supportsWrite) throw StateError('该源不支持写入，无法嵌入');
    // 以索引最新行为准：上一次内嵌会改写文件大小，调用方仍可能持有旧 Song。
    song = index.songByRef(song.sourceKey, song.sourceRef) ?? song;
    final content = await embeddableContent(song);
    final text = editableText(song);
    if (content == null && text == null) {
      throw StateError('没有可嵌入的内容（歌词/封面/文本元数据均为空）');
    }
    final isLocal = src.kind == SourceKind.local;
    final existingMeta = await _readFileMeta(src, song, isLocal: isLocal);
    final plan = _buildPatch(existingMeta, content, text);
    if (!plan.hasChanges) {
      return const EmbedResult(noOp: true);
    }

    if (!isLocal && settings.serverEmbedEnabled && api != null) {
      try {
        final r = await _serverEmbed(song, src, content, text, plan,
            onProgress: onProgress, shouldAbort: shouldAbort,
            beforeWrite: beforeWrite);
        return r;
      } on _ServerSkipped {
        onServerFallback?.call();
      } on _ServerFailed catch (e) {
        if (e.wrote) throw StateError(e.message);
        onServerFallback?.call();
      }
    }

    // 工作目录：本地用目标同目录（rename 原子性要求同 fs），远端用系统 tmp。
    final stageDir = isLocal
        ? p.dirname(await _requireLocalPath(src, song))
        : Directory.systemTemp.path;
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final tmpIn = p.join(stageDir, '.selfmusic-embed-$stamp-in.tmp');
    final tmpOut = p.join(stageDir, '.selfmusic-embed-$stamp-out.tmp');
    try {
      // ---- 1. 取原文件（tmpIn 同时就是远端回滚备份）
      if (isLocal) {
        final orig = await _requireLocalPath(src, song);
        await File(orig).copy(tmpIn);
      } else {
        var usedCache = false;
        final cached = await src.cachedFilePath(song);
        if (cached != null) {
          try {
            final f = File(cached);
            final len = await f.length();
            if (await f.exists() &&
                (song.fileSize <= 0 || len == song.fileSize)) {
              await f.copy(tmpIn);
              usedCache = true;
              onProgress?.call(EmbedPhase.downloading, 1);
            }
          } catch (_) {}
        }
        if (!usedCache) {
          onProgress?.call(EmbedPhase.downloading, 0);
          final opened =
              await src.open(song, scene: TrafficScene.embedDownload);
          final total = opened.totalLength ?? song.fileSize;
          final sink = File(tmpIn).openWrite();
          var got = 0;
          try {
            await for (final chunk in opened.stream) {
              checkAborted();
              sink.add(chunk);
              got += chunk.length;
              if (total > 0) {
                onProgress?.call(
                    EmbedPhase.downloading, (got / total).clamp(0.0, 1.0));
              }
            }
          } finally {
            await sink.close();
          }
          if (total > 0 && got < total) {
            throw StateError('下载被截断（$got/$total 字节），已放弃');
          }
        }
      }
      checkAborted();
      // ---- 2. 改
      onProgress?.call(EmbedPhase.embedding, null);
      await embedAudioTags(
        srcPath: tmpIn,
        dstPath: tmpOut,
        format: formatOf(song),
        lyrics: plan.lyricsToWrite,
        romaji: content?.romaji,
        replaceRomaji: plan.replaceRomaji,
        tokens: content?.tokens,
        replaceTokens: plan.replaceTokens,
        coverBytes: plan.coverToWrite,
        text: plan.textToWrite,
      );
      // ---- 3. 验（读侧全路径重读 tmp 产物）
      onProgress?.call(EmbedPhase.verifying, null);
      await _verifyEmbedded(tmpOut, song,
          content: content, text: text, cover: content?.coverBytes);
      checkAborted();
      // ---- 4. 落盘（写前钩子：调用方在此暂停正在播放的同曲并等落地）
      await beforeWrite?.call();
      checkAborted();
      if (isLocal) {
        final orig = await _requireLocalPath(src, song);
        await File(tmpOut).rename(orig);
      } else {
        onProgress?.call(EmbedPhase.uploading, 0);
        final parent = parentOf(song.sourceRef);
        final leaf = leafOf(song.sourceRef);
        final outFile = File(tmpOut);
        final length = await outFile.length();
        var sent = 0;
        // PUT 一旦发起就不得中途掐断（半截上传会给源站留坏文件且无法
        // 事后还原）；取消请求在整传完成后统一处理：回传备份还原。
        Stream<List<int>> chunks() async* {
          await for (final chunk in outFile.openRead()) {
            sent += chunk.length;
            yield chunk;
            onProgress?.call(
                EmbedPhase.uploading, (sent / length).clamp(0.0, 1.0));
          }
        }

        // WebDAV MOVE 回退时会再次调用工厂，每次实际传输单独计量。
        await src.replaceFile(parent, leaf, () => countTrafficStream(chunks(),
            TrafficScene.embedUpload, direction: TrafficDirection.up,
            sourceKey: src.key, songKey: song.uid), length);
        if (shouldAbort?.call() ?? false) {
          // 整传完成后才发现取消：回传原文件，保持源站与取消前一致。
          await _restoreRemote(src, parent, leaf, tmpIn);
          throw const PreloadAbortedException();
        }
        // ---- 5. 复验：头确认新标签已生效；失败还原备份。
        onProgress?.call(EmbedPhase.verifyingRemote, null);
        if (!await _remoteOk(src, song, length,
            content: content, text: text, cover: content?.coverBytes)) {
          await _restoreRemote(src, parent, leaf, tmpIn);
          throw StateError('上传后复验失败，已还原原文件');
        }
        await _refreshLocalCache(src, song, tmpOut);
      }
      // ---- 6. 收尾：删 sidecar + 刷指纹
      onProgress?.call(EmbedPhase.cleaning, null);
      final cleanupFailed = await _cleanupSidecars(song, src, content?.coverBytes);
      if (isLocal) {
        final st = await File(await _requireLocalPath(src, song)).stat();
        await index.updateFileFingerprint(song.sourceKey, song.sourceRef,
            st.size, st.modified.millisecondsSinceEpoch ~/ 1000);
      } else {
        await index.updateFileFingerprint(song.sourceKey, song.sourceRef,
            await File(tmpOut).length(),
            DateTime.now().millisecondsSinceEpoch ~/ 1000);
      }
      await _notifyFileChanged(song);
      return EmbedResult(noOp: false, cleanupFailed: cleanupFailed);
    } finally {
      for (final t in [tmpIn, tmpOut]) {
        try {
          final f = File(t);
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
    }
  }

  /// 内嵌成功后给其它设备一个轻量通知：song.state.file_rev 单调递增，
  /// 接收端据此把该曲标为待重读（不传歌词/封面字节）。
  Future<void> _notifyFileChanged(Song song) async {
    if (!settings.syncEnabled || api == null) return;
    if (api!.dio.options.baseUrl.isEmpty) return;
    final row = index.getSource(song.sourceKey);
    if (row == null || row.kind == 'local') return;
    final sid = index.sourceUuidOf(song.sourceKey);
    if (sid == null || sid.isEmpty) return;
    try {
      await index.enqueueOutbox(SyncEventTypes.songState, {
        'source': row.kind,
        'source_ref': song.sourceRef,
        'source_id': sid,
        'file_rev': DateTime.now().millisecondsSinceEpoch,
      });
    } catch (_) {}
  }

  String? _norm(String? v) {
    final s = v?.trim();
    return (s == null || s.isEmpty) ? null : s;
  }

  bool _sameCover(Uint8List? a, Uint8List? b) {
    if (a == null || b == null) return a == null && b == null;
    if (a.length != b.length) return false;
    return sha256.convert(a).toString() == sha256.convert(b).toString();
  }

  bool _textMatches(AudioMeta? meta, TagTextMeta text) {
    if (meta == null) return false;
    String? norm(String? v) => _norm(v);
    return norm(meta.title) == norm(text.title) &&
        norm(meta.artist) == norm(text.artist) &&
        norm(meta.album) == norm(text.album) &&
        norm(meta.albumArtist) == norm(text.albumArtist) &&
        meta.year == text.year;
  }

  Future<AudioMeta?> _readFileMeta(MusicSource src, Song song,
      {required bool isLocal}) async {
    Future<Uint8List> readRange(int start, int length) async {
      if (isLocal) {
        final path = await _requireLocalPath(src, song);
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
          range: IntRange(start, length), scene: TrafficScene.embedVerify);
      final out = BytesBuilder();
      await for (final chunk in opened.stream) {
        out.add(chunk);
        if (out.length >= length) break;
      }
      return out.takeBytes();
    }

    if (!isLocal && song.fileSize <= 0) return null;
    try {
      final fileSize = isLocal
          ? await File(await _requireLocalPath(src, song)).length()
          : song.fileSize;
      return await readAudioMeta(
        readRange: readRange,
        format: formatOf(song),
        fileSize: fileSize,
      );
    } catch (_) {
      return null;
    }
  }

  _EmbedPlan _buildPatch(AudioMeta? meta, EmbedPayload? content,
      TagTextMeta? text) {
    final sameLyrics = meta != null &&
        _norm(meta.lyrics) == _norm(content?.lyrics);
    final sameRomaji = meta != null &&
        _norm(meta.romaji) == _norm(content?.romaji);
    final sameTokens = meta != null &&
        _norm(meta.tokens) == _norm(content?.tokens);
    final sameCover = content?.coverBytes == null ||
        _sameCover(meta?.cover, content?.coverBytes);
    final sameText = text == null || _textMatches(meta, text);
    final lyricsToWrite =
        content != null && !sameLyrics ? content.lyrics : null;
    final replaceRomaji = content != null && !sameRomaji;
    final replaceTokens = content != null && !sameTokens;
    final coverToWrite = content?.coverBytes != null && !sameCover
        ? content!.coverBytes
        : null;
    final textToWrite = text != null && !sameText ? text : null;
    final hasChanges = lyricsToWrite != null ||
        replaceRomaji ||
        replaceTokens ||
        coverToWrite != null ||
        textToWrite != null;
    return _EmbedPlan(
      lyricsToWrite: lyricsToWrite,
      replaceRomaji: replaceRomaji,
      replaceTokens: replaceTokens,
      coverToWrite: coverToWrite,
      textToWrite: textToWrite,
      hasChanges: hasChanges,
    );
  }

  Map<String, String> _verifyExpectedAudio(
      AudioMeta meta, EmbedPayload? content, TagTextMeta? text, Uint8List? cover) {
    final failed = <String, String>{};
    if (content != null) {
      if (content.lyrics != null && _norm(meta.lyrics) != _norm(content.lyrics)) {
        failed['标准歌词'] = '内容不一致';
      }
      if (_norm(meta.romaji) != _norm(content.romaji)) {
        failed['罗马音'] = '内容不一致';
      }
      if (_norm(meta.tokens) != _norm(content.tokens)) {
        failed['逐字歌词'] = '内容不一致';
      }
      if (cover != null && !_sameCover(meta.cover, cover)) {
        failed['封面'] = '字节不一致';
      }
    }
    if (text != null && !_textMatches(meta, text)) {
      failed['文本元数据'] = '字段不一致';
    }
    return failed;
  }

  Future<Map<String, String>> _cleanupSidecars(
      Song song, MusicSource src, Uint8List? coverBytes) async {
    final online = OnlineMetaService(index: index, settings: settings);
    final r = await online.deleteSidecarsDetailed(song, src,
        coverBytes: coverBytes);
    return r.failed;
  }

  /// 当前文件是否已与 DB 可嵌入快照完全一致（供界面判断是否还需“待内嵌”）。
  Future<bool> isFileUpToDate(Song song, MusicSource src) async {
    final fresh = index.songByRef(song.sourceKey, song.sourceRef) ?? song;
    final content = await embeddableContent(fresh);
    final text = editableText(fresh);
    if (content == null && text == null) return true;
    final meta = await _readFileMeta(src, fresh,
        isLocal: src.kind == SourceKind.local);
    return !_buildPatch(meta, content, text).hasChanges;
  }

  /// 弹窗确认用：当前歌是否真的会走服务端（开关、配对、能力、格式、大小）。
  Future<bool> canUseServer(Song song, MusicSource src) async {
    if (!settings.serverEmbedEnabled || api == null) return false;
    if (src.kind == SourceKind.local) return false;
    final cap = await _serverCapability();
    final fresh = index.songByRef(song.sourceKey, song.sourceRef) ?? song;
    return _capAllows(cap, fresh, src);
  }

  Future<Map<String, dynamic>?> _serverCapability() async {
    try {
      final meta = await api?.fetchServerMeta();
      final cap = meta?['serverEmbed'];
      return cap is Map ? Map<String, dynamic>.from(cap) : null;
    } catch (_) {
      return null;
    }
  }

  bool _capAllows(Map<String, dynamic>? cap, Song song, MusicSource src) {
    if (cap == null || cap['available'] != true) return false;
    if (src.proxyOrigin(song) == null) return false;
    final formats = (cap['formats'] as List?)?.map((e) => '$e').toList() ??
        const <String>[];
    if (!formats.contains(formatOf(song))) return false;
    final maxMib = (cap['maxMib'] as num?)?.toInt() ?? 0;
    return maxMib <= 0 || song.fileSize <= maxMib * 1024 * 1024;
  }

  Future<EmbedResult> _serverEmbed(
    Song song,
    MusicSource src,
    EmbedPayload? content,
    TagTextMeta? text,
    _EmbedPlan plan, {
    EmbedProgressCallback? onProgress,
    bool Function()? shouldAbort,
    Future<void> Function()? beforeWrite,
  }) async {
    final client = api!;
    final fresh = index.songByRef(song.sourceKey, song.sourceRef) ?? song;
    final origin = src.proxyOrigin(fresh);
    final fmt = formatOf(fresh);
    if (origin == null) throw const _ServerSkipped();
    final cap = await _serverCapability();
    if (!_capAllows(cap, fresh, src)) throw const _ServerSkipped();

    final cover = plan.coverToWrite;
    String? mime;
    if (cover != null) {
      mime = _coverMime(cover);
      if (mime == null) throw const _ServerSkipped();
    }
    final lyrics = plan.lyricsToWrite;
    final digest = sha256.convert(utf8.encode(
        '${song.sourceKey}|${song.sourceRef}|${lyrics ?? ''}|'
        '${plan.replaceRomaji ? (content?.romaji ?? '') : '~'}|'
        '${plan.replaceTokens ? (content?.tokens ?? '') : '~'}|'
        '${cover == null ? '' : sha256.convert(cover)}|'
        '${plan.textToWrite?.title ?? '~'}|${plan.textToWrite?.artist ?? '~'}|'
        '${plan.textToWrite?.album ?? '~'}|${plan.textToWrite?.albumArtist ?? '~'}|'
        '${plan.textToWrite?.year ?? '~'}'));
    final idem = digest.toString();

    final headers = await src.proxyAuthHeaders(fresh, method: 'POST');
    final body = <String, dynamic>{
      'origin': origin,
      'format': fmt,
      if (fresh.fileSize > 0) 'expected_size': fresh.fileSize,
      if (lyrics != null) 'lyrics': lyrics,
      if (plan.replaceRomaji) 'romaji': content?.romaji ?? '',
      if (plan.replaceTokens) 'tokens': content?.tokens ?? '',
      if (cover != null)
        'cover': {'mime': mime, 'data': base64Encode(cover)},
      if (plan.textToWrite != null)
        'metadata': {
          'title': plan.textToWrite!.title ?? '',
          'artist': plan.textToWrite!.artist ?? '',
          'album': plan.textToWrite!.album ?? '',
          'album_artist': plan.textToWrite!.albumArtist ?? '',
          'year': plan.textToWrite!.year == null
              ? ''
              : '${plan.textToWrite!.year}',
        },
    };

    if (shouldAbort?.call() ?? false) {
      throw const PreloadAbortedException();
    }
    await beforeWrite?.call();

    onProgress?.call(EmbedPhase.downloading, 0);
    Map<String, dynamic>? created;
    try {
      created = await client.createEmbedJob(
          body: body, headers: headers, idempotencyKey: idem);
    } catch (e) {
      throw _ServerFailed(false, '$e');
    }
    final id = created?['job_id']?.toString();
    if (id == null) throw const _ServerFailed(false, '服务端未返回作业编号');

    var delay = const Duration(milliseconds: 400);
    final deadline = DateTime.now().add(const Duration(minutes: 30));
    while (DateTime.now().isBefore(deadline)) {
      if (shouldAbort?.call() ?? false) {
        try {
          await client.cancelEmbedJob(id);
        } catch (_) {}
        throw const PreloadAbortedException();
      }
      Map<String, dynamic>? job;
      try {
        job = await client.embedJob(id);
      } catch (e) {
        final safe = await _cancelServerJob(client, id);
        throw _ServerFailed(!safe, safe ? '$e' : '与服务端失联，已避免本机重写');
      }
      if (job == null) throw const _ServerFailed(false, '作业不存在');
      _reportServerProgress(job, onProgress);
      final state = job['state']?.toString();
      if (state == 'succeeded') {
        final size = (job['file_size'] as num?)?.toInt();
        if (size != null && size > 0) {
          await index.updateFileFingerprint(song.sourceKey, song.sourceRef,
              size, DateTime.now().millisecondsSinceEpoch ~/ 1000);
        }
        try {
          await cache?.deleteSongCache(src, song);
        } catch (_) {}
        onProgress?.call(EmbedPhase.cleaning, null);
        final cleanupFailed =
            await _cleanupSidecars(song, src, content?.coverBytes);
        await _notifyFileChanged(song);
        return EmbedResult(noOp: false, cleanupFailed: cleanupFailed);
      }
      if (state == 'failed') {
        final err = (job['error'] as Map?)?['message']?.toString();
        throw _ServerFailed(job['wrote'] == true,
            err == null || err.isEmpty ? '服务端内嵌失败' : err);
      }
      if (state == 'cancelled') {
        throw const PreloadAbortedException();
      }
      await Future<void>.delayed(delay);
      delay = const Duration(seconds: 1);
    }
    final safe = await _cancelServerJob(client, id);
    throw _ServerFailed(!safe, safe ? '服务端内嵌超时' : '服务端内嵌超时，已避免本机重写');
  }

  /// 轮询失联/超时时取消作业；返回 true 才允许回落本机。
  Future<bool> _cancelServerJob(ApiClient client, String id) async {
    try {
      final snap = await client.cancelEmbedJob(id);
      if (snap == null) return false;
      if (snap['state'] == 'succeeded') return false;
      return snap['wrote'] != true;
    } catch (_) {
      return false;
    }
  }

  void _reportServerProgress(
      Map<String, dynamic> job, EmbedProgressCallback? onProgress) {
    if (onProgress == null) return;
    final phase = job['phase']?.toString();
    final p = (job['progress'] as num?)?.toDouble() ?? 0;
    switch (phase) {
      case 'download':
        onProgress(EmbedPhase.downloading, (p / 0.4).clamp(0.0, 1.0));
      case 'embed':
        onProgress(EmbedPhase.embedding, null);
      case 'upload':
        onProgress(EmbedPhase.uploading, ((p - 0.6) / 0.35).clamp(0.0, 1.0));
      case 'verify':
        onProgress(EmbedPhase.verifying, null);
      default:
        onProgress(EmbedPhase.embedding, null);
    }
  }

  Future<String> _requireLocalPath(MusicSource src, Song song) async {
    final path = await src.localSandboxPath(song);
    if (path == null || path.isEmpty) throw StateError('本地文件不可达');
    return path;
  }

  /// 远端还原：把本地备份整文件回传（复验失败 / 上传后取消共用）。
  Future<void> _restoreRemote(
      MusicSource src, String parent, String leaf, String backup) async {
    final file = File(backup);
    final length = await file.length();
    final ref = parent.isEmpty ? leaf : '$parent/$leaf';
    await src.uploadFile(parent, leaf, countTrafficStream(file.openRead(), TrafficScene.embedRestore,
        direction: TrafficDirection.up,
        sourceKey: src.key,
        songKey: songKeyOf(src.key, ref)), length);
  }

  /// 内嵌成功后同步本地缓存字节，并清掉该歌的旧转码变体。
  Future<void> _refreshLocalCache(
      MusicSource src, Song song, String produced) async {
    if (src.kind == SourceKind.local) return;
    try {
      final cached = await src.cachedFilePath(song);
      if (cached != null) {
        final f = File(produced);
        await f.copy(cached);
      }
    } catch (_) {}
    try {
      await cache?.deleteVariantsOf(src, song);
    } catch (_) {}
  }

  /// 验签：读侧全路径重读嵌入产物，逐项精确校验。
  Future<void> _verifyEmbedded(
    String path,
    Song song, {
    EmbedPayload? content,
    TagTextMeta? text,
    Uint8List? cover,
  }) async {
    final fmt = formatOf(song);
    final f = File(path);
    final size = await f.length();
    Future<Uint8List> readRange(int start, int length) async {
      final raf = await f.open();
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

    final meta = await readAudioMeta(
        readRange: readRange, format: fmt, fileSize: size);
    if (meta == null) throw StateError('嵌入后文件无法解析，拒绝覆盖');
    final failed = _verifyExpectedAudio(meta, content, text, cover);
    if (failed.isNotEmpty) {
      final detail = failed.entries.map((e) => '${e.key}（${e.value}）').join('、');
      throw StateError('嵌入后验签失败：$detail');
    }
    if ((meta.title == null || meta.title!.isEmpty) && meta.duration == null) {
      throw StateError('嵌入后验签失败：文件已损坏（标题/时长全无）');
    }
  }

  /// 复验（远端 PUT 后）：精确校验。
  Future<bool> _remoteOk(
    MusicSource src,
    Song song,
    int fileSize, {
    EmbedPayload? content,
    TagTextMeta? text,
    Uint8List? cover,
  }) async {
    try {
      Future<Uint8List> readRange(int start, int length) async {
        final probe = await src.open(song,
            range: IntRange(start, length), scene: TrafficScene.embedVerify);
        final buf = <int>[];
        await for (final chunk in probe.stream) {
          buf.addAll(chunk);
          if (buf.length >= length) break;
        }
        return Uint8List.fromList(buf);
      }

      final meta = await readAudioMeta(
          readRange: readRange, format: formatOf(song), fileSize: fileSize);
      if (meta == null) return false;
      return _verifyExpectedAudio(meta, content, text, cover).isEmpty;
    } catch (_) {
      return false;
    }
  }

  /// 嵌入引擎支持的容器（与 [embedAudioTags] 的 switch 对齐）。
  static const Set<String> kEmbedFormats = {
    'mp3', 'flac', 'wav', 'aiff', 'aif', 'aifc', 'm4a', 'mp4',
  };

  static String formatOf(Song song) {
    final f = (song.format ?? '').toLowerCase();
    return f.isNotEmpty ? f : audioExtOf(song.sourceRef);
  }

  /// 该歌容器是否支持标签内嵌（保存前预检；不支持的退化为仅应用缓存）。
  static bool supportsFormat(Song song) =>
      kEmbedFormats.contains(formatOf(song));
}


class _EmbedPlan {
  final String? lyricsToWrite;
  final bool replaceRomaji;
  final bool replaceTokens;
  final Uint8List? coverToWrite;
  final TagTextMeta? textToWrite;
  final bool hasChanges;
  const _EmbedPlan({
    required this.lyricsToWrite,
    required this.replaceRomaji,
    required this.replaceTokens,
    required this.coverToWrite,
    required this.textToWrite,
    required this.hasChanges,
  });
}

/// 服务端不支持/超限：静默回落本机内嵌。
class _ServerSkipped implements Exception {
  const _ServerSkipped();
}

/// 服务端作业失败；[wrote] 为真时源文件可能已被改写，禁止再走本机。
class _ServerFailed implements Exception {
  final bool wrote;
  final String message;
  const _ServerFailed(this.wrote, this.message);
}

String? _coverMime(Uint8List b) {
  if (b.length > 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) {
    return 'image/jpeg';
  }
  if (b.length > 8 &&
      b[0] == 0x89 &&
      b[1] == 0x50 &&
      b[2] == 0x4E &&
      b[3] == 0x47) {
    return 'image/png';
  }
  return null;
}
