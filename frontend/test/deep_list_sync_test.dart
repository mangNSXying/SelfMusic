import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/data/deep_list_sync.dart';
import 'package:selfmusic/models/song.dart';

List<DeepEntry> entries(List<String> refs) => [
      for (final ref in refs)
        <String, dynamic>{'source': 'webdav', 'source_ref': ref},
    ];

List<String> refsOf(List<DeepEntry> list) => [
      for (final e in list) e['source_ref'] as String,
    ];

void main() {
  test('base 前缀判定：只在尾部追加时返回后缀', () {
    final base = entries(['/a', '/b']);
    final full = entries(['/a', '/b', '/c']);
    expect(deepListStartsWith(base, full), isTrue);
    expect(refsOf(full.sublist(base.length)), ['/c']);
    expect(deepListStartsWith(entries(['/a', '/x']), full), isFalse);
    expect(
        deepListStartsWith(entries(['/a', '/b', '/c', '/d']), full), isFalse);
  });

  test('三向合并：服务端分支在前、设备分支为末尾', () {
    final merged = mergeDeepLists(
      base: entries(['/a', '/b']),
      server: entries(['/a', '/b', '/s']),
      device: entries(['/a', '/b', '/d']),
      capacity: 10,
    );
    expect(refsOf(merged), ['/a', '/b', '/s', '/d']);
  });

  test('非追加操作自动裁决：pop/clear 且服务端未变时设备分支胜出', () {
    expect(
      refsOf(mergeDeepLists(
        base: entries(['/a', '/b']),
        server: entries(['/a', '/b']),
        device: entries(['/a']),
        capacity: 10,
      )),
      ['/a'],
    );
    expect(
      mergeDeepLists(
        base: entries(['/a', '/b']),
        server: entries(['/a', '/b']),
        device: const [],
        capacity: 10,
      ),
      isEmpty,
    );
  });

  test('裁剪：保留重复，容量溢出只裁最旧端', () {
    // 栈语义：同一首歌出现多次是合法的播放记录，裁剪不去重。
    expect(
      refsOf(trimDeepEntries(entries(['/a', '/b', '/b']), 10)),
      ['/a', '/b', '/b'],
    );
    expect(
      refsOf(trimDeepEntries(entries(['/a', '/b', '/c']), 2)),
      ['/b', '/c'],
    );
  });

  test('base 解析容错：坏行/缺 ref/坏 JSON 跳过', () {
    expect(parseDeepEntries('not json'), isEmpty);
    expect(
      refsOf(parseDeepEntries(
          '[{"source":"webdav","source_ref":"/a"},{"source_ref":""},{"x":1}]')),
      ['/a'],
    );
  });

  group('local 条目按设备隔离', () {
    DeepEntry local(String ref, {String? device}) => <String, dynamic>{
          'source': 'local',
          'source_ref': ref,
          if (device != null) 'device': device,
        };

    test('身份键：local 带 device 用组合键，缺 device 无身份', () {
      expect(deepEntryKey(local('/m/a.flac', device: 'dev-a')),
          'local\u0000dev-a\u0000/m/a.flac');
      expect(deepEntryKey(local('/m/a.flac')), isNull);
      // 非 local 仍只用 source_ref，不受设备维度影响
      expect(deepEntryKey(<String, dynamic>{
        'source': 'webdav',
        'source_ref': '/d/a.flac',
      }), '/d/a.flac');
    });

    test('两台设备路径相同的本地歌不是同一首', () {
      expect(
        deepEntryKey(local('/m/a.flac', device: 'dev-a')),
        isNot(deepEntryKey(local('/m/a.flac', device: 'dev-b'))),
      );
    });

    test('裁剪：不同设备同路径各留一条，缺 device 的旧数据被丢弃', () {
      final merged = trimDeepEntries([
        local('/m/a.flac', device: 'dev-a'),
        local('/m/a.flac', device: 'dev-b'),
        local('/m/legacy.flac'), // 旧数据，无 device
      ], 10);
      expect(merged.length, 2);
      expect(merged.every((e) => e['device'] != null), isTrue);
    });

    test('三向合并：local 旧数据不参与，也不影响其它 kind', () {
      final merged = mergeDeepLists(
        base: entries(['/a']),
        server: [...entries(['/a']), local('/m/legacy.flac')],
        device: [...entries(['/a']), local('/m/a.flac', device: 'dev-a')],
        capacity: 10,
      );
      expect(refsOf(merged), ['/a', '/m/a.flac']);
      expect(merged.last['device'], 'dev-a');
    });
  });

  group('别机 local 占位', () {
    test('合成 key/标题/身份可识别', () {
      final s = foreignLocalPlaceholder(
          device: 'dev-b', ref: '/storage/Music/a.flac');
      expect(s.source, 'local');
      expect(s.sourceKey, 'local@dev-b');
      expect(s.sourceRef, '/storage/Music/a.flac');
      expect(s.title, 'a.flac');
      expect(s.artist, '非本设备的本地歌曲');
      expect(isForeignLocalSong(s), isTrue);
      expect(foreignLocalDeviceOf(s), 'dev-b');
    });

    test('本机普通 local Song 不误判为占位', () {
      final s = Song(
        id: 1,
        sourceKey: 'local:本机',
        title: 'a.flac',
        source: 'local',
        sourceRef: '/storage/Music/a.flac',
        fileSize: 0,
      );
      expect(isForeignLocalSong(s), isFalse);
      expect(foreignLocalDeviceOf(s), isNull);
    });
  });
}
