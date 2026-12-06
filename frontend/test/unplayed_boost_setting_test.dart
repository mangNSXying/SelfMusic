import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/local/syncable_settings.dart';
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
  final dir = await Directory.systemTemp.createTemp('selfmusic_unplayed_');
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final index = LocalIndex();
  await index.open();
  return index;
}

void main() {
  late LocalIndex index;
  late AppSettings settings;

  setUp(() async {
    index = await _openIndex();
    settings = AppSettings(index);
  });

  tearDown(() {
    index.close();
  });

  group('未播增益设置项', () {
    test('默认 1.0（不启用），有效域 [1.0, 1.5]', () {
      expect(settings.unplayedWeightBoost, 1.0, reason: '默认不启用');

      settings.unplayedWeightBoost = 1.25;
      expect(settings.unplayedWeightBoost, closeTo(1.25, 1e-9));
      expect(AppSettings(index).unplayedWeightBoost, closeTo(1.25, 1e-9),
          reason: '写入后新实例重读一致');

      // 上下越界都钳制到最近边界（写侧）。
      settings.unplayedWeightBoost = 2.0;
      expect(settings.unplayedWeightBoost, 1.5);
      settings.unplayedWeightBoost = 0.8;
      expect(settings.unplayedWeightBoost, 1.0);
    });

    test('非法存量值读取时回退 1.0，不抛异常', () {
      index.settingsSet(AppSettings.kUnplayedWeightBoost, 'abc');
      expect(AppSettings(index).unplayedWeightBoost, 1.0);
      index.settingsSet(AppSettings.kUnplayedWeightBoost, '');
      expect(AppSettings(index).unplayedWeightBoost, 1.0);
      // 越界存量值读取时被钳回有效域。
      index.settingsSet(AppSettings.kUnplayedWeightBoost, '9.9');
      expect(AppSettings(index).unplayedWeightBoost, 1.5);
    });

    test('进 knownKeys（随备份导出/导入）且进设置同步白名单', () {
      expect(AppSettings.knownKeys,
          contains(AppSettings.kUnplayedWeightBoost));
      expect(SyncableSettings.playbackKeys, contains('unplayed_weight_boost'));
      expect(SyncableSettings.isSyncable('unplayed_weight_boost'), isTrue);
    });

    test('本地写入触发同步回调，远端应用抑制回声且钳制越界值', () {
      final changes = <String>[];
      settings.onLocalSettingChanged = (key, value) => changes.add('$key=$value');

      settings.unplayedWeightBoost = 1.3;
      expect(changes, ['unplayed_weight_boost=1.3']);

      changes.clear();
      // 远端值同样走钳制；写入不再回声。
      expect(settings.applyRemoteSetting('unplayed_weight_boost', '1.45'), isTrue);
      expect(settings.unplayedWeightBoost, closeTo(1.45, 1e-9));
      expect(changes, isEmpty, reason: '远端应用必须抑制回声');

      // 非法远端值直接拒绝，保持原值。
      expect(settings.applyRemoteSetting('unplayed_weight_boost', 'x'), isFalse);
      expect(settings.unplayedWeightBoost, closeTo(1.45, 1e-9));
    });
  });
}
