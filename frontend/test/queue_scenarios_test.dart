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

/// 播放队列 6 场景 + 队尾重开回归测试（用户例子：基座 [s1..s6]）。
///
/// 语义（DEVELOPER.md「播放算法与同步协议」深层列表段）：手动点播一律替换深层尾（不增长），自动推进才
/// 推入；队列恒为「深层 ‖ 基座续播段」；顺序推进越过接缝复本；顺序播到队尾
/// 深层清零从头播放；删当前曲播下一首（基座后一位）。
/// 全流程经真实 `_play`（fake 音频平台 + fake 直连源），不断言深层私有状态，
/// 只断言公开的 `current` 与 `queue`（面板所见即所得）。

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
      const DirectStream('https://example.com/a.mp3');

  Object? probeError;

  @override
  Future<void> probe(Song song) async {
    if (probeError != null) throw probeError!;
  }
}

class _FakePlatformPlayer extends AudioPlayerPlatform {
  _FakePlatformPlayer(this._owner, super.id);

  final _FakeJustAudio _owner;
  final _events = StreamController<PlaybackEventMessage>.broadcast();

  /// 装载次数：测试据此等待切歌装载真正开始/完成。
  int loads = 0;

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

  /// 模拟当前曲自然播放结束：平台上报 completed（playing 客户端侧仍为 true）。
  void emitCompleted() => _events.add(PlaybackEventMessage(
        processingState: ProcessingStateMessage.completed,
        updateTime: DateTime.now(),
        updatePosition: const Duration(minutes: 3),
        bufferedPosition: const Duration(minutes: 3),
        duration: const Duration(minutes: 3),
        icyMetadata: null,
        currentIndex: 0,
        androidAudioSessionId: null,
      ));

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    final err = _owner.loadError;
    if (err != null) throw err;
    loads++;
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
  Object? loadError;

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async =>
      players[request.id] = _FakePlatformPlayer(this, request.id);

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

List<Song> _songs6() => [for (var i = 1; i <= 6; i++) _song('s$i')];

List<String> _refs(PlayerProvider p) => [for (final s in p.queue) s.sourceRef];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late JustAudioPlatform saved;
  late _FakeJustAudio fake;

  setUp(() {
    saved = JustAudioPlatform.instance;
    fake = _FakeJustAudio();
    JustAudioPlatform.instance = fake;
  });

