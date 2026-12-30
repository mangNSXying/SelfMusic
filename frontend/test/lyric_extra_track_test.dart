import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/sources/local_direct_source.dart';
import 'package:selfmusic/data/sources/meta_enrich.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/data/sources/webdav_url.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/services/traffic_stats.dart';
import 'package:selfmusic/services/online_meta/online_meta_service.dart';
import 'package:sqlite3/open.dart';

/// 附加轨（罗马音 / 逐字）的写入必须与读取口径一致。
///
/// 读取侧（`romajiOf` / `tokensOf`）遍历 `webdavRefVariants` 的编码变体，
/// 写入侧若只匹配单一形态，形态不同时更新会**静默落空**——表现为「存了但
/// 永远读不到」，而调用方完全看不出错误。

DynamicLibrary _openOnLinux() {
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

Future<LocalIndex> _openIndex() async {
  open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
  final dir = await Directory.systemTemp.createTemp('selfmusic_lyrtrack_');
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final index = LocalIndex();
  await index.open();
  return index;
}

class _RemoteSidecarSource extends MusicSource {
  final Map<String, Uint8List> files = {};
  final List<String> uploads = [];
  final List<String> deletes = [];

  @override
  String get key => 'webdav:r';
  @override
  String get name => 'r';
  @override
  SourceKind get kind => SourceKind.webdav;
  @override
  bool get supportsDirect => true;
  @override
  bool get supportsWrite => true;

  @override
  Future<OpenedStream> open(Song song,
      {IntRange? range,
      TrafficScene scene = TrafficScene.metaRead,
      String? songKey}) async {
    final bytes = files[song.sourceRef];
    if (bytes == null) throw StateError('404 ${song.sourceRef}');
    final start = range?.start ?? 0;
    final len = range?.length ?? bytes.length;
    final end = (start + len).clamp(0, bytes.length);
    return OpenedStream(
      contentLength: bytes.length,
      contentType: 'application/octet-stream',
      totalLength: bytes.length,
      stream: Stream.value(Uint8List.sublistView(bytes, start, end)),
    );
  }

  @override
  Future<void> uploadSidecar(String parentRef, String filename,
      Stream<List<int>> bytes, int length) async {
    final ref = parentRef.isEmpty ? filename : '$parentRef/$filename';
    uploads.add(ref);
    final buf = <int>[];
    await for (final c in bytes) {
      buf.addAll(c);
    }
    files[ref] = Uint8List.fromList(buf);
  }

  @override
  Future<void> deleteSidecar(String parentRef, String filename) async {
    final ref = parentRef.isEmpty ? filename : '$parentRef/$filename';
    deletes.add(ref);
    files.remove(ref);
  }
}

class _ReadOnlyRemoteSource extends _RemoteSidecarSource {
  @override
  bool get supportsWrite => false;
}

void main() {
  test('tokens/romaji 写入对 ref 编码变体都生效', () async {
    final index = await _openIndex();
    const sourceKey = 'webdav:nas';
    // 含中文与空格的路径：存在多种合法编码形态。
    const rawRef = '/dav/周杰伦 - 稻香.flac';
    final variants = webdavRefVariants(rawRef);
    expect(variants.length, greaterThan(1), reason: '该路径应有多种编码形态');

    // 用「原始形态」写入正文，然后分别用每个变体读取附加轨。
    await index.setLyrics(sourceKey, rawRef, '[00:01.00]正文');
    await index.setTokens(sourceKey, rawRef, '[00:01.00]<00:01.00>正<00:01.30>文');
    await index.setRomaji(sourceKey, rawRef, '[00:01.00]zheng wen');

    for (final v in variants) {
      expect(index.tokensOf(sourceKey, v), isNotNull,
          reason: '变体 $v 应能读到 tokens');
      expect(index.romajiOf(sourceKey, v), isNotNull,
          reason: '变体 $v 应能读到 romaji');
    }

    // 清空同样要对所有变体生效。
    await index.setTokens(sourceKey, rawRef, null);
    for (final v in variants) {
      expect(index.tokensOf(sourceKey, v), isNull, reason: '变体 $v 应已清空');
    }

    index.close();
  });

  test('无既有歌词行时附加轨写入不新建行', () async {
    final index = await _openIndex();
    const sourceKey = 'webdav:nas';
    const ref = '/dav/不存在.flac';

    await index.setTokens(sourceKey, ref, '[00:01.00]<00:01.00>x');
    expect(index.tokensOf(sourceKey, ref), isNull);
    expect(index.lyricsOf(sourceKey, ref), isNull,
        reason: '不应凭空造出歌词行');

    index.close();
  });

  test('自定义歌词目录：三轨写入、读取回退与删除', () async {
    final index = await _openIndex();
    final settings = AppSettings(index);
    settings.onlineMetaSaveMode = OnlineMetaSaveMode.sidecar;
    final root = await Directory.systemTemp.createTemp('selfmusic_customroot_');
    final custom = await Directory.systemTemp.createTemp('selfmusic_customlrc_');
    settings.onlineMetaLyricDir = custom.path;
    await File('${root.path}/s.flac').writeAsBytes([1, 2, 3]);
    await index.upsertSource('local:t', 'local', 't', '{}');
    await index.upsertSongs([
      DirectSongRow(
          sourceKey: 'local:t',
          ref: 's.flac',
          title: 's',
          format: 'flac',
          size: 3,
          mtime: 1),
    ]);
    final song = index.songByRef('local:t', 's.flac')!;
    final src = LocalDirectSource(name: 't', rootPath: root.path, index: index);
    final svc = OnlineMetaService(index: index, settings: settings);
    await svc.applyLyrics(song, '[00:01.00]c',
        src: src,
        romaji: '[00:01.00]r',
        replaceRomaji: true,
        tokens: '[00:01.00]<00:01.00>t',
        replaceTokens: true);
    expect(File('${custom.path}/s.lrc').existsSync(), isTrue);
    expect(File('${custom.path}/s.romaji.lrc').existsSync(), isTrue);
    expect(File('${custom.path}/s.tokens.lrc').existsSync(), isTrue);
    final bundle = await readLyricsSidecarBundle(index, src, song);
    expect(bundle.lrc, contains('c'));
    expect(bundle.romaji, contains('r'));
    expect(bundle.tokens ?? '', contains('<00:01.00>t'));
    await svc.applyLyrics(song, '[00:01.00]c',
        src: src,
        tokens: null,
        replaceTokens: true,
        contentChanged: false);
    expect(File('${custom.path}/s.tokens.lrc').existsSync(), isFalse);
    expect(File('${custom.path}/s.romaji.lrc').existsSync(), isTrue);
    index.close();
  });

  test('远端 sidecar 三轨写/删、错误不丢弃、file_rev 入 outbox', () async {
    final index = await _openIndex();
    final settings = AppSettings(index);
    settings.onlineMetaSaveMode = OnlineMetaSaveMode.sidecar;
    settings.syncEnabled = true;
    await index.upsertSource('webdav:r', 'webdav', 'r', '{}');
    await index.ensureSourceUuid('webdav:r');
    await index.upsertSongs([
      DirectSongRow(
          sourceKey: 'webdav:r',
          ref: 'music/s.flac',
          title: 's',
          format: 'flac',
          size: 3,
          mtime: 1),
    ]);
    final song = index.songByRef('webdav:r', 'music/s.flac')!;
    final src = _RemoteSidecarSource();
    final svc = OnlineMetaService(index: index, settings: settings);
    const content = '[00:01.00]c';
    const romaji = '[00:01.00]r';
    const tokens = '[00:01.00]<00:01.00>t';
    final r = await svc.applyLyrics(
      song,
      content,
      src: src,
      romaji: romaji,
      replaceRomaji: true,
      tokens: tokens,
      replaceTokens: true,
    );
    expect(r.skipped, isEmpty);
    expect(r.failed, isEmpty);
    expect(src.uploads, containsAll([
      'music/s.lrc',
      'music/s.romaji.lrc',
      'music/s.tokens.lrc',
    ]));
    final outbox1 = await index.pendingOutbox();
    expect(outbox1, hasLength(1));
    expect(outbox1.first.type, 'song.state');
    expect(outbox1.first.payload['source_ref'], 'music/s.flac');
    expect(outbox1.first.payload['file_rev'], isA<int>());

    // 清空逐字：远端删除对应独立文件，标准/罗马音保留。
    final r2 = await svc.applyLyrics(song, content,
        src: src,
        tokens: null,
        replaceTokens: true,
        contentChanged: false);
    expect(r2.skipped, isEmpty);
    expect(src.deletes, contains('music/s.tokens.lrc'));
    expect(src.files['music/s.lrc'], isNotNull);
    expect(src.files['music/s.romaji.lrc'], isNotNull);
    expect(src.files['music/s.tokens.lrc'], isNull);
    expect(await index.pendingOutbox(), hasLength(2));

    // 源不可写时明确 skipped 项，不假装成功。
    final ro = _ReadOnlyRemoteSource();
    final r3 = await svc.applyLyrics(song, content,
        src: ro,
        romaji: 'x',
        replaceRomaji: true,
        contentChanged: false);
    expect(r3.skipped.keys, contains('romaji'));
    expect(r3.sidecarSkipped, isTrue);
    index.close();
  });

  test('封面 sidecar 写正确扩展名并清理旧 cover 变体', () async {
    final index = await _openIndex();
    final settings = AppSettings(index);
    settings.onlineMetaSaveMode = OnlineMetaSaveMode.sidecar;
    final root = await Directory.systemTemp.createTemp('selfmusic_coverside_');
    await File('${root.path}/s.flac').writeAsBytes([1, 2, 3]);
    await File('${root.path}/cover.jpg').writeAsBytes([9, 9, 9]);
    await index.upsertSource('local:t', 'local', 't', '{}');
    await index.upsertSongs([
      DirectSongRow(
          sourceKey: 'local:t',
          ref: 's.flac',
          title: 's',
          format: 'flac',
          size: 3,
          mtime: 1),
    ]);
    final song = index.songByRef('local:t', 's.flac')!;
    final src = LocalDirectSource(name: 't', rootPath: root.path, index: index);
    final svc = OnlineMetaService(index: index, settings: settings);
    // 最小合法 PNG（签名 + IHDR + IEND 简化字节，过 imageMimeOf/完整性头尾校验）。
    final png = <int>[
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
      0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52,
      0, 0, 0, 1, 0, 0, 0, 1, 8, 2, 0, 0, 0,
      0x90, 0x77, 0x53, 0xDE,
      0, 0, 0, 0, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
    ];
    final r = await svc.applyCover(song, png, src: src);
    expect(r.sidecarPath, endsWith('cover.png'));
    expect(r.skipped, isEmpty);
    expect(r.failed, isEmpty);
    expect(await File('${root.path}/cover.png').exists(), isTrue);
    expect(await File('${root.path}/cover.jpg').exists(), isFalse);
    expect(r.warning, isNull);

    // 同名图片优先：写入成功但提示会被遮蔽。
    await File('${root.path}/s.png').writeAsBytes(png);
    final r2 = await svc.applyCover(song, png, src: src);
    expect(r2.sidecarPath, endsWith('cover.png'));
    expect(r2.warning, contains('同名图片优先'));
    index.close();
  });

  test('sidecar 独立 .lrc：三轨分别写/删，不改标准歌词', () async {
    final index = await _openIndex();
    final settings = AppSettings(index);
    settings.onlineMetaSaveMode = OnlineMetaSaveMode.sidecar;
    final root = await Directory.systemTemp.createTemp('selfmusic_sidecar3_');
    await File('${root.path}/s.flac').writeAsBytes([1, 2, 3]);
    await index.upsertSource('local:t', 'local', 't', '{}');
    await index.upsertSongs([
      DirectSongRow(
          sourceKey: 'local:t',
          ref: 's.flac',
          title: 's',
          format: 'flac',
          size: 3,
          mtime: 1),
    ]);
    final song = index.songByRef('local:t', 's.flac')!;
    final src = LocalDirectSource(name: 't', rootPath: root.path, index: index);
    final svc = OnlineMetaService(index: index, settings: settings);
    const content = '[00:01.00]标准\n';
    const romaji = '[00:01.00]romaji\n';
    const tokens = '[00:01.00]<00:01.00>标<00:01.20>准\n';

    final r1 = await svc.applyLyrics(
      song,
      content,
      src: src,
      romaji: romaji,
      replaceRomaji: true,
      tokens: tokens,
      replaceTokens: true,
    );
    expect(r1.sidecarPath, endsWith('s.lrc'));
    expect(r1.skipped, isEmpty);
    expect(r1.failed, isEmpty);
    final stdFile = File('${root.path}/s.lrc');
    final stdBytes = await stdFile.readAsBytes();
    expect(await File('${root.path}/s.romaji.lrc').exists(), isTrue);
    expect(await File('${root.path}/s.tokens.lrc').exists(), isTrue);
    expect(await File('${root.path}/s.romaji.lrc').readAsString(), romaji.trim());

    // 只改逐字：不重写标准 .lrc。
    final r2 = await svc.applyLyrics(
      song,
      content,
      src: src,
      tokens: '[00:01.00]<00:01.00>新\n',
      replaceTokens: true,
      contentChanged: false,
    );
    expect(r2.skipped, isEmpty);
    expect(await stdFile.readAsBytes(), stdBytes);
    expect(await File('${root.path}/s.tokens.lrc').readAsString(),
        '[00:01.00]<00:01.00>新');

    // 清空逐字：删除独立文件，不动标准/罗马音。
    final r3 = await svc.applyLyrics(
      song,
      content,
      src: src,
      tokens: null,
      replaceTokens: true,
      contentChanged: false,
    );
    expect(r3.skipped, isEmpty);
    expect(await File('${root.path}/s.tokens.lrc').exists(), isFalse);
    expect(await File('${root.path}/s.romaji.lrc').exists(), isTrue);
    expect(await stdFile.readAsBytes(), stdBytes);
    index.close();
  });
}
