import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/player_provider.dart';

/// 统一失败处置（探测分诊 → 重连/切源/缓存/等待/跳歌）回归。
class _FakeSource extends MusicSource {
  _FakeSource(this.key);

  @override
  final String key;
  @override
  String get name => key;
  @override
  SourceKind get kind => SourceKind.webdav;
  @override
  bool get supportsDirect => true;

  /// 探测失败时抛出的异常；null 表示探测成功。
  Object? probeError;

  /// 返回的本地缓存路径（null=无缓存）。
  String? cachedPath;

  @override
  Future<void> probe(Song song) async {
    if (probeError != null) throw probeError!;
  }

  @override
  DirectStream? directStream(Song song) =>
      DirectStream('https://example.com/$key/${song.sourceRef}');

  @override
  Future<String?> userCachedFilePath(Song song) async => cachedPath;

  @override
  Future<String?> cachedFilePath(Song song) async => cachedPath;
}

class _FakePlatformPlayer extends AudioPlayerPlatform {
  _FakePlatformPlayer(this._owner, super.id);

  final _FakeJustAudio _owner;
  final _events = StreamController<PlaybackEventMessage>.broadcast();
  final loads = <LoadRequest>[];

  void emitProgress(Duration position) {
    _events.add(PlaybackEventMessage(
      processingState: ProcessingStateMessage.ready,
      updateTime: DateTime.now(),
      updatePosition: position,
      bufferedPosition: position,
      duration: const Duration(minutes: 3),
      icyMetadata: null,
      currentIndex: 0,
      androidAudioSessionId: null,
    ));
  }

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    loads.add(request);
    final source = request.audioSourceMessage;
    if (source is UriAudioSourceMessage) _owner.loadedUris.add(source.uri);
    emitProgress(Duration.zero);
    return LoadResponse(duration: const Duration(minutes: 3));
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async => PlayResponse();
  @override
  Future<PauseResponse> pause(PauseRequest request) async => PauseResponse();
  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    if (!_owner.suppressSeekProgress) {
      emitProgress(
          (request.position ?? Duration.zero) + _owner.seekProgressAdvance);
    }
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
  final loadedUris = <String>[];

  /// 为真时 seek 不回报位置事件（模拟恢复后位置验证永不通过）。
  bool suppressSeekProgress = false;

  /// 模拟真实播放器 seek 到位后位置继续前进，供恢复阶梯验证成功。
  Duration seekProgressAdvance = Duration.zero;

