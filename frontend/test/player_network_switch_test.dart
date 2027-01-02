import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/utils/network_info.dart';
import 'package:sqlite3/open.dart';

DynamicLibrary _openOnLinux() {
  try {
    return DynamicLibrary.open('libsqlite3.so');
  } on ArgumentError {
    return DynamicLibrary.open('libsqlite3.so.0');
  }
}

class _FakePathProvider extends PathProviderPlatform {
  final String dir;
  _FakePathProvider(this.dir);
  @override
  Future<String> getApplicationSupportPath() async => dir;
  @override
  Future<String> getApplicationCachePath() async => dir;
}

/// 切网（WiFi ↔ 蜂窝 / IP 变化）回归：
/// - 暂停态切网后恢复播放前必须重建实例并重载，不能在旧连接上 seek/play；
/// - 播放中所有远端源在断网/恢复边沿或指纹变化时重建重载，不等 12s 看门狗；
/// - 本地源不受网络变化影响；
/// - 暂停/播放态 seek 前指纹变化同样先重建重载。

class _FakeSource extends MusicSource {
  _FakeSource({this.kind = SourceKind.webdav, String? key}) : _key = key;

  @override
  final SourceKind kind;
  final String? _key;

  @override
  String get key =>
      _key ?? (kind == SourceKind.local ? 'local:test' : 'webdav:test');
  @override
  String get name => 'test';
  @override
  bool get supportsDirect => true;

  @override
  DirectStream? directStream(Song song) => DirectStream(kind == SourceKind.local
      ? 'file:///tmp/a.mp3'
      : 'https://example.com/a.mp3');

  bool probeFails = false;

  @override
  Future<void> probe(Song song) async {
    if (probeFails) {
      throw const SocketException('Network is unreachable');
    }
  }
}

class _FakePlatformPlayer extends AudioPlayerPlatform {
  _FakePlatformPlayer(this.owner, super.id);

  final _FakeJustAudio owner;
  final _events = StreamController<PlaybackEventMessage>.broadcast();
  final loads = <LoadRequest>[];
  final seeks = <SeekRequest>[];
  int playCalls = 0;
  int pauseCalls = 0;

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  void emitProgress(Duration position) {
    if (_events.isClosed) return;
    _events.add(PlaybackEventMessage(
      processingState: ProcessingStateMessage.ready,
      updateTime: DateTime.now(),
      updatePosition: position,
      bufferedPosition: position,
      duration: owner.duration,
      icyMetadata: null,
      currentIndex: 0,
      androidAudioSessionId: null,
    ));
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    loads.add(request);
    emitProgress(Duration.zero);
    return LoadResponse(duration: owner.duration);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    playCalls++;
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    pauseCalls++;
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    seeks.add(request);
    emitProgress(request.position ?? Duration.zero);
    return SeekResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async =>
      SetVolumeResponse();
  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async =>
      SetSpeedResponse();
  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest request) async =>
      SetPitchResponse();
  @override
  Future<SetSkipSilenceResponse> setSkipSilence(
          SetSkipSilenceRequest request) async =>
      SetSkipSilenceResponse();
  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async =>
      SetLoopModeResponse();
  @override
  Future<SetShuffleModeResponse> setShuffleMode(
          SetShuffleModeRequest request) async =>
      SetShuffleModeResponse();
  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(
          SetShuffleOrderRequest request) async =>
      SetShuffleOrderResponse();

  Future<void> close() => _events.close();
}

class _FakeJustAudio extends JustAudioPlatform {
  final players = <String, _FakePlatformPlayer>{};
  final all = <_FakePlatformPlayer>[];
  Duration duration = const Duration(minutes: 5);

  Iterable<LoadRequest> get allLoads => all.expand((p) => p.loads);
  Iterable<SeekRequest> get allSeeks => all.expand((p) => p.seeks);
  _FakePlatformPlayer get current => players.values.last;

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final p = _FakePlatformPlayer(this, request.id);
    players[request.id] = p;
    all.add(p);
    return p;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(
      DisposePlayerRequest request) async {
    await players.remove(request.id)?.close();
    return DisposePlayerResponse();
  }

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
      DisposeAllPlayersRequest request) async {
    for (final p in players.values) {
      await p.close();
    }
    players.clear();
    return DisposeAllPlayersResponse();
  }
}

