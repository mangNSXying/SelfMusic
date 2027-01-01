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

  test('长会话中高 RTT 抖动样本不会覆盖窗口内的低 RTT 校准', () {
    var mono = 0;
    final clock = ServerClock(monoMs: () => mono, sampleWindowMs: 30000);
    expect(clock.observeRest(100000, 0, 6), isTrue);
    expect(clock.offsetMs, 99997);
    // 15s 后一次 100ms 级 RTT 的 ack：窗口内仍有 6ms 样本，必须忽略。
    mono = 15000;
    expect(clock.observeRest(115000, 15300, 15402), isFalse);
    expect(clock.offsetMs, 99997);
    expect(clock.rttMs, 6);
    // 极低 RTT 新样本仍可替换。
    expect(clock.observeRest(115000, 15500, 15504), isTrue);
    expect(clock.rttMs, 4);
    expect(clock.offsetMs, 115000 - 15502);
  });

  test('同 RTT 邻域多个样本取中位数，抑制服务端取整噪声', () {
    var mono = 0;
    final clock = ServerClock(monoMs: () => mono, sampleWindowMs: 30000);
    expect(clock.observeRest(100000, 0, 10), isTrue); // offset 99995
    mono = 1000;
    expect(clock.observeRest(101004, 1000, 1010),
        isTrue); // offset 100 - 5 = 99999
    mono = 2000;
    expect(clock.observeRest(102000, 2000, 2010),
        isTrue); // offset 1000-5? => 99995? 102000-2005=99995
    // 三次 rtt=10 的样本偏移分别为 99995/99999/99995 -> 中位数 99995
    expect(clock.rttMs, 10);
    expect(clock.offsetMs, 99995);
  });

  test('PlaybackSyncClock 单调外推、暂停与倍率', () {
    var monoUs = 0;
    final clock = PlaybackSyncClock(monoUs: () => monoUs);
    clock.seekTo(const Duration(seconds: 10), playing: true);
    monoUs = 1000000;
    expect(clock.position(), const Duration(seconds: 11));

    clock.setRate(1.02);
    monoUs = 2000000;
    // 10s + 1s*1.0 + 1s*1.02 = 12.02s
    expect(clock.position().inMilliseconds, closeTo(12020, 2));

    clock.setPlaying(false);
    monoUs = 9000000;
    expect(clock.position().inMilliseconds, closeTo(12020, 2));

    // 暂停时直接接受新位置；恢复后从新位置继续。
    clock.observeNative(const Duration(seconds: 30), playing: false, rate: 1.0);
    clock.setPlaying(true);
    monoUs = 10000000;
    expect(clock.position(), const Duration(seconds: 31));
  });

  test('PlaybackSyncClock 原生位置只做限幅校正，大幅跳变才硬重锚', () {
    var monoUs = 0;
    final clock = PlaybackSyncClock(monoUs: () => monoUs);
    clock.seekTo(const Duration(seconds: 10), playing: true);
    monoUs = 1000000;
    // 原生事件滞后 100ms（量化/上报延迟）：单次只拉回最多 3ms。
    clock.observeNative(const Duration(milliseconds: 10900), playing: true);
    expect(clock.position().inMilliseconds, inInclusiveRange(10997, 11000));
    monoUs = 1000000;
    expect(clock.position().inMilliseconds, lessThan(11000));

    // 外部 seek 导致 500ms 级跳变：直接硬重锚。
    monoUs = 2000000;
    clock.observeNative(const Duration(seconds: 20), playing: true);
    expect(clock.position(), const Duration(seconds: 20));
  });
}
