import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/control/control_models.dart';
import 'package:selfmusic/control/playback_control_provider.dart';
import 'package:selfmusic/control/playback_executor.dart';
import 'package:selfmusic/data/deep_list.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/local/song_weight_store.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/playback/playback_runtime.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:sqlite3/open.dart';

/// 统一执行器回归：遥控/续播/齐播的最终动作必须只调用 PlayerProvider
/// 同一套公开功能，尤其 START_QUEUE 必须保留计划 playlistUuid 与原始下标/长度。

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

class _FakeSource extends MusicSource {
  @override
  String get key => 'webdav:exec';
  @override
  String get name => 'exec';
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
  int loadCalls = 0;
  bool failSeekTimeout = false;
  final seeks = <int>[];

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  void _emit(Duration position,
      {ProcessingStateMessage state = ProcessingStateMessage.ready}) {
    _events.add(PlaybackEventMessage(
      processingState: state,
      updateTime: DateTime.now(),
      updatePosition: position,
      bufferedPosition: position,
      duration: const Duration(minutes: 3),
      icyMetadata: null,
      currentIndex: 0,
      androidAudioSessionId: null,
    ));
  }

  /// 测试注入一条真实原生位置推进事件。
  void emitProgress(Duration position) => _emit(position);

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    loadCalls++;
    _emit(request.initialPosition ?? Duration.zero);
    return LoadResponse(duration: const Duration(minutes: 3));
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async => PlayResponse();

  @override
  Future<PauseResponse> pause(PauseRequest request) async => PauseResponse();

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    seeks.add((request.position ?? Duration.zero).inMilliseconds);
    if (failSeekTimeout) {
      final error = PlatformException(
        code: 'seekTimeout',
        message: '原生 seek 未在预期时间内完成',
      );
      _events.addError(error);
      throw error;
    }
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

class _SpyPlayer extends PlayerProvider {
  final events = <String>[];

  @override
  Future<void> playQueue(
    List<Song> songs, {
    int index = 0,
    MusicSource? source,
    String? playlistUuid,
    bool resumeFromBreakpoint = false,
    String? contextKey,
    bool resetAnchor = false,
    bool switchAnchor = false,
    bool play = true,
    bool trustQueue = false,
    String? preloadScope,
  }) {
    events.add('playQueue:play=$play:trust=$trustQueue');
    return super.playQueue(
      songs,
      index: index,
      source: source,
      playlistUuid: playlistUuid,
      resumeFromBreakpoint: resumeFromBreakpoint,
      contextKey: contextKey,
      resetAnchor: resetAnchor,
      switchAnchor: switchAnchor,
      play: play,
      trustQueue: trustQueue,
      preloadScope: preloadScope,
    );
  }

  @override
  Future<void> seek(Duration d) {
    events.add('seek:${d.inMilliseconds}');
    return super.seek(d);
  }

