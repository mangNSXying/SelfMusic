import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../platform/harmonyos/secure_storage_ohos.dart'
    show createSecureStorage;

/// 敏感凭据的统一存储（flutter_secure_storage），替代明文落盘（问题.md B1/B2）：
/// - WebDAV 密码：`webdav_pwd:<sourceKey>`（`sources.config` 不再含明文密码）
/// - SFTP 密码 / 私钥文本 / 私钥 passphrase：`sftp_pwd:<sourceKey>` /
///   `sftp_key:<sourceKey>` / `sftp_keypp:<sourceKey>`（同上，永不同步）
/// - SMB 密码：`smb_pwd:<sourceKey>`（同上，永不同步；用户名与密码双空即匿名）
/// - 配对密钥：`pairing_key`（`server_settings.json` 不再含明文密钥，仅存非敏感 baseUrl）
///
/// 构造可注入 [FlutterSecureStorage]，便于测试用 fake 替换；默认实例走
/// [createSecureStorage]（ohos 上绕过包前端，见 secure_storage_ohos.dart）。
class SecretStore {
  static const String pairingKeyId = 'pairing_key';
  static const String _webdavPwdPrefix = 'webdav_pwd:';
  static const String _sftpPwdPrefix = 'sftp_pwd:';
  static const String _sftpKeyPrefix = 'sftp_key:';
  static const String _sftpKeyPpPrefix = 'sftp_keypp:';
  static const String _smbPwdPrefix = 'smb_pwd:';

  final FlutterSecureStorage storage;

  SecretStore({FlutterSecureStorage? storage})
      : storage = storage ?? createSecureStorage();

  // ---------- 一次性读全量 + 内存缓存 ----------
  //
  // flutter_secure_storage 每次 read 都是一次平台通道 + KeyStore 解密
  // （冷启动首读实测 1~2s，见 main.dart 的顶格预热与 api_client 的
  // `_tokenCache`）。冷启动要问每个源的密码/私钥/备用槽位，串行 N 次
  // 通道往返会把首帧推迟到秒级。这里用一次 readAll 铺满缓存，之后逐源
  // 读取零通道开销；写/删同步更新缓存，保持「写完立刻读到新值」。
  //
  // 语义边界：
  // - 凭据只由本类写入 → 本类写入即更新缓存，不需要 TTL/失效定时器；
  // - primeAll 失败不阻断凭据读取：回退单 key storage.read（安全退化）；
  // - ohos 的 readAll 本身带单飞（OhosSecureStorage._ensureLoaded），
  //   在其上是零额外成本。

  /// `null` = 尚未加载；空 map = 已加载且无任何条目。
  Map<String, String?>? _cache;
  Future<Map<String, String>>? _loading;
  bool _primeFailed = false;

  /// readAll 超时（键盘解锁弹窗/系统 keyring 不可用）后本会话不再逐 key 重试：
  /// 否则每个源都会再等一个超时，启动链会被 N 个超时叠加拖慢。
  bool _readUnavailable = false;

  /// 一次性读全部凭据填满缓存。并发调用共享同一次 readAll（单飞）。
  ///
  /// 失败只记 `_primeFailed`，不抛出——由 [_read] 回退单 key 读取。
  Future<void> primeAll() async {
    if (_cache != null || _primeFailed) return;
    final inflight = _loading;
    if (inflight != null) {
      await inflight;
      return;
    }
    final f = storage.readAll();
    _loading = f;
    try {
      _cache = Map<String, String?>.of(await f);
    } catch (e) {
      _primeFailed = true;
      if (e is TimeoutException) _readUnavailable = true;
      debugPrint('[secret-store] 凭据预热失败，按无凭据继续: $e');
    } finally {
      // 块体：箭头体会把 setter 返回值当 Future 链进去（见 api_client 同类注释）。
      _loading = null;
    }
  }

  /// 读单个键：缓存命中直接用；未加载先 primeAll；缓存层不可用回退单 key。
  Future<String?> _read(String key) async {
    final cached = _cache;
    if (cached != null) return cached[key];
    if (_readUnavailable) return null;
    await primeAll();
    final after = _cache;
    if (after != null) return after[key];
    if (_readUnavailable) return null;
    try {
      return await storage.read(key: key);
    } catch (e) {
      if (e is TimeoutException) _readUnavailable = true;
      debugPrint('[secret-store] 读取凭据失败，按缺失处理: $e');
      return null;
    }
  }

