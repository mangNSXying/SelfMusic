import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/local/syncable_settings.dart';
import 'package:selfmusic/utils/weight_feedback.dart';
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
  final dir = await Directory.systemTemp.createTemp('selfmusic_feedback_');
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

  tearDown(() => index.close());

  test('三项表现调权默认关，独立持久化', () {
    expect(settings.skipFeedbackTier, WeightFeedbackTier.off);
    expect(settings.completeFeedbackTier, WeightFeedbackTier.off);
    expect(settings.pointFeedbackTier, WeightFeedbackTier.off);

    settings.skipFeedbackTier = WeightFeedbackTier.weak;
    settings.completeFeedbackTier = WeightFeedbackTier.normal;
    settings.pointFeedbackTier = WeightFeedbackTier.strong;

    final reloaded = AppSettings(index);
    expect(reloaded.skipFeedbackTier, WeightFeedbackTier.weak);
    expect(reloaded.completeFeedbackTier, WeightFeedbackTier.normal);
    expect(reloaded.pointFeedbackTier, WeightFeedbackTier.strong);
  });

  test('非法存量值回退关，远端值校验并抑制回声', () {
    index.settingsSet(AppSettings.kSkipFeedbackTier, 'bogus');
    expect(AppSettings(index).skipFeedbackTier, WeightFeedbackTier.off);

    final changes = <String>[];
    settings.onLocalSettingChanged = (k, v) => changes.add('$k=$v');
    expect(settings.applyRemoteSetting('complete_feedback_tier', 'strong'),
        isTrue);
    expect(settings.completeFeedbackTier, WeightFeedbackTier.strong);
    expect(changes, isEmpty);
    expect(settings.applyRemoteSetting('point_feedback_tier', 'nope'), isFalse);
    expect(settings.pointFeedbackTier, WeightFeedbackTier.off);
  });

  test('进 knownKeys 与设置同步白名单', () {
    for (final k in [
      AppSettings.kSkipFeedbackTier,
      AppSettings.kCompleteFeedbackTier,
      AppSettings.kPointFeedbackTier,
    ]) {
      expect(AppSettings.knownKeys, contains(k), reason: k);
      expect(SyncableSettings.playbackKeys, contains(k), reason: k);
      expect(SyncableSettings.isSyncable(k), isTrue, reason: k);
    }
  });
}