  Iterable<LoadRequest> get allLoads => all.expand((p) => p.loads);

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

Song _song(String ref, {String sourceKey = 'webdav:primary'}) => Song(
      id: 0,
      sourceKey: sourceKey,
      title: ref,
      source: 'webdav',
      sourceRef: ref,
      fileSize: 0,
    );

Future<void> _waitFor(bool Function() cond,
    {Duration timeout = const Duration(seconds: 3)}) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > timeout) fail('等待条件超时');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late JustAudioPlatform saved;
  final savedProbeTimeout = PlayerProvider.netProbeTimeout;
  final savedProbeInterval = PlayerProvider.netProbeInterval;
  final savedBackoff = PlayerProvider.loadBackoff;

  setUp(() {
    saved = JustAudioPlatform.instance;
    JustAudioPlatform.instance = _FakeJustAudio();
    PlayerProvider.netProbeTimeout = const Duration(milliseconds: 200);
    PlayerProvider.netProbeInterval = const Duration(milliseconds: 25);
    PlayerProvider.loadBackoff = const [Duration.zero, Duration.zero];
  });

  tearDown(() {
    JustAudioPlatform.instance = saved;
    PlayerProvider.netProbeTimeout = savedProbeTimeout;
    PlayerProvider.netProbeInterval = savedProbeInterval;
    PlayerProvider.loadBackoff = savedBackoff;
  });

  test('鉴权失败不跳歌、不挂起', () async {
    final fake = JustAudioPlatform.instance as _FakeJustAudio;
    final src = _FakeSource('webdav:primary');
    final p = PlayerProvider();
    addTearDown(p.dispose);

    await p.playQueue([_song('a.mp3'), _song('b.mp3')], source: src);
    src.probeError = const SourceAuthException('HTTP 401');
    final loadsBefore = fake.allLoads.length;

    await p.debugHandleFailure(
      _song('a.mp3'),
      const SourceAuthException('HTTP 401'),
      at: const Duration(seconds: 5),
      allowSkip: true,
    );

    expect(p.current?.sourceRef, 'a.mp3', reason: '鉴权是源级问题，不能跳歌');
    expect(p.reconnecting, isFalse, reason: '鉴权失败不应进入网络等待态');
    expect(p.debugCacheFallback, isFalse);
    expect(fake.allLoads.length, loadsBefore, reason: '不应重新装载');
  });

  test('全部候选缺失 → allowSkip=true 时跳下一首', () async {
    final src = _FakeSource('webdav:primary');
    final p = PlayerProvider();
    addTearDown(p.dispose);

    await p.playQueue([_song('a.mp3'), _song('b.mp3')], source: src);
    src.probeError = StateError('404 not found');

    await p.debugHandleFailure(
      _song('a.mp3'),
      StateError('404 not found'),
      at: const Duration(seconds: 5),
      allowSkip: true,
    );

    await _waitFor(() => p.current?.sourceRef == 'b.mp3');
    expect(p.current?.sourceRef, 'b.mp3');
  });

  test('全部候选缺失 → allowSkip=false 时不跳歌（手动点播口径）', () async {
    final src = _FakeSource('webdav:primary');
    final p = PlayerProvider();
    addTearDown(p.dispose);

    await p.playQueue([_song('a.mp3'), _song('b.mp3')], source: src);
    src.probeError = StateError('404 not found');

    await p.debugHandleFailure(
      _song('a.mp3'),
      StateError('404 not found'),
      at: const Duration(seconds: 5),
      allowSkip: false,
    );

    expect(p.current?.sourceRef, 'a.mp3');
    expect(p.reconnecting, isFalse);
  });

  test('主源不可达、备用可达 → 探测后直接切备用', () async {
    final fake = JustAudioPlatform.instance as _FakeJustAudio;
    final primary = _FakeSource('webdav:primary');
    final backup = _FakeSource('webdav:backup');
    final p = PlayerProvider();
    addTearDown(p.dispose);

    p.attachLineCandidates((_) => [(primary, 0), (backup, 1)]);
    p.attachSourceResolver((key) => key == primary.key ? primary : null);

    await p.playQueue([_song('a.mp3')], source: primary);
    primary.probeError = const SocketException('unreachable');

    await p.debugHandleFailure(
      _song('a.mp3'),
      const SocketException('unreachable'),
      at: const Duration(seconds: 10),
      allowSkip: true,
    );

    await _waitFor(() => p.curLine == 1);
    expect(p.curLine, 1);
    expect(fake.loadedUris.last, contains('webdav:backup'),
        reason: '应直接装载备用的 URL');
  });

  test('当前备用线路可达：机制恢复留在备用，不切回主源', () async {
    final savedReopenLoad = PlayerProvider.recoveryReopenLoadDeadline;
    final savedReopenSeek = PlayerProvider.recoveryReopenSeekDeadline;
    final savedVerify = PlayerProvider.recoveryVerifyWindow;
    addTearDown(() {
      PlayerProvider.recoveryReopenLoadDeadline = savedReopenLoad;
      PlayerProvider.recoveryReopenSeekDeadline = savedReopenSeek;
      PlayerProvider.recoveryVerifyWindow = savedVerify;
    });
    PlayerProvider.recoveryReopenLoadDeadline =
        const Duration(milliseconds: 500);
    PlayerProvider.recoveryReopenSeekDeadline =
        const Duration(milliseconds: 250);
    PlayerProvider.recoveryVerifyWindow = const Duration(milliseconds: 300);

    final fake = JustAudioPlatform.instance as _FakeJustAudio;
    final primary = _FakeSource('webdav:primary');
    final backup = _FakeSource('webdav:backup');
    final p = PlayerProvider();
    addTearDown(p.dispose);

    p.attachLineCandidates((_) => [(primary, 0), (backup, 1)]);
    p.attachSourceResolver((key) => key == primary.key ? primary : backup);

    await p.playQueue([_song('a.mp3')], source: primary);
    expect(p.curLine, 0);

    // 第一次失败：主源不可达 → 切到备用。
    primary.probeError = const SocketException('unreachable');
    await p.debugHandleFailure(
      _song('a.mp3'),
      const SocketException('unreachable'),
      at: const Duration(seconds: 10),
      allowSkip: true,
      skipCheapSteps: true,
    );
    await _waitFor(() => p.curLine == 1);
    expect(fake.loadedUris.last, contains('/webdav:backup/'));

    // 第二次失败：两条都可达，当前在备用 → 必须在备用做恢复。
    primary.probeError = null;
    fake.seekProgressAdvance = const Duration(seconds: 2);
    final loadsBefore = fake.allLoads.length;
    await p.debugHandleFailure(
      _song('a.mp3'),
      const SocketException('unreachable'),
      at: const Duration(seconds: 10),
      allowSkip: true,
      skipCheapSteps: true,
    );
    await _waitFor(() => fake.allLoads.length > loadsBefore);
    expect(p.curLine, 1, reason: '当前备用可达不得因候选首项是主源而切回');
    expect(fake.loadedUris.last, contains('/webdav:backup/'));
    expect(p.current?.sourceRef, 'a.mp3', reason: '恢复成功不得跳歌');
  });

  test('两条线路都已试过：耗尽后停止切换，不形成主备乒乓', () async {
    final savedReopenLoad = PlayerProvider.recoveryReopenLoadDeadline;
    final savedReopenSeek = PlayerProvider.recoveryReopenSeekDeadline;
    final savedVerify = PlayerProvider.recoveryVerifyWindow;
    addTearDown(() {
      PlayerProvider.recoveryReopenLoadDeadline = savedReopenLoad;
      PlayerProvider.recoveryReopenSeekDeadline = savedReopenSeek;
      PlayerProvider.recoveryVerifyWindow = savedVerify;
    });
    PlayerProvider.recoveryReopenLoadDeadline =
        const Duration(milliseconds: 500);
    PlayerProvider.recoveryReopenSeekDeadline =
        const Duration(milliseconds: 250);
    PlayerProvider.recoveryVerifyWindow = const Duration(milliseconds: 120);

    final fake = JustAudioPlatform.instance as _FakeJustAudio;
    final primary = _FakeSource('webdav:primary');
    final backup = _FakeSource('webdav:backup');
    final p = PlayerProvider();
    addTearDown(p.dispose);

    p.attachLineCandidates((_) => [(primary, 0), (backup, 1)]);
    p.attachSourceResolver((key) => key == primary.key ? primary : backup);
    await p.playQueue([_song('a.mp3')], source: primary);

    // 恢复位置验证永不通过：每次阶梯都会耗尽。
    fake.suppressSeekProgress = true;

    // 第一次失败：主源预算耗尽 → 切到备用（仅一次）。
    await p.debugHandleFailure(
      _song('a.mp3'),
      const SocketException('unreachable'),
      at: const Duration(seconds: 10),
      skipCheapSteps: true,
    );
    expect(p.curLine, 1);
    expect(fake.loadedUris.last, contains('/webdav:backup/'));

    // 第二次失败：备用预算耗尽 → 两条已试完，停在备用兜底，不切回主源。
    final loadsBefore = fake.allLoads.length;
    await p.debugHandleFailure(
      _song('a.mp3'),
      const SocketException('unreachable'),
      at: const Duration(seconds: 10),
      skipCheapSteps: true,
    );
    expect(p.curLine, 1);
    final newUris = fake.loadedUris.skip(loadsBefore);
    expect(newUris, isNotEmpty);
    expect(newUris.every((u) => u.contains('/webdav:backup/')), isTrue,
        reason: '已试过的主源不得被再次切回');
  });

  test('全候选不可达且无缓存 → 进入等待；备用恢复后切到备用', () async {
    final fake = JustAudioPlatform.instance as _FakeJustAudio;
    final primary = _FakeSource('webdav:primary');
    final backup = _FakeSource('webdav:backup');
    final p = PlayerProvider();
    addTearDown(p.dispose);

    p.attachLineCandidates((_) => [(primary, 0), (backup, 1)]);
    p.attachSourceResolver((key) => key == primary.key ? primary : null);

    await p.playQueue([_song('a.mp3')], source: primary);
    primary.probeError = const SocketException('unreachable');
    backup.probeError = const SocketException('unreachable');

    await p.debugHandleFailure(
      _song('a.mp3'),
      const SocketException('unreachable'),
      at: const Duration(seconds: 10),
      allowSkip: false,
    );
    await _waitFor(() => p.reconnecting);
    expect(p.reconnecting, isTrue);
    expect(p.current?.sourceRef, 'a.mp3');

    // 备用恢复、主源仍不可达 → 周期探测应选备用并重开。
    backup.probeError = null;
    await _waitFor(() => !p.reconnecting);
    await _waitFor(() => p.curLine == 1);
    expect(p.curLine, 1);
    expect(fake.loadedUris.last, contains('webdav:backup'));
  });

  test('网络不可用有本地缓存 → 切缓存播放；下次装载优先网络', () async {
    final fake = JustAudioPlatform.instance as _FakeJustAudio;
    final dir = await Directory.systemTemp.createTemp('selfmusic_cache_test');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final cacheFile = File('${dir.path}/cached.dat');
    await cacheFile.writeAsBytes([1, 2, 3]);

    final src = _FakeSource('webdav:primary');
    final p = PlayerProvider();
    addTearDown(p.dispose);

    await p.playQueue([_song('a.mp3')], source: src);
    src.cachedPath = cacheFile.path;
    src.probeError = const SocketException('unreachable');

    await p.debugHandleFailure(
      _song('a.mp3'),
      const SocketException('unreachable'),
      at: const Duration(seconds: 5),
      allowSkip: true,
    );

    expect(p.debugCacheFallback, isTrue, reason: '应切到本地缓存兜底');
    expect(p.reconnecting, isFalse, reason: '缓存兜底不显示等待态');
    expect(fake.loadedUris.last, contains('file://'));

    // 网络恢复后的下一次装载：优先尝试网络而不是缓存。
    src.probeError = null;
    await p.playQueue([_song('a.mp3')], source: src);
    expect(fake.loadedUris.last, startsWith('https://example.com/'),
        reason: '缓存兜底后的下次装载应切回网络源');
    expect(p.debugCacheFallback, isFalse);
  });

  test('缓存兜底播放中不主动切回（下次装载再切）', () async {
    final dir = await Directory.systemTemp.createTemp('selfmusic_cache_test2');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final cacheFile = File('${dir.path}/cached.dat');
    await cacheFile.writeAsBytes([1, 2, 3]);

    final src = _FakeSource('webdav:primary');
    final p = PlayerProvider();
    addTearDown(p.dispose);

    await p.playQueue([_song('a.mp3')], source: src);
    src.cachedPath = cacheFile.path;
    src.probeError = const SocketException('unreachable');

    await p.debugHandleFailure(
      _song('a.mp3'),
      const SocketException('unreachable'),
      at: const Duration(seconds: 5),
      allowSkip: true,
    );
    expect(p.debugCacheFallback, isTrue);

    // 网络已恢复，但当前处于缓存兜底态：不立即打断。
    src.probeError = null;
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(p.debugCacheFallback, isTrue, reason: '缓存兜底不曲中切回，等下次装载');
    expect(p.reconnecting, isFalse);
  });
}