Song _song({String sourceKey = 'webdav:test', String source = 'webdav'}) =>
    Song(
      id: 0,
      sourceKey: sourceKey,
      title: '歌',
      source: source,
      sourceRef: 'a.mp3',
      fileSize: 0,
    );

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 20));

Future<void> _waitFor(bool Function() cond,
    {Duration timeout = const Duration(seconds: 3)}) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > timeout) fail('等待条件超时');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

int _seekMs(SeekRequest s) => (s.position ?? Duration.zero).inMilliseconds;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late JustAudioPlatform savedPlatform;
  late List<NetworkInterfaceData> rawNetwork;

  setUp(() {
    savedPlatform = JustAudioPlatform.instance;
    JustAudioPlatform.instance = _FakeJustAudio();
    rawNetwork = [
      const NetworkInterfaceData('wlan0', ['192.168.1.10']),
    ];
    NetworkInfo.debugInterfaceLoader = () async => rawNetwork;
    NetworkInfo.resetCache();
  });

  tearDown(() {
    JustAudioPlatform.instance = savedPlatform;
    NetworkInfo.debugInterfaceLoader = null;
    NetworkInfo.resetCache();
  });

  test('暂停态切网后恢复：重建实例并从锚点重载，旧实例不再 seek/play', () async {
    final fake = JustAudioPlatform.instance as _FakeJustAudio;
    final p = PlayerProvider();
    addTearDown(p.dispose);

    await p.playQueue([_song()], source: _FakeSource());
    await _settle();
    final first = fake.current;
    first.emitProgress(const Duration(seconds: 42));
    await _waitFor(() => p.position.inSeconds >= 42);
    await p.pauseFromNotifier();
    await _settle();
    expect(p.player.playing, isFalse);
    final oldSeeks = first.seeks.length;
    final oldPlays = first.playCalls;

    rawNetwork = [
      const NetworkInterfaceData('rmnet_data0', ['10.20.30.40']),
    ];
    await p.resumeFromNotifier();
    await _waitFor(
        () => fake.all.length == 2 && fake.all.last.loads.isNotEmpty);
    await _waitFor(
        () => fake.all.last.seeks.isNotEmpty && fake.all.last.playCalls > 0);
    final second = fake.all.last;

    expect(second, isNot(same(first)), reason: '切网后必须重建播放器实例');
    expect(first.seeks.length, oldSeeks, reason: '禁止在旧连接上 seek');
    expect(first.playCalls, oldPlays, reason: '禁止在旧连接上 play');
    expect(_seekMs(second.seeks.last), inInclusiveRange(41000, 44000));
    expect(p.player.playing, isTrue);
    expect(p.playing, isTrue);
  });

  test('播放中切网：指纹变化后恢复边沿重建实例并按当前位置重载', () async {
    final fake = JustAudioPlatform.instance as _FakeJustAudio;
    final p = PlayerProvider();
    addTearDown(p.dispose);

    await p.playQueue([_song()], source: _FakeSource());
    await _settle();
    final first = fake.current;
    first.emitProgress(const Duration(seconds: 55));
    await _waitFor(() => p.position.inSeconds >= 55);
    final oldSeeks = first.seeks.length;
    final oldPlays = first.playCalls;

    rawNetwork = [
      const NetworkInterfaceData('rmnet_data0', ['10.20.30.40']),
    ];
    await p.onSyncNetworkRecovered();
    await _waitFor(
        () => fake.all.length == 2 && fake.all.last.loads.isNotEmpty);
    await _waitFor(
        () => fake.all.last.seeks.isNotEmpty && fake.all.last.playCalls > 0);
    final second = fake.all.last;

    expect(first.seeks.length, oldSeeks, reason: '旧连接不得再 seek');
    expect(first.playCalls, oldPlays, reason: '旧连接不得再 play');
    expect(_seekMs(second.seeks.last), inInclusiveRange(54000, 57000));
    expect(p.player.playing, isTrue);

    // 重载后基线落在新网络指纹上，重复恢复边沿不得再重载。
    final loadsAfter = fake.allLoads.length;
    await p.onSyncNetworkRecovered();
    await _settle();
    expect(fake.all.length, 2);
    expect(fake.allLoads.length, loadsAfter);
  });

  test('播放中断网→恢复边沿（同网络指纹）：仍重建实例并按当前位置重载', () async {
    final fake = JustAudioPlatform.instance as _FakeJustAudio;
    final p = PlayerProvider();
    addTearDown(p.dispose);

    await p.playQueue([_song()], source: _FakeSource());
    await _settle();
    final first = fake.current;
    first.emitProgress(const Duration(seconds: 20));
    await _waitFor(() => p.position.inSeconds >= 20);
    final oldSeeks = first.seeks.length;
    final oldPlays = first.playCalls;

    p.onSyncNetworkLost();
    await p.onSyncNetworkRecovered();
    await _waitFor(
        () => fake.all.length == 2 && fake.all.last.loads.isNotEmpty);
    await _waitFor(
        () => fake.all.last.seeks.isNotEmpty && fake.all.last.playCalls > 0);
    final second = fake.all.last;

    expect(first.seeks.length, oldSeeks);
    expect(first.playCalls, oldPlays);
    expect(_seekMs(second.seeks.last), inInclusiveRange(19000, 21000));
    expect(p.player.playing, isTrue);
  });

  test('本地源不受切网/断网恢复影响：不重建、不重载', () async {
    final fake = JustAudioPlatform.instance as _FakeJustAudio;
    final p = PlayerProvider();
    addTearDown(p.dispose);
    final src = _FakeSource(kind: SourceKind.local, key: 'local:test');

    await p.playQueue(
      [_song(sourceKey: 'local:test', source: 'local')],
      source: src,
    );
    await _settle();
    final first = fake.current;
    first.emitProgress(const Duration(seconds: 30));
    await _waitFor(() => p.position.inSeconds >= 30);

    rawNetwork = [
      const NetworkInterfaceData('rmnet_data0', ['10.20.30.40']),
    ];
    p.onSyncNetworkLost();
    await p.onSyncNetworkRecovered();
    await _settle();
    expect(fake.all.length, 1);
    expect(first.loads, hasLength(1));
    expect(first.seeks, isEmpty);

    await p.pauseFromNotifier();
    await _settle();
    expect(p.player.playing, isFalse);
    final playsBeforeResume = first.playCalls;
    rawNetwork = [
      const NetworkInterfaceData('wlan0', ['192.168.1.99']),
    ];
    await p.resumeFromNotifier();
    await _waitFor(() => first.playCalls > playsBeforeResume);
    await _settle();
    expect(fake.all.length, 1, reason: '本地源恢复播放不得重建实例');
    expect(first.loads, hasLength(1));
    expect(first.seeks, isEmpty);
    expect(p.player.playing, isTrue);
  });

  test('播放态 seek 前发现网络指纹变化：先重建实例再定位，旧实例不 seek', () async {
    final fake = JustAudioPlatform.instance as _FakeJustAudio;
    final p = PlayerProvider();
    addTearDown(p.dispose);

    await p.playQueue([_song()], source: _FakeSource());
    await _settle();
    final first = fake.current;
    first.emitProgress(const Duration(seconds: 10));
    await _waitFor(() => p.position.inSeconds >= 10);
    final oldSeeks = first.seeks.length;

    rawNetwork = [
      const NetworkInterfaceData('rmnet_data0', ['10.20.30.40']),
    ];
    await p.seek(const Duration(seconds: 70));
    await _waitFor(
        () => fake.all.length == 2 && fake.all.last.loads.isNotEmpty);
    await _waitFor(
        () => fake.all.last.seeks.isNotEmpty && fake.all.last.playCalls > 0);
    final second = fake.all.last;

    expect(first.seeks.length, oldSeeks, reason: '旧连接上不得原生 seek');
    expect(_seekMs(second.seeks.last), inInclusiveRange(69000, 71000));
    expect(p.player.playing, isTrue);
  });

  test('暂停态 seek 前发现网络指纹变化：重建实例后定位并保持暂停', () async {
    final fake = JustAudioPlatform.instance as _FakeJustAudio;
    final p = PlayerProvider();
    addTearDown(p.dispose);

    await p.playQueue([_song()], source: _FakeSource());
    await _settle();
    final first = fake.current;
    first.emitProgress(const Duration(seconds: 30));
    await _waitFor(() => p.position.inSeconds >= 30);
    await p.pauseFromNotifier();
    await _settle();
    expect(p.player.playing, isFalse);
    final oldSeeks = first.seeks.length;

    rawNetwork = [
      const NetworkInterfaceData('rmnet_data0', ['10.20.30.40']),
    ];
    await p.seek(const Duration(seconds: 12));
    await _waitFor(
        () => fake.all.length == 2 && fake.all.last.loads.isNotEmpty);
    await _waitFor(() => fake.all.last.seeks.isNotEmpty);
    await _settle();
    final second = fake.all.last;

    expect(first.seeks.length, oldSeeks, reason: '旧连接上不得原生 seek');
    expect(_seekMs(second.seeks.last), inInclusiveRange(11000, 13000));
    expect(second.playCalls, 0, reason: '暂停态 seek 不得起播');
    expect(p.player.playing, isFalse);

    // 再次切网恢复：续播锚点应留在上一步 seek 后的 12s，而不是切网前的 30s。
    rawNetwork = [
      const NetworkInterfaceData('wlan0', ['192.168.1.99']),
    ];
    await p.resumeFromNotifier();
    await _waitFor(
        () => fake.all.length == 3 && fake.all.last.loads.isNotEmpty);
    await _waitFor(
        () => fake.all.last.seeks.isNotEmpty && fake.all.last.playCalls > 0);
    final third = fake.all.last;
    expect(_seekMs(third.seeks.last), inInclusiveRange(11000, 13000));
    expect(second.seeks.length, 1, reason: '第二次重载的实例不得再被旧连接 seek');
  });

  test('并发到达的多个恢复事件复用同一次播放器重建，不泄漏/覆盖实例', () async {
    final fake = JustAudioPlatform.instance as _FakeJustAudio;
    final p = PlayerProvider();
    addTearDown(p.dispose);

    await p.playQueue([_song()], source: _FakeSource());
    await _settle();
    final first = fake.current;
    first.emitProgress(const Duration(seconds: 18));
    await _waitFor(() => p.position.inSeconds >= 18);

    rawNetwork = [
      const NetworkInterfaceData('rmnet_data0', ['10.20.30.40']),
    ];
    await Future.wait([
      p.onSyncNetworkRecovered(),
      p.onSyncNetworkRecovered(),
    ]);
    await _waitFor(
        () => fake.all.length == 2 && fake.all.last.loads.isNotEmpty);
    await _waitFor(
        () => fake.all.last.seeks.isNotEmpty && fake.all.last.playCalls > 0);
    await _settle();

    expect(fake.all.length, 2, reason: '并发恢复只应重建一个新实例');
    expect(fake.all.last.loads, hasLength(1));
    expect(_seekMs(fake.all.last.seeks.last), inInclusiveRange(17000, 19000));
    expect(p.player.playing, isTrue);
    expect(p.playing, isTrue);
  });

  test('淡出暂停中网络恢复不自动重载/起播；反向打断播放时先重建再继续', () async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    final dir = await Directory.systemTemp.createTemp('selfmusic_net_fade_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    final index = LocalIndex();
    await index.open();
    final p = PlayerProvider();
    try {
      final settings = AppSettings(index)
        ..fadeEnabled = true
        ..fadeDurationMs = 5000;
      p.attachAppSettings(settings);
      final fake = JustAudioPlatform.instance as _FakeJustAudio;

      await p.playQueue([_song()], source: _FakeSource());
      await _settle();
      final first = fake.current;
      first.emitProgress(const Duration(seconds: 20));
      await _waitFor(() => p.position.inSeconds >= 20);

      unawaited(p.toggle());
      await _waitFor(() => !p.playing && p.player.playing);
      final firstPlays = first.playCalls;

      rawNetwork = [
        const NetworkInterfaceData('rmnet_data0', ['10.20.30.40']),
      ];
      await p.onSyncNetworkRecovered();
      await _settle();
      expect(fake.all.length, 1, reason: '淡出暂停中不得自动重建/起播');
      expect(first.loads, hasLength(1));
      expect(first.playCalls, firstPlays);

      // 淡出尚未完成，用户反向打断恢复播放：旧连接已失效，必须先重建重载。
      await p.toggle();
      await _waitFor(
          () => fake.all.length == 2 && fake.all.last.loads.isNotEmpty);
      await _waitFor(
          () => fake.all.last.seeks.isNotEmpty && fake.all.last.playCalls > 0);
      final second = fake.all.last;
      expect(_seekMs(second.seeks.last), inInclusiveRange(19000, 21000));
      expect(p.playing, isTrue);
      expect(p.player.playing, isTrue);
    } finally {
      p.dispose();
      await index.closeAndWait();
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
  });

  test('IPv6 临时地址与次级接口闪断不触发切网指纹失效', () async {
    rawNetwork = [
      const NetworkInterfaceData('wlan0', [
        '192.168.1.10',
        '2409:8a55:2630:4441:c789:696f:5bed:44a0',
        '2409:8a55:2630:4441:e05d:c3ff:fefb:73d0',
      ]),
      const NetworkInterfaceData('wlan1', [
        '192.168.1.99',
        '2409:8a55:2630:4441:291f:962c:74:3608',
      ]),
    ];
    final fake = JustAudioPlatform.instance as _FakeJustAudio;
    final p = PlayerProvider();
    addTearDown(p.dispose);

    await p.playQueue([_song()], source: _FakeSource());
    await _settle();
    final first = fake.current;
    first.emitProgress(const Duration(seconds: 10));
    await _waitFor(() => p.position.inSeconds >= 10);
    final epochBefore = p.playbackEpoch;
    final instanceBefore = p.playbackInstanceEpoch;

    // 日志中的典型噪声：wlan1 消失 + IPv6 临时后缀轮换。
    rawNetwork = [
      const NetworkInterfaceData('wlan0', [
        '192.168.1.10',
        '2409:8a55:2630:4441:1111:2222:3333:4444',
        'fe80::1',
      ]),
    ];
    await p.onSyncNetworkRecovered();
    await _settle();
    expect(p.debugNetworkStale, isFalse);
    expect(p.playbackEpoch, epochBefore);
    expect(p.playbackInstanceEpoch, instanceBefore);
    expect(fake.all.length, 1);
    expect(first.loads.length, 1);
  });

  test('切网重载失败时保留失效标记，网络恢复后再次重载并清除', () async {
    final savedBackoff = PlayerProvider.loadBackoff;
    final savedProbeInterval = PlayerProvider.netProbeInterval;
    PlayerProvider.loadBackoff = const [Duration.zero, Duration.zero];
    PlayerProvider.netProbeInterval = const Duration(milliseconds: 30);
    final fake = JustAudioPlatform.instance as _FakeJustAudio;
    final src = _FakeSource();
    final p = PlayerProvider();
    try {
      await p.playQueue([_song()], source: src);
      await _settle();
      final first = fake.current;
      first.emitProgress(const Duration(seconds: 30));
      await _waitFor(() => p.position.inSeconds >= 30);

      var attempts = 0;
      p.loadOverride = (s, source) async {
        attempts++;
        throw const SocketException('still offline');
      };
      src.probeFails = true;
      rawNetwork = [
        const NetworkInterfaceData('rmnet_data0', ['10.20.30.40']),
      ];
      await p.onSyncNetworkRecovered();
      expect(attempts, 3, reason: '单线路失败应走完既有装载重试');
      expect(p.debugNetworkStale, isTrue, reason: '重载失败后不得清除失效标记，否则下次恢复会误信旧连接');
      expect(p.player.playing, isFalse);

      // 线路恢复：等待态探针（或下一次恢复）重载成功后才解除失效标记。
      p.loadOverride = null;
      src.probeFails = false;
      await _waitFor(() =>
          fake.all.length > 1 &&
          !identical(fake.all.last, first) &&
          fake.all.last.loads.isNotEmpty &&
          fake.all.last.playCalls > 0 &&
          !p.debugNetworkStale);
      expect(_seekMs(fake.all.last.seeks.last), inInclusiveRange(29000, 31000));
      expect(p.player.playing, isTrue);
      expect(p.playing, isTrue);
    } finally {
      p.dispose();
      PlayerProvider.loadBackoff = savedBackoff;
      PlayerProvider.netProbeInterval = savedProbeInterval;
    }
  });
}
