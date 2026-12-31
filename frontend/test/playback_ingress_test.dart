import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:selfmusic/control/playback_ingress_gate.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/services/selfmusic_audio_handler.dart';

/// 多设备播控入口门 / 系统媒体抑制回归：
/// 入口门挂上后本机播放行为不能被改变；只有控制态才接管；
/// 统一执行器用 runWithoutIngress 绕过入口门；控制端模式系统媒体会话要清空并恢复，
/// 且恢复时只 force 推送一次（不能重复推 IPC）。

class _FakeSource extends MusicSource {
  @override
  String get key => 'webdav:test';
  @override
  String get name => 'test';
  @override
  SourceKind get kind => SourceKind.webdav;
  @override
  bool get supportsDirect => true;
  @override
  DirectStream? directStream(Song song) =>
      const DirectStream('https://example.com/a.mp3');
}

class _FakePlatformPlayer extends AudioPlayerPlatform {
  _FakePlatformPlayer(super.id);

  final _events = StreamController<PlaybackEventMessage>.broadcast();

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  void _emit(Duration position) {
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
  Future<LoadResponse> load(LoadRequest request) async {
    _emit(request.initialPosition ?? Duration.zero);
    return LoadResponse(duration: const Duration(minutes: 3));
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async => PlayResponse();

  @override
  Future<PauseResponse> pause(PauseRequest request) async => PauseResponse();

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    _emit(request.position ?? Duration.zero);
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

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async =>
      players[request.id] = _FakePlatformPlayer(request.id);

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

class _CountingHandler extends SelfMusicAudioHandler {
  int forceSyncs = 0;
  @override
  void sync({bool force = false}) {
    if (force) forceSyncs++;
    super.sync(force: force);
  }
}

class _Gate implements PlaybackIngressGate {
  _Gate({this.handled = false});

  bool handled;
  bool executeLocal = false;
  final requests = <LocalIngressRequest>[];
  @override
  bool groupTimelineOwnsQueue = false;
  @override
  bool remoteControlOwnsQueue = false;
  @override
  bool breakpointMirrorSuspended = false;
  int completedHooks = 0;
  int failedHooks = 0;
  int remoteCompletedHooks = 0;
  int remoteFailedHooks = 0;
  Object? lastError;

  @override
  Future<bool> interceptPlaybackCall(
      LocalIngressRequest request, Future<void> Function() runLocal) async {
    requests.add(request);
    if (!handled) return false;
    if (executeLocal) await runLocal();
    return true;
  }

  @override
  void onGroupTimelineTrackCompleted() => completedHooks++;

  @override
  void onGroupTimelineTrackFailed(Object error) {
    failedHooks++;
    lastError = error;
  }

  @override
  void onRemoteControlTrackCompleted() => remoteCompletedHooks++;

  @override
  void onRemoteControlTrackFailed(Object error) {
    remoteFailedHooks++;
    lastError = error;
  }
}

Song _song(String ref) => Song(
      id: ref.hashCode,
      sourceKey: 'webdav:test',
      title: ref,
      source: 'webdav',
      sourceRef: ref,
      fileSize: 100,
      duration: 180,
    );

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 40));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late JustAudioPlatform saved;

  setUp(() {
    saved = JustAudioPlatform.instance;
    JustAudioPlatform.instance = _FakeJustAudio();
  });

  tearDown(() {
    JustAudioPlatform.instance = saved;
  });

  test('本机模式入口门放行：播放/暂停/seek/切歌仍走原有 PlayerProvider 逻辑', () async {
    final player = PlayerProvider();
    addTearDown(player.dispose);
    player.attachSourceResolver((key) => key == 'webdav:test' ? _FakeSource() : null);
    final gate = _Gate();
    player.attachIngressGate(gate);

    await player.playQueue([_song('/x/a.flac'), _song('/x/b.flac')],
        source: _FakeSource(), playlistUuid: 'pl-1');
    await _settle();
    expect(player.current?.sourceRef, '/x/a.flac');
    expect(player.playing, isTrue);
    expect(gate.requests.single.method, 'playQueue');
    expect(gate.requests.single.args['playlistUuid'], 'pl-1');

    await player.toggle();
    await _settle();
    expect(player.playing, isFalse);
    expect(gate.requests.last.method, 'toggle');

    await player.toggle();
    await _settle();
    expect(player.playing, isTrue);

    await player.seek(const Duration(seconds: 10));
    await _settle();
    expect(player.position.inSeconds, 10);
    expect(gate.requests.last.method, 'seek');

    await player.next();
    await _settle();
    expect(player.current?.sourceRef, '/x/b.flac');
    expect(gate.requests.last.method, 'next');

    await player.prev();
    await _settle();
    expect(player.current?.sourceRef, '/x/a.flac');
    expect(gate.requests.last.method, 'prev');

    await player.requestSetMode(PlayMode.loopList);
    await _settle();
    expect(player.mode, PlayMode.loopList);
    expect(gate.requests.last.method, 'setMode');

    await player.stopFromNotifier(clearResume: false);
    await _settle();
    expect(gate.requests.last.method, 'stop');
    expect(player.playing, isFalse);
  });

