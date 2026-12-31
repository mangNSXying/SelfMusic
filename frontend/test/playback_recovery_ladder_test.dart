import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/providers/playback_recovery.dart';

/// 恢复阶梯的纯逻辑回归（不碰播放器/平台）。
///
/// 协调器只负责机制恢复：单飞、截止期、位置验证、每曲预算、中止。
/// 失败后换线/缓存/跳过由上层按探测诊断决定，不在这里。
class _FakeHost implements RecoveryHost {
  bool playing = true;

  int nudges = 0;
  int seeks = 0;
  int reopens = 0;

  /// 每步是否「成功」（仅是动作发出成功，验证另算）。
  bool seekSucceeds = true;
  bool reopenSucceeds = true;

  /// 成功动作后是否真的把位置推进（模拟「动作成功但流still断」）。
  bool progressAfterAction = true;

  final progress = StreamController<Duration>.broadcast();

  /// 生产里 PlayerProvider 是**同步**调 `onProgress`（位置流回调内），
  /// 这里也同步转发，否则 stream 的异步投递会让验证漏掉那一拍。
  RecoveryCoordinator? sinkTo;

  @override
  bool get isPlaying => playing;

  @override
  Future<bool> nudge() async {
    nudges++;
    if (progressAfterAction) _advance();
    return true;
  }

  @override
  Future<bool> seekAndConfirm(Duration at, Duration deadline) async {
    seeks++;
    if (!seekSucceeds) return false;
    if (progressAfterAction) _advance(at);
    return true;
  }

  @override
  Future<bool> reopen(Duration at, {required bool forceRecreate}) async {
    reopens++;
    if (!reopenSucceeds) return false;
    if (progressAfterAction) _advance(at);
    return true;
  }

  Duration _last = Duration.zero;

  void _advance([Duration? from]) {
    // 模拟真实播放器：位置越过目标后才上报。
    final base = from ?? _last;
    _last = base + const Duration(seconds: 2);
    progress.add(_last);
    sinkTo?.onProgress(_last);
  }
}

RecoveryConfig _fastConfig() => const RecoveryConfig(
      nudgeDeadline: Duration(milliseconds: 60),
      reseekDeadline: Duration(milliseconds: 60),
      reopenLoadDeadline: Duration(milliseconds: 60),
      reopenSeekDeadline: Duration(milliseconds: 60),
      verifyWindow: Duration(milliseconds: 200),
      verifyAdvance: Duration(seconds: 1),
      cyclesPerTrack: 2,
    );

