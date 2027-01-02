import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/services/playback_latency/desktop_output_latency_probe.dart';

void main() {
  test('解析 mpv 转发的 FFmpeg ashowinfo 帧日志并计算结束 PTS', () {
    const line = 'Parsed_ashowinfo_0: n:12 pts:132300 pts_time:2.75625 '
        'fmt:s16 channels:2 chlayout:stereo rate:48000 nb_samples:1024 '
        'checksum:ABCD plane_checksums: [ 1 2 ]';
    final frame = parseMpvAshowinfoLog(line, monoMs: 42);
    expect(frame, isNotNull);
    expect(frame!.startPtsMs, closeTo(2756.25, 1e-6));
    expect(frame.nbSamples, 1024);
    expect(frame.sampleRate, 48000);
    expect(frame.channels, 2);
    expect(frame.format, 's16');
    expect(frame.monoMs, 42);
    expect(frame.endPtsMs, closeTo(2756.25 + 1024 / 48000 * 1000, 1e-6));
  });

  test('忽略非 ashowinfo / 缺少字段 / 非有限值的日志', () {
    expect(parseMpvAshowinfoLog('some other ffmpeg log'), isNull);
    expect(
        parseMpvAshowinfoLog('Parsed_ashowinfo_0: pts_time:NOPTS '
            'rate:48000 nb_samples:1024'),
        isNull);
    expect(
        parseMpvAshowinfoLog('Parsed_ashowinfo_0: pts_time:1 '
            'rate:0 nb_samples:1024'),
        isNull);
    expect(
        parseMpvAshowinfoLog('Parsed_ashowinfo_0: pts_time:1 '
            'rate:48000 nb_samples:0'),
        isNull);
  });

  test('解析 mpv audio-pts 秒值', () {
    expect(parseMpvAudioPtsSeconds('1.234000'), closeTo(1.234, 1e-9));
    expect(parseMpvAudioPtsSeconds(' 0 '), 0);
    expect(parseMpvAudioPtsSeconds(''), isNull);
    expect(parseMpvAudioPtsSeconds('nan'), isNull);
    expect(parseMpvAudioPtsSeconds('inf'), isNull);
  });

  test('解析 mpv WASAPI Device delay trace 日志', () {
    expect(
      parseMpvDeviceDelayMs('Device delay: 70861.5 us'),
      closeTo(70.8615, 1e-9),
    );
    expect(
        parseMpvDeviceDelayMs('Device delay: -0.2 us'), closeTo(-0.0002, 1e-9));
    expect(parseMpvDeviceDelayMs('Frame to fill: 441. Padding: 1764'), isNull);
    expect(parseMpvDeviceDelayMs('Device delay: nan us'), isNull);
    expect(parseMpvDeviceDelayMs('Device delay: 1.5 ms'), isNull);
  });

  test('mpv AO 提交领先量按 audio-buffer + 驱动延迟估算', () {
    final lat = estimateMpvAoOutputLatencyMs(
      audioBufferSec: 0.2,
      deviceDelayMs: 70.9,
      speed: 1.0,
    );
    expect(lat, closeTo(270.9, 1e-9));

    final faster = estimateMpvAoOutputLatencyMs(
      audioBufferSec: 0.2,
      deviceDelayMs: 70.9,
      speed: 1.05,
    );
    expect(faster, closeTo(270.9 * 1.05, 1e-9));

    expect(
      estimateMpvAoOutputLatencyMs(
        audioBufferSec: 0.2,
        deviceDelayMs: -1,
        speed: 1,
      ),
      isNull,
    );
    expect(
      estimateMpvAoOutputLatencyMs(
        audioBufferSec: -0.2,
        deviceDelayMs: 70,
        speed: 1,
      ),
      isNull,
    );
    expect(
      estimateMpvAoOutputLatencyMs(
        audioBufferSec: 0.2,
        deviceDelayMs: 70,
        speed: 0,
      ),
      isNull,
    );
  });
}
