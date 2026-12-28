import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/services.dart';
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

class _ProxiedSource extends MusicSource {
  @override
  String get key => 'webdav:test';
  @override
  String get name => 'test';
  @override
  SourceKind get kind => SourceKind.webdav;
  @override
  SourceRoute get route => SourceRoute.proxy;
  @override
  bool get supportsDirect => true;

  @override
  Future<String?> userCachedFilePath(Song song) async => null;
  @override
  Future<String?> cachedFilePath(Song song) async => null;
  @override
  DirectStream? directStream(Song song) =>
      const DirectStream('https://origin.test/a.flac');
  @override
  String? proxyOrigin(Song song) => 'https://origin.test/a.flac';
  @override
  Future<Map<String, String>> proxyAuthHeaders(Song song,
          {String method = 'GET'}) async =>
      const {};

  int probeCalls = 0;
  bool probeFails = false;
  @override
  Future<void> probe(Song song) async {
    probeCalls++;
    if (probeFails) throw const SocketException('Network is unreachable');
  }
}

class _FakeApi {
  final startSecs = <double>[];
  String get baseUrl => 'https://backend.test';
  Future<String?> getAccessToken() async => null;
  String? transcodeStreamUrl(String origin, int bitrate,
      {String format = 'mp3', String loudnorm = 'off', double startSec = 0}) {
    startSecs.add(startSec);
    return 'https://backend.test/tc?origin=$origin&start_sec=$startSec';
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
  bool disposed = false;
  Duration buffered = Duration.zero;

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  void emitProgress(Duration position, {Duration? buffered}) {
    if (_events.isClosed) return;
    if (buffered != null) this.buffered = buffered;
    _events.add(PlaybackEventMessage(
      processingState: ProcessingStateMessage.ready,
      updateTime: DateTime.now(),
      updatePosition: position,
      bufferedPosition: this.buffered,
      duration: owner.duration,
      icyMetadata: null,
      currentIndex: 0,
      androidAudioSessionId: null,
    ));
  }

  void emitError(Object error) {
    if (_events.isClosed) return;
    _events.addError(error);
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    loads.add(request);
    if (owner.failNextLoad) {
      owner.failNextLoad = false;
      throw PlatformException(
          code: '500', message: 'transcode 429 Too Many Requests');
    }
    buffered = Duration.zero;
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
    final target = request.position ?? Duration.zero;
    if (buffered < target) buffered = target;
    emitProgress(target);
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
  bool failNextLoad = false;

  _FakePlatformPlayer get current => players.values.last;

  Iterable<LoadRequest> get allLoads => all.expand((p) => p.loads);
  Iterable<SeekRequest> get allSeeks => all.expand((p) => p.seeks);

  static String uriOf(LoadRequest r) {
    final src = r.audioSourceMessage;
    if (src is UriAudioSourceMessage) return src.uri;
    return src.toString();
  }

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
    final p = players.remove(request.id);
    p?.disposed = true;
    await p?.close();
    return DisposePlayerResponse();
  }

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
      DisposeAllPlayersRequest request) async {
    for (final p in players.values) {
      p.disposed = true;
      await p.close();
    }
    players.clear();
    return DisposeAllPlayersResponse();
  }
}

