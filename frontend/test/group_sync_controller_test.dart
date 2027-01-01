import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/control/playback_control_provider.dart';

void main() {
  test('齐播控制器方向约束与积分泄放：在前不得加速、落后不得减速', () {
    final c = GroupSyncController();

    // 先制造一段“落后”学习到负积分（加速）。
    for (var i = 0; i < 8; i++) {
      c.update(errorMs: -25, dtSeconds: 0.25);
    }
    // 反转到“本机在前”：旧负积分必须泄放，倍率不能仍 >1。
    for (var i = 0; i < 8; i++) {
      final rate = c.update(errorMs: 25, dtSeconds: 0.25);
      expect(rate, lessThanOrEqualTo(1.0));
    }

    // 对称：先前学习到正积分（减速）后变为落后，倍率不得 <1。
    c.reset();
    for (var i = 0; i < 8; i++) {
      c.update(errorMs: 25, dtSeconds: 0.25);
    }
    for (var i = 0; i < 8; i++) {
      final rate = c.update(errorMs: -25, dtSeconds: 0.25);
      expect(rate, greaterThanOrEqualTo(1.0));
    }
  });

  test('小幅交替抖动不驱动倍率打摆，死区内倍率回到 1.0', () {
    final c = GroupSyncController();
    c.reset();
    for (var i = 0; i < 80; i++) {
      final rate = c.update(
        errorMs: i.isEven ? 7 : -7,
        dtSeconds: 0.25,
      );
      expect(rate, 1.0,
          reason: '±7ms 采样噪声不应产生 4Hz 倍率来回变化，实际 $rate');
    }

    c.reset();
    c.update(errorMs: 60, dtSeconds: 0.25);
    expect(c.update(errorMs: 3, dtSeconds: 0.25), 1.0);
  });

  test('持续真实偏差才平滑修正', () {
    final c = GroupSyncController();
    var r1 = c.update(errorMs: 15, dtSeconds: 0.25);
    expect(r1, 1.0);
    var r2 = c.update(errorMs: 15, dtSeconds: 0.25);
    expect(r2, lessThan(1.0));
    expect(r2, greaterThanOrEqualTo(0.95));
  });
}
