import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:selfmusic/services/playback_latency/playback_latency_context.dart';
import 'package:selfmusic/services/playback_latency/playback_latency_logger.dart';
import 'package:selfmusic/services/playback_latency/playback_latency_probe.dart';

class _FakeProbe implements OutputLatencyProbe {
  _FakeProbe({ProbeSnapshot? snapshot})
      : _snapshot = snapshot ??
            const ProbeSnapshot(
              kind: OutputLatencyKind.estimated,
              method: 'fake_probe',
              monoMs: 0,
              submittedMs: 1200,
              playingMs: 1000,
              outLatMs: 200,
              format: 's16',
              sampleRate: 48000,
              channels: 2,
              device: 'fake_device',
              offload: false,
            );

  ProbeSnapshot _snapshot;
  bool throwOnSnapshot = false;
  int starts = 0;
  int stops = 0;
  int resets = 0;
  int disposes = 0;
  int snapshots = 0;

  void setSnapshot(ProbeSnapshot s) => _snapshot = s;

  @override
  String get engine => 'fake';

  @override
  Future<void> startDiagnosticWindow(AudioPlayer player) async {
    starts++;
  }

  @override
  Future<void> stopDiagnosticWindow() async {
    stops++;
  }

  @override
  Future<ProbeSnapshot> snapshot(AudioPlayer player) async {
    snapshots++;
    if (throwOnSnapshot) throw StateError('probe boom');
    return _snapshot;
  }

  @override
  Future<void> resetSession() async {
    resets++;
  }

