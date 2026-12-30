import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/audio_metadata.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/sources/local_direct_source.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/services/api_client.dart';
import 'package:selfmusic/services/tag_embed_service.dart';
import 'package:selfmusic/services/traffic_stats.dart';
import 'package:sqlite3/open.dart';


DynamicLibrary _openSqlite() {
  try {
    return DynamicLibrary.open('libsqlite3.so');
  } on ArgumentError {
    return DynamicLibrary.open('libsqlite3.so.0');
  }
}

class _FakePathProvider extends PathProviderPlatform {
  final String dir;
  _FakePathProvider(this.dir);
  @override
  Future<String> getApplicationSupportPath() async => dir;
  @override
  Future<String> getApplicationCachePath() async => dir;
}

final String _tempDir = '${Directory.current.parent.path}/temp';

// 本地没有额外样本时，仅构造标签读写所需的容器头，不依赖音频内容。
Future<Uint8List> _fixture({bool aiff = false}) async {
  final file = File(aiff ? '$_tempDir/test-audio-aiff-16bit-44khz.aiff'
      : '$_tempDir/周杰伦 - 发如雪.flac');
  if (await file.exists()) return file.readAsBytes();
  if (aiff) {
    return Uint8List.fromList([
      ...'FORM'.codeUnits, 0,0,0,46, ...'AIFFCOMM'.codeUnits, 0,0,0,18,
      0,2, 0,0,0xac,0x44, 0,16, 0x40,0x0e,0xac,0x44,0,0,0,0,0,0,
      ...'SSND'.codeUnits, 0,0,0,8, ...Uint8List(8),
    ]);
  }
  return Uint8List.fromList([
    ...'fLaC'.codeUnits, 0,0,0,34, 0x10,0,0x10,0, ...Uint8List(6),
    0x0a,0xc4,0x42,0xf0, 0,0,0xac,0x44, ...Uint8List(16), 0x81,0,0,16, ...Uint8List(16),
  ]);
}
const String _lyrics =
    '[ti:embed-flow]\n[00:01.00]嵌入流程歌\n[00:05.00]第二行\n';

/// 内存目录型假远端源（webdav 口径：open/uploadFile/deleteSidecar）。
class _FakeRemoteSource extends MusicSource {
  final String root;
  _FakeRemoteSource(this.root);

  /// 上传次数（含还原回传），供顺序/还原断言。
  int uploads = 0;

  /// 每次 uploadFile 开头回调（用例里可翻转取消标志模拟“上传中取消”）。
  void Function()? onUpload;

  @override
  String get key => 'webdav:t';

  @override
  String get name => 't';

  @override
  SourceKind get kind => SourceKind.webdav;

  @override
  bool get supportsDirect => true;

  @override
  bool get supportsWrite => true;

  File _file(String ref) => File('$root/$ref');

  @override
  Future<OpenedStream> open(Song song,
      {IntRange? range,
      TrafficScene scene = TrafficScene.metaRead,
      String? songKey}) async {
    final f = _file(song.sourceRef);
    final len = await f.length();
    final start = range?.start ?? 0;
    final end = range?.length == null
        ? len
        : (start + range!.length!).clamp(0, len);
    Stream<List<int>> stream() async* {
      final raf = await f.open();
      try {
        await raf.setPosition(start);
        var rest = end - start;
        while (rest > 0) {
          final c = await raf.read(rest > 65536 ? 65536 : rest);
          if (c.isEmpty) break;
          yield c;
          rest -= c.length;
        }
      } finally {
        await raf.close();
      }
    }

    return OpenedStream(
      contentLength: end - start,
      contentType: 'audio/mpeg',
      stream: stream(),
      totalLength: len,
    );
  }

  @override
  Future<void> uploadFile(String parentRef, String filename,
      Stream<List<int>> bytes, int length) async {
    uploads++;
    onUpload?.call();
    final dir = parentRef.isEmpty ? root : '$root/$parentRef';
    await Directory(dir).create(recursive: true);
    final sink = File('$dir/$filename').openWrite();
    try {
      await sink.addStream(bytes);
    } finally {
      await sink.close();
    }
  }

