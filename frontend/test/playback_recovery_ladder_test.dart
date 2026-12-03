import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/providers/playback_fault.dart';
import 'package:selfmusic/providers/playback_recovery.dart';

/// 恢复阶梯的纯逻辑回归（不碰播放器/平台）。
///
/// 覆盖本次事故的三个核心约定：
/// 1. 动作返回 true 不算成功，只有位置真的越过目标才算（verified）。
/// 2. 每步都有截止期，超时即升级下一步。
/// 3. single-flight + 每曲预算：不叠加阶梯、不无限重载。
class _FakeHost implements RecoveryHost {
  _FakeHost({this.probeOk = true});

  bool probeOk;
  bool playing = true;

  int nudges = 0;
  int seeks = 0;
  int reopens = 0;
  int suspends = 0;
  int skips = 0;

  /// 每步是否「成功」（仅是动作发出成功，验证另算）。
  bool seekSucceeds = true;
  bool reopenSucceeds = true;

  /// 成功动作后是否真的把位置推进（模拟「动作成功但流still断」）。
  bool progressAfterAction = true;

  final progress = StreamController<Duration>.broadcast();

  /// 生产里 PlayerProvider 是**同步**调 `_recovery.onProgress`（位置流回调内），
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

  @override
  Future<bool> probe() async => probeOk;

  @override
  Future<void> suspend(Duration at, String reason) async {
    suspends++;
  }

