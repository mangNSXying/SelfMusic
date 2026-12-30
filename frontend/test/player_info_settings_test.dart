import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/local/syncable_settings.dart';
import 'package:selfmusic/utils/player_info_fields.dart';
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
  final dir = await Directory.systemTemp.createTemp('selfmusic_playerinfo_');
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final index = LocalIndex();
  await index.open();
  return index;
}

List<String> _listOf(String? raw) =>
    (jsonDecode(raw!) as List).cast<String>().toList();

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

  Future<(LocalIndex, AppSettings)> settingsWith(
      Map<String, String> initial) async {
    final idx = await _openIndex();
    addTearDown(idx.close);
    initial.forEach(idx.settingsSet);
    return (idx, AppSettings(idx));
  }

  test('默认配置为 5 项并写入新键；新旧键均在 knownKeys 与同步白名单', () {
    expect(settings.playerInfoBarItems, PlayerInfoFields.defaultIds);
    expect(settings.playerShowWeight, isTrue);
    expect(index.settingsGet(AppSettings.kPlayerInfoBarItems), isNotNull);
    expect(
      _listOf(index.settingsGet(AppSettings.kPlayerInfoBarItems)),
      PlayerInfoFields.defaultIds,
    );
    expect(AppSettings.knownKeys, contains(AppSettings.kPlayerInfoBarItems));
    expect(AppSettings.knownKeys, contains(AppSettings.kPlayerShowWeight));
    expect(
        SyncableSettings.isSyncable(AppSettings.kPlayerInfoBarItems), isTrue);
    expect(SyncableSettings.isSyncable(AppSettings.kPlayerShowWeight), isTrue);
  });

  test('旧开关为关时迁移为不含权重的 4 项默认', () async {
    final (idx, s) = await settingsWith({AppSettings.kPlayerShowWeight: '0'});
    expect(s.playerInfoBarItems, PlayerInfoFields.defaultWithoutWeightIds);
    expect(s.playerInfoBarItems, ['sourceName', 'format', 'quality', 'line']);
    expect(s.playerShowWeight, isFalse);
    expect(
      _listOf(idx.settingsGet(AppSettings.kPlayerInfoBarItems)),
      PlayerInfoFields.defaultWithoutWeightIds,
    );
    expect(idx.settingsGet(AppSettings.kPlayerShowWeight), '0');
  });

  test('旧开关为开或缺失时迁移为 5 项默认', () async {
    final (_, on) = await settingsWith({AppSettings.kPlayerShowWeight: '1'});
    expect(on.playerInfoBarItems, PlayerInfoFields.defaultIds);
    expect(on.playerShowWeight, isTrue);

    final (_, empty) = await settingsWith({});
    expect(empty.playerInfoBarItems, PlayerInfoFields.defaultIds);
    expect(empty.playerShowWeight, isTrue);
  });

  test('新键缺失时回退读取旧开关，重新构造时再补写迁移结果', () async {
    final (idx, s) = await settingsWith({AppSettings.kPlayerShowWeight: '0'});
    await idx
        .settingsImport(const {}, clearKeys: [AppSettings.kPlayerInfoBarItems]);
    expect(idx.settingsGet(AppSettings.kPlayerInfoBarItems), isNull);
    expect(s.playerInfoBarItems, PlayerInfoFields.defaultWithoutWeightIds);
    expect(s.playerShowWeight, isFalse);

    final migrated = AppSettings(idx);
    expect(
        migrated.playerInfoBarItems, PlayerInfoFields.defaultWithoutWeightIds);
    expect(idx.settingsGet(AppSettings.kPlayerInfoBarItems), isNotNull);
  });

  test('新键存在时以新键为准', () async {
    final (_, s) = await settingsWith({
      AppSettings.kPlayerShowWeight: '0',
      AppSettings.kPlayerInfoBarItems: '["album","bad","format","format"]',
    });
    expect(s.playerInfoBarItems, ['album', 'format']);
    expect(s.playerShowWeight, isFalse);
  });

  test('写入新键会清洗、持久化并镜像旧键', () {
    final rawUpdates = <String, String>{};
    final changes = <String>[];
    index.settingsSet(AppSettings.kPlayerShowWeight, '0');
    settings.onLocalSettingChanged = (key, value) {
      changes.add('$key=$value');
      rawUpdates[key] = value;
    };

    settings.playerInfoBarItems = [
      'weight',
      'format',
      'bad',
      'format',
      'album',
      'year',
      'duration',
      'size',
    ];
    const expected = [
      'weight',
      'format',
      'album',
      'year',
      'duration',
      'size',
    ];
    expect(settings.playerInfoBarItems, expected);
    expect(
        _listOf(index.settingsGet(AppSettings.kPlayerInfoBarItems)), expected);
    expect(index.settingsGet(AppSettings.kPlayerShowWeight), '1');
    expect(settings.playerShowWeight, isTrue);
    expect(changes, [
      'player_info_bar_items=${jsonEncode(expected)}',
      'player_show_weight=1',
    ]);
    expect(rawUpdates[AppSettings.kPlayerInfoBarItems], jsonEncode(expected));
    expect(rawUpdates[AppSettings.kPlayerShowWeight], '1');

    changes.clear();
    settings.playerInfoBarItems = ['duration', 'format'];
    expect(settings.playerInfoBarItems, ['duration', 'format']);
    expect(index.settingsGet(AppSettings.kPlayerShowWeight), '0');
    expect(settings.playerShowWeight, isFalse);
    expect(changes, [
      'player_info_bar_items=${jsonEncode(['duration', 'format'])}',
      'player_show_weight=0',
    ]);

    changes.clear();
    settings.playerInfoBarItems = const [];
    expect(settings.playerInfoBarItems, PlayerInfoFields.defaultIds);
    expect(index.settingsGet(AppSettings.kPlayerShowWeight), '1');
    expect(settings.playerShowWeight, isTrue);
  });

  test('旧开关读写兼容：增减权重项并遵守数量约束', () {
    settings.playerShowWeight = false;
    expect(
        settings.playerInfoBarItems, PlayerInfoFields.defaultWithoutWeightIds);
    expect(settings.playerShowWeight, isFalse);
    expect(index.settingsGet(AppSettings.kPlayerShowWeight), '0');

    settings.playerShowWeight = true;
    expect(settings.playerInfoBarItems, PlayerInfoFields.defaultIds);
    expect(settings.playerShowWeight, isTrue);
    expect(index.settingsGet(AppSettings.kPlayerShowWeight), '1');

    // 仅剩权重时关闭旧开关：至少保留 1 项且不含权重。
    settings.playerInfoBarItems = ['weight'];
    settings.playerShowWeight = false;
    expect(settings.playerInfoBarItems, ['sourceName']);
    expect(settings.playerShowWeight, isFalse);

    // 已选满 6 项时无法再加入权重，旧键按当前配置镜像为不含权重。
    settings.playerInfoBarItems = [
      'sourceName',
      'sourceType',
      'format',
      'quality',
      'line',
      'duration',
    ];
    settings.playerShowWeight = true;
    expect(settings.playerInfoBarItems, [
      'sourceName',
      'sourceType',
      'format',
      'quality',
      'line',
      'duration',
    ]);
    expect(settings.playerShowWeight, isFalse);
    expect(index.settingsGet(AppSettings.kPlayerShowWeight), '0');
  });

  test('远端应用新键：校验、清洗、镜像旧键且不回声', () {
    final changes = <String>[];
    settings.onLocalSettingChanged = (key, value) => changes.add('$key=$value');

    expect(
      settings.applyRemoteSetting(AppSettings.kPlayerInfoBarItems,
          '["weight","format","bad","format"]'),
      isTrue,
    );
    expect(settings.playerInfoBarItems, ['weight', 'format']);
    expect(index.settingsGet(AppSettings.kPlayerShowWeight), '1');
    expect(
      _listOf(index.settingsGet(AppSettings.kPlayerInfoBarItems)),
      ['weight', 'format'],
    );
    expect(changes, isEmpty);

    expect(
      settings.applyRemoteSetting(
          AppSettings.kPlayerInfoBarItems, '["format","album"]'),
      isTrue,
    );
    expect(settings.playerInfoBarItems, ['format', 'album']);
    expect(index.settingsGet(AppSettings.kPlayerShowWeight), '0');
    expect(changes, isEmpty);

    for (final invalid in ['not-json', '{}', '["format",1]']) {
      expect(
        settings.applyRemoteSetting(AppSettings.kPlayerInfoBarItems, invalid),
        isFalse,
        reason: invalid,
      );
      expect(settings.playerInfoBarItems, ['format', 'album']);
    }

    // 与当前持久化值相同：不算变化。
    expect(
      settings.applyRemoteSetting(
          AppSettings.kPlayerInfoBarItems, '["format","album"]'),
      isFalse,
    );
  });

  test('远端应用旧键仍兼容，并同步更新新配置', () {
    final changes = <String>[];
    settings.onLocalSettingChanged = (key, value) => changes.add('$key=$value');

    expect(settings.applyRemoteSetting(AppSettings.kPlayerShowWeight, '0'),
        isTrue);
    expect(settings.playerShowWeight, isFalse);
    expect(
        settings.playerInfoBarItems, PlayerInfoFields.defaultWithoutWeightIds);
    expect(changes, isEmpty);

    expect(settings.applyRemoteSetting(AppSettings.kPlayerShowWeight, '1'),
        isTrue);
    expect(settings.playerShowWeight, isTrue);
    expect(settings.playerInfoBarItems, PlayerInfoFields.defaultIds);
    expect(changes, isEmpty);
  });
}