  Future<void> pumpUntil(bool Function() done) async {
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (!done() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  tearDown(() {
    JustAudioPlatform.instance = saved;
  });

  /// 建 6 首歌单 + 索引 + provider（顺序模式默认）。
  Future<(LocalIndex, PlayerProvider, String, int)> setup() async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    final dir = await Directory.systemTemp.createTemp('selfmusic_qscenario_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    final index = LocalIndex();
    await index.open();
    final pid = await index.createPlaylist('p');
    final uuid = index.playlistUuidOf(pid);
    for (var i = 1; i <= 6; i++) {
      final r = 's$i';
      await index.addPlaylistItem(pid,
          sourceKey: 'webdav:test', songRef: r, title: r, source: 'webdav');
      index.setLyrics('webdav:test', r, '[00:00.00]x');
    }
    expect(uuid, isNotNull);
    final player = PlayerProvider()
      ..attachSourceResolver(
          (key) => key == 'webdav:test' ? _FakeSource() : null)
      ..attachPersistence(
        index: index,
        weight: SongWeightStore(index),
        submitCurrentMeta: (_, __) {},
      );
    return (index, player, uuid!, pid);
  }

  /// 同歌单点播（手动）：换尾不增长。
  Future<void> tap(PlayerProvider p, String uuid, int index) => p.playQueue(
        _songs6(),
        index: index,
        source: _FakeSource(),
        playlistUuid: uuid,
        contextKey: 'playlist:$uuid',
      );

  group('用户例子全链', () {
    test('点播换尾 + 推进越过接缝复本', () async {
      final (index, player, uuid, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      await tap(player, uuid, 0); // 首播 s1：深层 [s1]
      expect(player.current?.sourceRef, 's1');
      expect(_refs(player), ['s1', 's2', 's3', 's4', 's5', 's6']);

      await player.next(); // 自动到 s2：深层 [s1,s2]
      expect(player.current?.sourceRef, 's2');

      await tap(player, uuid, 4); // 点播 s5：换尾，深层 [s1,s5]
      expect(player.current?.sourceRef, 's5');
      expect(_refs(player), ['s1', 's5', 's3', 's4', 's5', 's6']);

      await tap(player, uuid, 2); // 点播 s3：换尾，深层 [s1,s3]
      expect(player.current?.sourceRef, 's3');
      expect(_refs(player), ['s1', 's3', 's3', 's4', 's5', 's6'],
          reason: '接缝复本不断言去重，但深层不再随点播增长');

      await player.next(); // 越过接缝 s3 → s4（推入，深层 [s1,s3,s4]）
      expect(player.current?.sourceRef, 's4', reason: '下一首不得原地打转重播 s3');
      expect(_refs(player), ['s1', 's3', 's4', 's4', 's5', 's6']);
    });

    test('顺序播到队尾：深层清零从头播放', () async {
      final (index, player, uuid, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      await tap(player, uuid, 0);
      await player.next(); // s2
      await tap(player, uuid, 4); // s5（换尾）
      await tap(player, uuid, 2); // s3（换尾）
      await player.next(); // s4
      await player.next(); // s5
      await player.next(); // s6
      expect(player.current?.sourceRef, 's6');
      expect(_refs(player), ['s1', 's3', 's4', 's5', 's6', 's6'],
          reason: '用户预期：深层 1 3 4 5 6，面板 1 3 4 5 6 6');

      await player.next(); // 队尾 → 清零重开
      expect(player.current?.sourceRef, 's1',
          reason: '队尾不清零就会停住（旧 _finishQueue 口径）');
      expect(_refs(player), ['s1', 's2', 's3', 's4', 's5', 's6'],
          reason: '用户预期：深层回到 1，面板回到 1 2 3 4 5 6');
    });
  });

  group('删歌联动', () {
    test('删已播非当前曲：不断播，续播不错位', () async {
      final (index, player, uuid, pid) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      await tap(player, uuid, 0);
      await player.next(); // s2，当前 s2@1
      await index.removePlaylistItem(pid, 'webdav:test', 's1');
      await player.onPlaylistSongRemoved(uuid, _song('s1'),
          newPlaylistCount: 5);

      expect(player.current?.sourceRef, 's2');
      expect(_refs(player), ['s2', 's3', 's4', 's5', 's6'],
          reason: '旧基座会把 s2 顶到当前曲后面接出 [s3,s2,…]');
    });

    test('删当前曲播下一首', () async {
      final (index, player, uuid, pid) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      await tap(player, uuid, 0);
      await player.next(); // s2，当前 s2@1
      await index.removePlaylistItem(pid, 'webdav:test', 's2');
      await player.onPlaylistSongRemoved(uuid, _song('s2'),
          newPlaylistCount: 5);

      expect(player.current?.sourceRef, 's3', reason: '用户预期：删当前改播下一首（不再回放上一首）');
      expect(_refs(player), ['s1', 's3', 's4', 's5', 's6'],
          reason: '用户预期：深层 1 3（此处为 1 3 结构类比），已删的 s2 不复活');
    });

    test('删当前曲且是基座末尾 → 退回播新尾', () async {
      final (index, player, uuid, pid) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      await tap(player, uuid, 0);
      for (var i = 0; i < 5; i++) {
        await player.next(); // 一路播到 s6
      }
      expect(player.current?.sourceRef, 's6');
      await index.removePlaylistItem(pid, 'webdav:test', 's6');
      await player.onPlaylistSongRemoved(uuid, _song('s6'),
          newPlaylistCount: 5);

      expect(player.current?.sourceRef, 's5');
      expect(_refs(player), ['s1', 's2', 's3', 's4', 's5']);
    });
  });

  group('批量删歌 / 扫描 missing', () {
    test('一次移除当前曲+其后一首：播旧歌单顺序中的下一首存活曲', () async {
      final (index, player, uuid, pid) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      await tap(player, uuid, 0);
      await player.next(); // s2，当前 s2@1
      await index.removePlaylistItem(pid, 'webdav:test', 's2');
      await index.removePlaylistItem(pid, 'webdav:test', 's3');
      await player.onPlaylistSongsRemoved(uuid, [_song('s2'), _song('s3')],
          newPlaylistCount: 4);

      expect(player.current?.sourceRef, 's4', reason: '旧歌单顺序里 s2 之后第一首存活曲是 s4');
      expect(_refs(player), ['s1', 's4', 's5', 's6']);
    });

    test('移除最后一首/整单：队列空、停播、清断点', () async {
      final (index, player, uuid, pid) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      await tap(player, uuid, 5); // s6
      for (var i = 1; i <= 6; i++) {
        await index.removePlaylistItem(pid, 'webdav:test', 's$i');
      }
      await player.onPlaylistSongsRemoved(uuid, _songs6(), newPlaylistCount: 0);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(player.queue, isEmpty);
      expect(player.current, isNull, reason: '没有存活曲应停播，而不是留着死引用');
      expect(index.getPlayState(), isNull);
    });

    test('非锚定歌单移除：当前队列完全不变', () async {
      final (index, player, uuid, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      await tap(player, uuid, 0);
      await player.onPlaylistSongsRemoved('another-uuid', [_song('s2')]);
      expect(_refs(player), ['s1', 's2', 's3', 's4', 's5', 's6']);
      expect(player.current?.sourceRef, 's1');
    });

    test('missing 当前曲：按旧歌单顺序续播下一首存活曲', () async {
      final (index, player, uuid, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      await tap(player, uuid, 0);
      await player.next(); // s2
      await player.onSongsMissing('webdav:test', {'s2', 's3'});

      expect(player.current?.sourceRef, 's4');
      expect(_refs(player), ['s1', 's4', 's5', 's6']);
    });

    test('missing 非当前曲：队列剔除，播放不打断', () async {
      final (index, player, uuid, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      await tap(player, uuid, 0); // s1
      await player.onSongsMissing('webdav:test', {'s3'});

      expect(player.current?.sourceRef, 's1');
      expect(_refs(player), ['s1', 's2', 's4', 's5', 's6']);
    });

    test('playQueue 过滤 missing 曲并 remap 起播下标', () async {
      final (index, player, uuid, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      await index.upsertSource('webdav:test', 'webdav', 'test', '{}');
      await index.upsertSongs([
        for (var i = 1; i <= 6; i++)
          DirectSongRow(
            sourceKey: 'webdav:test',
            ref: 's$i',
            title: 's$i',
            size: 1,
            mtime: 1,
          ),
      ]);
      // 只留 s1 为 alive → s2 被标记 missing。
      await index
          .markMissingExcept('webdav:test', ['s1', 's3', 's4', 's5', 's6']);

      await tap(player, uuid, 1); // 点名 s2（已 missing）
      expect(player.current?.sourceRef, 's3', reason: '被点曲不可播时应落到其后第一首可播曲');
      expect(player.queueLength, 6, reason: '歌单锚定队列必须保留歌单完整长度，missing 曲不缩短队列');
      expect(_refs(player), contains('s2'), reason: 'missing 曲保留占位，只在起播时避开');
    });
  });

  group('上一首 / 下一首播放', () {
    test('上一首弹栈回自动历史', () async {
      final (index, player, uuid, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      await tap(player, uuid, 0);
      await player.next(); // s2
      await player.prev();
      expect(player.current?.sourceRef, 's1');
      expect(_refs(player), ['s1', 's2', 's3', 's4', 's5', 's6']);
    });

    test('下一首播放占当前曲后一位，播后出队', () async {
      final (index, player, uuid, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      await tap(player, uuid, 0); // 深层 [s1]
      expect(player.playNext(_song('s6')), isTrue);
      expect(_refs(player), ['s1', 's6', 's3', 's4', 's5', 's6'],
          reason: '预载换人不加位：顶掉原下一首 s2');

      await player.next();
      expect(player.current?.sourceRef, 's6');
      expect(_refs(player), ['s1', 's6', 's3', 's4', 's5', 's6'],
          reason: 's6 出队进入深层，原被顶的 s2 不复活');
    });

    test('下一首播放自然完播：与点播同口径，立即升一档', () async {
      final (index, player, uuid, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      final target = _song('s6');

      await tap(player, uuid, 0); // 手动点播 s1
      expect(player.playNext(target), isTrue);

      // s1 自然播完 → 自动起播「下一首播放」的 s6（手动起点）。
      fake.players.values.last.emitCompleted();
      await pumpUntil(() =>
          player.current?.sourceRef == 's6' &&
          fake.players.values.last.loads >= 2);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      // s6 自然播完：complete_manual 强制 +0.1（无进度样本也直接升权）。
      // fake 播放器不会推进位置流，这里直接注入“已听满整首”的本轮秒数。
      player.debugSetRoundPlayedSec(180);
      fake.players.values.last.emitCompleted();
      await pumpUntil(() => index.playMetaOf('webdav:test', 's6').factor > 1.0);

      final m = index.playMetaOf('webdav:test', 's6');
      expect(m.factor, closeTo(1.1, 1e-9));
      expect(m.likeStreak, 0);
      expect(m.dislikeStreak, 0);
      expect(m.startCount, 1);
      expect(m.completeCount, 1);
      expect(m.manualCompleteCount, 1);
      expect(m.skipCount, 0);
    });

    test('下一首播放中途同曲重载后自然完播仍升一档', () async {
      final (index, player, uuid, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      final target = _song('s6');

      await tap(player, uuid, 0);
      expect(player.playNext(target), isTrue);
      fake.players.values.last.emitCompleted();
      await pumpUntil(() =>
          player.current?.sourceRef == 's6' &&
          fake.players.values.last.loads >= 2);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      // 同曲重载（音频配置变更重建播放器）：不得把手动起播标记清掉。
      await player.applyAudioConfig();
      await pumpUntil(() => fake.players.values.last.loads >= 1);

      player.debugSetRoundPlayedSec(180);
      fake.players.values.last.emitCompleted();
      await pumpUntil(() => index.playMetaOf('webdav:test', 's6').factor > 1.0);

      final m = index.playMetaOf('webdav:test', 's6');
      expect(m.factor, closeTo(1.1, 1e-9));
      expect(m.startCount, 1, reason: '同曲重载不重复计开播');
      expect(m.completeCount, 1);
      expect(m.manualCompleteCount, 1);
    });

    test('加载失败不计开播，也不计跳过', () async {
      final (index, player, uuid, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      final src = _FakeSource()
        ..probeError = const SourceAuthException('HTTP 401');
      fake.loadError = StateError('load failed');
      await player.playQueue(
        [_song('s1'), _song('s2')],
        index: 0,
        source: src,
        playlistUuid: uuid,
        contextKey: 'playlist:$uuid',
      );
      await Future<void>.delayed(const Duration(milliseconds: 80));

      final m = index.playMetaOf('webdav:test', 's1');
      expect(m.startCount, 0);
      expect(m.skipCount, 0);
      expect(m.completeCount, 0);
    });

    test('正常开播计开播次数；<30% 切歌计跳过次数', () async {
      final (index, player, uuid, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      await tap(player, uuid, 0);
      await pumpUntil(
          () => index.playMetaOf('webdav:test', 's1').startCount == 1);
      expect(index.playMetaOf('webdav:test', 's1').skipCount, 0);

      // 尚未播放（0%）即切到下一首：按跳过计一次。
      await player.next();
      await pumpUntil(() =>
          index.playMetaOf('webdav:test', 's1').skipCount == 1 &&
          index.playMetaOf('webdav:test', 's2').startCount == 1);
      final s1 = index.playMetaOf('webdav:test', 's1');
      expect(s1.startCount, 1);
      expect(s1.skipCount, 1);
      expect(s1.completeCount, 0);
      final s2 = index.playMetaOf('webdav:test', 's2');
      expect(s2.startCount, 1);
      expect(s2.skipCount, 0);
    });

    test('刷新元数据后添加下一首播放：当前曲封面不回退', () async {
      final (index, player, uuid, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      await tap(player, uuid, 0); // 深层快照里的 s1 尚无封面
      expect(player.current?.coverPath, isNull);

      // 模拟在线获取/内嵌封面后刷新当前曲：队列与 current 已带封面，
      // 但深层列表/融合基座仍是起播时的旧快照。
      player.refreshSongMeta(
          player.current!.copyWith(coverPath: '/covers/s1.jpg'));
      expect(player.current?.coverPath, '/covers/s1.jpg');

      // 添加下一首播放会重建融合队列（深层 + 预载 + 基座续播段）。
      expect(player.playNext(_song('s6')), isTrue);

      expect(player.current?.sourceRef, 's1');
      expect(player.current?.coverPath, '/covers/s1.jpg',
          reason: '重建后 current 不得换回深层/基座里的无封面旧快照');
      expect(player.queue.first.coverPath, '/covers/s1.jpg',
          reason: '队列面板当前行同样应保留新封面');

      // 基座续播段里的歌刷新后同样不能被旧快照回退（s3 来自融合基座）。
      player.refreshSongMeta(
          player.queue[2].copyWith(coverPath: '/covers/s3.jpg'));
      expect(player.playNext(_song('s7')), isTrue);
      expect(player.queue[2].sourceRef, 's3');
      expect(player.queue[2].coverPath, '/covers/s3.jpg',
          reason: '融合基座快照也必须随元数据刷新');
    });

    test('刷新当前曲元数据：强制回推系统媒体，非当前曲不回推', () async {
      final (index, player, uuid, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      await tap(player, uuid, 0); // s1 起播
      var syncs = 0;
      var forced = false;
      player.attachSystemMediaSync(({bool force = false}) {
        syncs++;
        forced = force;
      });

      // 当前曲的文案编辑 / 封面原地重写：必须回推通知栏/播控卡。
      player.refreshSongMeta(
          player.current!.copyWith(title: '新标题', coverPath: '/covers/s1.jpg'),
          forceMedia: true);
      expect(syncs, 1);
      expect(forced, isTrue);

      // 非当前曲编辑：只刷队列，不产生系统媒体推送。
      player.refreshSongMeta(_song('s6').copyWith(title: '改名'));
      expect(syncs, 1);
    });
  });

  group('歌单切换保留深层列表现场', () {
    List<Song> songsB() => [for (var i = 1; i <= 6; i++) _song('b$i')];

    Future<void> playB(PlayerProvider p, String uuidB,
            {int index = 0, bool switchAnchor = false, bool reset = false}) =>
        p.playQueue(
          songsB(),
          index: index,
          source: _FakeSource(),
          playlistUuid: uuidB,
          contextKey: 'playlist:$uuidB',
          switchAnchor: switchAnchor,
          resetAnchor: reset,
        );

    Future<void> playA(PlayerProvider p, String uuidA,
            {int index = 0, bool switchAnchor = false}) =>
        p.playQueue(
          _songs6(),
          index: index,
          source: _FakeSource(),
          playlistUuid: uuidA,
          contextKey: 'playlist:$uuidA',
          switchAnchor: switchAnchor,
        );

    test('A→B→A：A 的深层历史与当前曲恢复，而不是从头开始', () async {
      final (index, player, uuidA, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);
      const uuidB = 'uuid-b';

      await tap(player, uuidA, 0); // s1
      await player.next(); // s2
      await player.next(); // s3
      await tap(player, uuidA, 4); // 点 s5：深层 [s1,s2,s5]
      final aQueue = _refs(player);
      expect(player.current?.sourceRef, 's5');

      await playB(player, uuidB, switchAnchor: true);
      expect(player.current?.sourceRef, 'b1');
      expect(player.isAnchoredToPlaylist(uuidB), isTrue);

      await playA(player, uuidA, switchAnchor: true);
      expect(player.isAnchoredToPlaylist(uuidA), isTrue,
          reason: '「播放」异歌单应切回 A');
      expect(player.current?.sourceRef, 's5', reason: 'A 的当前曲应恢复，而不是按模式重新选曲');
      expect(_refs(player), aQueue, reason: 'A 的深层历史与融合队列应原样恢复');
    });

    test('重播：只清目标歌单历史并回第一首，另一个歌单现场保留', () async {
      final (index, player, uuidA, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);
      const uuidB = 'uuid-b';

      await tap(player, uuidA, 0); // s1
      await player.next(); // s2
      await playB(player, uuidB, switchAnchor: true); // b1
      await player.next(); // b2
      await playB(player, uuidB, index: 4); // 同锚定点 b5：深层 [b1,b5]
      expect(_refs(player), ['b1', 'b5', 'b3', 'b4', 'b5', 'b6']);

      await playB(player, uuidB, reset: true); // 重播 B
      expect(player.current?.sourceRef, 'b1');
      expect(_refs(player), ['b1', 'b2', 'b3', 'b4', 'b5', 'b6'],
          reason: '重播应清空 B 的深层历史');

      await playA(player, uuidA, switchAnchor: true);
      expect(player.current?.sourceRef, 's2', reason: '重播 B 不应影响 A 的现场');
      expect(_refs(player), ['s1', 's2', 's3', 's4', 's5', 's6']);
    });

    test('外点保留：点 B 的歌不切锚定，切回 A 仍恢复被替换的末尾', () async {
      final (index, player, uuidA, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);
      const uuidB = 'uuid-b';

      await tap(player, uuidA, 0); // s1
      await player.next(); // s2
      // 在 A 播放时点 B 的歌：外点，只替换 A 的深层末尾。
      await player.playQueue(songsB(),
          index: 2,
          source: _FakeSource(),
          playlistUuid: uuidB,
          contextKey: 'playlist:$uuidB');
      expect(player.isAnchoredToPlaylist(uuidA), isTrue);
      expect(player.isAnchoredToPlaylist(uuidB), isFalse);
      expect(player.current?.sourceRef, 'b3');
      expect(_refs(player), ['s1', 'b3', 's3', 's4', 's5', 's6']);

      // 显式切到 B：B 没有本机现场，按传入下标起播。
      await playB(player, uuidB, switchAnchor: true);
      expect(player.current?.sourceRef, 'b1');

      // 切回 A：外点换掉的末尾仍在，现场不被 B 覆盖。
      await playA(player, uuidA, switchAnchor: true);
      expect(player.current?.sourceRef, 'b3');
      expect(_refs(player), ['s1', 'b3', 's3', 's4', 's5', 's6']);
    });
  });

  group('复本定位（只亮新播行）', () {
    test('复播旧歌：currentIndex 指深层尾，下一首从尾后续播', () async {
      final (index, player, uuid, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);

      await tap(player, uuid, 0); // s1：深层 [s1]
      await player.next(); // s2：深层 [s1,s2]
      await tap(player, uuid, 0); // 点播 s1：换尾，深层 [s1,s1]
      expect(player.current?.sourceRef, 's1');
      expect(player.currentIndex, 1,
          reason: '旧口径 indexWhere 会指回旧复本 0，面板两行同亮且接续错位');
      expect(_refs(player), ['s1', 's1', 's3', 's4', 's5', 's6']);

      await player.next(); // 应播 s3，而非重播 s1 原地打转
      expect(player.current?.sourceRef, 's3');
      expect(player.currentIndex, 2);
    });
  });
  group('歌单队列曲数严格对账', () {
    test('本地加歌/排序/删歌后 reconcile 保持队列长度=歌单长度', () async {
      final (index, player, uuid, pid) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);
      await tap(player, uuid, 0);
      expect(player.queueLength, 6);

      await index.addPlaylistItem(pid,
          sourceKey: 'webdav:test',
          songRef: 's7',
          title: 's7',
          source: 'webdav');
      await player.reconcilePlaylist(uuid);
      expect(player.queueLength, 7);
      expect(index.playlistItemCount(pid), 7);

      // 上移 s3 到 s2 前：基座顺序随之变化（深层占首位，其余接续），长度仍等于歌单长度。
      final items = index.playlistItems(pid);
      final s3row = items.firstWhere((e) => e.songRef == 's3');
      await index.movePlaylistItem(pid, s3row.id, -1);
      await player.reconcilePlaylist(uuid);
      expect(player.queueLength, 7);
      expect(player.queue[1].sourceRef, 's3');

      // 删歌：基座与深层一起收缩，队列长度仍严格等于歌单。
      await index.removePlaylistItem(pid, 'webdav:test', 's3');
      await player.reconcilePlaylist(uuid);
      expect(player.queueLength, 6);
      expect(index.playlistItemCount(pid), 6);
      expect(player.queue.any((e) => e.sourceRef == 's3'), isFalse);
    });

    test('绑定歌单时 removeAt/clearQueue 不得独立改变队列长度', () async {
      final (index, player, uuid, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);
      await tap(player, uuid, 0);
      player.removeAt(0);
      expect(player.queueLength, 6);
      player.clearQueue();
      expect(player.queueLength, 6);
      expect(player.current?.sourceRef, 's1');
    });

    test('深层覆盖整个基座时 playNext 记为新一轮种子，推进时开启新深层', () async {
      final (index, player, uuid, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);
      await tap(player, uuid, 0);
      for (var i = 0; i < 5; i++) {
        await player.next();
      }
      expect(player.current?.sourceRef, 's6');
      expect(player.queueLength, 6);
      expect(player.playNext(_song('s2')), isTrue);
      // 当前旧一轮队列投影暂不变，下一首指向种子。
      expect(player.queueLength, 6);
      expect(player.current?.sourceRef, 's6');
      expect(player.peekNext()?.sourceRef, 's2');
      await player.next();
      expect(player.current?.sourceRef, 's2');
      expect(player.queueLength, 6);
      expect(player.queue.first.sourceRef, 's2', reason: '新深层列表首位应为选中的下一首');
    });

    test('满轮种子可被替换，歌单变长后转普通 _nextUp 且长度不失配', () async {
      final (index, player, uuid, pid) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);
      await tap(player, uuid, 0);
      for (var i = 0; i < 5; i++) {
        await player.next();
      }
      expect(player.playNext(_song('s2')), isTrue);
      expect(player.playNext(_song('s3')), isTrue);
      expect(player.playNext(_song('s3')), isFalse);
      expect(player.peekNext()?.sourceRef, 's3');

      await index.addPlaylistItem(pid,
          sourceKey: 'webdav:test',
          songRef: 's7',
          title: 's7',
          source: 'webdav');
      await player.reconcilePlaylist(uuid);
      expect(player.queueLength, 7);
      expect(player.peekNext()?.sourceRef, 's3');
      await player.next();
      expect(player.current?.sourceRef, 's3');
      expect(player.queueLength, 7);
    });

    test('满轮种子期间按上一首会转成普通 _nextUp，下一首仍跟随', () async {
      final (index, player, uuid, _) = await setup();
      addTearDown(index.close);
      addTearDown(player.dispose);
      await tap(player, uuid, 0);
      for (var i = 0; i < 5; i++) {
        await player.next();
      }
      expect(player.playNext(_song('s2')), isTrue);
      await player.prev();
      expect(player.current?.sourceRef, 's5');
      expect(player.queueLength, 6);
      expect(player.peekNext()?.sourceRef, 's2');
      await player.next();
      expect(player.current?.sourceRef, 's2');
      expect(player.queueLength, 6);
    });
  });
}