  @override
  Future<void> dispose() async {
    disposes++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AudioPlayer player;
  late _FakeProbe probe;
  late List<String> logs;
  late int nativePos;
  late int syncPos;
  late bool playing;
  late int generation;

  setUp(() {
    player = AudioPlayer();
    probe = _FakeProbe();
    logs = <String>[];
    nativePos = 1000;
    syncPos = 1000;
    playing = true;
    generation = 1;
  });

  tearDown(() async {
    await player.dispose();
  });

  PlaybackLatencyLogger buildLogger(
    FakeAsync async, {
    int bucketCapacity = 10,
    double refill = 0.5,
    PlaybackLatencyClockSnapshot Function()? clock,
    PlaybackLatencyGroupContext? Function()? group,
  }) {
    final logger = PlaybackLatencyLogger(
      probe: probe,
      sampleStateReader: () => PlaybackLatencySampleState(
        player: player,
        generation: generation,
        nativePosMs: nativePos,
        nativeAgeMs: 120,
        syncPosMs: syncPos,
        routeKind: 'direct',
        engine: 'fake',
        speed: 1.0,
        state: 'ready',
        playing: playing,
      ),
      monoMs: () => async.elapsed.inMilliseconds,
      logSink: logs.add,
      sampleBucketCapacity: bucketCapacity,
      sampleRefillPerSecond: refill,
    );
    if (clock != null || group != null) {
      logger.attachContext(clockReader: clock, groupReader: group);
    }
    return logger;
  }

  List<String> linesWith(String prefix) =>
      logs.where((l) => l.contains(prefix)).toList();

  test('命令日志 + firstpos 确认 + 超时/被新命令取代', () {
    fakeAsync((async) {
      final logger = buildLogger(async);
      logger.onSamplingChanged(active: true);

      final id = logger.recordCommand(
        type: 'play',
        source: 'user',
        targetMs: 1000,
      );
      expect(id, 1);
      expect(linesWith('ev=cmd cmdId=1 type=play src=user'), hasLength(1));
      expect(linesWith('targetMs=1000'), hasLength(1));

      async.elapse(const Duration(milliseconds: 40));
      logger.onNativePosition(1035);
      final fp = linesWith('ev=firstpos cmdId=1');
      expect(fp, hasLength(1));
      expect(fp.single, contains('ackMs=40'));
      expect(fp.single, contains('posMs=1035'));
      expect(fp.single, contains('deltaMs=35'));
      expect(fp.single, contains('advanced=1'));
      expect(fp.single, contains('timeout=0'));

      final id2 = logger.recordCommand(
        type: 'seek',
        source: 'user',
        targetMs: 5000,
      );
      expect(id2, 2);
      async.elapse(const Duration(milliseconds: 1600));
      async.flushMicrotasks();
      final timeoutLines = linesWith('ev=firstpos cmdId=2');
      expect(timeoutLines, hasLength(1));
      expect(timeoutLines.single, contains('timeout=1'));
      expect(timeoutLines.single, contains('reason=timeout'));
      expect(timeoutLines.single, contains('cmdId=2'));

      final id3 = logger.recordCommand(type: 'play', source: 'user');
      logger.recordCommand(type: 'pause', source: 'user');
      final superseded = linesWith('ev=firstpos cmdId=$id3');
      expect(superseded, hasLength(1));
      expect(superseded.single, contains('timeout=1'));
      expect(superseded.single, contains('reason=superseded'));

      logger.dispose();
      async.flushMicrotasks();
      expect(probe.disposes, 1);
    });
  });

  test('采样：2 秒 4Hz 突发、之后 5 秒、每 30 秒汇总与内部 1Hz 探针', () {
    fakeAsync((async) {
      final logger = buildLogger(async);
      logger.onSamplingChanged(active: true);

      async.elapse(const Duration(seconds: 2));
      async.flushMicrotasks();
      final burstSamples = linesWith('ev=sample');
      expect(burstSamples.length, 8);
      expect(burstSamples.first, contains('outLatMs=200'));
      expect(burstSamples.first, contains('outKind=estimated'));
      expect(burstSamples.first, contains('submittedMs=1200'));
      expect(burstSamples.first, contains('playingPosMs=1000'));
      expect(burstSamples.first, contains('format=s16'));
      expect(burstSamples.first, contains('sampleRate=48000'));
      expect(probe.starts, greaterThanOrEqualTo(1));

      final probesAt2s = probe.snapshots;
      async.elapse(const Duration(seconds: 3));
      async.flushMicrotasks();
      expect(linesWith('ev=sample').length, 8, reason: '突发结束后 5 秒间隔未到，不输出样本');
      expect(probe.snapshots, greaterThan(probesAt2s),
          reason: '内部 1Hz 仍在刷新探针供汇总统计');

      async.elapse(const Duration(seconds: 2));
      async.flushMicrotasks();
      expect(linesWith('ev=sample').length, 9);
      expect(linesWith('ev=sample').last, contains('cmdId=0'));

      async.elapse(const Duration(seconds: 23));
      async.flushMicrotasks();
      final summaries = linesWith('ev=summary');
      expect(summaries, isNotEmpty);
      final s = summaries.last;
      expect(s, contains('outN='));
      expect(s, contains('outP50=200'));
      expect(s, contains('outMin=200'));
      expect(s, contains('outP95='));
      expect(s, contains('outMax=200'));
      expect(s, contains('fpN=0'));

      logger.dispose();
      async.flushMicrotasks();
    });
  });

  test('暂停/会话切换停止采样、作废旧探针并清空统计', () {
    fakeAsync((async) {
      final logger = buildLogger(async);
      logger.onSamplingChanged(active: true);
      async.elapse(const Duration(milliseconds: 500));
      async.flushMicrotasks();
      expect(linesWith('ev=sample'), isNotEmpty);

      final samplesBeforePause = linesWith('ev=sample').length;
      final resetsBefore = probe.resets;
      logger.onSamplingChanged(active: false);
      async.flushMicrotasks();
      expect(probe.resets, greaterThan(resetsBefore));
      async.elapse(const Duration(seconds: 6));
      async.flushMicrotasks();
      expect(linesWith('ev=sample').length, samplesBeforePause);

      generation = 2;
      logger.onSessionChanged(generation: 2, reason: 'handover');
      async.flushMicrotasks();
      final sessionLines = linesWith('type=session');
      expect(sessionLines, hasLength(1));
      expect(sessionLines.single, contains('ev=cmd'));
      expect(sessionLines.single, contains('gen=2'));
      expect(sessionLines.single, contains('reason=handover'));
      expect(probe.resets, greaterThanOrEqualTo(2));

      logger.dispose();
      async.flushMicrotasks();
    });
  });

  test('时钟与齐播上下文写入所有日志，未知探针降级不抛异常', () {
    fakeAsync((async) {
      probe.throwOnSnapshot = true;
      final logger = buildLogger(
        async,
        clock: () => const PlaybackLatencyClockSnapshot(
          monoMs: 123,
          serverMs: 1712345678123,
          offsetMs: 1712345678000,
          rttMs: 18,
          calibrated: true,
          source: 'server',
        ),
        group: () => const PlaybackLatencyGroupContext(
          sessionId: 'g-1',
          sessionKind: 'group',
          timelineVersion: 7,
          itemId: 'item-2',
          anchorMs: 1712345600000,
          expectedPosMs: 5000,
          phase: 'playing',
          timelinePlaying: true,
        ),
      );
      syncPos = 5040;
      logger.onSamplingChanged(active: true);
      final cmdId = logger.recordCommand(
        type: 'seekForSync',
        source: 'group',
        targetMs: 5000,
      );
      expect(cmdId, 1);
      async.elapse(const Duration(milliseconds: 250));
      async.flushMicrotasks();
      final sample = linesWith('ev=sample').single;
      expect(sample, contains('clockCal=1'));
      expect(sample, contains('clockSrc=server'));
      expect(sample, contains('clockOffMs=1712345678000'));
      expect(sample, contains('clockRttMs=18'));
      expect(sample, contains('monoMs=123'));
      expect(sample, contains('serverMs=1712345678123'));
      expect(sample, contains('sid=g-1'));
      expect(sample, contains('sidKind=group'));
      expect(sample, contains('tlVersion=7'));
      expect(sample, contains('item=item-2'));
      expect(sample, contains('anchorMs=1712345600000'));
      expect(sample, contains('grpExpectedMs=5000'));
      expect(sample, contains('grpDriftMs=40'));
      expect(sample, contains('outKind=unknown'));
      expect(sample, contains('outReason=probe_exception'));
      expect(sample, isNot(contains('outLatMs=')));

      logger.dispose();
      async.flushMicrotasks();
    });
  });

  test('时钟/齐播上下文读取异常时日志降级为墙钟且不影响调用方', () {
    fakeAsync((async) {
      final logger = buildLogger(
        async,
        clock: () => throw StateError('clock boom'),
        group: () => throw StateError('group boom'),
      );
      expect(
        () => logger.recordCommand(type: 'play', source: 'user'),
        returnsNormally,
      );
      final cmd = linesWith('ev=cmd').single;
      expect(cmd, contains('clockSrc=wall'));
      expect(cmd, isNot(contains('sid=')));
      logger.dispose();
      async.flushMicrotasks();
    });
  });

  test('样本令牌桶限流：突发外样本按预算丢弃并计入 summary', () {
    fakeAsync((async) {
      final logger = buildLogger(async, bucketCapacity: 2, refill: 0.0);
      logger.onSamplingChanged(active: true);
      async.elapse(const Duration(seconds: 30));
      async.flushMicrotasks();
      expect(linesWith('ev=sample').length, 2);
      final summary = linesWith('ev=summary').last;
      expect(summary, contains('sampleDrop='));
      expect(summary, isNot(contains('sampleDrop=0 ')));
      // 突发外 1Hz 探针仍按摘要窗口收集 outLat 统计。
      expect(summary, contains('outN='));
      expect(summary, isNot(contains('outN=0')));

      logger.dispose();
      async.flushMicrotasks();
    });
  });

  test('探针快照只读转发给校准订阅，样本/汇总带校准字段', () {
    fakeAsync((async) {
      final logger = buildLogger(
        async,
        group: () => const PlaybackLatencyGroupContext(
          sessionId: 'g-1',
          sessionKind: 'group',
          timelineVersion: 3,
          itemId: 'item-1',
          anchorMs: 1000,
          expectedPosMs: 5000,
          phase: 'playing',
          timelinePlaying: true,
          calMs: 250,
          calSource: 'probe_estimated',
          calResolved: true,
          calSamples: 3,
          calAgeMs: 1200,
        ),
      );
      final seen = <ProbeSnapshot>[];
      logger.attachProbeSnapshotListener((snap, state) {
        seen.add(snap);
        expect(state.generation, generation);
      });
      syncPos = 5040;
      logger.onSamplingChanged(active: true);
      async.elapse(const Duration(milliseconds: 250));
      async.flushMicrotasks();

      expect(seen, hasLength(1));
      expect(seen.single.outLatMs, 200);
      final sample = linesWith('ev=sample').first;
      expect(sample, contains('calMs=250'));
      expect(sample, contains('calSrc=probe_estimated'));
      expect(sample, contains('calValid=1'));
      expect(sample, contains('calSamples=3'));
      expect(sample, contains('calAgeMs=1200'));
      expect(sample, contains('grpDriftMs=40'));
      expect(sample, contains('grpCalDriftMs=-210'));

      async.elapse(const Duration(seconds: 30));
      async.flushMicrotasks();
      final summary = linesWith('ev=summary').last;
      expect(summary, contains('calMs=250'));
      expect(summary, contains('calSrc=probe_estimated'));
      expect(summary, contains('calValid=1'));
      logger.dispose();
      async.flushMicrotasks();
    });
  });

  test('校准订阅抛异常不影响日志采样', () {
    fakeAsync((async) {
      final logger = buildLogger(async);
      var calls = 0;
      logger.attachProbeSnapshotListener((_, __) {
        calls++;
        throw StateError('listener boom');
      });
      logger.onSamplingChanged(active: true);
      async.elapse(const Duration(milliseconds: 250));
      async.flushMicrotasks();
      expect(calls, 1);
      expect(linesWith('ev=sample'), isNotEmpty);
      logger.dispose();
      async.flushMicrotasks();
    });
  });
}
