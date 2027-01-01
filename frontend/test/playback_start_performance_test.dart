import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/local/song_weight_store.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:sqlite3/open.dart';

/// 起播性能：远端曲目的元数据/歌词 sidecar 探测推迟到稳定播放后，
/// 暂停/武装阶段不发起这些网络与主线程工作。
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
  String get key => 'webdav:perf';
  @override
  String get name => 'perf';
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

Song _remoteSong(String ref) => Song(
      id: ref.hashCode,
      sourceKey: 'webdav:perf',
      title: ref,
      source: 'webdav',
      sourceRef: ref,
      fileSize: 100,
      duration: 180,
    );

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

  Future<(LocalIndex, PlayerProvider, List<String>, String)> setup() async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    final dir = await Directory.systemTemp.createTemp('selfmusic_perf_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    final index = LocalIndex();
    await index.open();
    final pid = await index.createPlaylist('perf');
    final uuid = index.playlistUuidOf(pid)!;
    await index.upsertSongs([
      DirectSongRow(
        sourceKey: 'webdav:perf',
        ref: '/a.flac',
        title: 'a',
        duration: 180,
        size: 100,
        mtime: 0,
      ),
    ]);
    final submits = <String>[];
    final player = PlayerProvider()
      ..attachSourceResolver((key) => key == 'webdav:perf' ? _FakeSource() : null)
      ..attachPersistence(
        index: index,
        weight: SongWeightStore(index),
        // 只记录调度，不真正发起网络补读（快速验证时机）。
        submitCurrentMeta: (key, _) => submits.add(key),
      );
    addTearDown(index.close);
    addTearDown(player.dispose);
    return (index, player, submits, uuid);
  }

  test('远端曲目暂停装载不触发补读，稳定播放后才调度', () async {
    final (_, player, submits, uuid) = await setup();
    final song = _remoteSong('/a.flac');

    // resetAnchor 路径才会把 play=false 透传到 _play（控制/齐播 arming 走该口径）。
    await player.playQueue([song],
        source: _FakeSource(),
        playlistUuid: uuid,
        resetAnchor: true,
        play: false);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(submits, isEmpty, reason: '暂停/武装装载不应发起远端元数据/歌词补读');

    // 暂停状态不会因为定时器到点而补读。
    await Future<void>.delayed(const Duration(milliseconds: 2200));
    expect(submits, isEmpty);

    // 实际起播后重新计时，2 秒稳定窗口内仍不补读。
    await player.playQueue([song],
        source: _FakeSource(), playlistUuid: uuid, resetAnchor: true);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(player.playing, isTrue);
    expect(submits, isEmpty);

    await Future<void>.delayed(
        PlayerProvider.postStartMediaDelay + const Duration(milliseconds: 200));
    expect(submits, hasLength(1));
    expect(submits.single, contains(':postStart'));
  });
}
