import 'dart:ffi';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/sources/webdav_direct_source.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/screens/settings/songs_section.dart';
import 'package:selfmusic/services/api_client.dart';
import 'package:selfmusic/utils/network_info.dart';
import 'package:selfmusic/widgets/single_choice_group.dart';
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

Future<LocalIndex> _openIndex() async {
  open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
  final dir = await Directory.systemTemp.createTemp('selfmusic_fallback_mode_');
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final index = LocalIndex();
  await index.open();
  return index;
}

void main() {
  test('备用源同步模式：四态存取与旧布尔映射', () async {
    final index = await _openIndex();
    final s = AppSettings(index);
    expect(s.fallbackBackupMode, FallbackBackupMode.off);
    expect(s.fallbackAutoRepair, isFalse);

    s.fallbackBackupMode = FallbackBackupMode.wifi;
    expect(index.settingsGet(AppSettings.kFallbackAutoRepair), 'wifi');
    expect(AppSettings(index).fallbackBackupMode, FallbackBackupMode.wifi);
    expect(s.fallbackAutoRepair, isTrue);

    s.fallbackBackupMode = FallbackBackupMode.server;
    expect(AppSettings(index).fallbackBackupMode, FallbackBackupMode.server);

    s.fallbackBackupMode = FallbackBackupMode.always;
    expect(index.settingsGet(AppSettings.kFallbackAutoRepair), '1');

    s.fallbackAutoRepair = false;
    expect(s.fallbackBackupMode, FallbackBackupMode.off);
    expect(index.settingsGet(AppSettings.kFallbackAutoRepair), '0');

    // 旧客户端写入的 '1'/'0' 兼容读取。
    index.settingsSet(AppSettings.kFallbackAutoRepair, '1');
    expect(AppSettings(index).fallbackBackupMode, FallbackBackupMode.always);
    index.settingsSet(AppSettings.kFallbackAutoRepair, '0');
    expect(AppSettings(index).fallbackBackupMode, FallbackBackupMode.off);
    index.close();
  });

  test('远程设置应用：支持四态并拒绝非法值', () async {
    final index = await _openIndex();
    final s = AppSettings(index);
    expect(
        s.applyRemoteSetting(AppSettings.kFallbackAutoRepair, 'wifi'), isTrue);
    expect(s.fallbackBackupMode, FallbackBackupMode.wifi);
    expect(s.applyRemoteSetting(AppSettings.kFallbackAutoRepair, 'server'),
        isTrue);
    expect(s.fallbackBackupMode, FallbackBackupMode.server);
    expect(s.applyRemoteSetting(AppSettings.kFallbackAutoRepair, '1'), isTrue);
    expect(s.fallbackBackupMode, FallbackBackupMode.always);
    expect(s.applyRemoteSetting(AppSettings.kFallbackAutoRepair, '0'), isTrue);
    expect(s.fallbackBackupMode, FallbackBackupMode.off);
    expect(s.applyRemoteSetting(AppSettings.kFallbackAutoRepair, 'bogus'),
        isFalse);
    expect(s.fallbackBackupMode, FallbackBackupMode.off);
    index.close();
  });

  test('WiFi 时：有线网卡也算满足，蜂窝/异常不算', () {
    expect(NetworkInfo.looksLikeWifiOrWired('wlan0'), isTrue);
    expect(NetworkInfo.looksLikeWifiOrWired('Wi-Fi'), isTrue);
    expect(NetworkInfo.looksLikeWifiOrWired('eth0'), isTrue);
    expect(NetworkInfo.looksLikeWifiOrWired('enp3s0'), isTrue);
    expect(NetworkInfo.looksLikeWifiOrWired('Ethernet 2'), isTrue);
    expect(NetworkInfo.looksLikeWifiOrWired('rmnet_data0'), isFalse);
    expect(NetworkInfo.looksLikeWifiOrWired('lo'), isFalse);
    expect(NetworkInfo.looksLikeWifiOrWired('tun0'), isFalse);
  });

  test('服务端备份目标头映射：X-Origin-* → X-Target-*', () {
    expect(
      backupTargetHeaders({
        'X-Origin-Auth': 'a',
        'X-Origin-Ssh': 'b',
        'X-Origin-Smb': 'c',
        'Other': 'd',
      }),
      {
        'X-Target-Auth': 'a',
        'X-Target-Ssh': 'b',
        'X-Target-Smb': 'c',
        'Other': 'd',
      },
    );
  });

  test('WebDAV 备用源 ignores 主源 sourceUrl，按备用 base 重建 origin', () {
    final song = Song(
      id: 1,
      sourceKey: 'webdav:main',
      title: 't',
      source: 'webdav',
      sourceRef: '/dav/a b.flac',
      fileSize: 1,
      sourceUrl: 'https://primary.example/dav/a%20b.flac',
      isDirect: true,
    );
    final primary = WebdavDirectSource(
      name: 'main',
      baseUrl: 'https://primary.example/dav',
      index: LocalIndex(),
    );
    final fallback = WebdavDirectSource(
      name: 'main',
      baseUrl: 'https://backup.example/dav',
      index: LocalIndex(),
      ignoreSongSourceUrl: true,
    );
    expect(primary.proxyOrigin(song), 'https://primary.example/dav/a%20b.flac');
    expect(fallback.proxyOrigin(song), 'https://backup.example/dav/a%20b.flac');
  });

  group('歌曲设置页备用源同步', () {
    late LocalIndex index;

    setUp(() async {
      index = await _openIndex();
    });

    tearDown(() async {
      await index.closeAndWait();
    });

    testWidgets('按规范使用内联单选组而非弹窗', (tester) async {
      final settings = AppSettings(index);
      final direct = DirectSourceManager()..settings = settings;
      final api = ApiClient(dio: Dio());

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
            Provider<ApiClient>.value(value: api),
          ],
          child: const MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(child: SongsSection()),
            ),
          ),
        ),
      );
      await tester.pump();

      final group = find.byType(SingleChoiceGroup<FallbackBackupMode>);
      expect(group, findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('settings-anchor:songs/备用源同步')),
        findsOneWidget,
      );
      for (final label in ['关闭', '由服务端', 'WiFi时', '随时']) {
        expect(find.descendant(of: group, matching: find.text(label)),
            findsOneWidget);
      }
      final serverOption =
          find.descendant(of: group, matching: find.text('由服务端'));
      await tester.ensureVisible(serverOption);
      await tester.pump();
      await tester.tap(serverOption);
      await tester.pump();
      expect(settings.fallbackBackupMode, FallbackBackupMode.server);
      expect(find.text('由服务端下载并写入备用源；服务端不可达则跳过'), findsOneWidget);
    });
  });
}
