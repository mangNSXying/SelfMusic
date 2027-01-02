import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:selfmusic/services/playback_latency/android_output_latency_probe.dart';
import 'package:selfmusic/services/playback_latency/playback_latency_probe.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AudioPlayer player;
  late AndroidOutputLatencyProbe probe;
  late MethodChannel channel;
  Map<String, dynamic>? response;

  setUp(() {
    player = AudioPlayer();
    probe = AndroidOutputLatencyProbe();
    channel = MethodChannel(
      'com.ryanheise.just_audio.methods.${player.platformId}',
    );
    response = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'getOutputLatencyProbe') return null;
      return response;
    });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await player.dispose();
  });

  test('有效通道结果映射为 estimated 与完整字段', () async {
    response = <String, dynamic>{
      'valid': true,
      'method': 'android_audiosink_buffer',
      'submittedEndMs': 3245.5,
      'playingPosMs': 3000,
      'outLatMs': 245.5,
      'format': 'audio/raw',
      'sampleRate': 48000,
      'channels': 2,
      'encoding': 2,
      'offload': false,
      'trackSampleRate': 48000,
      'trackChannels': 12,
      'trackEncoding': 2,
      'trackTunneling': false,
      'trackOffload': false,
    };
    final snap = await probe.snapshot(player);
    expect(snap.kind, OutputLatencyKind.estimated);
    expect(snap.method, 'android_audiosink_buffer');
    expect(snap.submittedMs, 3245.5);
    expect(snap.playingMs, 3000);
    expect(snap.outLatMs, closeTo(245.5, 1e-9));
    expect(snap.format, 'audio/raw');
    expect(snap.sampleRate, 48000);
    expect(snap.channels, 2);
    expect(snap.offload, isFalse);
    expect(snap.device, contains('audiotrack'));
  });

  test('原生无效/缺失/超范围结果降级为 unknown 并保留原因', () async {
    response = <String, dynamic>{
      'valid': false,
      'reason': 'encoded_offload_unsupported',
      'format': 'audio/mp4a-latm',
      'sampleRate': 48000,
      'channels': 2,
      'offload': true,
    };
    var snap = await probe.snapshot(player);
    expect(snap.kind, OutputLatencyKind.unknown);
    expect(snap.reason, 'encoded_offload_unsupported');
    expect(snap.offload, isTrue);

    response = <String, dynamic>{
      'valid': true,
      'submittedEndMs': 100,
      'playingPosMs': 5000,
      'outLatMs': -4900,
    };
    snap = await probe.snapshot(player);
    expect(snap.kind, OutputLatencyKind.unknown);
    expect(snap.reason, 'out_of_range');

    response = null;
    snap = await probe.snapshot(player);
    expect(snap.kind, OutputLatencyKind.unknown);
    expect(snap.reason, 'no_result');
  });
}
