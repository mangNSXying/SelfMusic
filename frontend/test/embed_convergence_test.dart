import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:sqlite3/open.dart';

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

void main() {
  late LocalIndex index;
  late Directory dir;

  setUp(() async {
    open.overrideFor(OperatingSystem.linux, _openOnLinux);
    dir = await Directory.systemTemp.createTemp('selfmusic_converge_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    index = LocalIndex();
    await index.open();
  });

  tearDown(() async {
    index.close();
    dir.deleteSync(recursive: true);
  });

  test('forceText：文件比本机编辑新时覆盖文本并解除保护', () async {
    await index.upsertSongs([
      DirectSongRow(
        sourceKey: 'webdav:t',
        ref: 'a.mp3',
        title: '文件旧标题',
        artist: '旧歌手',
        duration: 1,
        format: 'mp3',
        size: 10,
        mtime: 1000,
      ),
    ]);
    await index.updateSongUserMeta('webdav:t', 'a.mp3',
        title: '本地标题', artist: '本地歌手');
    expect(index.isUserEdited('webdav:t', 'a.mp3'), isTrue);
    expect(index.metaEditedAt('webdav:t', 'a.mp3'), greaterThan(0));

    await index.enrichSong('webdav:t', 'a.mp3',
        title: '文件新标题', artist: '文件新歌手', duration: 1,
        forceText: true);

    final song = index.songByRef('webdav:t', 'a.mp3')!;
    expect(song.title, '文件新标题');
    expect(song.artist, '文件新歌手');
    expect(index.isUserEdited('webdav:t', 'a.mp3'), isFalse);
  });

  test('file_rev 通知把歌曲标为待重读并更新逻辑 mtime', () async {
    await index.upsertSource('webdav:t', 'webdav', 'T', '{}');
    final uuid = await index.ensureSourceUuid('webdav:t');
    await index.upsertSongs([
      DirectSongRow(
        sourceKey: 'webdav:t',
        ref: 'a.mp3',
        title: 'A',
        duration: 1,
        format: 'mp3',
        size: 10,
        mtime: 1000,
      ),
    ]);
    expect(index.songByRef('webdav:t', 'a.mp3')!.metaRead, isTrue);

    await index.applySongSnapshotsRaw([
      {
        'source_id': uuid,
        'source_ref': 'a.mp3',
        'source': 'webdav',
        'weight': 1.0,
        'file_rev': 5000,
      }
    ]);

    final song = index.songByRef('webdav:t', 'a.mp3')!;
    expect(song.metaRead, isFalse);
    expect(index.songMtime('webdav:t', 'a.mp3'), 5);
    expect(index.isLyricsStale('webdav:t', 'a.mp3'), isTrue);

    // 本地写入歌词后触发自动清除，避免稍后的强制重读覆盖用户编辑。
    await index.setLyrics('webdav:t', 'a.mp3', '[00:01.00]local');
    expect(index.isLyricsStale('webdav:t', 'a.mp3'), isFalse);
  });
}