  void _cachePut(String key, String? value) => _cache?[key] = value;

  void _cacheRemove(String key) => _cache?.remove(key);

  String _webdavKey(String sourceKey) => '$_webdavPwdPrefix$sourceKey';

  Future<String?> webdavPassword(String sourceKey) =>
      _read(_webdavKey(sourceKey));

  /// 写密码；空串/不含内容即删除该键。
  Future<void> setWebdavPassword(String sourceKey, String? password) async {
    await _writeOrDelete(_webdavKey(sourceKey), password);
  }

  /// 空值写键的统一规则：空即删。
  ///
  /// 注意调用方语义：编辑弹窗若把“没读到旧密码”当成“用户清空了密码”，
  /// 会把本来可用的凭据删掉。写入口前应先确认这是用户的真实意图
  /// （见 [DirectSourceManager.updateSource] 的 keepPassword 处理）。
  Future<void> _writeOrDelete(String key, String? value) async {
    final v = (value ?? '').trim();
    if (v.isEmpty) {
      _cacheRemove(key);
      await storage.delete(key: key);
    } else {
      _cachePut(key, v);
      await storage.write(key: key, value: v);
    }
  }

  /// 源改名（key 变化）时迁移 WebDAV 密码键，并清理旧键。
  Future<void> migrateWebdav(String oldKey, String newKey) async {
    if (oldKey == newKey) return;
    final v = await webdavPassword(oldKey);
    if (v != null && v.isNotEmpty) {
      await setWebdavPassword(newKey, v);
    }
    await deleteWebdav(oldKey);
  }

  Future<void> deleteWebdav(String sourceKey) async {
    _cacheRemove(_webdavKey(sourceKey));
    await storage.delete(key: _webdavKey(sourceKey));
  }

  String _sftpKey(String prefix, String sourceKey) => '$prefix$sourceKey';

  Future<String?> sftpPassword(String sourceKey) =>
      _read(_sftpKey(_sftpPwdPrefix, sourceKey));

  Future<String?> sftpKeyPem(String sourceKey) =>
      _read(_sftpKey(_sftpKeyPrefix, sourceKey));

  Future<String?> sftpKeyPassphrase(String sourceKey) =>
      _read(_sftpKey(_sftpKeyPpPrefix, sourceKey));

  /// 写 SFTP 三件套（空即删键）；调用方按认证方式只传对应项。
  Future<void> setSftpSecrets(String sourceKey,
      {String? password, String? keyPem, String? passphrase}) async {
    await _setOrDelete(
        _sftpKey(_sftpPwdPrefix, sourceKey), password?.trim());
    await _setOrDelete(_sftpKey(_sftpKeyPrefix, sourceKey), keyPem?.trim());
    await _setOrDelete(
        _sftpKey(_sftpKeyPpPrefix, sourceKey), passphrase?.trim());
  }

  Future<void> _setOrDelete(String key, String? v) async {
    if (v == null || v.isEmpty) {
      _cacheRemove(key);
      await storage.delete(key: key);
    } else {
      _cachePut(key, v);
      await storage.write(key: key, value: v);
    }
  }

  /// 源改名（key 变化）时迁移 SFTP 三件套，并清理旧键。
  Future<void> migrateSftp(String oldKey, String newKey) async {
    if (oldKey == newKey) return;
    final triples = [
      _sftpPwdPrefix,
      _sftpKeyPrefix,
      _sftpKeyPpPrefix,
    ];
    // 三项互不依赖：并发读/写/删，减少改名时的通道往返。
    await Future.wait(triples.map((prefix) async {
      final v = await _read(_sftpKey(prefix, oldKey));
      if (v != null && v.isNotEmpty) {
        await _setOrDelete(_sftpKey(prefix, newKey), v);
      }
      await _setOrDelete(_sftpKey(prefix, oldKey), null);
    }));
  }

  Future<void> deleteSftp(String sourceKey) async {
    for (final prefix in const [
      _sftpPwdPrefix,
      _sftpKeyPrefix,
      _sftpKeyPpPrefix,
    ]) {
      _cacheRemove(_sftpKey(prefix, sourceKey));
    }
    await storage.delete(key: _sftpKey(_sftpPwdPrefix, sourceKey));
    await storage.delete(key: _sftpKey(_sftpKeyPrefix, sourceKey));
    await storage.delete(key: _sftpKey(_sftpKeyPpPrefix, sourceKey));
  }