  @override
  Future<void> deleteSidecar(String parentRef, String filename) async {
    final p = parentRef.isEmpty ? '$root/$filename' : '$root/$parentRef/$filename';
    final f = File(p);
    if (await f.exists()) await f.delete();
  }

  @override
  String displayPath(Song song) => '$root/${song.sourceRef}';

  @override
  String? proxyOrigin(Song song) => 'http://127.0.0.1:1/${song.sourceRef}';

  @override
  Future<Map<String, String>> proxyAuthHeaders(Song song,
          {String method = 'GET'}) async =>
      const {};
}

class _BadDeleteRemoteSource extends _FakeRemoteSource {
  _BadDeleteRemoteSource(super.root);
  @override
  Future<void> deleteSidecar(String parentRef, String filename) async {
    throw StateError('delete denied');
  }
}

class _FakeServerApi extends ApiClient {
  _FakeServerApi() : super(dio: Dio());

  final List<Map<String, dynamic>> bodies = [];
  int nextFileSize = 0;

  @override
  Future<Map<String, dynamic>?> fetchServerMeta() async => {
        'serverEmbed': {
          'available': true,
          'formats': ['flac'],
          'maxMib': 100,
        },
      };

  @override
  Future<Map<String, dynamic>?> createEmbedJob({
    required Map<String, dynamic> body,
    required Map<String, String> headers,
    String? idempotencyKey,
  }) async {
    bodies.add(body);
    return {'job_id': 'job-${bodies.length}', 'state': 'queued'};
  }

  @override
  Future<Map<String, dynamic>?> embedJob(String id) async => {
        'job_id': id,
        'state': 'succeeded',
        'file_size': nextFileSize,
      };

  @override
  Future<Map<String, dynamic>?> cancelEmbedJob(String id) async => null;
}

Future<LocalIndex> _openIndex() async {
  open.overrideFor(OperatingSystem.linux, () => _openSqlite());
  final dir = await Directory.systemTemp.createTemp('selfmusic_embedflow_');
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final index = LocalIndex();
  await index.open();
  return index;
}

