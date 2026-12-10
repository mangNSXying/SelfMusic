import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/models/collection_filter.dart';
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
  test('筛选设置：默认空、JSON 往返、清空与 knownKeys', () async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    final dir = await Directory.systemTemp.createTemp('selfmusic_filter_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    final index = LocalIndex();
    await index.open();
    try {
      final s = AppSettings(index);
      expect(s.filterAlbums, isNull);
      expect(s.filterArtists, isNull);

      const albumsFilter = CollectionFilter(
        metric: CollectionFilterMetric.weight,
        min: 1.0,
        max: 1.2,
      );
      const artistsFilter = CollectionFilter(
        metric: CollectionFilterMetric.playTime,
        min: 30,
        max: 120,
      );
      const songsFilter = CollectionFilter(
        metric: CollectionFilterMetric.duration,
        min: 3,
        max: 5,
      );
      s.filterAlbums = albumsFilter;
      s.filterArtists = artistsFilter;
      s.filterSongs = songsFilter;
      s.filterFavorites = songsFilter;
      s.filterPlaylistDetail = songsFilter;
      s.filterQueue = songsFilter;
      s.filterSourceSongs = songsFilter;

      // 同一连接重新构造（模拟重启后的读取）保持。
      final s2 = AppSettings(index);
      expect(s2.filterAlbums, albumsFilter);
      expect(s2.filterArtists, artistsFilter);
      expect(s2.filterSongs, songsFilter);
      expect(s2.filterFavorites, songsFilter);
      expect(s2.filterPlaylistDetail, songsFilter);
      expect(s2.filterQueue, songsFilter);
      expect(s2.filterSourceSongs, songsFilter);

      for (final key in [
        AppSettings.kFilterAlbums,
        AppSettings.kFilterArtists,
        AppSettings.kFilterSongs,
        AppSettings.kFilterFavorites,
        AppSettings.kFilterPlaylistDetail,
        AppSettings.kFilterQueue,
        AppSettings.kFilterSourceSongs,
      ]) {
        expect(AppSettings.knownKeys, contains(key));
      }

      s2.filterAlbums = null;
      s2.filterArtists = null;
      s2.filterSongs = null;
      s2.filterFavorites = null;
      s2.filterPlaylistDetail = null;
      s2.filterQueue = null;
      s2.filterSourceSongs = null;
      final s3 = AppSettings(index);
      expect(s3.filterAlbums, isNull);
      expect(s3.filterArtists, isNull);
      expect(s3.filterSongs, isNull);
      expect(s3.filterFavorites, isNull);
      expect(s3.filterPlaylistDetail, isNull);
      expect(s3.filterQueue, isNull);
      expect(s3.filterSourceSongs, isNull);
    } finally {
      index.close();
      dir.deleteSync(recursive: true);
    }
  });
}
