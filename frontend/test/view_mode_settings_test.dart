import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/app_settings.dart';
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
  test('集合页展示形式与标题格式：默认值、持久化、备份白名单', () async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    final dir = await Directory.systemTemp.createTemp('selfmusic_settings_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    final index = LocalIndex();
    await index.open();

    final s = AppSettings(index);
    expect(s.viewModePlaylists, CollectionViewMode.list);
    expect(s.viewModeSources, CollectionViewMode.card);
    expect(s.viewModeAlbums, CollectionViewMode.card);
    expect(s.viewModeArtists, CollectionViewMode.card);
    expect(s.songTitleFormat, SongTitleFormat.titleOnly);
    expect(s.songArtistFormat, SongArtistFormat.artistAlbum);
    expect(s.artistDisplayMode, ArtistDisplayMode.smart);
    // 网络与安全开关默认关（settings.md §3.3）。
    expect(s.allowInsecureHttp, isFalse);
    expect(s.allowSelfSigned, isFalse);
    // 视图行为默认 A：长按组头进入多选。
    expect(s.longPressCollapseGroups, isFalse);

    s.viewModePlaylists = CollectionViewMode.card;
    s.viewModeAlbums = CollectionViewMode.list;
    s.songTitleFormat = SongTitleFormat.titleArtist;
    s.songArtistFormat = SongArtistFormat.albumArtist;
    s.artistDisplayMode = ArtistDisplayMode.split;
    s.allowInsecureHttp = true;
    s.allowSelfSigned = true;
    s.longPressCollapseGroups = true;

    // 重新读取（模拟重启）保持。
    final s2 = AppSettings(index);
    expect(s2.viewModePlaylists, CollectionViewMode.card);
    expect(s2.viewModeAlbums, CollectionViewMode.list);
    expect(s2.viewModeArtists, CollectionViewMode.card);
    expect(s2.songTitleFormat, SongTitleFormat.titleArtist);
    expect(s2.songArtistFormat, SongArtistFormat.albumArtist);
    expect(s2.artistDisplayMode, ArtistDisplayMode.split);
    expect(s2.allowInsecureHttp, isTrue);
    expect(s2.allowSelfSigned, isTrue);
    expect(s2.longPressCollapseGroups, isTrue);

    for (final k in [
      AppSettings.kSongTitleFormat,
      AppSettings.kViewModePlaylists,
      AppSettings.kViewModeSources,
      AppSettings.kViewModeAlbums,
      AppSettings.kViewModeArtists,
      AppSettings.kAllowInsecureHttp,
      AppSettings.kAllowSelfSigned,
      AppSettings.kLongPressCollapseGroups,
    ]) {
      expect(AppSettings.knownKeys, contains(k));
    }

    await index.closeAndWait();
    await dir.delete(recursive: true);
  });

  test('源页目录树展开状态：默认空、按集合持久化并 URI 编码', () async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    final dir = await Directory.systemTemp.createTemp('selfmusic_folder_exp_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    final index = LocalIndex();
    await index.open();

    final s = AppSettings(index);
    expect(s.folderExpanded('source:test'), isEmpty);

    s.setFolderExpanded('source:test', {'rock/deep', '空 文件夹'});
    expect(AppSettings(index).folderExpanded('source:test'),
        {'rock/deep', '空 文件夹'});
    expect(AppSettings(index).folderExpanded('source:other'), isEmpty);

    s.setFolderExpanded('source:test', {});
    expect(AppSettings(index).folderExpanded('source:test'), isEmpty);

    await index.closeAndWait();
    await dir.delete(recursive: true);
  });

  test('日志导出时长：默认 1、钳制 1~30、持久化并随设置导出', () async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    final dir =
        await Directory.systemTemp.createTemp('selfmusic_log_settings_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    final index = LocalIndex();
    await index.open();

    final s = AppSettings(index);
    expect(s.logExportMinutes, 1);

    s.logExportMinutes = 30;
    expect(AppSettings(index).logExportMinutes, 30);

    s.logExportMinutes = 0;
    expect(s.logExportMinutes, AppSettings.logExportMinutesMin);
    s.logExportMinutes = 99;
    expect(s.logExportMinutes, AppSettings.logExportMinutesMax);

    expect(AppSettings.knownKeys, contains(AppSettings.kLogExportMinutes));

    await index.closeAndWait();
    await dir.delete(recursive: true);
  });
}
