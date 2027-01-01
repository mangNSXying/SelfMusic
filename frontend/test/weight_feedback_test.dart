import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/utils/play_stats.dart';
import 'package:selfmusic/utils/weight_feedback.dart';

PlayCounters _counters({
  int start = 100,
  int skip = 0,
  int complete = 0,
  int manual = 0,
}) =>
    PlayCounters(
      startCount: start,
      skipCount: skip,
      completeCount: complete,
      manualCompleteCount: manual,
    );

WeightFeedbackRule _preset(WeightFeedbackRuleKind kind,
        [WeightFeedbackTier tier = WeightFeedbackTier.normal]) =>
    WeightFeedback.presetRule(kind, tier);

void main() {
  group('WeightFeedback：预设阶梯与档位力度', () {
    test('跳过率 40/60/80 三阶：正常档负增益 0.90/0.75/0.60 + 上限锁', () {
      final r1 = WeightFeedback.evaluate(
        _counters(skip: 40),
        skipRule: _preset(WeightFeedbackRuleKind.skip),
      );
      expect(r1.skipGain, closeTo(0.90, 1e-9));
      expect(r1.skipCap, closeTo(1.00, 1e-9));

      final r2 = WeightFeedback.evaluate(
        _counters(skip: 60),
        skipRule: _preset(WeightFeedbackRuleKind.skip),
      );
      expect(r2.skipGain, closeTo(0.75, 1e-9));
      expect(r2.skipCap, closeTo(0.80, 1e-9));

      final r3 = WeightFeedback.evaluate(
        _counters(skip: 80),
        skipRule: _preset(WeightFeedbackRuleKind.skip),
      );
      expect(r3.skipGain, closeTo(0.60, 1e-9));
      expect(r3.skipCap, closeTo(0.60, 1e-9));

      final below = WeightFeedback.evaluate(
        _counters(skip: 39),
        skipRule: _preset(WeightFeedbackRuleKind.skip),
      );
      expect(below.skipGain, 1.0);
      expect(below.skipCap, isNull);
    });

    test('跳过档位只调力度，不改阈值', () {
      final weak = WeightFeedback.evaluate(
        _counters(skip: 80),
        skipRule: _preset(WeightFeedbackRuleKind.skip, WeightFeedbackTier.weak),
      );
      expect(weak.skipGain, closeTo(0.75, 1e-9));
      expect(weak.skipCap, closeTo(0.70, 1e-9));

      final strong = WeightFeedback.evaluate(
        _counters(skip: 40),
        skipRule:
            _preset(WeightFeedbackRuleKind.skip, WeightFeedbackTier.strong),
      );
      expect(strong.skipGain, closeTo(0.85, 1e-9));
      expect(strong.skipCap, closeTo(0.90, 1e-9));
    });

    test('完播率+净完播率 70+60 / 80+75 / 90+90 同时达标才加增益', () {
      // complete=70, skip=10 → 完播 70%、净完播 60%
      final r1 = WeightFeedback.evaluate(
        _counters(skip: 10, complete: 70),
        completeRule: _preset(WeightFeedbackRuleKind.complete),
      );
      expect(r1.positiveGain, closeTo(1.10, 1e-9));

      // complete=80, skip=5 → 80%、净 75%
      final r2 = WeightFeedback.evaluate(
        _counters(skip: 5, complete: 80),
        completeRule: _preset(WeightFeedbackRuleKind.complete),
      );
      expect(r2.positiveGain, closeTo(1.15, 1e-9));

      // complete=90, skip=0 → 90%、净 90%
      final r3 = WeightFeedback.evaluate(
        _counters(complete: 90),
        completeRule: _preset(WeightFeedbackRuleKind.complete),
      );
      expect(r3.positiveGain, closeTo(1.20, 1e-9));

      // 完播高但净完播差 → 不触发
      final lowNet = WeightFeedback.evaluate(
        _counters(skip: 15, complete: 70), // 净 55 < 60
        completeRule: _preset(WeightFeedbackRuleKind.complete),
      );
      expect(lowNet.positiveGain, 1.0);
    });

    test('点播率 30/50/80 三阶：正常档正增益 1.10/1.20/1.30', () {
      expect(
        WeightFeedback.evaluate(_counters(manual: 30),
                pointRule: _preset(WeightFeedbackRuleKind.point))
            .positiveGain,
        closeTo(1.10, 1e-9),
      );
      expect(
        WeightFeedback.evaluate(_counters(manual: 50),
                pointRule: _preset(WeightFeedbackRuleKind.point))
            .positiveGain,
        closeTo(1.20, 1e-9),
      );
      expect(
        WeightFeedback.evaluate(_counters(manual: 80),
                pointRule: _preset(WeightFeedbackRuleKind.point))
            .positiveGain,
        closeTo(1.30, 1e-9),
      );
      expect(
        WeightFeedback.evaluate(_counters(manual: 29),
                pointRule: _preset(WeightFeedbackRuleKind.point))
            .positiveGain,
        1.0,
      );
    });

    test('完播与点播正增益叠乘，总上限 1.40', () {
      final both = WeightFeedback.evaluate(
        _counters(skip: 10, complete: 90, manual: 90),
        completeRule:
            _preset(WeightFeedbackRuleKind.complete, WeightFeedbackTier.strong),
        pointRule:
            _preset(WeightFeedbackRuleKind.point, WeightFeedbackTier.strong),
      );
      expect(both.positiveGain, closeTo(WeightFeedback.maxPositiveGain, 1e-9));
    });

    test('跳过/完播样本不足 5 次不触发；关闭档不生效', () {
      final small = WeightFeedback.evaluate(
        _counters(start: 4, skip: 4, complete: 4),
        skipRule:
            _preset(WeightFeedbackRuleKind.skip, WeightFeedbackTier.strong),
        completeRule:
            _preset(WeightFeedbackRuleKind.complete, WeightFeedbackTier.strong),
      );
      expect(small.positiveGain, 1.0);
      expect(small.skipGain, 1.0);
      expect(small.skipCap, isNull);

      final off = WeightFeedback.evaluate(
        _counters(skip: 100, complete: 0, manual: 0),
        skipRule: _preset(WeightFeedbackRuleKind.skip, WeightFeedbackTier.off),
        completeRule:
            _preset(WeightFeedbackRuleKind.complete, WeightFeedbackTier.off),
        pointRule:
            _preset(WeightFeedbackRuleKind.point, WeightFeedbackTier.off),
      );
      expect(off.positiveGain, 1.0);
      expect(off.skipGain, 1.0);
      expect(off.skipCap, isNull);
    });

    test('点播绕过 5 次闸门：增益按 startCount/5 线性折算至满额', () {
      double pointGainAt(int start,
          {int? manual, WeightFeedbackTier tier = WeightFeedbackTier.normal}) {
        final r = WeightFeedback.evaluate(
          _counters(start: start, manual: manual ?? start),
          pointRule: _preset(WeightFeedbackRuleKind.point, tier),
        );
        return r.positiveGain;
      }

      // 1 次开播、点播率 100% → 正常档第三阶 1.30 折算 1/5：1 + 0.30 × 0.2
      expect(pointGainAt(1), closeTo(1.06, 1e-9));
      expect(pointGainAt(2), closeTo(1.12, 1e-9));
      expect(pointGainAt(3), closeTo(1.18, 1e-9));
      expect(pointGainAt(4), closeTo(1.24, 1e-9));
      expect(pointGainAt(5), closeTo(1.30, 1e-9));
      expect(pointGainAt(100), closeTo(1.30, 1e-9));

      // 强档首播 100% 点播：1 + 0.40 × 0.2
      expect(
          pointGainAt(1, tier: WeightFeedbackTier.strong), closeTo(1.08, 1e-9));

      // 小样本同样按阈值阶梯取阶：3 次开播、1 次点播 = 33.3% → 第一阶 1.10，
      // 再按 3/5 折算：1 + 0.10 × 0.6
      expect(pointGainAt(3, manual: 1), closeTo(1.06, 1e-9));
      // 1 次开播 0 次点播 → 点播率 0% 不命中
      expect(pointGainAt(1, manual: 0), 1.0);
      // 无开播 → pointRate 为 null 不触发
      expect(
        WeightFeedback.evaluate(
          _counters(start: 0, manual: 0),
          pointRule:
              _preset(WeightFeedbackRuleKind.point, WeightFeedbackTier.strong),
        ).positiveGain,
        1.0,
      );
    });

    test('小样本点播与完播叠乘仍受 1.40 总上限约束', () {
      // 正常档：完播需 5 次闸门；小样本下完播不触发，仅点播折算值
      final small = WeightFeedback.evaluate(
        _counters(start: 4, skip: 0, complete: 4, manual: 4),
        completeRule:
            _preset(WeightFeedbackRuleKind.complete, WeightFeedbackTier.strong),
        pointRule: _preset(WeightFeedbackRuleKind.point),
      );
      expect(small.positiveGain, closeTo(1.24, 1e-9));

      // 满样本叠乘封顶
      final full = WeightFeedback.evaluate(
        _counters(start: 10, skip: 0, complete: 10, manual: 10),
        completeRule:
            _preset(WeightFeedbackRuleKind.complete, WeightFeedbackTier.strong),
        pointRule:
            _preset(WeightFeedbackRuleKind.point, WeightFeedbackTier.strong),
      );
      expect(full.positiveGain, closeTo(WeightFeedback.maxPositiveGain, 1e-9));
    });

    test('收藏豁免跳过（withoutSkip 保留正增益）', () {
      final r = WeightFeedback.evaluate(
        _counters(skip: 90, complete: 0, manual: 90),
        skipRule:
            _preset(WeightFeedbackRuleKind.skip, WeightFeedbackTier.strong),
        pointRule: _preset(WeightFeedbackRuleKind.point),
      );
      expect(r.skipGain, lessThan(1.0));
      final fav = r.withoutSkip();
      expect(fav.skipGain, 1.0);
      expect(fav.skipCap, isNull);
      expect(fav.positiveGain, closeTo(r.positiveGain, 1e-9));
    });

    test('所有预设增益/上限都落在 0/5 结尾（0.05 步进）', () {
      for (final kind in WeightFeedbackRuleKind.values) {
        for (final tier in WeightFeedback.presetTiers) {
          for (final step in WeightFeedback.presetSteps(kind, tier)) {
            expect(((step.gain * 100).round()) % 5, 0, reason: '$step');
            if (step.cap != null) {
              expect(((step.cap! * 100).round()) % 5, 0, reason: '$step');
            }
          }
        }
      }
    });
  });

  group('WeightFeedback：自定义阶梯与配置编解码', () {
    test('自定义跳过低/高档与上限锁', () {
      const rule = WeightFeedbackRule(
        kind: WeightFeedbackRuleKind.skip,
        enabled: true,
        steps: [
          WeightFeedbackStep(at: 50, gain: 0.80, cap: 1.20),
          WeightFeedbackStep(at: 70, gain: 0.60, cap: 0.70),
        ],
      );
      final mid = WeightFeedback.evaluate(_counters(skip: 55), skipRule: rule);
      expect(mid.skipGain, closeTo(0.80, 1e-9));
      expect(mid.skipCap, closeTo(1.20, 1e-9));
      final high = WeightFeedback.evaluate(_counters(skip: 70), skipRule: rule);
      expect(high.skipGain, closeTo(0.60, 1e-9));
      expect(high.skipCap, closeTo(0.70, 1e-9));
      expect(
          WeightFeedback.evaluate(_counters(skip: 49), skipRule: rule).skipGain,
          1.0);
    });

    test('自定义完播双阈值同时达标取最高档', () {
      const rule = WeightFeedbackRule(
        kind: WeightFeedbackRuleKind.complete,
        enabled: true,
        steps: [
          WeightFeedbackStep(at: 50, net: 40, gain: 1.05),
          WeightFeedbackStep(at: 75, net: 60, gain: 1.18),
        ],
      );
      // complete=50%, net=40%
      expect(
        WeightFeedback.evaluate(_counters(skip: 10, complete: 50),
                completeRule: rule)
            .positiveGain,
        closeTo(1.05, 1e-9),
      );
      // complete=75%, net=60%
      expect(
        WeightFeedback.evaluate(_counters(skip: 15, complete: 75),
                completeRule: rule)
            .positiveGain,
        closeTo(1.18, 1e-9),
      );
      // complete=75%, net=55%：只满足第一档
      expect(
        WeightFeedback.evaluate(_counters(skip: 20, complete: 75),
                completeRule: rule)
            .positiveGain,
        closeTo(1.05, 1e-9),
      );
    });

    test('自定义点播阶梯仍受 startCount/5 置信度折算', () {
      const rule = WeightFeedbackRule(
        kind: WeightFeedbackRuleKind.point,
        enabled: true,
        steps: [WeightFeedbackStep(at: 25, gain: 1.12)],
      );
      expect(
        WeightFeedback.evaluate(_counters(start: 100, manual: 25),
                pointRule: rule)
            .positiveGain,
        closeTo(1.12, 1e-9),
      );
      expect(
        WeightFeedback.evaluate(_counters(start: 1, manual: 1), pointRule: rule)
            .positiveGain,
        closeTo(1.024, 1e-9),
      );
    });

    test('自定义高增益仍受 1.40 总上限约束', () {
      const rule = WeightFeedbackRule(
        kind: WeightFeedbackRuleKind.complete,
        enabled: true,
        steps: [WeightFeedbackStep(at: 10, net: 10, gain: 1.5)],
      );
      expect(
        WeightFeedback.evaluate(_counters(complete: 100), completeRule: rule)
            .positiveGain,
        closeTo(WeightFeedback.maxPositiveGain, 1e-9),
      );
    });

    test('阈值下限 5%：0% 阈值被钳到 5%，零命中率不触发', () {
      const pointRule = WeightFeedbackRule(
        kind: WeightFeedbackRuleKind.point,
        enabled: true,
        steps: [WeightFeedbackStep(at: 0, gain: 1.20)],
      );
      final point = WeightFeedback.evaluate(
        _counters(start: 100, manual: 0),
        pointRule: WeightFeedback.normalizeRule(pointRule),
      );
      expect(point.positiveGain, 1.0);

      const skipRule = WeightFeedbackRule(
        kind: WeightFeedbackRuleKind.skip,
        enabled: true,
        steps: [WeightFeedbackStep(at: 0, gain: 0.80, cap: 0.90)],
      );
      final skip = WeightFeedback.evaluate(
        _counters(start: 100, skip: 0),
        skipRule: WeightFeedback.normalizeRule(skipRule),
      );
      expect(skip.skipGain, 1.0);
      expect(skip.skipCap, isNull);
    });

    test('normalizeSteps 钳制、排序、合并同阈值、最多 5 档', () {
      final skip = WeightFeedback.normalizeSteps(
        WeightFeedbackRuleKind.skip,
        const [
          WeightFeedbackStep(at: 120, gain: 1.4, cap: 2.0),
          WeightFeedbackStep(at: -5, gain: 0.1, cap: 0.1),
          WeightFeedbackStep(at: 50, gain: 0.8, cap: 1.0),
          WeightFeedbackStep(at: 50, gain: 0.7, cap: 0.9),
        ],
      );
      expect(skip.map((s) => s.at).toList(), [5, 50, 100]);
      expect(skip[0].gain, 0.5);
      expect(skip[0].cap, 0.5);
      expect(skip[1].gain, 0.7);
      expect(skip[1].cap, 0.9);
      expect(skip[2].gain, 1.0);
      expect(skip[2].cap, 1.5);

      final complete = WeightFeedback.normalizeSteps(
        WeightFeedbackRuleKind.complete,
        const [
          WeightFeedbackStep(at: 80, net: 70, gain: 2.0),
          WeightFeedbackStep(at: 60, net: 130, gain: 0.2),
        ],
      );
      expect(complete.map((s) => s.at).toList(), [60, 80]);
      expect(complete[0].net, 100);
      expect(complete[0].gain, 1.0);
      expect(complete[1].gain, 1.5);
      expect(complete[1].net, 70);

      final many = WeightFeedback.normalizeSteps(
        WeightFeedbackRuleKind.point,
        [
          for (var i = 0; i < 8; i++)
            WeightFeedbackStep(at: 10 + i * 10, gain: 1.0 + i * 0.05),
        ],
      );
      expect(many, hasLength(WeightFeedback.maxSteps));
    });

    test('编码/解析往返与非法 JSON 回退', () {
      for (final kind in WeightFeedbackRuleKind.values) {
        final rule = WeightFeedback.presetRule(kind, WeightFeedbackTier.strong)
            .copyWith(steps: const [
          WeightFeedbackStep(at: 45, net: 35, gain: 1.05, cap: 0.95),
          WeightFeedbackStep(at: 85, net: 80, gain: 1.35, cap: 1.25),
        ]);
        final normalized = WeightFeedback.normalizeRule(rule);
        final parsed =
            WeightFeedback.parseRule(kind, WeightFeedback.encodeRule(rule));
        expect(parsed, isNotNull, reason: '$kind');
        expect(parsed!.enabled, normalized.enabled);
        expect(
          WeightFeedback.matchingPresetTier(kind, parsed.steps),
          isNull,
        );
        expect(WeightFeedback.encodeRule(parsed),
            WeightFeedback.encodeRule(normalized));
      }

      expect(
          WeightFeedback.parseRule(WeightFeedbackRuleKind.skip, 'bad'), isNull);
      expect(
          WeightFeedback.parseRule(
              WeightFeedbackRuleKind.skip, '{"enabled":true,"steps":[]}'),
          isNull);
      expect(
          WeightFeedback.parseRule(WeightFeedbackRuleKind.complete,
              '{"enabled":true,"steps":[{"at":70,"gain":1.1}]}'),
          isNull);
      expect(
          WeightFeedback.parseRule(WeightFeedbackRuleKind.point,
              '{"enabled":true,"steps":[{"at":30,"gain":"x"}]}'),
          isNull);
    });

    test('预设匹配：预设命中档位，手调后为自定义', () {
      for (final kind in WeightFeedbackRuleKind.values) {
        for (final tier in WeightFeedback.presetTiers) {
          expect(
            WeightFeedback.matchingPresetTier(
                kind, WeightFeedback.presetSteps(kind, tier)),
            tier,
          );
        }
        expect(
          WeightFeedback.matchingPresetTier(
            kind,
            const [WeightFeedbackStep(at: 11, gain: 1.03, cap: 1.07)],
          ),
          isNull,
        );
      }
    });

    test('旧版档位回退：off 关闭、其余为对应预设', () {
      for (final kind in WeightFeedbackRuleKind.values) {
        final off =
            WeightFeedback.ruleFromLegacyTier(kind, WeightFeedbackTier.off);
        expect(off.enabled, isFalse);
        expect(off.steps,
            WeightFeedback.presetSteps(kind, WeightFeedbackTier.normal));

        final weak =
            WeightFeedback.ruleFromLegacyTier(kind, WeightFeedbackTier.weak);
        expect(weak.enabled, isTrue);
        expect(weak.steps,
            WeightFeedback.presetSteps(kind, WeightFeedbackTier.weak));
      }
    });
  });

  group('effectiveWeight 接入表现反馈', () {
    test('正增益叠乘后钳制，跳过上限锁最后生效', () {
      // 1.5 × 1.2 × 0.9 = 1.62 → clamp 1.5 → 上限锁压到 0.8
      expect(
        PlayerProvider.effectiveWeight(
          factor: 1.5,
          frozen: false,
          curveMultiplier: 1.0,
          feedbackPositiveGain: 1.2,
          feedbackSkipGain: 0.9,
          feedbackSkipCap: 0.8,
        ),
        closeTo(0.8, 1e-9),
      );
      // 0.8 × 1.2 × 0.9 = 0.864，小于上限 0.8? 0.864 > 0.8 → 压到 0.8
      expect(
        PlayerProvider.effectiveWeight(
          factor: 0.8,
          frozen: false,
          curveMultiplier: 1.0,
          feedbackPositiveGain: 1.2,
          feedbackSkipGain: 0.9,
          feedbackSkipCap: 0.8,
        ),
        closeTo(0.8, 1e-9),
      );
      // 不触发跳过上限时正常相乘：0.8 × 1.2 × 0.9 = 0.864
      expect(
        PlayerProvider.effectiveWeight(
          factor: 0.8,
          frozen: false,
          curveMultiplier: 1.0,
          feedbackPositiveGain: 1.2,
          feedbackSkipGain: 0.9,
        ),
        closeTo(0.864, 1e-9),
      );
    });

    test('不喜欢锁定态恒 0.1，不受反馈影响', () {
      expect(
        PlayerProvider.effectiveWeight(
          factor: 0.5,
          frozen: true,
          curveMultiplier: 1.5,
          feedbackPositiveGain: 1.4,
          feedbackSkipGain: 0.5,
          feedbackSkipCap: 0.5,
        ),
        0.1,
      );
    });
  });
}
