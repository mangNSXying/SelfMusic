import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/control/control_clock.dart';

void main() {
  test('REST 往返样本按往返中点估算偏移，并用单调时钟推进', () {
    var mono = 1000;
    final clock = ServerClock(monoMs: () => mono, wallMs: () => 999999999);

    expect(clock.observeRest(10000, 1000, 1200), isTrue);
    expect(clock.calibrated, isTrue);
    expect(clock.offsetMs, 8900);
    expect(clock.rttMs, 200);

    mono = 1500;
    expect(clock.nowMs(), 10400);
    expect(clock.nowMs(monoAt: 1800), 10700);
  });

  test('采样窗口内保留 RTT 最小样本，高抖动样本不覆盖校准', () {
    var mono = 0;
    final clock = ServerClock(monoMs: () => mono);
    // 高延迟样本：偏移被单向延迟带偏
    expect(clock.observeRest(10000, 0, 1000), isTrue);
    expect(clock.offsetMs, 9500);
    // 低延迟样本：应替换
    expect(clock.observeRest(22000, 1000, 1020), isTrue);
    expect(clock.offsetMs, 20990);
    expect(clock.rttMs, 20);
    // 窗口内高 RTT 样本：忽略
    expect(clock.observeRest(30000, 1100, 2100), isFalse);
    expect(clock.offsetMs, 20990);
    mono = 1200;
    expect(clock.nowMs(), 22190);
  });

  test('采样窗口过期后强制接受新样本，避免休眠后一直沿用旧偏移', () {
    var mono = 0;
    final clock = ServerClock(monoMs: () => mono, sampleWindowMs: 1000);
    expect(clock.observeRest(10000, 0, 100), isTrue);
    expect(clock.offsetMs, 9950);
    // 窗口内 RTT 更大（200 > 100）：忽略
    expect(clock.observeRest(11000, 200, 400), isFalse);

    mono = 1500;
    expect(clock.observeRest(11550, 1400, 1600), isTrue);
    expect(clock.offsetMs, 10050);
    expect(clock.rttMs, 200);
    expect(clock.nowMs(monoAt: 1600), 11650);
  });

  test('SSE 时间只在未校准时兜底，不能覆盖 REST 校准结果', () {
    var mono = 0;
    final clock = ServerClock(monoMs: () => mono, wallMs: () => 777777);
    expect(clock.observeSse(5000, monoAt: 0), isTrue);
    expect(clock.nowMs(monoAt: 100), 5100);

    expect(clock.observeRest(9000, 100, 140), isTrue);
    expect(clock.offsetMs, 8880);
    // 迟到的 SSE 单向时间（带下行延迟）不得把已校准时钟拉回去
    expect(clock.observeSse(8500, monoAt: 200), isFalse);
    expect(clock.offsetMs, 8880);
    expect(clock.nowMs(monoAt: 300), 9180);
  });

  test('设备墙钟跳变不影响服务端时间推进', () {
    var mono = 0;
    var wall = 5000000;
    final clock = ServerClock(monoMs: () => mono, wallMs: () => wall);
    expect(clock.observeRest(100000, 0, 20), isTrue);
    wall = 0; // 墙钟被回拨
    mono = 500;
    expect(clock.nowMs(), 100490);
  });
}
