import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/control/output_latency_calibration.dart';
import 'package:selfmusic/services/playback_latency/playback_latency_probe.dart';

ProbeSnapshot _snap({
  double? outLatMs = 250,
  OutputLatencyKind kind = OutputLatencyKind.estimated,
  String method = 'fake_probe',
  String? format = 's16',
  int? sampleRate = 48000,
  int? channels = 2,
  String? device = 'dev-a',
  bool? offload = false,
  String? reason,
}) {
  return ProbeSnapshot(
    kind: kind,
    method: method,
    monoMs: 0,
    reason: reason,
    outLatMs: outLatMs,
    format: format,
    sampleRate: sampleRate,
    channels: channels,
    device: device,
    offload: offload,
  );
}

ProbeSnapshot _unknown({String reason = 'no_device_delay'}) {
  return ProbeSnapshot.unknown(method: 'fake_probe', reason: reason);
}

void main() {
  group('控制闭环位置换算', () {
    test('可听位置 = 报告位置 - 校准偏移，定位目标 = 可听目标 + 校准偏移', () {
      expect(controlAudiblePositionMs(10000, 250), 9750);
      expect(controlReportedTargetMs(5000, 250), 5250);
      expect(controlAudiblePositionMs(10000, 0), 10000);
      expect(controlReportedTargetMs(5000, 0), 5000);
      expect(controlReportedTargetMs(5000.4, 250.2), 5251);
      expect(controlReportedTargetMs(9850, 250, maxMs: 10000), 10000);
      expect(controlReportedTargetMs(-50, 0), 0);
    });
  });

  group('鸿蒙假设 0ms', () {
    test('初始即 resolved 且忽略探针数值，reset/切换会话仍为 0ms', () {
      final cal = ControlOutputLatencyCalibrator(
        assumedZero: true,
        monoMs: () => 100,
      );
      expect(cal.current.resolved, isTrue);
      expect(cal.current.offsetMs, 0);
      expect(cal.current.source,
          ControlOutputLatencySnapshot.sourceAssumedZeroOhos);
      expect(cal.current.revision, 1);

      final after = cal.onSnapshot(
        _snap(outLatMs: 280),
        scopeKey: 'g1',
        routeKey: 'cached',
        speed: 1.0,
        playing: true,
      );
      expect(after.offsetMs, 0);
      expect(after.source, ControlOutputLatencySnapshot.sourceAssumedZeroOhos);
      expect(after.revision, 1);

      cal.reset(scopeKey: 'g2');
      final next = cal.onSnapshot(
        _snap(outLatMs: 280),
        scopeKey: 'g2',
        routeKey: 'cached',
        speed: 1.0,
        playing: true,
      );
      expect(next.offsetMs, 0);
      expect(next.resolved, isTrue);
      expect(next.source, ControlOutputLatencySnapshot.sourceAssumedZeroOhos);
    });
  });

  group('探针平台校准锁定', () {
    test('3 个有效样本取中位数锁定，锁后冻结不再跟随新样本', () {
      final cal = ControlOutputLatencyCalibrator(
        assumedZero: false,
        monoMs: () => 1000,
      );
      expect(cal.current.resolved, isFalse);
      expect(cal.current.offsetMs, 0);

      final a = cal.onSnapshot(_snap(outLatMs: 280),
          scopeKey: 'g1', routeKey: 'cached', speed: 1.0, playing: true);
      expect(a.resolved, isFalse);
      final b = cal.onSnapshot(_snap(outLatMs: 300),
          scopeKey: 'g1', routeKey: 'cached', speed: 1.0, playing: true);
      expect(b.resolved, isFalse);
      final c = cal.onSnapshot(_snap(outLatMs: 290),
          scopeKey: 'g1', routeKey: 'cached', speed: 1.0, playing: true);
      expect(c.resolved, isTrue);
      expect(c.offsetMs, 290);
      expect(c.samples, 3);
      expect(c.source, ControlOutputLatencySnapshot.sourceProbeEstimated);
      expect(c.method, 'fake_probe');
      expect(c.updatedMonoMs, 1000);
      expect(c.revision, greaterThan(0));

      final frozen = cal.onSnapshot(_snap(outLatMs: 900),
          scopeKey: 'g1', routeKey: 'cached', speed: 1.0, playing: true);
      expect(frozen.offsetMs, 290);
      expect(frozen.revision, c.revision);
    });

    test('窗口极差超过阈值时不锁定，滑窗后连续稳定样本才锁定', () {
      final cal = ControlOutputLatencyCalibrator(
        assumedZero: false,
        monoMs: () => 0,
      );
      cal.onSnapshot(_snap(outLatMs: 200),
          scopeKey: 'g', routeKey: 'r', speed: 1, playing: true);
      cal.onSnapshot(_snap(outLatMs: 300),
          scopeKey: 'g', routeKey: 'r', speed: 1, playing: true);
      final spread = cal.onSnapshot(_snap(outLatMs: 250),
          scopeKey: 'g', routeKey: 'r', speed: 1, playing: true);
      expect(spread.resolved, isFalse);

      // 窗口保留 [300,250]，再补 260 后极差 50 -> 中位数 260。
      final locked = cal.onSnapshot(_snap(outLatMs: 260),
          scopeKey: 'g', routeKey: 'r', speed: 1, playing: true);
      expect(locked.resolved, isTrue);
      expect(locked.offsetMs, 260);
    });

    test('无效样本、速率偏离、暂停、holdOff 不计数并清空未完成窗口', () {
      final cal = ControlOutputLatencyCalibrator(
        assumedZero: false,
        monoMs: () => 0,
      );
      int feed({
        double? lat = 250,
        double speed = 1.0,
        bool playing = true,
        bool holdOff = false,
      }) {
        final s = cal.onSnapshot(
          lat == null ? _unknown() : _snap(outLatMs: lat),
          scopeKey: 'g',
          routeKey: 'r',
          speed: speed,
          playing: playing,
          holdOff: holdOff,
        );
        return s.resolved ? 1 : 0;
      }

      expect(feed(lat: null), 0);
      expect(feed(lat: 250), 0);
      expect(feed(lat: 251), 0);
      // 速率变化清空窗口。
      expect(feed(lat: 252, speed: 1.05), 0);
      expect(feed(lat: 253), 0);
      expect(feed(lat: 254), 0);
      // holdOff 清空窗口。
      expect(feed(lat: 255, holdOff: true), 0);
      expect(feed(lat: 256), 0);
      expect(feed(lat: 257), 0);
      // 暂停清空窗口。
      expect(feed(lat: 258, playing: false), 0);
      expect(feed(lat: 259), 0);
      expect(feed(lat: 260), 0);
      // 越界样本直接忽略，不破坏窗口。
      expect(feed(lat: -10), 0);
      expect(feed(lat: 1500), 0);
      expect(feed(lat: 261), 1);
      expect(cal.current.offsetMs, 260);
    });

    test('unknown 保留已锁定值；reset 后回到 unmeasured 并提升 revision', () {
      final cal = ControlOutputLatencyCalibrator(
        assumedZero: false,
        monoMs: () => 0,
      );
      for (final v in [240.0, 250.0, 260.0]) {
        cal.onSnapshot(_snap(outLatMs: v),
            scopeKey: 'g1', routeKey: 'r', speed: 1, playing: true);
      }
      final locked = cal.current;
      expect(locked.resolved, isTrue);

      final unknown = cal.onSnapshot(_unknown(),
          scopeKey: 'g1', routeKey: 'r', speed: 1, playing: true);
      expect(unknown.resolved, isTrue);
      expect(unknown.offsetMs, 250);
      expect(unknown.revision, locked.revision);

      cal.reset(scopeKey: 'g2');
      final reset = cal.current;
      expect(reset.resolved, isFalse);
      expect(reset.offsetMs, 0);
      expect(reset.source, ControlOutputLatencySnapshot.sourceUnmeasured);
      expect(reset.revision, greaterThan(locked.revision));
    });

    test('路由/设备/格式变化时保留旧偏移过渡，新 key 稳定后切换到新值', () {
      final cal = ControlOutputLatencyCalibrator(
        assumedZero: false,
        monoMs: () => 0,
      );
      for (final v in [280.0, 290.0, 300.0]) {
        cal.onSnapshot(_snap(outLatMs: v, device: 'dev-a', format: 's16'),
            scopeKey: 'g', routeKey: 'cached', speed: 1, playing: true);
      }
      final first = cal.current;
      expect(first.resolved, isTrue);
      expect(first.offsetMs, 290);

      // 设备/格式变化后的首个样本仍沿用旧值（不瞬间掉回 0）。
      final transitional = cal.onSnapshot(
        _snap(outLatMs: 350, device: 'dev-b', format: 'flac'),
        scopeKey: 'g',
        routeKey: 'cached',
        speed: 1,
        playing: true,
      );
      expect(transitional.resolved, isTrue);
      expect(transitional.offsetMs, 290);
      expect(transitional.revision, first.revision);

      cal.onSnapshot(
        _snap(outLatMs: 360, device: 'dev-b', format: 'flac'),
        scopeKey: 'g',
        routeKey: 'cached',
        speed: 1,
        playing: true,
      );
      final switched = cal.onSnapshot(
        _snap(outLatMs: 340, device: 'dev-b', format: 'flac'),
        scopeKey: 'g',
        routeKey: 'cached',
        speed: 1,
        playing: true,
      );
      expect(switched.resolved, isTrue);
      expect(switched.offsetMs, 350);
      expect(switched.revision, greaterThan(first.revision));
      expect(switched.deviceKey, contains('flac'));
    });

    test('探针给出 0ms 时来源仍为 probe_estimated 而不是 assumed_zero', () {
      final cal = ControlOutputLatencyCalibrator(
        assumedZero: false,
        monoMs: () => 0,
      );
      for (var i = 0; i < 3; i++) {
        cal.onSnapshot(_snap(outLatMs: 0),
            scopeKey: 'g', routeKey: 'r', speed: 1, playing: true);
      }
      expect(cal.current.resolved, isTrue);
      expect(cal.current.offsetMs, 0);
      expect(cal.current.source,
          ControlOutputLatencySnapshot.sourceProbeEstimated);
      expect(cal.current.isAssumedZero, isFalse);
    });
  });
}
