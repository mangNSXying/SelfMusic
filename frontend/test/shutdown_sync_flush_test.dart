import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/local/song_weight_store.dart';
import 'package:selfmusic/data/local/sync_event_types.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/services/api_client.dart';
import 'package:selfmusic/services/sync_engine.dart';
import 'package:sqlite3/open.dart';

/// 睡眠定时「播放结束退出软件」的落库链：`shutdown()` 必须把最终断点/播放时长
/// 写进本机 outbox（而不是被 25s 节流挡掉），否则退出前的补推无事件可推，
/// 最后一段进度只能等下次启动才回传。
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
  String get key => 'webdav:test';
  @override
  String get name => 'test';
  @override
  SourceKind get kind => SourceKind.webdav;
  @override
  bool get supportsDirect => true;
  @override
  DirectStream? directStream(Song song) =>
      DirectStream('https://example.com/${song.sourceRef}');
}

class _FakePlatformPlayer extends AudioPlayerPlatform {
  _FakePlatformPlayer(super.id);

  final _events = StreamController<PlaybackEventMessage>.broadcast();
  Completer<void>? _playDone;

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  PlaybackEventMessage _event(ProcessingStateMessage state, int posMs) =>
      PlaybackEventMessage(
        processingState: state,
        updateTime: DateTime.now(),
        updatePosition: Duration(milliseconds: posMs),
        bufferedPosition: Duration(milliseconds: posMs),
        duration: const Duration(minutes: 3),
        icyMetadata: null,
        currentIndex: 0,
        androidAudioSessionId: null,
      );

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    _events.add(_event(ProcessingStateMessage.ready, 0));
    return LoadResponse(duration: const Duration(minutes: 3));
  }

  /// 推进原生播放位置（断点落库读的就是这个值）。
  void moveTo(int ms) => _events.add(_event(ProcessingStateMessage.ready, ms));

  @override
  Future<PlayResponse> play(PlayRequest request) {
    _playDone = Completer<void>();
    return _playDone!.future.then((_) => PlayResponse());
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    _playDone?.complete();
    _playDone = null;
    return PauseResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async =>
      SetVolumeResponse();
  @override
  Future<SeekResponse> seek(SeekRequest request) async => SeekResponse();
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

Song _song(String ref) => Song(
      id: 0,
      sourceKey: 'webdav:test',
      title: ref,
      source: 'webdav',
      sourceRef: ref,
      fileSize: 0,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late JustAudioPlatform saved;
  late _FakeJustAudio fake;

  setUp(() {
    saved = JustAudioPlatform.instance;
    fake = _FakeJustAudio();
    JustAudioPlatform.instance = fake;
  });

  tearDown(() {
    JustAudioPlatform.instance = saved;
  });

  _FakePlatformPlayer lastPlayer() => fake.players.values.last;

  Future<void> pumpUntil(bool Function() done) async {
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (!done() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<(LocalIndex, PlayerProvider, String)> setup() async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    final dir = await Directory.systemTemp.createTemp('selfmusic_shutdown_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    final index = LocalIndex();
    await index.open();
    final pid = await index.createPlaylist('p');
    final uuid = index.playlistUuidOf(pid)!;
    await index.addPlaylistItem(pid,
        sourceKey: 'webdav:test', songRef: 'a.mp3', title: 'a', source: 'webdav');
    final player = PlayerProvider()
      ..attachSourceResolver(
          (key) => key == 'webdav:test' ? _FakeSource() : null)
      ..attachServerAvailable(() => true)
      ..attachPersistence(
        index: index,
        weight: SongWeightStore(index, serverAvailable: () => true),
        submitCurrentMeta: (_, __) {},
      );
    return (index, player, uuid);
  }

  test('shutdown：最终断点强制进 outbox（不等 25s 节流），退出补推能带走', () async {
    final (index, player, uuid) = await setup();
    addTearDown(index.close);
    addTearDown(player.dispose);

    await player.playQueue(
      [_song('a.mp3')],
      source: _FakeSource(),
      playlistUuid: uuid,
      contextKey: 'playlist:$uuid',
    );
    expect(player.playing, isTrue);

    // 播放推进到 90s：位置流会把断点入队，随后 25s 节流窗口尚未过期。
    lastPlayer().moveTo(90000);
    await pumpUntil(() => player.position.inMilliseconds >= 90000);
    final beforeShutdown = await index.pendingOutboxCount();

    // 再前进到 150s 后立刻 shutdown：这一跳落在节流窗口内，旧实现会直接丢。
    lastPlayer().moveTo(150000);
    await pumpUntil(() => player.position.inMilliseconds >= 150000);
    await player.shutdown();
    await index.flushWrites();

    final pending = await index.pendingOutbox();
    final bps = pending
        .where((e) => e.type == SyncEventTypes.breakpointSet)
        .toList();
    expect(bps, isNotEmpty, reason: '退出必须留下一条断点事件');
    // 播放器位置是插值量，允许毫秒级抖动；关键是它必须来自退出时刻，
    // 而不是停在节流窗口里的旧值。
    final finalPos = bps.last.payload['position_ms'] as int;
    expect(finalPos, greaterThanOrEqualTo(150000),
        reason: '留下的必须是最终位置，不能停在节流窗口里的旧值');
    expect(pending.length, greaterThanOrEqualTo(beforeShutdown));

    // 退出收口把这条最终断点推走（服务端可达时）。
    final api = _OkApi();
    final engine =
        SyncEngine(api: api, index: index, settings: AppSettings(index));
    await engine.syncBeforeExit();
    expect(api.sentBreakpoints.last['position_ms'], finalPos,
        reason: '退出前的补推必须带走最终断点，否则要等下次启动');
  });

  test('shutdown：位置没前进时不重复入队（不把陈旧断点盖上 now 推上去）', () async {
    final (index, player, uuid) = await setup();
    addTearDown(index.close);
    addTearDown(player.dispose);

    await player.playQueue(
      [_song('a.mp3')],
      source: _FakeSource(),
      playlistUuid: uuid,
      contextKey: 'playlist:$uuid',
    );
    lastPlayer().moveTo(60000);
    await pumpUntil(() => player.position.inMilliseconds >= 60000);
    await player.shutdown();
    await index.flushWrites();
    final firstCount = await index.pendingOutboxCount();

    await player.shutdown();
    await index.flushWrites();
    expect(await index.pendingOutboxCount(), firstCount,
        reason: '位置无变化时第二次退出不该再压一条断点');
  });
}

class _OkApi extends ApiClient {
  final sentBreakpoints = <Map<String, dynamic>>[];

  @override
  String get baseUrl => 'https://sync.example';
  @override
  Future<String?> getClientId() async => 'test-client';

  @override
  Future<Map<String, dynamic>?> syncPush(
      String clientId, List<Map<String, dynamic>> events) async {
    for (final e in events) {
      final payload = e['payload'];
      if (e['type'] == SyncEventTypes.breakpointSet &&
          payload is Map<String, dynamic>) {
        sentBreakpoints.add(payload);
      }
    }
    return {
      'applied': [
        for (final e in events)
          if (e['event_uuid'] is String) e['event_uuid'] as String
      ],
      'duplicates': [],
    };
  }

  @override
  Future<Map<String, dynamic>?> syncPull(int cursor,
          {Map<String, int>? historyRevs,
          bool settingsDelta = false,
          bool settingsFull = false}) async =>
      {'cursor': cursor, 'has_more': false, 'songs': []};
}
