import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/data/deep_list_sync.dart';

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

  test('纯追加：已有历史原样保留，只接新增，容量溢出只裁最旧端', () {
    // 服务端历史是栈，重复合法：server 里的 b 不会被 added 的 b 抹掉，
    // 结果是 server + added 的追加，按容量从头部裁。
    final merged = appendDeepAdded(
      entries(['/a', '/b', '/c']),
      entries(['/b', '/d']),
      4,
    );
    expect(refsOf(merged), ['/b', '/c', '/b', '/d']);
    // 有 base 时，added 里落在 base 内的不算新增。
    expect(
      refsOf(appendDeepAdded(
        entries(['/a', '/b', '/c']),
        entries(['/b', '/d']),
        10,
        base: entries(['/a', '/b']),
      )),
      ['/a', '/b', '/c', '/d'],
    );
    expect(
      refsOf(appendDeepAdded(entries(['/a', '/b', '/c']), entries(['/d']), 3)),
      ['/b', '/c', '/d'],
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

    test('去重：不同设备同路径各留一条，缺 device 的旧数据被丢弃', () {
      final merged = dedupeDeepEntries([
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
}
