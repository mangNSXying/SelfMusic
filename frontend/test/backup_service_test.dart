import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/backup_service.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/services/server_settings.dart';
import 'package:selfmusic/theme/theme_provider.dart';
import 'package:sqlite3/open.dart';

ffi.DynamicLibrary _openOnLinux() {
  try {
    return ffi.DynamicLibrary.open('libsqlite3.so');
  } on ArgumentError {
    return ffi.DynamicLibrary.open('libsqlite3.so.0');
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
  late Directory dir;
  late LocalIndex index;
  late BackupService service;

  setUp(() async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    dir = await Directory.systemTemp.createTemp('selfmusic_backup_service_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    index = LocalIndex();
    await index.open();
    service = BackupService(
      index: index,
      server: ServerSettings(),
      theme: ThemeProvider(autoLoad: false),
    );
  });

  tearDown(() async {
    index.close();
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('设置导出、合并与替换', () async {
    index.settingsSet(AppSettings.kResumeOnStartup, 'true');
    index.settingsSet(AppSettings.kLyricsShowCover, 'true');
    await index.flushWrites();

    final path = '${dir.path}/settings.json';
    await service.exportSettingsTo(path);
    final preview = service.inspect(File(path));
    expect(preview.kind, BackupKind.settings);
    expect(preview.settingsCount, greaterThanOrEqualTo(2));

    index.settingsSet(AppSettings.kResumeOnStartup, 'false');
    index.settingsSet(AppSettings.kLyricsShowCover, 'false');
    index.settingsSet(AppSettings.kWeightedRandomEnabled, 'false');
    await service.importBackup(preview, BackupImportMode.merge);
    expect(index.settingsGet(AppSettings.kResumeOnStartup), 'true');
    expect(index.settingsGet(AppSettings.kLyricsShowCover), 'true');
    expect(index.settingsGet(AppSettings.kWeightedRandomEnabled), 'false');

    await service.importBackup(preview, BackupImportMode.replace);
    expect(index.settingsGet(AppSettings.kResumeOnStartup), 'true');
    expect(index.settingsGet(AppSettings.kLyricsShowCover), 'true');
    expect(index.settingsGet(AppSettings.kWeightedRandomEnabled), isNull);
  });

  test('收藏与播放统计导出、合并与替换', () async {
    await index.upsertPlayMeta('src', 'a',
        favorite: true, playSec: 100, startCount: 3, completeCount: 2);
    await index.flushWrites();

    final path = '${dir.path}/userdata.json';
    await service.exportUserdataTo(path);
    final preview = service.inspect(File(path));
    expect(preview.kind, BackupKind.userdata);
    expect(preview.favoriteCount, 1);
    expect(preview.statisticCount, 1);

    // 本机改小统计并增加另一首收藏，合并后取较大值且并集保留。
    await index.upsertPlayMeta('src', 'a', favorite: false, playSec: 20);
    await index.upsertPlayMeta('src', 'c', favorite: true);
    await service.importBackup(preview, BackupImportMode.merge);
    final merged = {for (final r in index.listAllPlayMeta()) r.songRef: r};
    expect(merged['a']!.favorite, true);
    expect(merged['a']!.playSec, 100);
    expect(merged['a']!.startCount, 3);
    expect(merged['c']!.favorite, true);

    await service.importBackup(preview, BackupImportMode.replace);
    final replaced = index.listAllPlayMeta();
    expect(replaced.map((r) => r.songRef), ['a']);
    expect(replaced.single.favorite, true);
    expect(replaced.single.playSec, 100);
  });

  test('歌单导出、合并与替换', () async {
    final p = await index.createPlaylist('P');
    await index.addPlaylistItems(p, [
      {
        'sourceKey': 'src',
        'songRef': 'a',
        'title': 'A',
        'artist': null,
        'album': null,
        'coverPath': null,
        'source': null,
        'origin': null,
      },
      {
        'sourceKey': 'src',
        'songRef': 'b',
        'title': 'B',
        'artist': null,
        'album': null,
        'coverPath': null,
        'source': null,
        'origin': null,
      },
    ]);
    await index.flushWrites();

    final path = '${dir.path}/playlists.json';
    await service.exportPlaylistsTo(path);
    final preview = service.inspect(File(path));
    expect(preview.kind, BackupKind.playlists);
    expect(preview.playlistCount, 1);
    expect(preview.playlistItemCount, 2);

    await index.removePlaylistItem(p, 'src', 'b');
    final extra = await index.createPlaylist('Extra');
    await index.addPlaylistItem(extra,
        sourceKey: 'src', songRef: 'x', title: 'X');
    await service.importBackup(preview, BackupImportMode.merge);
    final byName = {for (final pl in index.listPlaylists()) pl.name: pl};
    expect(byName.keys.toSet(), {'P', 'Extra'});
    expect(
      index.playlistItems(byName['P']!.id).map((e) => e.songRef).toSet(),
      {'a', 'b'},
    );

    await service.importBackup(preview, BackupImportMode.replace);
    final replaced = index.listPlaylists();
    expect(replaced.map((e) => e.name), ['P']);
    expect(index.playlistItems(replaced.single.id).map((e) => e.songRef),
        ['a', 'b']);
  });

  test('兼容 schema=1 综合备份并拒绝未知版本', () async {
    final legacy = File('${dir.path}/legacy.json')..writeAsStringSync('''
{
  "schema": 1,
  "settings": {"${AppSettings.kResumeOnStartup}": "true"},
  "server": {"baseUrl": ""},
  "theme": {"mode": "system", "accent": 4279647974},
  "playlists": [
    {"name": "Old", "description": null, "items": []}
  ]
}''');
    final preview = service.inspect(legacy);
    expect(preview.kind, BackupKind.full);
    expect(preview.settingsCount, 1);
    expect(preview.playlistCount, 1);
    await service.importBackup(preview, BackupImportMode.replace);
    expect(index.settingsGet(AppSettings.kResumeOnStartup), 'true');
    expect(index.listPlaylists().single.name, 'Old');

    final bad = File('${dir.path}/bad.json')
      ..writeAsStringSync('{"schema":99,"type":"settings"}');
    expect(() => service.inspect(bad), throwsFormatException);
  });
}