Future<Uint8List> _rangeOf(File f, int start, int length) async {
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

Future<AudioMeta?> _readBack(String path, String format, int size) {
  final f = File(path);
  return readAudioMeta(
    readRange: (start, length) => _rangeOf(f, start, length),
    format: format,
    fileSize: size,
  );
}

void main() {
  test('远端全流程：GET→嵌入→PUT→复验→清sidecar→刷指纹', () async {
    final index = await _openIndex();
    final settings = AppSettings(index);
    final root = await Directory.systemTemp.createTemp('selfmusic_fakeroot_');
    await Directory('${root.path}/sub').create();
    final origBytes = await _fixture();
    await File('${root.path}/sub/song.flac').writeAsBytes(origBytes);
    // 预置 sidecar（嵌入后应被删）。
    await File('${root.path}/sub/song.lrc').writeAsString('[00:01.00]旧\n');
    await File('${root.path}/sub/cover.jpg').writeAsBytes(List.filled(20, 0));

    const sourceKey = 'webdav:t';
    const ref = 'sub/song.flac';
    await index.upsertSongs([
      DirectSongRow(
        sourceKey: sourceKey,
        ref: ref,
        title: '发如雪',
        artist: '周杰伦',
        duration: 302,
        format: 'flac',
        size: origBytes.length,
        mtime: 1,
      ),
    ]);
    await index.setLyrics(sourceKey, ref, _lyrics);
    final song = index.songByRef(sourceKey, ref)!;

    final svc = TagEmbedService(index: index, settings: settings);
    final src = _FakeRemoteSource(root.path);
    await svc.embedSong(song, src);

    // 远端文件已带新歌词。
    final after = await _readBack(
        '${root.path}/$ref', 'flac', await File('${root.path}/$ref').length());
    expect(after, isNotNull);
    expect(after!.lyrics, contains('嵌入流程歌'));
    // 歌词 sidecar 已清；不匹配本曲封面的目录级 cover.jpg 保留。
    expect(await File('${root.path}/sub/song.lrc').exists(), isFalse);
    expect(await File('${root.path}/sub/cover.jpg').exists(), isTrue);
    // 指纹已刷（size 变化，mtime 推进）。
    final row = index.songByRef(sourceKey, ref)!;
    expect(row.fileSize, isNot(origBytes.length));
    index.close();
  });

  test('本地全流程：tmp+rename，旧歌词保留合并', () async {
    final index = await _openIndex();
    final settings = AppSettings(index);
    final root = await Directory.systemTemp.createTemp('selfmusic_localroot_');
    final origBytes = await _fixture(aiff: true);
    await File('${root.path}/s.aiff').writeAsBytes(origBytes);

    const sourceKey = 'local:t';
    const ref = 's.aiff';
    await index.upsertSongs([
      DirectSongRow(
        sourceKey: sourceKey,
        ref: ref,
        title: 's',
        duration: 30,
        format: 'aiff',
        size: origBytes.length,
        mtime: 1,
      ),
    ]);
    await index.setLyrics(sourceKey, ref, _lyrics);
    final song = index.songByRef(sourceKey, ref)!;

    final src = LocalDirectSource(name: 't', rootPath: root.path, index: index);
    final svc = TagEmbedService(index: index, settings: settings);
    await svc.embedSong(song, src);

    final after = await _readBack(
        '${root.path}/$ref', 'aiff', await File('${root.path}/$ref').length());
    expect(after, isNotNull);
    expect(after!.lyrics, contains('嵌入流程歌'));
    final row = index.songByRef(sourceKey, ref)!;
    expect(row.fileSize, isNot(origBytes.length));
    index.close();
  });

  test('本地内嵌三轨：逐字/罗马音独立写入并可清空', () async {
    final index = await _openIndex();
    final settings = AppSettings(index);
    final root = await Directory.systemTemp.createTemp('selfmusic_tracks_');
    final origBytes = await _fixture();
    await File('${root.path}/s.flac').writeAsBytes(origBytes);
    const sourceKey = 'local:t';
    const ref = 's.flac';
    await index.upsertSongs([
      DirectSongRow(
          sourceKey: sourceKey,
          ref: ref,
          title: 's',
          duration: 30,
          format: 'flac',
          size: origBytes.length,
          mtime: 1),
    ]);
    const romaji = '[00:01.00]romaji';
    const tokens = '[00:01.00]<00:01.00>嵌<00:01.20>入';
    await index.setLyrics(sourceKey, ref, _lyrics);
    await index.setRomaji(sourceKey, ref, romaji);
    await index.setTokens(sourceKey, ref, tokens);
    final song = index.songByRef(sourceKey, ref)!;
    final src = LocalDirectSource(name: 't', rootPath: root.path, index: index);
    final svc = TagEmbedService(index: index, settings: settings);
    await svc.embedSong(song, src);

    var after = await _readBack(
        '${root.path}/$ref', 'flac', await File('${root.path}/$ref').length());
    expect(after, isNotNull);
    expect(after!.lyrics, contains('嵌入流程歌'));
    expect(after.romaji, romaji);
    expect(after.tokens, tokens);

    await index.setRomaji(sourceKey, ref, null);
    await index.setTokens(sourceKey, ref, null);
    final song2 = index.songByRef(sourceKey, ref)!;
    await svc.embedSong(song2, src);
    after = await _readBack(
        '${root.path}/$ref', 'flac', await File('${root.path}/$ref').length());
    expect(after!.lyrics, contains('嵌入流程歌'));
    expect(after.romaji, isNull);
    expect(after.tokens, isNull);
    index.close();
  });

  test('内嵌幂等：文件已是最新时返回 noOp 且不重复写盘', () async {
    final index = await _openIndex();
    final settings = AppSettings(index);
    final root = await Directory.systemTemp.createTemp('selfmusic_noop_');
    final origBytes = await _fixture();
    await File('${root.path}/s.flac').writeAsBytes(origBytes);
    const sourceKey = 'local:t';
    const ref = 's.flac';
    await index.upsertSongs([
      DirectSongRow(
          sourceKey: sourceKey,
          ref: ref,
          title: 's',
          duration: 30,
          format: 'flac',
          size: origBytes.length,
          mtime: 1),
    ]);
    await index.setLyrics(sourceKey, ref, _lyrics);
    await index.setRomaji(sourceKey, ref, '[00:01.00]r');
    await index.setTokens(sourceKey, ref, '[00:01.00]<00:01.00>t');
    final src = LocalDirectSource(name: 't', rootPath: root.path, index: index);
    final svc = TagEmbedService(index: index, settings: settings);
    final first = await svc.embedSong(index.songByRef(sourceKey, ref)!, src);
    expect(first.noOp, isFalse);
    final bytes1 = await File('${root.path}/$ref').readAsBytes();
    final row = index.songByRef(sourceKey, ref)!;
    // 第二次目录扫描不会变；用同一索引行再嵌入，应识别为 noOp。
    final second = await svc.embedSong(row, src);
    expect(second.noOp, isTrue);
    final bytes2 = await File('${root.path}/$ref').readAsBytes();
    expect(bytes2, bytes1);
    index.close();
  });

  test('远端复验：大封面触发头阶梯仍通过', () async {
    final index = await _openIndex();
    final settings = AppSettings(index);
    final root = await Directory.systemTemp.createTemp('selfmusic_bigcover_');
    await Directory('${root.path}/sub').create();
    final origBytes = await _fixture();
    await File('${root.path}/sub/song.flac').writeAsBytes(origBytes);

    // 400KB 伪 JPEG（头 FFD8＋尾 FFD9，过轻量校验；读侧不解码只验头尾）。
    final bigCover = Uint8List(400 * 1024);
    bigCover[0] = 0xFF;
    bigCover[1] = 0xD8;
    bigCover[bigCover.length - 2] = 0xFF;
    bigCover[bigCover.length - 1] = 0xD9;
    final coverPath = index.persistCover(bigCover, 'sub/song.flac');

    const sourceKey = 'webdav:t';
    const ref = 'sub/song.flac';
    await index.upsertSongs([
      DirectSongRow(
        sourceKey: sourceKey,
        ref: ref,
        title: '发如雪',
        artist: '周杰伦',
        duration: 302,
        format: 'flac',
        size: origBytes.length,
        mtime: 1,
      ),
    ]);
    await index.setLyrics(sourceKey, ref, _lyrics);
    await index.enrichSong(sourceKey, ref, coverPath: coverPath);
    final song = index.songByRef(sourceKey, ref)!;

    final svc = TagEmbedService(index: index, settings: settings);
    final src = _FakeRemoteSource(root.path);
    // 旧复验（固定 256KB 头）会在此用例误判失败并还原；新复验走头阶梯应通过。
    await svc.embedSong(song, src);

    final after = await _readBack(
        '${root.path}/$ref', 'flac', await File('${root.path}/$ref').length());
    expect(after, isNotNull);
    expect(after!.lyrics, contains('嵌入流程歌'));
    expect(after.cover, isNotNull);
    expect(after.cover!.length, bigCover.length);
    index.close();
  });

  test('远端内嵌清理：三轨 sidecar 与匹配封面删除，不匹配封面保留', () async {
    final index = await _openIndex();
    final settings = AppSettings(index);
    final root = await Directory.systemTemp.createTemp('selfmusic_cleanup3_');
    await Directory('${root.path}/sub').create();
    final origBytes = await _fixture();
    await File('${root.path}/sub/song.flac').writeAsBytes(origBytes);
    final cover = Uint8List.fromList([
      0xFF, 0xD8, 0xFF, 0xE0, 0, 16, 0x4A, 0x46, 0x49, 0x46, 0, 1, 1, 0,
      0, 1, 0, 1, 0xFF, 0xD9,
    ]);
    final coverPath = index.persistCover(cover, 'sub/song.flac');
    await File('${root.path}/sub/cover.jpg').writeAsBytes(cover);
    await File('${root.path}/sub/song.lrc').writeAsString('old');
    await File('${root.path}/sub/song.romaji.lrc').writeAsString('old');
    await File('${root.path}/sub/song.tokens.lrc').writeAsString('old');
    const sourceKey = 'webdav:t';
    const ref = 'sub/song.flac';
    await index.upsertSongs([
      DirectSongRow(
          sourceKey: sourceKey,
          ref: ref,
          title: 's',
          duration: 30,
          format: 'flac',
          size: origBytes.length,
          mtime: 1),
    ]);
    await index.setLyrics(sourceKey, ref, _lyrics);
    await index.setRomaji(sourceKey, ref, '[00:01.00]r');
    await index.setTokens(sourceKey, ref, '[00:01.00]<00:01.00>t');
    await index.enrichSong(sourceKey, ref, coverPath: coverPath);
    final song = index.songByRef(sourceKey, ref)!;
    final svc = TagEmbedService(index: index, settings: settings);
    await svc.embedSong(song, _FakeRemoteSource(root.path));
    expect(await File('${root.path}/sub/song.lrc').exists(), isFalse);
    expect(await File('${root.path}/sub/song.romaji.lrc').exists(), isFalse);
    expect(await File('${root.path}/sub/song.tokens.lrc').exists(), isFalse);
    expect(await File('${root.path}/sub/cover.jpg').exists(), isFalse);
    final after = await _readBack('${root.path}/$ref', 'flac',
        await File('${root.path}/$ref').length());
    expect(after?.romaji, '[00:01.00]r');
    expect(after?.tokens, '[00:01.00]<00:01.00>t');
    index.close();
  });

  test('无可嵌入内容拒绝', () async {
    final index = await _openIndex();
    final settings = AppSettings(index);
    const sourceKey = 'webdav:t';
    const ref = 'sub/x.flac';
    await index.upsertSongs([
      DirectSongRow(
        sourceKey: sourceKey,
        ref: ref,
        title: 'x',
        duration: 10,
        format: 'flac',
        size: 100,
        mtime: 1,
      ),
    ]);
    final song = index.songByRef(sourceKey, ref)!;
    final svc = TagEmbedService(index: index, settings: settings);
    final root = await Directory.systemTemp.createTemp('selfmusic_empty_');
    await expectLater(
      svc.embedSong(song, _FakeRemoteSource(root.path)),
      throwsA(isA<StateError>()),
    );
    index.close();
  });

  test('写前钩子：本地在 rename 前调用，原文件未动', () async {
    final index = await _openIndex();
    final settings = AppSettings(index);
    final root = await Directory.systemTemp.createTemp('selfmusic_hooklocal_');
    final origBytes = await _fixture(aiff: true);
    await File('${root.path}/s.aiff').writeAsBytes(origBytes);

    const sourceKey = 'local:t';
    const ref = 's.aiff';
    await index.upsertSongs([
      DirectSongRow(
        sourceKey: sourceKey,
        ref: ref,
        title: 's',
        duration: 30,
        format: 'aiff',
        size: origBytes.length,
        mtime: 1,
      ),
    ]);
    await index.setLyrics(sourceKey, ref, _lyrics);
    final song = index.songByRef(sourceKey, ref)!;

    final svc = TagEmbedService(index: index, settings: settings);
    var hooks = 0;
    await svc.embedSong(
      song,
      LocalDirectSource(name: 't', rootPath: root.path, index: index),
      beforeWrite: () async {
        hooks++;
        // 钩子必须落在 rename 之前：此刻原文件还是旧字节。
        expect(await File('${root.path}/$ref').readAsBytes(), origBytes);
      },
    );
    expect(hooks, 1);
    // 写盘已发生（歌词进文件）。
    final after = await _readBack(
        '${root.path}/$ref', 'aiff', await File('${root.path}/$ref').length());
    expect(after!.lyrics, contains('嵌入流程歌'));
    index.close();
  });

  test('写前钩子：远端在 PUT 前调用且只调一次', () async {
    final index = await _openIndex();
    final settings = AppSettings(index);
    final root = await Directory.systemTemp.createTemp('selfmusic_hookremote_');
    await Directory('${root.path}/sub').create();
    final origBytes = await _fixture();
    await File('${root.path}/sub/song.flac').writeAsBytes(origBytes);

    const sourceKey = 'webdav:t';
    const ref = 'sub/song.flac';
    await index.upsertSongs([
      DirectSongRow(
        sourceKey: sourceKey,
        ref: ref,
        title: '发如雪',
        artist: '周杰伦',
        duration: 302,
        format: 'flac',
        size: origBytes.length,
        mtime: 1,
      ),
    ]);
    await index.setLyrics(sourceKey, ref, _lyrics);
    final song = index.songByRef(sourceKey, ref)!;

    final svc = TagEmbedService(index: index, settings: settings);
    final src = _FakeRemoteSource(root.path);
    var hooks = 0;
    var uploadsAtHook = -1;
    await svc.embedSong(song, src, beforeWrite: () async {
      hooks++;
      uploadsAtHook = src.uploads;
    });
    expect(hooks, 1);
    expect(uploadsAtHook, 0); // 钩子先于 PUT
    expect(src.uploads, 1); // 正常流程只上传一次（无还原回传）
    index.close();
  });

  test('上传中取消：整传完成后回传备份还原并抛取消', () async {
    final index = await _openIndex();
    final settings = AppSettings(index);
    final root = await Directory.systemTemp.createTemp('selfmusic_abort_');
    await Directory('${root.path}/sub').create();
    final origBytes = await _fixture();
    await File('${root.path}/sub/song.flac').writeAsBytes(origBytes);

    const sourceKey = 'webdav:t';
    const ref = 'sub/song.flac';
    await index.upsertSongs([
      DirectSongRow(
        sourceKey: sourceKey,
        ref: ref,
        title: '发如雪',
        artist: '周杰伦',
        duration: 302,
        format: 'flac',
        size: origBytes.length,
        mtime: 1,
      ),
    ]);
    await index.setLyrics(sourceKey, ref, _lyrics);
    final song = index.songByRef(sourceKey, ref)!;

    final svc = TagEmbedService(index: index, settings: settings);
    final src = _FakeRemoteSource(root.path);
    var abort = false;
    // 第一次 PUT 开始后请求取消：整传不允许掐断，应在传完后还原。
    src.onUpload = () => abort = true;
    await expectLater(
      svc.embedSong(song, src, shouldAbort: () => abort),
      throwsA(isA<PreloadAbortedException>()),
    );
    expect(src.uploads, 2); // 新文件 + 还原回传
    expect(await File('${root.path}/$ref').readAsBytes(), origBytes);
    index.close();
  });

  test('服务端内嵌：二次请求使用索引最新文件大小，不传陈旧 Song.fileSize', () async {
    final index = await _openIndex();
    final settings = AppSettings(index);
    settings.serverEmbedEnabled = true;
    final root = await Directory.systemTemp.createTemp('selfmusic_serverembed_');
    const sourceKey = 'webdav:t';
    const ref = 'sub/song.flac';
    final origBytes = await _fixture();
    await index.upsertSongs([
      DirectSongRow(
        sourceKey: sourceKey,
        ref: ref,
        title: '发如雪',
        artist: '周杰伦',
        duration: 302,
        format: 'flac',
        size: origBytes.length,
        mtime: 1,
      ),
    ]);
    await index.setLyrics(sourceKey, ref, _lyrics);
    final staleSong = index
        .songByRef(sourceKey, ref)!
        .copyWith(fileSize: origBytes.length - 123);

    final api = _FakeServerApi();
    final svc = TagEmbedService(index: index, settings: settings, api: api);
    final src = _FakeRemoteSource(root.path);
    var fallbacks = 0;

    api.nextFileSize = origBytes.length + 500;
    await svc.embedSong(staleSong, src,
        onServerFallback: () => fallbacks++);
    expect(fallbacks, 0);
    expect(api.bodies, hasLength(1));
    expect(api.bodies.first['expected_size'], origBytes.length);
    expect(index.songByRef(sourceKey, ref)!.fileSize, origBytes.length + 500);

    // 第二次：内容变化触发重新嵌入；同一份陈旧 Song 仍应取索引最新大小。
    await index.setLyrics(sourceKey, ref, '$_lyrics[00:09.00]第二段\n');
    api.nextFileSize = origBytes.length + 900;
    await svc.embedSong(staleSong, src,
        onServerFallback: () => fallbacks++);
    expect(fallbacks, 0);
    expect(api.bodies, hasLength(2));
    expect(api.bodies[1]['expected_size'], origBytes.length + 500);
    expect(index.songByRef(sourceKey, ref)!.fileSize, origBytes.length + 900);
    index.close();
  });

  test('服务端内嵌请求：携带三轨歌词与元数据清空标记', () async {
    final index = await _openIndex();
    final settings = AppSettings(index);
    settings.serverEmbedEnabled = true;
    final root = await Directory.systemTemp.createTemp('selfmusic_serverbody_');
    await Directory('${root.path}/sub').create();
    final origBytes = await _fixture();
    await File('${root.path}/sub/song.flac').writeAsBytes(origBytes);
    const sourceKey = 'webdav:t';
    const ref = 'sub/song.flac';
    await index.upsertSongs([
      DirectSongRow(
          sourceKey: sourceKey,
          ref: ref,
          title: '发如雪',
          artist: '周杰伦',
          duration: 302,
          format: 'flac',
          size: origBytes.length,
          mtime: 1),
    ]);
    await index.setLyrics(sourceKey, ref, _lyrics);
    await index.setRomaji(sourceKey, ref, '[00:01.00]romaji');
    await index.setTokens(sourceKey, ref, '[00:01.00]<00:01.00>tokens');
    await index.updateSongUserMeta(sourceKey, ref,
        title: '新标题', artist: '');
    final api = _FakeServerApi();
    api.nextFileSize = origBytes.length + 100;
    final svc = TagEmbedService(index: index, settings: settings, api: api);
    await svc.embedSong(index.songByRef(sourceKey, ref)!,
        _FakeRemoteSource(root.path));
    expect(api.bodies, hasLength(1));
    final body = api.bodies.first;
    expect(body['lyrics'], contains('嵌入流程歌'));
    expect(body['romaji'], '[00:01.00]romaji');
    expect(body['tokens'], '[00:01.00]<00:01.00>tokens');
    final meta = body['metadata'] as Map;
    expect(meta['title'], '新标题');
    expect(meta['artist'], '', reason: '清空字段要以空串传给服务端执行删除');
    index.close();
  });

  test('内嵌格式预检：支持的容器与回退口径', () {
    Song song(String ref, [String? format]) => Song(
          id: 0,
          sourceKey: 'local:t',
          title: 't',
          source: 'local',
          sourceRef: ref,
          fileSize: 0,
          format: format,
          isDirect: true,
        );
    for (final ext in ['mp3', 'flac', 'wav', 'aiff', 'aif', 'aifc', 'm4a', 'mp4']) {
      expect(TagEmbedService.supportsFormat(song('a.$ext')), isTrue,
          reason: ext);
    }
    for (final ext in ['ogg', 'opus', 'ape']) {
      expect(TagEmbedService.supportsFormat(song('a.$ext')), isFalse,
          reason: ext);
    }
    // song.format 优先于 ref 后缀；均无则判不支持。
    expect(TagEmbedService.supportsFormat(song('a.ogg', 'flac')), isTrue);
    expect(TagEmbedService.supportsFormat(song('noext')), isFalse);
  });

  test('内嵌 cleanup 失败：结果明确报告 sidecar 未清理', () async {
    final index = await _openIndex();
    final settings = AppSettings(index);
    final root = await Directory.systemTemp.createTemp('selfmusic_cleanfail_');
    await Directory('${root.path}/sub').create();
    final origBytes = await _fixture();
    await File('${root.path}/sub/song.flac').writeAsBytes(origBytes);
    await File('${root.path}/sub/song.lrc').writeAsString('old');
    const sourceKey = 'webdav:t';
    const ref = 'sub/song.flac';
    await index.upsertSongs([
      DirectSongRow(
          sourceKey: sourceKey,
          ref: ref,
          title: 's',
          duration: 30,
          format: 'flac',
          size: origBytes.length,
          mtime: 1),
    ]);
    await index.setLyrics(sourceKey, ref, _lyrics);
    final song = index.songByRef(sourceKey, ref)!;
    final svc = TagEmbedService(index: index, settings: settings);
    final res = await svc.embedSong(song, _BadDeleteRemoteSource(root.path));
    expect(res.noOp, isFalse);
    expect(res.cleanupFailed, isNotEmpty);
    expect(res.cleanupFailed.keys.join(), contains('lrc'));
    index.close();
  });
}