  @override
  Future<void> skip(String reason) async {
    skips++;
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
      probeTimeout: Duration(milliseconds: 100),
      cyclesPerTrack: 2,
      skipLimit: 3,
    );

const _transient = PlaybackFault(
  kind: PlaybackFaultKind.transient,
  message: 'test',
);

void main() {
  group('成功路径', () {
    test('平台错误 → reseek 成功且位置前进 → verified', () async {
      final host = _FakeHost();
      final rec = RecoveryCoordinator(config: _fastConfig(), host: host);
      host.sinkTo = rec;

      final out = await rec.trigger(
        trigger: RecoveryTrigger.platformError,
        fault: _transient,
        at: const Duration(seconds: 60),
      );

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

      final out = await rec.trigger(
        trigger: RecoveryTrigger.platformError,
        fault: _transient,
        at: const Duration(seconds: 60),
      );

      // 所有步骤都不会被验证通过 → 跳出阶梯（probe 可达 → 跳歌）
      expect(out.success, isFalse);
      expect(host.seeks, 1);
      expect(host.reopens, 1, reason: 'seek 未验证通过必须升级 reopen');
    });
  });

  group('停滞路径', () {
    test('停滞跳过 cheap steps，直接 reopen', () async {
      final host = _FakeHost()..progressAfterAction = true;
      final rec = RecoveryCoordinator(config: _fastConfig(), host: host);
      host.sinkTo = rec;

      await rec.trigger(
        trigger: RecoveryTrigger.stall,
        fault: _transient,
        at: const Duration(seconds: 30),
      );

      expect(host.nudges, 0, reason: '停滞时音源已死，nudge 无意义');
      expect(host.seeks, 0, reason: '停滞时对同一连接 seek 只会再挂一次');
      expect(host.reopens, 1);
    });
  });

  group('网络不可达', () {
    test('探针失败 → 直接挂起，一个动作都不试', () async {
      final host = _FakeHost(probeOk: false);
      final rec = RecoveryCoordinator(config: _fastConfig(), host: host);
      host.sinkTo = rec;

      final out = await rec.trigger(
        trigger: RecoveryTrigger.platformError,
        fault: _transient,
        at: const Duration(seconds: 60),
      );

      expect(out.stage, RecoveryStage.suspended);
      expect(host.suspends, 1);
      expect(host.seeks, 0, reason: '网络不可达时 seek 必然白等一个截止期');
      expect(host.reopens, 0);
      expect(host.skips, 0);
    });
  });

  group('不可重试故障', () {
    test('鉴权失败 → 直接跳歌，不进阶梯', () async {
      final host = _FakeHost();
      final rec = RecoveryCoordinator(config: _fastConfig(), host: host);
      host.sinkTo = rec;

      final out = await rec.trigger(
        trigger: RecoveryTrigger.platformError,
        fault: const PlaybackFault(
          kind: PlaybackFaultKind.auth,
          message: 'HTTP 401',
        ),
        at: const Duration(seconds: 60),
      );

      expect(out.stage, RecoveryStage.exhausted);
      expect(host.skips, 1);
      expect(host.seeks, 0);
      expect(host.reopens, 0);
    });
  });

  group('预算', () {
    test('同一首两轮后耗尽，不再重载', () async {
      final host = _FakeHost()..progressAfterAction = false;
      final rec = RecoveryCoordinator(config: _fastConfig(), host: host);
      host.sinkTo = rec;
      rec.resetTrackBudget('track-a');

      // 第一轮
      await rec.trigger(
        trigger: RecoveryTrigger.platformError,
        fault: _transient,
        at: const Duration(seconds: 60),
      );
      final reopensAfter1 = host.reopens;

      // 第二轮
      await rec.trigger(
        trigger: RecoveryTrigger.platformError,
        fault: _transient,
        at: const Duration(seconds: 60),
      );
      expect(host.reopens, greaterThan(reopensAfter1),
          reason: '第二轮仍在预算内');

      // 第三轮：预算耗尽
      final before = host.reopens;
      final out = await rec.trigger(
        trigger: RecoveryTrigger.platformError,
        fault: _transient,
        at: const Duration(seconds: 60),
      );
      expect(out.stage, RecoveryStage.exhausted);
      expect(host.reopens, before, reason: '预算耗尽后不得再重载');
    });

    test('换曲重置预算', () async {
      final host = _FakeHost()..progressAfterAction = false;
      final rec = RecoveryCoordinator(config: _fastConfig(), host: host);
      host.sinkTo = rec;
      rec.resetTrackBudget('track-a');
      for (var i = 0; i < 2; i++) {
        await rec.trigger(
          trigger: RecoveryTrigger.platformError,
          fault: _transient,
          at: const Duration(seconds: 60),
        );
      }
      final before = host.reopens;
      rec.resetTrackBudget('track-b');
      await rec.trigger(
        trigger: RecoveryTrigger.platformError,
        fault: _transient,
        at: const Duration(seconds: 10),
      );
      expect(host.reopens, greaterThan(before), reason: '新曲应重新获得预算');
    });
  });

  group('single-flight', () {
    test('并发 trigger 只跑一条阶梯', () async {
      final host = _FakeHost();
      final rec = RecoveryCoordinator(config: _fastConfig(), host: host);
      host.sinkTo = rec;

      final f1 = rec.trigger(
        trigger: RecoveryTrigger.platformError,
        fault: _transient,
        at: const Duration(seconds: 60),
      );
      final f2 = rec.trigger(
        trigger: RecoveryTrigger.platformError,
        fault: _transient,
        at: const Duration(seconds: 61),
      );

      await Future.wait([f1, f2]);
      expect(host.seeks, 1, reason: '第二条 trigger 应复用同一条 in-flight 阶梯');
    });
  });

  group('中止', () {
    test('abort 后阶梯在检查点收手，不产生跳歌', () async {
      final host = _FakeHost()..progressAfterAction = false;
      final rec = RecoveryCoordinator(
        config: _fastConfig().copyWith(
          reseekDeadline: const Duration(milliseconds: 200),
          verifyWindow: const Duration(milliseconds: 200),
        ),
        host: host,
      );
      host.sinkTo = rec;

      final f = rec.trigger(
        trigger: RecoveryTrigger.platformError,
        fault: _transient,
        at: const Duration(seconds: 60),
      );
      // 让阶梯跑到 reseek 的等待里，再中止。
      await Future<void>.delayed(const Duration(milliseconds: 50));
      rec.abort();
      final out = await f;

      expect(out.success, isFalse);
      expect(host.skips, 0, reason: '中止不是失败，不能导致跳歌');
    });
  });
}
