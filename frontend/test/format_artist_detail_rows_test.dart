import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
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

Future<DirectSourceManager> _openDirect() async {
  open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
  final dir = await Directory.systemTemp.createTemp('selfmusic_fmt_artist_');
  addTearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final mgr = DirectSourceManager();
  await mgr.init();
  addTearDown(mgr.dispose);
  return mgr;
}

void main() {
  test('格式明细：空格式归未知、duration=0 不计入平均时长', () async {
    final mgr = await _openDirect();
    await mgr.index.upsertSongs(<DirectSongRow>[
      // mp3 ×2：一个有时长、一个 duration=0（不能把均值拉成 60）
      DirectSongRow(
          sourceKey: 'local:test',
          ref: 'a',
          title: 'A',
          format: 'mp3',
          duration: 100,
          size: 1000,
          mtime: 1),
      DirectSongRow(
          sourceKey: 'local:test',
          ref: 'b',
          title: 'B',
          format: 'mp3',
          duration: 0,
          size: 3000,
          mtime: 2),
      // 空格式 → 未知
      DirectSongRow(
          sourceKey: 'local:test',
          ref: 'c',
          title: 'C',
          format: '',
          duration: 60,
          size: 500,
          mtime: 3),
    ]);

    final rows = await mgr.index.formatDetailRowsInBackground();
    final byFormat = {for (final r in rows) r.format: r};

    final mp3 = byFormat['mp3']!;
    expect(mp3.count, 2);
    expect(mp3.totalSize, 4000);
    // 只统计 duration>0 的行：均值 = 100，而不是 (100+0)/2 = 50。
    expect(mp3.avgDurationSec, 100);
    expect(mp3.avgSize, 2000);

    expect(byFormat.containsKey('未知'), isTrue);
    expect(byFormat['未知']!.count, 1);
  });

  test('歌手明细：曲目数按 main 映射计、无映射身份计 0 且照样列出', () async {
    final mgr = await _openDirect();
    await mgr.index.upsertSongs(<DirectSongRow>[
      DirectSongRow(
          sourceKey: 'local:test',
          ref: 's1',
          title: 'S1',
          artist: '甲',
          duration: 100,
          size: 1000,
          mtime: 1),
      DirectSongRow(
          sourceKey: 'local:test',
          ref: 's2',
          title: 'S2',
          artist: '甲',
          duration: 100,
          size: 1000,
          mtime: 2),
      DirectSongRow(
          sourceKey: 'local:test',
          ref: 's3',
          title: 'S3',
          artist: '乙',
          duration: 100,
          size: 1000,
          mtime: 3),
    ]);

    // 身份映射由索引对 idx_songs 的歌手名校准生成（生产路径）。
    await mgr.index.reconcileArtists();

    final exact = await mgr.index.artistDetailRowsInBackground();
    final byName = {for (final r in exact) r.displayName: r};
    expect(byName['甲']!.songCount, 2);
    expect(byName['乙']!.songCount, 1);

    // 再插一个没有任何歌曲映射的身份：必须列出且计 0。
    await mgr.index.artistUpsert(
      artistKey: 'orphan',
      canonicalKey: 'orphan',
      displayName: '丙',
      status: 'local',
      errorCount: 2,
      nextAt: 0,
    );

    final rows = await mgr.index.artistDetailRowsInBackground();
    final byKey = {for (final r in rows) r.artistKey: r};
    expect(rows.length, 3, reason: '每个身份都要列出（含 0 曲目的）');
    expect(byKey['orphan']!.songCount, 0);
    expect(byKey['orphan']!.status, 'local');

    // 默认按曲目数降序：2 首的「甲」在最前。
    expect(rows.first.displayName, '甲');
  });

  test('歌手明细：resolvedAt 解析为 epoch，未解析为 0', () async {
    final mgr = await _openDirect();
    await mgr.index.artistUpsert(
      artistKey: 'r1',
      canonicalKey: 'r1',
      displayName: '已解析',
      status: 'resolved',
      errorCount: 0,
      nextAt: 0,
      resolvedAt: '2026-11-01T10:00:00.000Z',
    );
    await mgr.index.artistUpsert(
      artistKey: 'p1',
      canonicalKey: 'p1',
      displayName: '待解析',
      status: 'pending',
      errorCount: 0,
      nextAt: 0,
    );

    final rows = await mgr.index.artistDetailRowsInBackground();
    final byKey = {for (final r in rows) r.artistKey: r};
    expect(byKey['r1']!.resolvedAtEpoch, greaterThan(0));
    expect(byKey['p1']!.resolvedAtEpoch, 0);
  });
}