  test('入口门接管时不执行本地动作；执行本地时不得重复执行', () async {
    final player = PlayerProvider();
    addTearDown(player.dispose);
    player.attachSourceResolver((key) => key == 'webdav:test' ? _FakeSource() : null);
    await player.playQueue([_song('/x/a.flac'), _song('/x/b.flac')],
        source: _FakeSource());
    await _settle();
    final gate = _Gate(handled: true);
    player.attachIngressGate(gate);

    // 控制端/被接管：入口门返回 true 且不跑本地，本机状态不能变化
    final beforeRef = player.current?.sourceRef;
    final beforePlaying = player.playing;
    await player.toggle();
    await player.next();
    await player.seek(const Duration(seconds: 30));
    await player.playAt(1);
    await _settle();
    expect(player.current?.sourceRef, beforeRef);
    expect(player.playing, beforePlaying);
    expect(player.position.inSeconds, isNot(30));
    expect(gate.requests.map((e) => e.method),
        containsAll(['toggle', 'next', 'seek', 'playAt']));

    // 被控端本机夺回：入口门自己调用 runLocal 并返回 true，动作只执行一次
    gate.executeLocal = true;
    await player.toggle();
    await _settle();
    expect(player.playing, isNot(beforePlaying));

    // 系统媒体键的停止与播放模式同样必须经过入口门
    gate.executeLocal = false;
    gate.handled = true;
    await player.requestSetMode(PlayMode.loopOne);
    await _settle();
    expect(player.mode, isNot(PlayMode.loopOne));
    expect(gate.requests.last.method, 'setMode');
    final playingBeforeStop = player.playing;
    await player.stopFromNotifier();
    await _settle();
    expect(player.playing, playingBeforeStop,
        reason: '入口门接管时 stop 不得绕过控制直接停本机');
    expect(gate.requests.last.method, 'stop');
    expect(gate.requests.last.args['clearResume'], true);
  });

  test('runWithoutIngress 绕过入口门，统一执行器可在控制态执行本机命令', () async {
    final player = PlayerProvider();
    addTearDown(player.dispose);
    player.attachSourceResolver((key) => key == 'webdav:test' ? _FakeSource() : null);
    await player.playQueue([_song('/x/a.flac')], source: _FakeSource());
    await _settle();
    final gate = _Gate(handled: true);
    player.attachIngressGate(gate);
    final callsBefore = gate.requests.length;
    final playingBefore = player.playing;

    await player.runWithoutIngress(player.toggle);
    await _settle();
    expect(player.playing, isNot(playingBefore));
    expect(gate.requests.length, callsBefore);

    await player.runWithoutIngress(
        () => player.seek(const Duration(seconds: 20)));
    await _settle();
    expect(player.position.inSeconds, 20);
    expect(gate.requests.length, callsBefore);
  });

  test('系统媒体抑制：控制端模式不推送，退出时只 force 推送一次', () async {
    final player = PlayerProvider();
    addTearDown(player.dispose);
    var suppressed = false;
    var syncCalls = 0;
    final forces = <bool>[];
    final sink = <bool>[];
    player.attachSystemMediaSuppressed(() => suppressed);
    player.attachSystemMediaSync(({bool force = false}) {
      syncCalls++;
      forces.add(force);
    });
    player.attachSystemMediaSuppressionSink(sink.add);

    player.refreshSystemMedia();
    expect(syncCalls, 1);
    expect(forces, [false]);

    suppressed = true;
    player.refreshSystemMedia();
    expect(syncCalls, 1, reason: '控制端模式下本机媒体会话必须保持静默');

    player.resyncSystemMediaAfterControlModeChange();
    expect(sink, [true]);
    expect(syncCalls, 1);
    expect(forces, [false]);

    suppressed = false;
    player.resyncSystemMediaAfterControlModeChange();
    expect(sink, [true, false]);
    expect(syncCalls, 2, reason: '退出控制模式只做一次 force 推送，不能重复调 systemMediaSync');
    expect(forces, [false, true]);
  });

  test('AudioService 处理器抑制时清空媒体项/播放态，恢复后重新同步', () async {
    final player = PlayerProvider();
    addTearDown(player.dispose);
    player.attachSourceResolver((key) => key == 'webdav:test' ? _FakeSource() : null);
    final handler = SelfMusicAudioHandler();
    player.attachAudioHandler(handler);
    await player.playQueue([_song('/x/a.flac')], source: _FakeSource());
    await _settle();
    expect(handler.mediaItem.valueOrNull?.title, '/x/a.flac');

    handler.setSuppressedForControl(true);
    expect(handler.mediaItem.valueOrNull, isNull);
    expect(handler.playbackState.value.processingState, AudioProcessingState.idle);
    expect(handler.playbackState.value.controls, isEmpty);
    expect(handler.playbackState.value.playing, isFalse);

    handler.setSuppressedForControl(false);
    handler.sync(force: true);
    expect(handler.mediaItem.valueOrNull?.title, '/x/a.flac');
    expect(handler.playbackState.value.processingState, AudioProcessingState.ready);
  });

  test('退出控制模式：系统媒体处理端与平台桥各只收到一次 force 同步', () async {
    final player = PlayerProvider();
    addTearDown(player.dispose);
    final handler = _CountingHandler();
    player.attachAudioHandler(handler);
    var bridgeForces = <bool>[];
    player.attachSystemMediaSync(({bool force = false}) {
      bridgeForces.add(force);
    });
    var suppressed = true;
    player.attachSystemMediaSuppressed(() => suppressed);

    player.resyncSystemMediaAfterControlModeChange();
    expect(handler.forceSyncs, 0);
    expect(bridgeForces, isEmpty);

    suppressed = false;
    player.resyncSystemMediaAfterControlModeChange();
    expect(handler.forceSyncs, 1,
        reason: '恢复本机媒体会话只能强制同步一次，不能 handler 内部和 Provider 各推一次');
    expect(bridgeForces, [true],
        reason: '恢复本机媒体会话只能强制同步一次，不能平台桥和 Provider 各推一次');
  });
}
