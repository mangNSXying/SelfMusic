import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/local/song_weight_store.dart';
import 'package:selfmusic/data/sources/local_direct_source.dart';
import 'package:selfmusic/providers/player_provider.dart';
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
  TestWidgetsFlutterBinding.ensureInitialized();

  test('播放懒加载：显式无歌词标记 + 自定义歌词目录 sidecar 三轨恢复', () async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    final dir = await Directory.systemTemp.createTemp('selfmusic_lazy_load_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    final index = LocalIndex();
    await index.open();
    final root = await Directory.systemTemp.createTemp('selfmusic_lazy_root_');
    final custom = await Directory.systemTemp.createTemp('selfmusic_lazy_lrc_');
    await File('${root.path}/s.flac').writeAsBytes([1, 2, 3]);
    const content = '[00:01.00]标准歌词\n';
    const romaji = '[00:01.00]romaji\n';
    const tokens =
        '[00:01.00]<00:01.00>标<00:01.20>准<00:01.40>歌<00:01.60>词\n';
    await File('${custom.path}/s.lrc').writeAsString(content);
    await File('${custom.path}/s.romaji.lrc').writeAsString(romaji);
    await File('${custom.path}/s.tokens.lrc').writeAsString(tokens);

    final settings = AppSettings(index);
    settings.onlineMetaLyricDir = custom.path;
    await index.upsertSource('local:t', 'local', 't', '{}');
    await index.upsertSongs([
      DirectSongRow(
          sourceKey: 'local:t',
          ref: 's.flac',
          title: 's',
          duration: 30,
          format: 'flac',
          size: 3,
          mtime: 1),
    ]);
    await index.markLyricsMissing('local:t', 's.flac');
    expect(index.lyricsOf('local:t', 's.flac'), '');
    final song = index.songByRef('local:t', 's.flac')!;
    final src = LocalDirectSource(name: 't', rootPath: root.path, index: index);

    final player = PlayerProvider();
    addTearDown(() async {
      player.dispose();
      index.close();
      try {
        root.deleteSync(recursive: true);
        custom.deleteSync(recursive: true);
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
    player
      ..attachAppSettings(settings)
      ..attachPersistence(index: index, weight: SongWeightStore(index));
    player.loadOverride = (s, source) async {};
    await player.playQueue([song], source: src);
    // 等待异步歌词懒加载完成。
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(index.lyricsOf('local:t', 's.flac'), content.trim());
    expect(index.romajiOf('local:t', 's.flac'), romaji.trim());
    expect(index.tokensOf('local:t', 's.flac'), tokens.trim());
    expect(player.lyricLines, isNotEmpty);
    expect(player.lyricLines.first.text, '标准歌词');
    expect(player.lyricLines.first.romaji, 'romaji');
    expect(player.lyricLines.first.tokens, isNotEmpty);
  });
}