  String _smbKey(String sourceKey) => '$_smbPwdPrefix$sourceKey';

  /// SMB 密码；空串/不含内容即删除该键（匿名源不存）。
  Future<String?> smbPassword(String sourceKey) =>
      _read(_smbKey(sourceKey));

  Future<void> setSmbPassword(String sourceKey, String? password) async {
    final key = _smbKey(sourceKey);
    final v = (password ?? '').trim();
    if (v.isEmpty) {
      _cacheRemove(key);
      await storage.delete(key: key);
    } else {
      _cachePut(key, v);
      await storage.write(key: key, value: v);
    }
  }

  /// 源改名（key 变化）时迁移 SMB 密码键，并清理旧键。
  Future<void> migrateSmb(String oldKey, String newKey) async {
    if (oldKey == newKey) return;
    final v = await smbPassword(oldKey);
    if (v != null && v.isNotEmpty) {
      await setSmbPassword(newKey, v);
    }
    await deleteSmb(oldKey);
  }

  Future<void> deleteSmb(String sourceKey) async {
    _cacheRemove(_smbKey(sourceKey));
    await storage.delete(key: _smbKey(sourceKey));
  }

  // ---------- 备用源槽位（`#fb0` / `#fb1` 后缀；与主槽位隔离） ----------

  String _slotKey(String sourceKey, int slot) => '$sourceKey#fb$slot';

  Future<String?> webdavPasswordFb(String sourceKey, int slot) =>
      webdavPassword(_slotKey(sourceKey, slot));
  Future<void> setWebdavPasswordFb(
          String sourceKey, int slot, String? password) =>
      setWebdavPassword(_slotKey(sourceKey, slot), password);
  Future<void> migrateWebdavFb(
          String oldKey, String newKey, int slot) =>
      migrateWebdav(_slotKey(oldKey, slot), _slotKey(newKey, slot));
  Future<void> deleteWebdavFb(String sourceKey, int slot) =>
      deleteWebdav(_slotKey(sourceKey, slot));

  Future<String?> sftpPasswordFb(String sourceKey, int slot) =>
      sftpPassword(_slotKey(sourceKey, slot));
  Future<String?> sftpKeyPemFb(String sourceKey, int slot) =>
      sftpKeyPem(_slotKey(sourceKey, slot));
  Future<String?> sftpKeyPassphraseFb(String sourceKey, int slot) =>
      sftpKeyPassphrase(_slotKey(sourceKey, slot));
  Future<void> setSftpSecretsFb(String sourceKey, int slot,
          {String? password, String? keyPem, String? passphrase}) =>
      setSftpSecrets(_slotKey(sourceKey, slot),
          password: password, keyPem: keyPem, passphrase: passphrase);
  Future<void> migrateSftpFb(String oldKey, String newKey, int slot) =>
      migrateSftp(_slotKey(oldKey, slot), _slotKey(newKey, slot));
  Future<void> deleteSftpFb(String sourceKey, int slot) =>
      deleteSftp(_slotKey(sourceKey, slot));

  Future<String?> smbPasswordFb(String sourceKey, int slot) =>
      smbPassword(_slotKey(sourceKey, slot));
  Future<void> setSmbPasswordFb(
          String sourceKey, int slot, String? password) =>
      setSmbPassword(_slotKey(sourceKey, slot), password);
  Future<void> migrateSmbFb(String oldKey, String newKey, int slot) =>
      migrateSmb(_slotKey(oldKey, slot), _slotKey(newKey, slot));
  Future<void> deleteSmbFb(String sourceKey, int slot) =>
      deleteSmb(_slotKey(sourceKey, slot));

  Future<String?> pairingKey() => _read(pairingKeyId);

  Future<void> setPairingKey(String? key) async {
    final v = (key ?? '').trim();
    if (v.isEmpty) {
      _cacheRemove(pairingKeyId);
      await storage.delete(key: pairingKeyId);
    } else {
      _cachePut(pairingKeyId, v);
      await storage.write(key: pairingKeyId, value: v);
    }
  }
}