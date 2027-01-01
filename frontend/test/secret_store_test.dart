import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/platform/harmonyos/secure_storage_ohos.dart';
import 'package:selfmusic/services/secret_store.dart';

/// 内存版 fake：替换平台通道，覆盖 read/write/delete 即可（其余命名参数忽略）。
class _FakeStorage extends FlutterSecureStorage {
  final Map<String, String> store = {};
  int readCount = 0;
  int readAllCount = 0;

  /// 置 true 时 readAll 抛错，用于验证缓存层的安全退化路径。
  bool failReadAll = false;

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
    if (failReadAll) throw StateError('readAll 不可用');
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

void main() {
  test('SecretStore：WebDAV 密码 roundtrip / 空值清除 / 删除', () async {
    final fake = _FakeStorage();
    final store = SecretStore(storage: fake);

    expect(await store.webdavPassword('webdav:NAS'), isNull);

    await store.setWebdavPassword('webdav:NAS', 's3cret');
    expect(await store.webdavPassword('webdav:NAS'), 's3cret');
    // 不同源互不串扰。
    expect(await store.webdavPassword('webdav:Other'), isNull);

    await store.setWebdavPassword('webdav:NAS', '   ');
    expect(await store.webdavPassword('webdav:NAS'), isNull);
    expect(fake.store.containsKey('webdav_pwd:webdav:NAS'), isFalse);

    await store.setWebdavPassword('webdav:NAS', 'again');
    await store.deleteWebdav('webdav:NAS');
    expect(await store.webdavPassword('webdav:NAS'), isNull);
  });

  test('SecretStore：源改名迁移旧键并清理', () async {
    final store = SecretStore(storage: _FakeStorage());
    await store.setWebdavPassword('webdav:NAS', 'pwd');

    await store.migrateWebdav('webdav:NAS', 'webdav:新NAS');
    expect(await store.webdavPassword('webdav:新NAS'), 'pwd');
    expect(await store.webdavPassword('webdav:NAS'), isNull);

    // 同键 no-op，不丢数据。
    await store.migrateWebdav('webdav:新NAS', 'webdav:新NAS');
    expect(await store.webdavPassword('webdav:新NAS'), 'pwd');
  });

  test('SecretStore：配对密钥 roundtrip / 清除', () async {
    final fake = _FakeStorage();
    final store = SecretStore(storage: fake);
    expect(await store.pairingKey(), isNull);

    await store.setPairingKey('abc-123');
    expect(await store.pairingKey(), 'abc-123');

    await store.setPairingKey('');
    expect(await store.pairingKey(), isNull);
    expect(fake.store.containsKey(SecretStore.pairingKeyId), isFalse);
  });

  test('SecretStore：primeAll 后多次读只走一次 readAll', () async {
    final fake = _FakeStorage();
    fake.store['webdav_pwd:webdav:NAS'] = 'pwd';
    fake.store['smb_pwd:smb:NAS'] = 'smb';
    fake.store['sftp_pwd:sftp:NAS'] = 'sftp';
    final store = SecretStore(storage: fake);

    await store.primeAll();
    expect(await store.webdavPassword('webdav:NAS'), 'pwd');
    expect(await store.smbPassword('smb:NAS'), 'smb');
    expect(await store.sftpPassword('sftp:NAS'), 'sftp');
    expect(await store.sftpKeyPem('sftp:NAS'), isNull);

    expect(fake.readAllCount, 1);
    expect(fake.readCount, 0, reason: '缓存命中后不得再走单 key 通道读');
  });

  test('SecretStore：未显式 primeAll 时，首次读自动铺缓存', () async {
    final fake = _FakeStorage();
    fake.store['webdav_pwd:webdav:NAS'] = 'pwd';
    final store = SecretStore(storage: fake);

    expect(await store.webdavPassword('webdav:NAS'), 'pwd');
    expect(await store.smbPassword('smb:NAS'), isNull);

    expect(fake.readAllCount, 1);
    expect(fake.readCount, 0);
  });

  test('SecretStore：写后读立即生效（缓存与磁盘同步更新）', () async {
    final fake = _FakeStorage();
    final store = SecretStore(storage: fake);
    await store.primeAll();

    await store.setWebdavPassword('webdav:NAS', 'new');
    expect(await store.webdavPassword('webdav:NAS'), 'new');
    expect(fake.store['webdav_pwd:webdav:NAS'], 'new');

    // 空值 = 删除，缓存同样清除。
    await store.setWebdavPassword('webdav:NAS', '');
    expect(await store.webdavPassword('webdav:NAS'), isNull);

    // 写入不得退回单 key 通道读。
    expect(fake.readCount, 0);
    expect(fake.readAllCount, 1);
  });

  test('SecretStore：改名迁移读写缓存一致（含 SFTP 三件套）', () async {
    final fake = _FakeStorage();
    final store = SecretStore(storage: fake);
    await store.primeAll();

    await store.setWebdavPassword('webdav:NAS', 'pwd');
    await store.migrateWebdav('webdav:NAS', 'webdav:新NAS');
    expect(await store.webdavPassword('webdav:新NAS'), 'pwd');
    expect(await store.webdavPassword('webdav:NAS'), isNull);
    expect(fake.store['webdav_pwd:webdav:新NAS'], 'pwd');
    expect(fake.store.containsKey('webdav_pwd:webdav:NAS'), isFalse);

    await store.setSftpSecrets('sftp:NAS', password: 'p', keyPem: 'k');
    await store.migrateSftp('sftp:NAS', 'sftp:新NAS');
    expect(await store.sftpPassword('sftp:新NAS'), 'p');
    expect(await store.sftpKeyPem('sftp:新NAS'), 'k');
    expect(await store.sftpPassword('sftp:NAS'), isNull);

    expect(fake.readCount, 0);
  });

  test('SecretStore：readAll 失败时回退单 key 读，凭据不丢', () async {
    final fake = _FakeStorage();
    fake.store['webdav_pwd:webdav:NAS'] = 'pwd';
    fake.failReadAll = true;
    final store = SecretStore(storage: fake);

    expect(await store.webdavPassword('webdav:NAS'), 'pwd');
    expect(await store.smbPassword('smb:NAS'), isNull);
    expect(fake.readCount, 2, reason: '缓存不可用时每次读回退单 key');
  });

  test('SecretStore：readAll 超时后按无凭据继续，不再逐 key 重试', () async {
    final fake = _HangingStorage();
    final store = SecretStore(
      storage: TimeoutFlutterSecureStorage(
        fake,
        readTimeout: const Duration(milliseconds: 10),
        writeTimeout: const Duration(milliseconds: 10),
      ),
    );

    await store.primeAll();
    expect(await store.webdavPassword('webdav:NAS'), isNull);
    expect(fake.readCount, 0, reason: '超时表示 keyring 不可用，不再逐 key 等超时');
  });

  test('TimeoutFlutterSecureStorage：读取超时抛 TimeoutException', () async {
    final storage = TimeoutFlutterSecureStorage(
      _HangingStorage(),
      readTimeout: const Duration(milliseconds: 10),
      writeTimeout: const Duration(milliseconds: 10),
    );
    await expectLater(
      storage.read(key: 'k'),
      throwsA(isA<TimeoutException>()),
    );
  });
}

/// 永不回包的底层存储（模拟 libsecret 等待解锁 keyring）。
class _HangingStorage extends _FakeStorage {
  @override
  Future<String?> read({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) => Completer<String?>().future;

  @override
  Future<Map<String, String>> readAll({
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) => Completer<Map<String, String>>().future;
}