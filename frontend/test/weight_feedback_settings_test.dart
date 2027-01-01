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
  } catch (_) {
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

  test('三项表现调权默认启用正常预设，独立持久化', () {
    for (final kind in WeightFeedbackRuleKind.values) {
      final rule = settings.feedbackRule(kind);
      expect(rule.enabled, isTrue);
      expect(rule.steps,
          WeightFeedback.presetSteps(kind, WeightFeedbackTier.normal));
    }

    final skip = WeightFeedback.presetRule(
        WeightFeedbackRuleKind.skip, WeightFeedbackTier.weak);
    final complete = WeightFeedback.presetRule(
        WeightFeedbackRuleKind.complete, WeightFeedbackTier.normal);
    final point = WeightFeedback.presetRule(
        WeightFeedbackRuleKind.point, WeightFeedbackTier.strong);
    settings.setFeedbackRule(skip);
    settings.setFeedbackRule(complete);
    settings.setFeedbackRule(point);

    final reloaded = AppSettings(index);
    expect(reloaded.feedbackRule(WeightFeedbackRuleKind.skip).enabled, isTrue);
    expect(
      WeightFeedback.matchingPresetTier(WeightFeedbackRuleKind.skip,
          reloaded.feedbackRule(WeightFeedbackRuleKind.skip).steps),
      WeightFeedbackTier.weak,
    );
    expect(
      WeightFeedback.matchingPresetTier(WeightFeedbackRuleKind.complete,
          reloaded.feedbackRule(WeightFeedbackRuleKind.complete).steps),
      WeightFeedbackTier.normal,
    );
    expect(
      WeightFeedback.matchingPresetTier(WeightFeedbackRuleKind.point,
          reloaded.feedbackRule(WeightFeedbackRuleKind.point).steps),
      WeightFeedbackTier.strong,
    );
  });

  test('自定义规则写新键 JSON，旧档位键镜像为 off', () {
    const custom = WeightFeedbackRule(
      kind: WeightFeedbackRuleKind.skip,
      enabled: true,
      steps: [
        WeightFeedbackStep(at: 55, gain: 0.72, cap: 0.88),
      ],
    );
    settings.setFeedbackRule(custom);

    expect(index.settingsGet(AppSettings.kSkipFeedbackRule), isNotNull);
    expect(index.settingsGet(AppSettings.kSkipFeedbackTier),
        WeightFeedbackTier.off.name);

    final roundtrip =
        AppSettings(index).feedbackRule(WeightFeedbackRuleKind.skip);
    expect(roundtrip.enabled, isTrue);
    expect(roundtrip.steps, hasLength(1));
    expect(roundtrip.steps.single.at, 55);
    expect(roundtrip.steps.single.gain, closeTo(0.72, 1e-9));
    expect(roundtrip.steps.single.cap, closeTo(0.88, 1e-9));
  });

  test('预设规则写新键并把旧档位键镜像为预设名', () {
    settings.setFeedbackRule(WeightFeedback.presetRule(
        WeightFeedbackRuleKind.complete, WeightFeedbackTier.strong));
    expect(index.settingsGet(AppSettings.kCompleteFeedbackTier),
        WeightFeedbackTier.strong.name);

    settings.setFeedbackRule(WeightFeedback.presetRule(
        WeightFeedbackRuleKind.complete, WeightFeedbackTier.off));
    expect(index.settingsGet(AppSettings.kCompleteFeedbackTier),
        WeightFeedbackTier.off.name);
  });

  test('旧档位键作为迁移源：新键缺失时回退为对应预设', () {
    index.settingsSet(
        AppSettings.kSkipFeedbackTier, WeightFeedbackTier.weak.name);
    index.settingsSet(
        AppSettings.kPointFeedbackTier, WeightFeedbackTier.strong.name);
    index.settingsSet(
        AppSettings.kCompleteFeedbackTier, WeightFeedbackTier.off.name);

    final skip = AppSettings(index).feedbackRule(WeightFeedbackRuleKind.skip);
    expect(skip.enabled, isTrue);
    expect(
        skip.steps,
        WeightFeedback.presetSteps(
            WeightFeedbackRuleKind.skip, WeightFeedbackTier.weak));

    final point = AppSettings(index).feedbackRule(WeightFeedbackRuleKind.point);
    expect(point.enabled, isTrue);
    expect(
        point.steps,
        WeightFeedback.presetSteps(
            WeightFeedbackRuleKind.point, WeightFeedbackTier.strong));

    final complete =
        AppSettings(index).feedbackRule(WeightFeedbackRuleKind.complete);
    expect(complete.enabled, isFalse);
    expect(
        complete.steps,
        WeightFeedback.presetSteps(
            WeightFeedbackRuleKind.complete, WeightFeedbackTier.normal));
  });

  test('新键损坏时回退旧键，无有效存量回退正常预设', () {
    index.settingsSet(AppSettings.kSkipFeedbackRule, '{not-json');
    index.settingsSet(AppSettings.kCompleteFeedbackRule, 'bogus');
    index.settingsSet(
        AppSettings.kPointFeedbackTier, WeightFeedbackTier.weak.name);
    index.settingsSet(AppSettings.kPointFeedbackRule, '[]');

    final skip =
        AppSettings(index).feedbackRule(WeightFeedbackRuleKind.skip);
    expect(skip.enabled, isTrue);
    expect(skip.steps,
        WeightFeedback.presetSteps(WeightFeedbackRuleKind.skip, WeightFeedbackTier.normal));
    final complete =
        AppSettings(index).feedbackRule(WeightFeedbackRuleKind.complete);
    expect(complete.enabled, isTrue);
    expect(
        complete.steps,
        WeightFeedback.presetSteps(
            WeightFeedbackRuleKind.complete, WeightFeedbackTier.normal));
    expect(
      WeightFeedback.matchingPresetTier(WeightFeedbackRuleKind.point,
          AppSettings(index).feedbackRule(WeightFeedbackRuleKind.point).steps),
      WeightFeedbackTier.weak,
    );
  });

  test('远端应用：新键校验并抑制回声，旧键仅在新键缺失时接收', () {
    final changes = <String>[];
    settings.onLocalSettingChanged = (k, v) => changes.add('$k=$v');

    const remote = WeightFeedbackRule(
      kind: WeightFeedbackRuleKind.point,
      enabled: true,
      steps: [WeightFeedbackStep(at: 40, gain: 1.22)],
    );
    expect(
      settings.applyRemoteSetting(
          AppSettings.kPointFeedbackRule, WeightFeedback.encodeRule(remote)),
      isTrue,
    );
    expect(settings.feedbackRule(WeightFeedbackRuleKind.point).enabled, isTrue);
    expect(
      settings.applyRemoteSetting(AppSettings.kPointFeedbackRule, '{"x":1}'),
      isFalse,
    );
    expect(
      settings.applyRemoteSetting(AppSettings.kPointFeedbackRule,
          '{"enabled":true,"steps":[{"at":"bad","gain":1.1}]}'),
      isFalse,
    );
    expect(changes, isEmpty, reason: '远端应用不得回推');

    // 新键已存在时旧档位键不覆盖新配置，也不视为本地变更。
    expect(
        settings.applyRemoteSetting(
            AppSettings.kPointFeedbackTier, WeightFeedbackTier.strong.name),
        isFalse);
    expect(
      WeightFeedback.matchingPresetTier(WeightFeedbackRuleKind.point,
          settings.feedbackRule(WeightFeedbackRuleKind.point).steps),
      isNull,
    );

    // 新键缺失时可接收旧档位键（迁移）。
    expect(
        settings.applyRemoteSetting(
            AppSettings.kSkipFeedbackTier, WeightFeedbackTier.strong.name),
        isTrue);
    final skip = settings.feedbackRule(WeightFeedbackRuleKind.skip);
    expect(skip.enabled, isTrue);
    expect(
      WeightFeedback.matchingPresetTier(
          WeightFeedbackRuleKind.skip, skip.steps),
      WeightFeedbackTier.strong,
    );
    expect(settings.applyRemoteSetting(AppSettings.kSkipFeedbackTier, 'bogus'),
        isFalse);
    expect(changes, isEmpty);
  });

  test('进 knownKeys 与设置同步白名单（新旧键都在）', () {
    for (final k in [
      AppSettings.kSkipFeedbackTier,
      AppSettings.kCompleteFeedbackTier,
      AppSettings.kPointFeedbackTier,
      AppSettings.kSkipFeedbackRule,
      AppSettings.kCompleteFeedbackRule,
      AppSettings.kPointFeedbackRule,
    ]) {
      expect(AppSettings.knownKeys, contains(k), reason: k);
      expect(SyncableSettings.playbackKeys, contains(k), reason: k);
      expect(SyncableSettings.isSyncable(k), isTrue, reason: k);
    }
  });
}
