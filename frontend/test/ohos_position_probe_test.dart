import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:selfmusic/services/playback_latency/ohos_position_probe.dart';
import 'package:selfmusic/services/playback_latency/playback_latency_probe.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('selfmusic/avplayer');
  late AudioPlayer player;
  late OhosPositionProbe probe;
  Map<String, dynamic>? response;
  MethodCall? lastCall;
  Object? error;

  setUp(() {
    player = AudioPlayer();
    probe = OhosPositionProbe();
    response = null;
    lastCall = null;
    error = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      lastCall = call;
      if (error != null) throw error!;
      if (call.method != 'getPlaybackPositionProbe') return null;
      return response;
    });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await player.dispose();
  });

  test('API 23 presentation timestamp 映射为位置快照且不伪造 outLat', () async {
    response = <String, dynamic>{
      'valid': true,
      'method': 'ohos_avplayer_presentation_us',
      'positionMs': 103331.125,
      'state': 'playing',
    };
    final snap = await probe.snapshot(player);
    expect(lastCall?.method, 'getPlaybackPositionProbe');
    expect((lastCall?.arguments as Map)['playerId'], player.platformId);
    expect(snap.kind, OutputLatencyKind.unknown);
    expect(snap.method, 'ohos_avplayer_presentation_us');
    expect(snap.reason, 'position_only_no_output_latency');
    expect(snap.playingMs, 103331.125);
    expect(snap.submittedMs, isNull);
    expect(snap.outLatMs, isNull);
    expect(snap.hasEstimate, isFalse);
  });

  test('原生无效状态/错误位置降级为 unknown 并保留原因', () async {
    response = <String, dynamic>{
      'valid': false,
      'method': 'ohos_avplayer_position',
      'reason': 'invalid_state',
    };
    var snap = await probe.snapshot(player);
    expect(snap.kind, OutputLatencyKind.unknown);
    expect(snap.method, 'ohos_avplayer_position');
    expect(snap.reason, 'invalid_state');
    expect(snap.playingMs, isNull);

    response = <String, dynamic>{
      'valid': true,
      'method': 'ohos_avplayer_position_ms',
      'positionMs': -1,
    };
    snap = await probe.snapshot(player);
    expect(snap.kind, OutputLatencyKind.unknown);
    expect(snap.method, 'ohos_avplayer_position_ms');
    expect(snap.reason, 'invalid_position');
    expect(snap.outLatMs, isNull);
  });

  test('通道异常或空结果一律 unknown 且不抛异常', () async {
    response = null;
    var snap = await probe.snapshot(player);
    expect(snap.kind, OutputLatencyKind.unknown);
    expect(snap.reason, 'no_result');

    error = PlatformException(code: 'probe_failed', message: 'boom');
    snap = await probe.snapshot(player);
    expect(snap.kind, OutputLatencyKind.unknown);
    expect(snap.reason, 'platform_error');
  });

  test('回退毫秒接口的来源名称透传', () async {
    response = <String, dynamic>{
      'valid': true,
      'method': 'ohos_avplayer_position_ms',
      'positionMs': 4200,
      'state': 'playing',
    };
    final snap = await probe.snapshot(player);
    expect(snap.method, 'ohos_avplayer_position_ms');
    expect(snap.playingMs, 4200);
    expect(snap.reason, 'position_only_no_output_latency');
  });
}
