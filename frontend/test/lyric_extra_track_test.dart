import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/sources/webdav_url.dart';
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
}