Song _song() => Song(
      id: 0,
      sourceKey: 'webdav:test',
      title: 'a.flac',
      source: 'webdav',
      sourceRef: 'a.flac',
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
  late Directory dir;
  late LocalIndex index;
  late AppSettings settings;
  late _FakeApi api;
  late _ProxiedSource source;
  late _FakeJustAudio fake;

  setUp(() async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    savedPlatform = JustAudioPlatform.instance;
    fake = _FakeJustAudio();
    JustAudioPlatform.instance = fake;
    rawNetwork = [
      const NetworkInterfaceData('wlan0', ['192.168.1.10'])
    ];
    NetworkInfo.debugInterfaceLoader = () async => rawNetwork;
    NetworkInfo.resetCache();
    dir = await Directory.systemTemp.createTemp('selfmusic_handover_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    index = LocalIndex();
    await index.open();
    settings = AppSettings(index)..transcodeMode = TranscodeMode.mobileOnly;
    api = _FakeApi();
    source = _ProxiedSource();
  });

  tearDown(() async {
    JustAudioPlatform.instance = savedPlatform;
    NetworkInfo.debugInterfaceLoader = null;
    NetworkInfo.resetCache();
    await index.closeAndWait();
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  PlayerProvider buildProvider() {
    final p = PlayerProvider()
      ..attachAppSettings(settings)
      ..attachApi(api);
    return p;
  }

  test('WiFi 直连缓冲→蜂窝 mobileOnly：备用转码预热并在边界切换', () async {
    final p = buildProvider();
    addTearDown(p.dispose);
    await p.playQueue([_song()],
        source: source).timeout(const Duration(seconds: 2));
    await _settle();
    final first = fake.current;
    expect(fake.all.length, 1);
    expect(_FakeJustAudio.uriOf(first.loads.single), contains('origin.test'));
    expect(api.startSecs, isEmpty, reason: 'WiFi 下 mobileOnly 不应转码');

    first.emitProgress(const Duration(seconds: 5),
        buffered: const Duration(seconds: 50));
    await _waitFor(() => p.position.inSeconds >= 5);

    // 切到蜂窝：直连会话继续播缓冲，同时预热转码流。
    rawNetwork = [
      const NetworkInterfaceData('rmnet_data0', ['10.20.30.40'])
    ];
    await p.onSyncNetworkRecovered();
    await _waitFor(
        () => fake.all.length == 2 && fake.all.last.loads.isNotEmpty);
    final standby = fake.all.last;
    expect(first.disposed, isFalse, reason: '旧会话在边界前不得释放');
    expect(first.pauseCalls, 0, reason: '旧会话在边界前不得被暂停');
    expect(p.player, same(p.player));
    expect(fake.all.length, 2);
    final tcUri = _FakeJustAudio.uriOf(standby.loads.single);
    expect(tcUri, contains('/tc?'));
    expect(tcUri, contains('start_sec='));
    expect(api.startSecs.last, closeTo(48.0, 0.01),
        reason: 'S = buffered(50s) - 安全余量(2s)');
    expect(standby.playCalls, 0, reason: '预热阶段不得起播');
    await _waitFor(() => p.debugStandbyReady);

    // A 播到边界 S：短淡出后切换活动会话为 B。
    first.emitProgress(const Duration(seconds: 48),
        buffered: const Duration(seconds: 50));
    await _waitFor(() =>
        fake.players.containsKey(standby.id) &&
        !fake.players.containsKey(first.id) &&
        standby.playCalls > 0 &&
        p.player.playing);
    expect(p.player, isNot(same(first)));
    expect(_FakeJustAudio.uriOf(standby.loads.single), contains('/tc?'));
    expect(p.position.inSeconds, inInclusiveRange(47, 52));
    expect(p.debugStandbyReady, isFalse);
    expect(p.debugHasStandby, isFalse);
    expect(p.debugBufferProtected, isFalse);
    expect(p.debugNetworkStale, isFalse);
    expect(first.seeks, isEmpty, reason: '旧会话切网后不得再原生 seek');
    expect(first.playCalls, 1, reason: '旧会话切网后不得再次起播');
  });

  test('蜂窝转码→WiFi：备用直连 seek 到 S 并在边界切换', () async {
    rawNetwork = [
      const NetworkInterfaceData('rmnet_data0', ['10.20.30.40'])
    ];
    final p = buildProvider();
    addTearDown(p.dispose);
    await p.playQueue([_song()],
        source: source).timeout(const Duration(seconds: 2));
    await _settle();
    final first = fake.current;
    expect(_FakeJustAudio.uriOf(first.loads.single), contains('/tc?'));
    expect(api.startSecs.first, 0);

    first.emitProgress(const Duration(seconds: 10),
        buffered: const Duration(seconds: 80));
    await _waitFor(() => p.position.inSeconds >= 10);

    rawNetwork = [
      const NetworkInterfaceData('wlan0', ['192.168.1.99'])
    ];
    await p.onSyncNetworkRecovered();
    await _waitFor(
        () => fake.all.length == 2 && fake.all.last.loads.isNotEmpty);
    final standby = fake.all.last;
    expect(_FakeJustAudio.uriOf(standby.loads.single), contains('origin.test'));
    expect(standby.seeks, isNotEmpty, reason: '直连备用需 seek 到 S');
    expect(_seekMs(standby.seeks.last), inInclusiveRange(77000, 79000));
    await _waitFor(() => p.debugStandbyReady);

    first.emitProgress(const Duration(seconds: 78),
        buffered: const Duration(seconds: 80));
    await _waitFor(() =>
        fake.players.containsKey(standby.id) &&
        !fake.players.containsKey(first.id) &&
        standby.playCalls > 0);
    expect(p.player.playing, isTrue);
    expect(p.position.inSeconds, inInclusiveRange(77, 82));
    expect(p.debugNetworkStale, isFalse);
  });

  test('同路由指纹变化：旧缓冲继续播并预热同路由新连接后切换', () async {
    final p = buildProvider();
    addTearDown(p.dispose);
    await p.playQueue([_song()],
        source: source).timeout(const Duration(seconds: 2));
    await _settle();
    final first = fake.current;
    first.emitProgress(const Duration(seconds: 5),
        buffered: const Duration(seconds: 40));
    await _waitFor(() => p.position.inSeconds >= 5);

    // 同是 WiFi，但 IP 变更（同一接口指纹变化）。
    rawNetwork = [
      const NetworkInterfaceData('wlan0', ['192.168.1.77'])
    ];
    await p.onSyncNetworkRecovered();
    await _waitFor(
        () => fake.all.length == 2 && fake.all.last.loads.isNotEmpty);
    final standby = fake.all.last;
    expect(_FakeJustAudio.uriOf(standby.loads.single), contains('origin.test'));
    expect(first.pauseCalls, 0);
    await _waitFor(() => p.debugStandbyReady);

    first.emitProgress(const Duration(seconds: 38),
        buffered: const Duration(seconds: 40));
    await _waitFor(
        () => !fake.players.containsKey(first.id) && standby.playCalls > 0);
  });

  test('整首已缓冲：不曲中切链路、不重载，自然播完', () async {
    settings.transcodeMode = TranscodeMode.always;
    final p = buildProvider();
    addTearDown(p.dispose);
    await p.playQueue([_song()],
        source: source).timeout(const Duration(seconds: 2));
    await _settle();
    final first = fake.current;
    first.emitProgress(const Duration(seconds: 20),
        buffered: const Duration(minutes: 5));
    await _waitFor(() => p.position.inSeconds >= 20);

    rawNetwork = [
      const NetworkInterfaceData('rmnet_data0', ['10.20.30.40'])
    ];
    await p.onSyncNetworkRecovered();
    await _settle();
    expect(fake.all.length, 1, reason: '整首已缓冲不得创建备用/重建');
    expect(first.pauseCalls, 0);
    expect(p.player.playing, isTrue);
    expect(p.debugBufferProtected, isFalse);
  });

  test('备用预热失败（429）：旧会话继续播缓冲，耗尽后降级重载', () async {
    final p = buildProvider();
    addTearDown(p.dispose);
    final savedWindow = PlayerProvider.bufferStallWindow;
    addTearDown(() => PlayerProvider.bufferStallWindow = savedWindow);
    await p.playQueue([_song()],
        source: source).timeout(const Duration(seconds: 2));
    await _settle();
    final first = fake.current;
    first.emitProgress(const Duration(seconds: 5),
        buffered: const Duration(seconds: 30));
    await _waitFor(() => p.position.inSeconds >= 5);

    fake.failNextLoad = true; // 备用转码请求 429
    rawNetwork = [
      const NetworkInterfaceData('rmnet_data0', ['10.20.30.40'])
    ];
    await p.onSyncNetworkRecovered();
    await _waitFor(() => !p.debugHasStandby);
    expect(fake.all.length, 2);
    final failedStandby = fake.all.last;
    expect(failedStandby.playCalls, 0);
    expect(first.pauseCalls, 0, reason: '预热失败不得打断旧缓冲');
    expect(p.player.playing, isTrue);

    // 原生位置停住（缓冲耗尽）→ 结束保护并从最新位置重载。
    await _waitFor(
        () => fake.all.length == 3 && !fake.players.containsKey(first.id),
        timeout: const Duration(seconds: 5));
    final reloaded = fake.all.last;
    expect(_FakeJustAudio.uriOf(reloaded.loads.single), contains('/tc?'));
    expect(api.startSecs.last, inInclusiveRange(4, 7));
    expect(reloaded.playCalls, greaterThan(0));
    expect(p.player.playing, isTrue);
  });

  test('暂停取消备用预热且不自动起播；恢复播放按既有规则重载', () async {
    final p = buildProvider();
    addTearDown(p.dispose);
    await p.playQueue([_song()],
        source: source).timeout(const Duration(seconds: 2));
    await _settle();
    final first = fake.current;
    first.emitProgress(const Duration(seconds: 5),
        buffered: const Duration(seconds: 50));
    await _waitFor(() => p.position.inSeconds >= 5);

    rawNetwork = [
      const NetworkInterfaceData('rmnet_data0', ['10.20.30.40'])
    ];
    await p.onSyncNetworkRecovered();
    await _waitFor(
        () => fake.all.length == 2 && fake.all.last.loads.isNotEmpty);
    final standby = fake.all.last;
    await _waitFor(() => p.debugStandbyReady);

    await p.pauseFromNotifier();
    await _waitFor(() => standby.disposed);
    expect(p.player.playing, isFalse);
    expect(p.debugHasStandby, isFalse);
    expect(p.debugNetworkStale, isTrue);
    expect(standby.playCalls, 0);

    await p.resumeFromNotifier();
    await _waitFor(() =>
        fake.all.length == 3 &&
        fake.all.last.loads.isNotEmpty &&
        fake.all.last.playCalls > 0);
    expect(fake.all.last, isNot(same(first)));
    expect(fake.all.last, isNot(same(standby)));
    expect(api.startSecs.last, inInclusiveRange(4, 7),
        reason: '恢复后按新网络策略走转码并用当前绝对位置作为 start_sec');
  });

  test('seek 取消备用会话并按目标位置重载', () async {
    final p = buildProvider();
    addTearDown(p.dispose);
    await p.playQueue([_song()],
        source: source).timeout(const Duration(seconds: 2));
    await _settle();
    final first = fake.current;
    first.emitProgress(const Duration(seconds: 5),
        buffered: const Duration(seconds: 50));
    await _waitFor(() => p.position.inSeconds >= 5);

    rawNetwork = [
      const NetworkInterfaceData('rmnet_data0', ['10.20.30.40'])
    ];
    await p.onSyncNetworkRecovered();
    await _waitFor(
        () => fake.all.length == 2 && fake.all.last.loads.isNotEmpty);
    final standby = fake.all.last;
    await _waitFor(() => p.debugStandbyReady);

    await p.seek(const Duration(seconds: 20));
    await _waitFor(() =>
        standby.disposed &&
        fake.all.length == 3 &&
        fake.all.last.loads.isNotEmpty &&
        fake.all.last.playCalls > 0);
    final reloaded = fake.all.last;
    expect(_FakeJustAudio.uriOf(reloaded.loads.single), contains('/tc?'));
    expect(api.startSecs.last, inInclusiveRange(19, 21));
    expect(reloaded.playCalls, greaterThan(0));
    expect(p.position.inSeconds, inInclusiveRange(19, 22));
  });

  test('网络类播放错误且缓冲仍在：先延后失败，旧会话继续推进', () async {
    final p = buildProvider();
    addTearDown(p.dispose);
    final savedReserve = PlayerProvider.bufferHandoverReserve;
    addTearDown(() => PlayerProvider.bufferHandoverReserve = savedReserve);
    // 让 S 不可计算以只验证基础层错误延后（不启动备用）。
    PlayerProvider.bufferHandoverReserve = const Duration(seconds: 100);
    await p.playQueue([_song()],
        source: source).timeout(const Duration(seconds: 2));
    await _settle();
    final first = fake.current;
    first.emitProgress(const Duration(seconds: 5),
        buffered: const Duration(seconds: 40));
    await _waitFor(() => p.position.inSeconds >= 5);

    first.emitError(PlatformException(code: '1003', message: 'Source error'));
    await _settle();
    expect(fake.all.length, 1, reason: '缓冲保护期间不得重建');
    expect(first.disposed, isFalse);
    expect(p.debugBufferProtected, isTrue);
    expect(p.player.playing, isTrue);

    // 原生位置继续推进：保持保护，不进入等待/重建。
    first.emitProgress(const Duration(seconds: 10),
        buffered: const Duration(seconds: 40));
    await _settle();
    expect(fake.all.length, 1);
    expect(p.debugBufferProtected, isTrue);
    expect(p.reconnecting, isFalse);
  });

  test('播放期指纹巡检（无需同步边沿）触发双会话预热交接', () async {
    final savedWatch = PlayerProvider.networkWatchInterval;
    addTearDown(() => PlayerProvider.networkWatchInterval = savedWatch);
    PlayerProvider.networkWatchInterval = const Duration(milliseconds: 40);
    final p = buildProvider();
    addTearDown(p.dispose);
    await p.playQueue([_song()],
        source: source).timeout(const Duration(seconds: 2));
    await _settle();
    final first = fake.current;
    first.emitProgress(const Duration(seconds: 5),
        buffered: const Duration(seconds: 50));
    await _waitFor(() => p.position.inSeconds >= 5);

    // 只改变网络快照，不调用 onSyncNetworkRecovered。
    rawNetwork = [
      const NetworkInterfaceData('rmnet_data0', ['10.20.30.40'])
    ];
    await _waitFor(() => fake.all.length == 2 && fake.all.last.loads.isNotEmpty,
        timeout: const Duration(seconds: 3));
    final standby = fake.all.last;
    expect(_FakeJustAudio.uriOf(standby.loads.single), contains('/tc?'));
    expect(first.pauseCalls, 0);
    await _waitFor(() => p.debugStandbyReady);
    first.emitProgress(const Duration(seconds: 48),
        buffered: const Duration(seconds: 50));
    await _waitFor(
        () => !fake.players.containsKey(first.id) && standby.playCalls > 0);
    expect(p.player.playing, isTrue);
  });

  test('切歌取消备用预热，旧歌曲/备用事件不串入新曲', () async {
    final p = buildProvider();
    addTearDown(p.dispose);
    final other = Song(
      id: 1,
      sourceKey: 'webdav:test',
      title: 'b.flac',
      source: 'webdav',
      sourceRef: 'b.flac',
      fileSize: 0,
    );
    await p.playQueue([_song(), other],
        source: source).timeout(const Duration(seconds: 2));
    await _settle();
    final first = fake.current;
    first.emitProgress(const Duration(seconds: 5),
        buffered: const Duration(seconds: 50));
    await _waitFor(() => p.position.inSeconds >= 5);

    rawNetwork = [
      const NetworkInterfaceData('rmnet_data0', ['10.20.30.40'])
    ];
    await p.onSyncNetworkRecovered();
    await _waitFor(
        () => fake.all.length == 2 && fake.all.last.loads.isNotEmpty);
    final standby = fake.all.last;
    await _waitFor(() => p.debugStandbyReady);

    final activePlayer = p.player;
    await p.next();
    await _waitFor(() =>
        standby.disposed &&
        p.current?.sourceRef == 'b.flac' &&
        first.loads.length >= 2);
    // 新曲装载在蜂窝网络策略下走转码，直接复用活动实例，不提升备用会话。
    await _waitFor(() =>
        _FakeJustAudio.uriOf(first.loads.last).contains('/tc?') &&
        first.playCalls >= 2);
    expect(p.current?.sourceRef, 'b.flac');
    expect(p.player, same(activePlayer));
    expect(p.debugHasStandby, isFalse);
    expect(p.debugBufferProtected, isFalse);
    expect(standby.playCalls, 0);
    // 备用会话在取消后不得到达边界被错误提升/串入新状态。
    standby.emitProgress(const Duration(seconds: 50),
        buffered: const Duration(seconds: 60));
    await _settle();
    expect(p.player, same(activePlayer));
    expect(p.player.playing, isTrue);
  });
}
