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

void main() {
  group('WeightFeedback：固定阶梯与档位力度', () {
    test('跳过率 40/60/80 三阶：正常档负增益 0.90/0.75/0.60 + 上限锁', () {
      final r1 = WeightFeedback.evaluate(
        _counters(skip: 40),
        skipTier: WeightFeedbackTier.normal,
      );
      expect(r1.skipGain, closeTo(0.90, 1e-9));
      expect(r1.skipCap, closeTo(1.00, 1e-9));

      final r2 = WeightFeedback.evaluate(
        _counters(skip: 60),
        skipTier: WeightFeedbackTier.normal,
      );
      expect(r2.skipGain, closeTo(0.75, 1e-9));
      expect(r2.skipCap, closeTo(0.80, 1e-9));

      final r3 = WeightFeedback.evaluate(
        _counters(skip: 80),
        skipTier: WeightFeedbackTier.normal,
      );
      expect(r3.skipGain, closeTo(0.60, 1e-9));
      expect(r3.skipCap, closeTo(0.60, 1e-9));

      final below = WeightFeedback.evaluate(
        _counters(skip: 39),
        skipTier: WeightFeedbackTier.normal,
      );
      expect(below.skipGain, 1.0);
      expect(below.skipCap, isNull);
    });

    test('跳过档位只调力度，不改阈值', () {
      final weak = WeightFeedback.evaluate(
        _counters(skip: 80),
        skipTier: WeightFeedbackTier.weak,
      );
      expect(weak.skipGain, closeTo(0.75, 1e-9));
      expect(weak.skipCap, closeTo(0.70, 1e-9));

      final strong = WeightFeedback.evaluate(
        _counters(skip: 40),
        skipTier: WeightFeedbackTier.strong,
      );
      expect(strong.skipGain, closeTo(0.85, 1e-9));
      expect(strong.skipCap, closeTo(0.90, 1e-9));
    });

    test('完播率+净完播率 70+60 / 80+75 / 90+90 同时达标才加增益', () {
      // complete=70, skip=10 → 完播 70%、净完播 60%
      final r1 = WeightFeedback.evaluate(
        _counters(skip: 10, complete: 70),
        completeTier: WeightFeedbackTier.normal,
      );
      expect(r1.positiveGain, closeTo(1.10, 1e-9));

      // complete=80, skip=5 → 80%、净 75%
      final r2 = WeightFeedback.evaluate(
        _counters(skip: 5, complete: 80),
        completeTier: WeightFeedbackTier.normal,
      );
      expect(r2.positiveGain, closeTo(1.15, 1e-9));

      // complete=90, skip=0 → 90%、净 90%
      final r3 = WeightFeedback.evaluate(
        _counters(complete: 90),
        completeTier: WeightFeedbackTier.normal,
      );
      expect(r3.positiveGain, closeTo(1.20, 1e-9));

      // 完播高但净完播差 → 不触发
      final lowNet = WeightFeedback.evaluate(
        _counters(skip: 15, complete: 70), // 净 55 < 60
        completeTier: WeightFeedbackTier.normal,
      );
      expect(lowNet.positiveGain, 1.0);
    });

    test('点播率 30/50/80 三阶：正常档正增益 1.10/1.20/1.30', () {
      expect(
        WeightFeedback.evaluate(_counters(manual: 30),
                pointTier: WeightFeedbackTier.normal)
            .positiveGain,
        closeTo(1.10, 1e-9),
      );
      expect(
        WeightFeedback.evaluate(_counters(manual: 50),
                pointTier: WeightFeedbackTier.normal)
            .positiveGain,
        closeTo(1.20, 1e-9),
      );
      expect(
        WeightFeedback.evaluate(_counters(manual: 80),
                pointTier: WeightFeedbackTier.normal)
            .positiveGain,
        closeTo(1.30, 1e-9),
      );
      expect(
        WeightFeedback.evaluate(_counters(manual: 29),
                pointTier: WeightFeedbackTier.normal)
            .positiveGain,
        1.0,
      );
    });

    test('完播与点播正增益叠乘，总上限 1.40', () {
      final both = WeightFeedback.evaluate(
        _counters(skip: 10, complete: 90, manual: 90),
        completeTier: WeightFeedbackTier.strong,
        pointTier: WeightFeedbackTier.strong,
      );
      expect(both.positiveGain, closeTo(WeightFeedback.maxPositiveGain, 1e-9));
    });

    test('跳过/完播样本不足 5 次不触发；关闭档不生效', () {
      final small = WeightFeedback.evaluate(
        _counters(start: 4, skip: 4, complete: 4),
        skipTier: WeightFeedbackTier.strong,
        completeTier: WeightFeedbackTier.strong,
      );
      expect(small.positiveGain, 1.0);
      expect(small.skipGain, 1.0);
      expect(small.skipCap, isNull);

      final off = WeightFeedback.evaluate(
        _counters(skip: 100, complete: 0, manual: 0),
        skipTier: WeightFeedbackTier.off,
        completeTier: WeightFeedbackTier.off,
        pointTier: WeightFeedbackTier.off,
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
          pointTier: tier,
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
          pointTier: WeightFeedbackTier.strong,
        ).positiveGain,
        1.0,
      );
    });

    test('小样本点播与完播叠乘仍受 1.40 总上限约束', () {
      // 正常档：完播需 5 次闸门；小样本下完播不触发，仅点播折算值
      final small = WeightFeedback.evaluate(
        _counters(start: 4, skip: 0, complete: 4, manual: 4),
        completeTier: WeightFeedbackTier.strong,
        pointTier: WeightFeedbackTier.normal,
      );
      expect(small.positiveGain, closeTo(1.24, 1e-9));

      // 满样本叠乘封顶
      final full = WeightFeedback.evaluate(
        _counters(start: 10, skip: 0, complete: 10, manual: 10),
        completeTier: WeightFeedbackTier.strong,
        pointTier: WeightFeedbackTier.strong,
      );
      expect(full.positiveGain, closeTo(WeightFeedback.maxPositiveGain, 1e-9));
    });

    test('收藏豁免跳过（withoutSkip 保留正增益）', () {
      final r = WeightFeedback.evaluate(
        _counters(skip: 90, complete: 0, manual: 90),
        skipTier: WeightFeedbackTier.strong,
        pointTier: WeightFeedbackTier.normal,
      );
      expect(r.skipGain, lessThan(1.0));
      final fav = r.withoutSkip();
      expect(fav.skipGain, 1.0);
      expect(fav.skipCap, isNull);
      expect(fav.positiveGain, closeTo(r.positiveGain, 1e-9));
    });

    test('所有增益/上限都落在 0/5 结尾（0.05 步进）', () {
      final values = [
        ...WeightFeedback.skipGains.values.expand((v) => v),
        ...WeightFeedback.skipCaps.values.expand((v) => v),
        ...WeightFeedback.completeGains.values.expand((v) => v),
        ...WeightFeedback.pointGains.values.expand((v) => v),
      ];
      for (final v in values) {
        expect(((v * 100).round()) % 5, 0, reason: '$v 应为 0/5 结尾');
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
