import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/services/secret_store.dart';
import 'package:sqlite3/open.dart';

/// 内存版安全存储 + 调用计数：验证冷启动凭据只走一次 readAll。
class _FakeStorage extends FlutterSecureStorage {
  final Map<String, String> store = {};
  int readCount = 0;
  int readAllCount = 0;

  @override
  Future<String?> read({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    readCount++;
    return store[key];
  }

  @override
  Future<Map<String, String>> readAll({
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    readAllCount++;
    return Map<String, String>.of(store);
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value == null || value.isEmpty) {
      store.remove(key);
    } else {
      store[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    store.remove(key);
  }
}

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

/// 预置多个源（2 webdav + sftp 带 2 个备用槽 + smb），并写入对应凭据。
///
/// **必须在 DirectSourceManager 创建之前完成**：SecretStore 的缓存只由本类
/// 维护，先 init 铺出空缓存后再往 fake 里塞值不会生效。
Future<void> _seedSources(String dir, _FakeStorage fake) async {
  final index = LocalIndex();
  await index.open();
  try {
    await index.upsertSource(
        'webdav:A', 'webdav', 'A', jsonEncode({'name': 'A'}));
    await index.upsertSource(
        'webdav:B', 'webdav', 'B', jsonEncode({'name': 'B'}));
    await index.upsertSource(
        'sftp:C',
        'sftp',
        'C',
        jsonEncode({
          'name': 'C',
          'host': 'h',
          'port': 22,
          'username': 'u',
          'authMethod': 'password',
          'path': '/m',
          'fallbacks': [
            {'kind': 'sftp'},
            {'kind': 'smb'},
          ],
        }));
    await index.upsertSource('smb:D', 'smb', 'D', jsonEncode({'name': 'D'}));

    fake.store['webdav_pwd:webdav:A'] = 'pa';
    fake.store['webdav_pwd:webdav:B'] = 'pb';
    fake.store['sftp_pwd:sftp:C'] = 'pc';
    fake.store['smb_pwd:smb:D'] = 'pd';
    fake.store['sftp_pwd:sftp:C#fb0'] = 'fb0';
    fake.store['smb_pwd:sftp:C#fb1'] = 'fb1';
    await index.flushWrites();
  } finally {
    index.close();
  }
}

/// Windows 上写隔离句柄释放是异步的，删临时目录偶发 errno=32
///（既有环境问题，见 DEVELOPER.md「元数据补读」节末条），这里只容忍该错误。
void _tryDelete(Directory dir) {
  try {
    dir.deleteSync(recursive: true);
  } on FileSystemException {
    // 交给系统临时目录清理。
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('冷启动：多源凭据只走一次 readAll，且每个源都取到密码', () async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    final dir = await Directory.systemTemp.createTemp('selfmusic_credprime_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    final fake = _FakeStorage();
    DirectSourceManager? direct;
    try {
      await _seedSources(dir.path, fake);

      direct = DirectSourceManager();
      direct.secrets = SecretStore(storage: fake);
      await direct.init();

      // 4 个源（sftp 另带 2 个备用槽）旧实现是 10+ 次单 key 通道读。
      expect(fake.readAllCount, 1, reason: '凭据应一次性铺满');
      expect(fake.readCount, 0, reason: 'primeAll 后不得再走单 key 通道读');
      expect(direct.sources.map((s) => s.key).toList(),
          ['webdav:A', 'webdav:B', 'sftp:C', 'smb:D'],
          reason: '有界并发构建必须保持库顺序');
      expect(direct.sourceNeedsPassword('webdav:A'), isFalse,
          reason: '密码必须真的取到（取不到会被判为需要补密码）');
    } finally {
      direct?.index.close();
      _tryDelete(dir);
    }
  });

  test('reloadSourcesFromIndex：保序且不额外产生通道读', () async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    final dir = await Directory.systemTemp.createTemp('selfmusic_credreload_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    final fake = _FakeStorage();
    DirectSourceManager? direct;
    try {
      await _seedSources(dir.path, fake);

      direct = DirectSourceManager();
      direct.secrets = SecretStore(storage: fake);
      await direct.init();
      final before = fake.readAllCount + fake.readCount;

      await direct.reloadSourcesFromIndex();

      expect(direct.sources.map((s) => s.key).toList(),
          ['webdav:A', 'webdav:B', 'sftp:C', 'smb:D'],
          reason: '有界并发构建必须保持库顺序');
      expect(fake.readAllCount + fake.readCount, before,
          reason: '缓存已铺满，重载不应再产生通道读');
    } finally {
      direct?.index.close();
      _tryDelete(dir);
    }
  });
}
