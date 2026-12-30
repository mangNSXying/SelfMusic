import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/models/album.dart';
import 'package:selfmusic/models/artist.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/utils/off_thread.dart';
import 'package:sqlite3/open.dart';

/// 启动聚焦的读写分离回归（UI 卡顿治理）：
/// `librarySnapshotInBackground` 在后台 isolate 另开连接读库并完成分组，
/// 结果必须与主连接的同步查询完全一致（同一份 SQL/映射/分组逻辑）。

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

DirectSongRow _song(String ref, String artist, {String? album}) =>
    DirectSongRow(
      sourceKey: 'local:test',
      ref: ref,
      title: '标题 $ref',
      artist: artist,
      album: album ?? '专辑',
      duration: 100,
      format: 'mp3',
      size: 1024,
      mtime: 1,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('后台快照：歌曲/专辑/歌手与同步查询完全一致', () async {
    // 本用例专测后台 isolate 路径：测试环境默认内联（见 off_thread.dart），
    // 这里强制走真实 Isolate.run。
    forceOffThreadIsolateInTests = true;
    addTearDown(() => forceOffThreadIsolateInTests = false);
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    final dir = await Directory.systemTemp.createTemp('selfmusic_snap_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    final index = LocalIndex();
    await index.open();
    try {
      await index.upsertSongs([
        _song('a', '组合X', album: '专辑一'),
        _song('b', '组合X', album: '专辑一'),
        _song('c', '组合X', album: '专辑二'),
        _song('d', '独唱Y', album: '专辑三'),
      ]);
      await index.reconcileArtists();
      // 组合→角色→声优：确保歌手分组带身份数据（二级祖先计数）。
      final group = index.artistRowByCanonical('组合X')!;
      await index.artistUpsert(
        artistKey: group.artistKey,
        canonicalKey: group.canonicalKey,
        mbid: 'gx',
        displayName: '组合X',
        names: const [
          {'name': 'Group X', 'name_type': 'alias'},
        ],
        status: 'resolved',
        errorCount: 0,
        nextAt: 0,
        type: 'group',
      );
      await index.artistSetMembers(artistKey: group.artistKey, members: [
        {
          'mbid': 'cx',
          'name': '角色X',
          'type': 'character',
          'relation': 'member of band',
        },
      ]);
      final ch = index.artistRowByMbid('cx')!;
      await index.artistSetMembers(artistKey: ch.artistKey, members: [
        {
          'mbid': 'px',
          'name': '声优X',
          'type': 'person',
          'relation': 'voice actor',
        },
      ]);
      // 播放统计：专辑一（a=300s / b=60s，时长均 100s）→ 中位数 180s、1.8 次。
      await index.addPlaySec('local:test', 'a', 300);
      await index.addPlaySec('local:test', 'b', 60);
      await index.addPlaySec('local:test', 'c', 500);
      // 长期进度：a=80/80/20（中位 80%、平均 60%）/ b=20% / c=60%。
      await index.recordProgress('local:test', 'a', 80);
      await index.recordProgress('local:test', 'a', 80);
      await index.recordProgress('local:test', 'a', 20);
      await index.recordProgress('local:test', 'b', 20);
      await index.recordProgress('local:test', 'c', 60);

      final snap =
          await index.librarySnapshotInBackground(sourceKeys: ['local:test']);

      final syncSongs = index.searchSongs(sourceKey: 'local:test');
      String key(Song s) => '${s.sourceKey}:${s.sourceRef}';
      expect(snap.songs.map(key), syncSongs.map(key));
      expect(snap.albums.map((a) => '${a.artist}\u0000${a.album}'),
          Album.fromSongs(syncSongs).map((a) => '${a.artist}\u0000${a.album}'));

      // 专辑统计中位数：组内歌曲 a/b 的播放秒数 [300,60] 与次数 [3.0,0.6]。
      final albumOne = snap.albums.firstWhere((a) => a.album == '专辑一');
      expect(albumOne.stats, isNotNull);
      expect(albumOne.stats!.weight, 1.0);
      expect(albumOne.stats!.playSec, 180);
      expect(albumOne.stats!.playCount, closeTo(1.8, 1e-9));
      expect(albumOne.stats!.duration, 100);
      // 组内先逐曲取平均/中位，再取组内中位数：a 平均 60、b 20 → 40；a 中位 80、b 20 → 50。
      expect(albumOne.stats!.avgProgress, 40);
      expect(albumOne.stats!.progress, 50);

      // 歌手统计中位数：声优X 沿成员边继承组合X 的 a/b/c 三首。
      final voice = snap.artists.firstWhere((a) => a.name == '声优X');
      expect(voice.stats?.weight, 1.0);
      expect(voice.stats?.playSec, 300);
      expect(voice.stats?.playCount, closeTo(3.0, 1e-9));
      expect(voice.stats?.duration, 100);
      expect(voice.stats?.avgProgress, 60);
      expect(voice.stats?.progress, 60);

      final syncArtists = [
        ...index.identityArtistGroups(),
        ...index.identityFallbackGroups(),
      ];
      String label(Artist a) => '${a.name}/${a.songCount}/${a.albumCount}/'
          '${a.stats?.weight}/${a.stats?.playSec}/${a.stats?.playCount}/'
          '${a.stats?.duration}/${a.stats?.progress}';
      expect(snap.artists.map(label), syncArtists.map(label));

      // 只刷歌手的后台路径也同口径。
      final refreshed = await index.artistGroupsInBackground();
      expect(refreshed.artists.map(label), syncArtists.map(label));
      for (final directory in [snap.directory, refreshed.directory]) {
        final group = directory.lookup('组合X')!;
        expect(directory.lookup('Group X')?.identityKey, group.identityKey);
        expect(directory.people(group.identityKey!).single.name, '声优X');
      }
    } finally {
      await index.closeAndWait();
      await dir.delete(recursive: true);
    }
  });

  test('测试环境 runOffThread 默认内联', () async {
    final mainId = Isolate.current.hashCode;
    final childId = await runOffThread(() => Isolate.current.hashCode);
    expect(childId, mainId);
  });
}