void main() {
  group('成功路径', () {
    test('平台错误 → reseek 成功且位置前进 → verified', () async {
      final host = _FakeHost();
      final rec = RecoveryCoordinator(config: _fastConfig(), host: host);
      host.sinkTo = rec;

      final out = await rec.runLadder(at: const Duration(seconds: 60));

      expect(out.success, isTrue);
      expect(out.step, RecoveryStep.reseek);
      expect(host.seeks, 1);
      expect(host.reopens, 0, reason: '便宜的步骤成功就不该重建实例');
      expect(rec.stage, RecoveryStage.idle);
    });
  });

  group('动作成功但流没恢复', () {
    test('seek 返回成功但位置不动 → 不算 verified，升级到 reopen', () async {
      final host = _FakeHost()..progressAfterAction = false;
      final rec = RecoveryCoordinator(config: _fastConfig(), host: host);
      host.sinkTo = rec;

      final out = await rec.runLadder(at: const Duration(seconds: 60));

      // 所有步骤都不会被验证通过 → 阶梯耗尽，交棒上层
      expect(out.success, isFalse);
      expect(out.stage, RecoveryStage.exhausted);
      expect(host.seeks, 1);
      expect(host.reopens, 1, reason: 'seek 未验证通过必须升级 reopen');
    });
  });

  group('停滞路径', () {
    test('skipCheapSteps 跳过 nudge/reseek，直接 reopen', () async {
      final host = _FakeHost()..progressAfterAction = true;
      final rec = RecoveryCoordinator(config: _fastConfig(), host: host);
      host.sinkTo = rec;

      await rec.runLadder(
        at: const Duration(seconds: 30),
        skipCheapSteps: true,
      );

      expect(host.nudges, 0, reason: '停滞时音源已死，nudge 无意义');
      expect(host.seeks, 0, reason: '停滞时对同一连接 seek 只会再挂一次');
      expect(host.reopens, 1);
    });
  });

  group('预算', () {
    test('同一首两轮后耗尽，不再重载', () async {
      final host = _FakeHost()..progressAfterAction = false;
      final rec = RecoveryCoordinator(config: _fastConfig(), host: host);
      host.sinkTo = rec;
      rec.resetTrackBudget('track-a');

      // 第一轮
      await rec.runLadder(at: const Duration(seconds: 60));
      final reopensAfter1 = host.reopens;

      // 第二轮
      await rec.runLadder(at: const Duration(seconds: 60));
      expect(host.reopens, greaterThan(reopensAfter1), reason: '第二轮仍在预算内');

      // 第三轮：预算耗尽
      final before = host.reopens;
      final out = await rec.runLadder(at: const Duration(seconds: 60));
      expect(out.stage, RecoveryStage.exhausted);
      expect(host.reopens, before, reason: '预算耗尽后不得再重载');
    });

    test('换线后的新预算 key 独立计账', () async {
      final host = _FakeHost()..progressAfterAction = false;
      final rec = RecoveryCoordinator(config: _fastConfig(), host: host);
      host.sinkTo = rec;
      rec.resetTrackBudget('track-a#0');
      for (var i = 0; i < 2; i++) {
        await rec.runLadder(at: const Duration(seconds: 60));
      }
      final before = host.reopens;
      final exhausted = await rec.runLadder(at: const Duration(seconds: 60));
      expect(exhausted.stage, RecoveryStage.exhausted);
      expect(host.reopens, before);

      rec.resetTrackBudget('track-a#1');
      await rec.runLadder(at: const Duration(seconds: 60));
      expect(host.reopens, greaterThan(before), reason: '新线路应获得自己的预算');
    });

    test('确认稳定播放开启新周期：同一首重新获得预算', () async {
      final host = _FakeHost()..progressAfterAction = false;
      final rec = RecoveryCoordinator(config: _fastConfig(), host: host);
      host.sinkTo = rec;
      rec.resetTrackBudget('track-a#0');
      for (var i = 0; i < 2; i++) {
        await rec.runLadder(at: const Duration(seconds: 60));
      }
      final before = host.reopens;
      expect((await rec.runLadder(at: const Duration(seconds: 60))).stage,
          RecoveryStage.exhausted);

      rec.resetEpisodeBudget();
      await rec.runLadder(at: const Duration(seconds: 60));
      expect(host.reopens, greaterThan(before), reason: '稳定播稳后应结束旧故障周期并重新获得预算');
    });

    test('换曲重置预算', () async {
      final host = _FakeHost()..progressAfterAction = false;
      final rec = RecoveryCoordinator(config: _fastConfig(), host: host);
      host.sinkTo = rec;
      rec.resetTrackBudget('track-a');
      for (var i = 0; i < 2; i++) {
        await rec.runLadder(at: const Duration(seconds: 60));
      }
      final before = host.reopens;
      rec.resetTrackBudget('track-b');
      await rec.runLadder(at: const Duration(seconds: 10));
      expect(host.reopens, greaterThan(before), reason: '新曲应重新获得预算');
    });
  });

  group('single-flight', () {
    test('并发 runLadder 只跑一条阶梯', () async {
      final host = _FakeHost();
      final rec = RecoveryCoordinator(config: _fastConfig(), host: host);
      host.sinkTo = rec;

      final f1 = rec.runLadder(at: const Duration(seconds: 60));
      final f2 = rec.runLadder(at: const Duration(seconds: 61));

      await Future.wait([f1, f2]);
      expect(host.seeks, 1, reason: '第二次调用应复用同一条 in-flight 阶梯');
    });
  });

  group('中止', () {
    test('abort 后阶梯在检查点收手', () async {
      final host = _FakeHost()..progressAfterAction = false;
      final rec = RecoveryCoordinator(
        config: _fastConfig().copyWith(
          reseekDeadline: const Duration(milliseconds: 200),
          verifyWindow: const Duration(milliseconds: 200),
        ),
        host: host,
      );
      host.sinkTo = rec;

      final f = rec.runLadder(at: const Duration(seconds: 60));
      // 让阶梯跑到 reseek 的等待里，再中止。
      await Future<void>.delayed(const Duration(milliseconds: 50));
      rec.abort();
      final out = await f;

      expect(out.success, isFalse);
      expect(out.stage, RecoveryStage.idle);
    });
  });
}