  @override
  Future<void> toggle() {
    events.add('toggle:before=$playing');
    return super.toggle();
  }
}

Song _song(String ref) => Song(
      id: ref.hashCode,
      sourceKey: 'webdav:exec',
      title: ref,
      source: 'webdav',
      sourceRef: ref,
      fileSize: 100,
      duration: 180,
    );

QueuePlan _plan(String playlistUuid) => QueuePlan(
      portable: true,
      playMode: 'loopList',
      playlistUuid: playlistUuid,
      items: [
        QueuePlanItem.fromSong(_song('/x/a.flac')),
        QueuePlanItem.fromSong(_song('/x/b.flac')),
      ],
    );

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 80));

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

  Future<(LocalIndex, PlayerProvider, String, PlaybackExecutor)> setup(
      {bool spy = false}) async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    final dir = await Directory.systemTemp.createTemp('selfmusic_exec_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    final index = LocalIndex();
    await index.open();
    final pid = await index.createPlaylist('p');
    final uuid = index.playlistUuidOf(pid)!;
    await index.addPlaylistItem(pid,
        sourceKey: 'webdav:exec',
        songRef: '/x/a.flac',
        title: 'a',
        source: 'webdav');
    await index.addPlaylistItem(pid,
        sourceKey: 'webdav:exec',
        songRef: '/x/b.flac',
        title: 'b',
        source: 'webdav');
    await index.upsertSongs([
      DirectSongRow(
          sourceKey: 'webdav:exec',
          ref: '/x/a.flac',
          title: 'a',
          duration: 180,
          size: 100,
          mtime: 0),
      DirectSongRow(
          sourceKey: 'webdav:exec',
          ref: '/x/b.flac',
          title: 'b',
          duration: 180,
          size: 100,
          mtime: 0),
    ]);
    final player = (spy ? _SpyPlayer() : PlayerProvider())
      ..attachSourceResolver(
          (key) => key == 'webdav:exec' ? _FakeSource() : null)
      ..attachPersistence(
        index: index,
        weight: SongWeightStore(index),
        submitCurrentMeta: (_, __) {},
      )
      ..attachSyncHooks(onSyncPoke: () {})
      ..attachServerAvailable(() => true);
    addTearDown(index.close);
    addTearDown(player.dispose);
    return (index, player, uuid, PlaybackExecutor(player));
  }

  const origin = ExecutionOrigin(kind: ExecutionKind.remoteCommand);

  test('START_QUEUE 精确装载共享队列并保留 playlistUuid/下标/暂停位置/模式', () async {
    final (_, player, uuid, executor) = await setup();
    final plan = _plan(uuid);
    await executor.execute(
      PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 1,
        'positionMs': 12345,
        'play': false,
        'playMode': 'loopList',
      }),
      origin,
    );
    await _settle();
    expect(player.queue.length, 2);
    expect(player.current?.sourceRef, '/x/b.flac');
    expect(player.playing, isFalse);
    expect(player.mode, PlayMode.loopList);
    expect(player.position.inMilliseconds, 12345);
    expect(player.syncPlaylistUuid, uuid,
        reason: '远端/续播装载不能清空 playlist_uuid，否则断点会停更');
  });

  test('START_QUEUE 带进度起播先暂停装载并定位，最后才切到播放', () async {
    final (_, player, uuid, executor) = await setup(spy: true);
    final spy = player as _SpyPlayer;
    final plan = _plan(uuid);
    await executor.execute(
      PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 0,
        'positionMs': 12345,
        'play': true,
        'playMode': 'sequence',
      }),
      origin,
    );
    await _settle();
    final queueCall = spy.events.firstWhere((e) => e.startsWith('playQueue:'));
    expect(queueCall, contains('play=false'),
        reason: '不得先以 play=true 从 0 起播再 seek 到目标进度');
    final seekIdx = spy.events.indexOf('seek:12345');
    final toggleIdx = spy.events.indexOf('toggle:before=false');
    expect(seekIdx, greaterThanOrEqualTo(0));
    expect(toggleIdx, greaterThan(seekIdx), reason: '必须先定位到目标进度，再解除暂停开始播放');
    expect(player.playing, isTrue);
    expect(player.position.inMilliseconds, inInclusiveRange(12345, 13000));
  });

  test('PLAY/PAUSE/SEEK/PLAY_ITEM/SET_PLAY_MODE/NEXT/PREVIOUS/STOP 全部生效',
      () async {
    final (_, player, uuid, executor) = await setup();
    final plan = _plan(uuid);
    await executor.execute(
      PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 0,
        'positionMs': 0,
        'play': true,
        'playMode': 'sequence',
      }),
      origin,
    );
    await _settle();
    expect(player.current?.sourceRef, '/x/a.flac');
    expect(player.playing, isTrue);

    await executor.execute(const PlaybackAction('PAUSE'), origin);
    await _settle();
    expect(player.playing, isFalse);

    await executor.execute(const PlaybackAction('PLAY'), origin);
    await _settle();
    expect(player.playing, isTrue);

    await executor.execute(
        const PlaybackAction('SEEK', {'positionMs': 5000}), origin);
    await _settle();
    expect(player.position.inMilliseconds, inInclusiveRange(5000, 6000));

    await executor.execute(
        const PlaybackAction('SET_PLAY_MODE', {'playMode': 'weighted'}),
        origin);
    await _settle();
    expect(player.mode, PlayMode.weighted);

    await executor.execute(const PlaybackAction('NEXT'), origin);
    await _settle();
    expect(player.current?.sourceRef, '/x/b.flac');

    await executor.execute(const PlaybackAction('PREVIOUS'), origin);
    await _settle();
    expect(player.current?.sourceRef, '/x/a.flac');

    await executor.execute(
        const PlaybackAction('PLAY_ITEM', {'index': 1}), origin);
    await _settle();
    expect(player.current?.sourceRef, '/x/b.flac');

    await executor.execute(const PlaybackAction('STOP'), origin);
    await _settle();
    expect(player.playing, isFalse);
    expect(player.position.inMilliseconds, 0);
  });

  test('控制会话使用独立深层列表：会话中不写 canonical，退出时与并发独立历史三向合并', () async {
    final (index, player, uuid, executor) = await setup();
    final anchor = PlayerProvider.anchorForPlaylist(uuid);
    await player.playQueue([_song('/x/a.flac'), _song('/x/b.flac')],
        index: 0, source: _FakeSource(), playlistUuid: uuid);
    await _settle();
    expect(
      DeepListController.parseEntries(jsonDecode(index.loadDeepList(anchor)!))
          .map((s) => s.sourceRef)
          .toList(),
      ['/x/a.flac'],
    );

    player.beginControlSessionContext(sessionId: 'ctrl-1', playlistUuid: uuid);
    final plan = _plan(uuid);
    await executor.execute(
      PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 1,
        'positionMs': 0,
        'play': false,
        'playMode': 'loopList',
      }),
      origin,
    );
    await _settle();
    // 会话队列严格等于计划顺序/下标，不受本地深层列表融合影响。
    expect(player.queue.map((s) => s.sourceRef).toList(),
        ['/x/a.flac', '/x/b.flac']);
    expect(player.current?.sourceRef, '/x/b.flac');
    // 会话进行中 canonical 仍保持进入前的历史，未被控制装载清空。
    expect(
      DeepListController.parseEntries(jsonDecode(index.loadDeepList(anchor)!))
          .map((s) => s.sourceRef)
          .toList(),
      ['/x/a.flac'],
    );

    // 模拟独立端/另一设备在会话期间推进了该歌单 canonical 深层列表。
    await index.saveDeepList(
      anchor,
      jsonEncode([
        _song('/x/a.flac').toJson(),
        _song('/x/b.flac').toJson(),
      ]),
    );

    await player.endControlSessionContext(mergeHistory: true);
    await _settle();
    expect(
      DeepListController.parseEntries(jsonDecode(index.loadDeepList(anchor)!))
          .map((s) => s.sourceRef)
          .toList(),
      ['/x/a.flac', '/x/b.flac'],
      reason: '退出时应基于 base=进入前历史，把并发独立历史与会话历史按现有三向合并收敛',
    );
    expect(player.current?.sourceRef, '/x/b.flac');
    expect(player.syncPlaylistUuid, uuid);
    expect(player.hasControlSessionContext, isFalse);
  });

  test('控制会话退出可选择丢弃会话历史并恢复 canonical 上下文', () async {
    final (index, player, uuid, executor) = await setup();
    final anchor = PlayerProvider.anchorForPlaylist(uuid);
    await player.playQueue([_song('/x/a.flac'), _song('/x/b.flac')],
        index: 0, source: _FakeSource(), playlistUuid: uuid);
    await _settle();
    await index.saveDeepList(anchor, jsonEncode([_song('/x/a.flac').toJson()]));

    player.beginControlSessionContext(sessionId: 'ctrl-2', playlistUuid: uuid);
    final plan = _plan(uuid);
    await executor.execute(
      PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 1,
        'positionMs': 0,
        'play': false,
        'playMode': 'sequence',
      }),
      origin,
    );
    await _settle();
    await player.endControlSessionContext(mergeHistory: false);
    await _settle();
    expect(
      DeepListController.parseEntries(jsonDecode(index.loadDeepList(anchor)!))
          .map((s) => s.sourceRef)
          .toList(),
      ['/x/a.flac'],
    );
    expect(player.syncPlaylistUuid, uuid);
    expect(player.hasControlSessionContext, isFalse);
  });

  test('控制会话丢弃时恢复进入前的歌单上下文与当前播放', () async {
    final (_, player, uuid, executor) = await setup();
    await player.playQueue([_song('/x/a.flac'), _song('/x/b.flac')],
        index: 0, source: _FakeSource(), playlistUuid: uuid);
    await _settle();
    expect(player.current?.sourceRef, '/x/a.flac');
    expect(player.playing, isTrue);

    player.beginControlSessionContext(
        sessionId: 'ctrl-fail', playlistUuid: 'pl-other');
    final otherPlan = _plan('pl-other');
    await executor.execute(
      PlaybackAction.startQueue({
        'queuePlan': otherPlan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 1,
        'positionMs': 0,
        'play': false,
        'playMode': 'sequence',
      }),
      origin,
    );
    await _settle();
    expect(player.current?.sourceRef, '/x/b.flac');

    await player.endControlSessionContext(mergeHistory: false);
    await _settle();
    expect(player.syncPlaylistUuid, uuid, reason: '丢弃会话必须回到进入前的歌单上下文');
    expect(player.current?.sourceRef, '/x/a.flac',
        reason: '失败/丢弃会话应恢复进入前的本地曲目');
    expect(player.playing, isTrue);
    expect(player.queue.map((s) => s.sourceRef).toList(),
        ['/x/a.flac', '/x/b.flac']);
  });

  test('齐播闭环控制器：连续倍率 PI 收敛、6ms 死区与 ±5% 限幅', () {
    final c = GroupSyncController();
    // 超前 100ms -> 立即降速（限幅 5%）。
    expect(c.update(errorMs: 100, dtSeconds: 0.25), closeTo(0.95, 1e-9));
    // 设备长期慢 0.4ms/s 时，积分学习偏置后误差不会无限增长。
    c.reset();
    var errMs = 0.0;
    var rate = 1.0;
    for (var i = 0; i < 480; i++) {
      errMs += (rate - 1.0) * 1000 * 0.25 - 0.4 * 0.25;
      rate = c.update(errorMs: errMs, dtSeconds: 0.25);
    }
    expect(errMs.abs(), lessThan(12.0));
    expect(c.integral, lessThan(0));
    // 死区内不施加 P 项；积分清零时保持 1.0x。
    c.reset();
    expect(c.update(errorMs: 3, dtSeconds: 0.25), 1.0);
  });

  test('PlayerProvider 同步时钟与 seekForSync 确认/倍率接口', () async {
    final (_, player, uuid, executor) = await setup();
    final plan = _plan(uuid);
    await executor.execute(
      PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 0,
        'positionMs': 5000,
        'play': false,
        'playMode': 'sequence',
      }),
      origin,
    );
    await _settle();
    expect(player.syncPosition.inMilliseconds, closeTo(5000, 100));

    final res = await player.seekForSync(const Duration(seconds: 12));
    expect(res.confirmed, isTrue);
    expect(res.position.inMilliseconds, inInclusiveRange(12000, 12300));
    expect(res.elapsedMs, greaterThanOrEqualTo(0));
    expect(player.syncPosition.inMilliseconds, inInclusiveRange(12000, 12300));

    expect(await player.setPlaybackRate(1.02), isTrue);
    expect(player.playbackRate, closeTo(1.02, 1e-9));
    await player.resetPlaybackRate();
    expect(player.playbackRate, 1.0);
  });

  test('seekForSync：未就绪/超时返回明确状态，且超时不触发恢复重建', () async {
    final audio = JustAudioPlatform.instance as _FakeJustAudio;
    final (_, player, uuid, executor) = await setup();
    final notReady = await player.seekForSync(const Duration(seconds: 1));
    expect(notReady.status, SyncSeekStatus.notReady);
    expect(notReady.confirmed, isFalse);

    final plan = _plan(uuid);
    await executor.execute(
      PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 0,
        'positionMs': 5000,
        'play': false,
        'playMode': 'sequence',
      }),
      origin,
    );
    await _settle();
    expect(player.syncReady, isTrue);
    expect(audio.players.values.single.loadCalls, 1);
    final epochBefore = player.playbackEpoch;

    audio.players.values.single.failSeekTimeout = true;
    final res = await player.seekForSync(const Duration(seconds: 12));
    expect(res.confirmed, isFalse);
    expect(res.status, SyncSeekStatus.timeout);
    expect(res.epoch, epochBefore);
    // 给错误流和恢复协调器留出调度时间：不得因此重建/重新装载。
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(player.debugRecoveryInFlight, isFalse);
    expect(player.syncReady, isTrue);
    expect(audio.players.length, 1);
    expect(audio.players.values.single.loadCalls, 1);

    // 平台恢复正常后，同步 seek 仍可确认且不改变播放 epoch。
    audio.players.values.single.failSeekTimeout = false;
    final ok = await player.seekForSync(const Duration(seconds: 12));
    expect(ok.confirmed, isTrue);
    expect(ok.status, SyncSeekStatus.confirmed);
    expect(ok.epoch, epochBefore);
  });

  test('期望状态协调：先起播并等待原生动推进，150ms 延迟后才执行定位', () async {
    final audio = JustAudioPlatform.instance as _FakeJustAudio;
    final (_, player, uuid, executor) = await setup();
    final plan = _plan(uuid);
    await executor.execute(
      PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 0,
        'positionMs': 0,
        'play': false,
        'playMode': 'sequence',
      }),
      origin,
    );
    await _settle();
    final fake = audio.players.values.single;
    expect(fake.seeks, isEmpty);
    expect(player.nativePlaybackAdvancing, isFalse);

    final rev = player.submitPlaybackDesired(PlaybackDesiredState(
      revision: 1,
      itemId: 'a',
      playing: true,
      target: PlaybackPositionTarget(
        positionMs: 30000,
        anchorMonoMs: DateTime.now().millisecondsSinceEpoch,
      ),
      rate: 1.0,
      expectedEpoch: player.playbackEpoch,
      allowSeek: true,
      seekThresholdMs: 100,
      startupAlign: true,
      startupDelayMs: 50,
    ));
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(player.playing, isTrue);
    expect(fake.seeks, isEmpty, reason: '原生位置未确认推进前不能 seek');
    expect(player.nativePlaybackAdvancing, isFalse);

    fake.emitProgress(const Duration(milliseconds: 200));
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(fake.seeks, isNotEmpty, reason: '确认推进并经过启动延迟后应定位');
    expect(fake.seeks.single, greaterThanOrEqualTo(30000));
    await rev;
  });

  test('起播看门狗：play 后原生长期不推进只触发一次协调恢复', () async {
    final audio = JustAudioPlatform.instance as _FakeJustAudio;
    final (_, player, uuid, executor) = await setup();
    final plan = _plan(uuid);
    final epochBefore = player.playbackEpoch;
    await executor.execute(
      PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 0,
        'positionMs': 0,
        'play': true,
        'playMode': 'sequence',
      }),
      origin,
    );
    await _settle();
    final firstId = audio.players.keys.single;
    expect(player.playing, isTrue);
    expect(player.nativePlaybackAdvancing, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 1900));
    expect(player.playbackEpoch, greaterThan(epochBefore));
    expect(audio.players.keys.single, isNot(firstId));
  });

  test('nativePlaybackAdvancing 只在真实原生位置推进后置位，暂停/seek 后复位', () async {
    final audio = JustAudioPlatform.instance as _FakeJustAudio;
    final (_, player, uuid, executor) = await setup();
    final plan = _plan(uuid);
    await executor.execute(
      PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 0,
        'positionMs': 0,
        'play': true,
        'playMode': 'sequence',
      }),
      origin,
    );
    await _settle();
    expect(player.playing, isTrue, reason: 'just_audio 的 playing 是乐观值');
    expect(player.syncReady, isTrue);
    expect(player.nativePlaybackAdvancing, isFalse,
        reason: '原生尚未上报位置推进，不能允许同步控制 seek');

    final fake = audio.players.values.single;
    fake.emitProgress(const Duration(milliseconds: 240));
    await _settle();
    expect(player.nativePlaybackAdvancing, isTrue);

    final res = await player.seekForSync(const Duration(seconds: 5));
    expect(res.confirmed, isTrue);
    expect(player.nativePlaybackAdvancing, isFalse,
        reason: 'seek 后必须重新等待原生位置推进');
    fake.emitProgress(const Duration(milliseconds: 5200));
    await _settle();
    expect(player.nativePlaybackAdvancing, isTrue);

    await executor.execute(const PlaybackAction('PAUSE'), origin);
    await _settle();
    expect(player.playing, isFalse);
    expect(player.nativePlaybackAdvancing, isFalse);
  });

  test('同步 seek 超时且原生不推进时，触发一次协调恢复而不是反复 seek', () async {
    final audio = JustAudioPlatform.instance as _FakeJustAudio;
    final (_, player, uuid, executor) = await setup();
    final plan = _plan(uuid);
    await executor.execute(
      PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 0,
        'positionMs': 0,
        'play': true,
        'playMode': 'sequence',
      }),
      origin,
    );
    await _settle();
    final first = audio.players.values.single;
    final firstId = audio.players.keys.single;
    first.emitProgress(const Duration(milliseconds: 300));
    await _settle();
    expect(player.nativePlaybackAdvancing, isTrue);

    final epochBefore = player.playbackEpoch;
    final instanceBefore = player.playbackInstanceEpoch;
    first.failSeekTimeout = true;
    final res = await player.seekForSync(const Duration(seconds: 9));
    expect(res.status, SyncSeekStatus.timeout);
    expect(res.confirmed, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(player.playbackInstanceEpoch, greaterThan(instanceBefore),
        reason: '超时且原生未推进应协调重建原生实例');
    expect(player.playbackEpoch, greaterThan(epochBefore));
    expect(audio.players.length, 1);
    expect(audio.players.keys.single, isNot(firstId), reason: '旧原生实例应被重建替换');
  });

  test('生命周期 epoch/实例代次在装载与停止时变化，预载租约随之失效', () async {
    final (_, player, uuid, executor) = await setup();
    final plan = _plan(uuid);
    await executor.execute(
      PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 1,
        'positionMs': 0,
        'play': true,
        'playMode': 'sequence',
      }),
      origin,
    );
    await _settle();
    expect(player.syncReady, isTrue);
    final epochBefore = player.playbackEpoch;
    final instanceBefore = player.playbackInstanceEpoch;

    final preloaded = await player.preparePlaybackStage(
      key: 'handoff:t-lease',
      song: _song('/x/a.flac'),
      positionMs: 4000,
    );
    expect(preloaded.state, 'ready');
    expect(player.debugPreparedStageCount, 1);

    // 网络失效标记：实例代次递增且旧预载租约立即失效。
    player.onSyncNetworkLost();
    expect(player.debugNetworkStale, isTrue);
    expect(player.playbackInstanceEpoch, greaterThan(instanceBefore));
    expect(player.debugPreparedStageCount, 0);

    // 停止同样递增 epoch 并让后续预载失效。
    final preloaded2 = await player.preparePlaybackStage(
      key: 'handoff:t-lease2',
      song: _song('/x/a.flac'),
      positionMs: 4000,
    );
    expect(preloaded2.state, 'ready');
    await player.stopFromNotifier(clearResume: false);
    await _settle();
    expect(player.playbackEpoch, greaterThan(epochBefore));
    expect(player.debugPreparedStageCount, 0);
    expect(player.syncReady, isFalse);
  });

  test('准备阶段预载独立会话，命中后 START_QUEUE 直接接管且不打断原播放', () async {
    final (_, player, uuid, executor) = await setup();
    final plan = _plan(uuid);
    // 先让目标端本机在播 B；预载 A 时不能打断本机 B。
    await executor.execute(
      PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 1,
        'positionMs': 0,
        'play': true,
        'playMode': 'sequence',
      }),
      origin,
    );
    await _settle();
    expect(player.current?.sourceRef, '/x/b.flac');
    expect(player.playing, isTrue);

    final preloaded = await player.preparePlaybackStage(
      key: 'handoff:t-hit',
      song: _song('/x/a.flac'),
      positionMs: 4000,
    );
    expect(preloaded.state, 'ready');
    expect(player.current?.sourceRef, '/x/b.flac');
    expect(player.playing, isTrue, reason: '预载会话必须独立，不能打断目标端当前本机播放');
    expect(player.hasReadyPreload('handoff:t-hit'), isTrue);

    await executor.execute(
      PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 0,
        'positionMs': 5000,
        'play': true,
        'playMode': 'sequence',
      }),
      origin,
    );
    await _settle();
    expect(player.current?.sourceRef, '/x/a.flac');
    expect(player.hasReadyPreload('handoff:t-hit'), isFalse,
        reason: 'commit 接管后预载会话应被消费');
    expect(player.lastLoadUsedPreload, isTrue);
    expect(player.playing, isTrue);
    expect(player.position.inMilliseconds, inInclusiveRange(5000, 6000));
  });

  test('续播专用暂停不使用用户淡出设置；fadeEnabled 默认关闭时立即暂停', () async {
    final (_, player, uuid, executor) = await setup();
    final plan = _plan(uuid);
    await executor.execute(
      PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 0,
        'positionMs': 0,
        'play': true,
        'playMode': 'sequence',
      }),
      origin,
    );
    await _settle();
    expect(player.playing, isTrue);
    final sw = Stopwatch()..start();
    final elapsed = await player.pauseForHandoff();
    sw.stop();
    expect(player.playing, isFalse);
    expect(elapsed, lessThan(220), reason: '未启用淡出设置时应立即暂停，不继承用户淡出时长');
    expect(sw.elapsedMilliseconds, lessThan(220));
  });

  test('预载只被对应控制域消费，普通本机播放不会误用准备态会话', () async {
    final (_, player, uuid, executor) = await setup();
    final plan = _plan(uuid);
    await executor.execute(
      PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 0,
        'positionMs': 0,
        'play': true,
        'playMode': 'sequence',
      }),
      origin,
    );
    await _settle();
    expect(player.current?.sourceRef, '/x/a.flac');
    final preloaded = await player.preparePlaybackStage(
      key: 'handoff:t-scope',
      song: _song('/x/a.flac'),
      positionMs: 3000,
    );
    expect(preloaded.state, 'ready');

    await player.playAt(1, source: _FakeSource());
    await _settle();
    expect(player.current?.sourceRef, '/x/b.flac');
    expect(player.hasReadyPreload('handoff:t-scope'), isTrue,
        reason: '普通本机播放不应消费续播准备态的预载会话');
    expect(player.lastLoadUsedPreload, isFalse);
    player.cancelPlaybackStage('handoff:t-scope');

    // 对应控制域的 START_QUEUE 仍能正常命中/接管。
    final exec = PlaybackExecutor(player);
    await exec.execute(
      PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 0,
        'positionMs': 3000,
        'play': false,
        'playMode': 'sequence',
      }),
      origin,
    );
    await _settle();
    expect(player.current?.sourceRef, '/x/a.flac');
  });

  test('命中非零位置预载但目标位置为 0 时仍会 seek 回开头', () async {
    final (_, player, uuid, executor) = await setup();
    final plan = _plan(uuid);
    final preloaded = await player.preparePlaybackStage(
      key: 'handoff:t-zero',
      song: _song('/x/a.flac'),
      positionMs: 3000,
    );
    expect(preloaded.state, 'ready');
    await executor.execute(
      PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        '_songs': [_song('/x/a.flac'), _song('/x/b.flac')],
        'startIndex': 0,
        'positionMs': 0,
        'play': false,
        'playMode': 'sequence',
      }),
      origin,
    );
    await _settle();
    expect(player.current?.sourceRef, '/x/a.flac');
    expect(player.lastLoadUsedPreload, isTrue);
    expect(player.position.inMilliseconds, lessThan(100),
        reason: '预载位置 3000ms，但目标时间线位置为 0，必须定位回 0');
  });

  test('执行器拒绝未知动作与空队列 START_QUEUE', () async {
    final (_, __, uuid, executor) = await setup();
    await expectLater(
      executor.execute(const PlaybackAction('UNKNOWN'), origin),
      throwsA(isA<ControlFailure>()
          .having((e) => e.code, 'code', 'unsupported_action')),
    );
    await expectLater(
      executor.execute(
        PlaybackAction.startQueue({
          'queuePlan': _plan(uuid).toJson(),
          '_songs': const <Song>[],
          'startIndex': 0,
          'play': true,
        }),
        origin,
      ),
      throwsA(
          isA<ControlFailure>().having((e) => e.code, 'code', 'empty_queue')),
    );
  });
}
