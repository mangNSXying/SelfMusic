import 'dart:async';
import 'dart:io';

import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/models/album.dart';
import 'package:selfmusic/models/artist.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/library_provider.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/screens/library/album_detail.dart';
import 'package:selfmusic/screens/library/artist_detail.dart';

class _FakePathProvider extends PathProviderPlatform {
  final String dir;
  _FakePathProvider(this.dir);
  @override
  Future<String> getApplicationSupportPath() async => dir;
  @override
  Future<String> getApplicationCachePath() async => dir;
}

class _FakeLib extends LibraryProvider {
  bool ready = false;
  int albumCalls = 0;
  int artistCalls = 0;
  Completer<List<Song>>? albumGate;
  List<Song> albumResult = const [];

  int ensureCalls = 0;
  Completer<void>? ensureGate;

  @override
  bool get loadedOnce => ready;

  @override
  Future<void> ensureLoaded() {
    ensureCalls++;
    if (ready) return Future.value();
    return ensureGate?.future ?? Future.value();
  }

  @override
  Future<List<Song>> albumSongsAsync(Album album) {
    albumCalls++;
    final gate = albumGate;
    if (gate != null) return gate.future;
    return Future.value(albumResult);
  }

  @override
  Future<List<Song>> artistSongsAsync(Artist artist) {
    artistCalls++;
    return Future.value(const <Song>[]);
  }

  @override
  Future<ArtistDetail?> artistDetailAsync(Artist artist) =>
      Future.value(null);
}

Album _album() => Album(
      id: 1,
      artist: 'Band',
      album: 'Album A',
      groupKey: 'album\u0000Album A',
      trackCount: 1,
      totalDuration: 100,
    );

const _artist = Artist(name: 'Band', songCount: 1, albumCount: 1);

Song _song(int i) => Song(
      id: i,
      sourceKey: 'local:test',
      title: 'Song $i',
      artist: 'Band',
      albumName: 'Album A',
      source: 'local',
      sourceRef: 'r$i',
      fileSize: 1,
    );

late DirectSourceManager _direct;
late Directory _dir;

Widget _host(Widget child, _FakeLib lib, {Size size = const Size(1280, 800)}) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider<LibraryProvider>.value(value: lib),
      ChangeNotifierProvider<DirectSourceManager>.value(value: _direct),
      ChangeNotifierProvider<NavigationProvider>(create: (_) => NavigationProvider()),
      ChangeNotifierProvider<PlayerProvider>(create: (_) => PlayerProvider()),
    ],
    child: MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(size: size),
        child: Scaffold(body: child),
      ),
    ),
  );
}

void main() {
  setUpAll(() async {
    _dir = await Directory.systemTemp.createTemp('selfmusic_detail_load_');
    PathProviderPlatform.instance = _FakePathProvider(_dir.path);
    _direct = DirectSourceManager();
    await _direct.init();
  });

  tearDownAll(() {
    _direct.dispose();
    try {
      _dir.deleteSync(recursive: true);
    } catch (_) {}
  });

  testWidgets('专辑详情加载中父级重建不重复发起加载', (tester) async {
    final lib = _FakeLib()
      ..ready = true
      ..albumGate = Completer<List<Song>>();
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(_host(
        AlbumSongsView(
          album: _album(),
          scrollCtrl: scroll,
          fromSheet: false,
        ),
        lib));
    await tester.pump();
    expect(lib.albumCalls, 1);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    // 模拟父级/动画重建：State 保留但 build 重跑，不应再发一次请求。
    await tester.pumpWidget(_host(
        AlbumSongsView(
          album: _album(),
          scrollCtrl: scroll,
          fromSheet: false,
        ),
        lib,
        size: const Size(1200, 800)));
    await tester.pump();
    expect(lib.albumCalls, 1);

    lib.albumGate!.complete([_song(0)]);
    await tester.pump();
    await tester.pump();
    expect(lib.albumCalls, 1);
    expect(find.text('Song 0'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('首份曲库快照未发布时只补加载一次并退出加载态', (tester) async {
    final lib = _FakeLib()..ready = false;
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(_host(
        AlbumSongsView(
          album: _album(),
          scrollCtrl: scroll,
          fromSheet: false,
        ),
        lib));
    await tester.pump();
    await tester.pump();
    expect(lib.albumCalls, 1);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    lib.ready = true;
    lib.notifyListeners();
    await tester.pump();
    await tester.pumpAndSettle();
    expect(lib.albumCalls, 2);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('歌手详情（无身份键）加载中父级重建不重复发起加载', (tester) async {
    final lib = _FakeLib()
      ..ready = false
      ..artistCalls = 0;
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(_host(
        ArtistSongsView(
          artist: _artist,
          scrollCtrl: scroll,
          fromSheet: false,
        ),
        lib));
    await tester.pump();
    await tester.pump();
    expect(lib.artistCalls, 1);

    await tester.pumpWidget(_host(
        ArtistSongsView(
          artist: _artist,
          scrollCtrl: scroll,
          fromSheet: false,
        ),
        lib,
        size: const Size(1200, 800)));
    await tester.pump();
    await tester.pump();
    expect(lib.artistCalls, 1);

    lib.ready = true;
    lib.notifyListeners();
    await tester.pump();
    await tester.pumpAndSettle();
    expect(lib.artistCalls, 2);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('冷启动曲库未加载：专辑详情主动等待首份快照后再查询', (tester) async {
    final lib = _FakeLib()
      ..ready = false
      ..ensureGate = Completer<void>()
      ..albumResult = [_song(0)];
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(_host(
        AlbumSongsView(
          album: _album(),
          scrollCtrl: scroll,
          fromSheet: false,
        ),
        lib));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(lib.ensureCalls, 1);
    expect(lib.albumCalls, 0);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    lib.ready = true;
    lib.ensureGate!.complete();
    await tester.pump();
    await tester.pump();
    expect(lib.albumCalls, 1);
    expect(find.text('Song 0'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('冷启动曲库未加载：无身份键歌手详情主动等待首份快照',
      (tester) async {
    final lib = _FakeLib()
      ..ready = false
      ..ensureGate = Completer<void>();
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(_host(
        ArtistSongsView(
          artist: _artist,
          scrollCtrl: scroll,
          fromSheet: false,
        ),
        lib));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(lib.ensureCalls, 1);
    expect(lib.artistCalls, 0);

    lib.ready = true;
    lib.ensureGate!.complete();
    await tester.pump();
    await tester.pump();
    expect(lib.artistCalls, 1);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  test('ensureLoaded 并发调用只触发一次 startup 且等待首份快照', () async {
    final lib = _CountingLib()..attachDirectManager(_direct);
    final a = lib.ensureLoaded();
    final b = lib.ensureLoaded();
    expect(lib.loadedOnce, isFalse);
    await Future.wait([a, b]);
    expect(lib.loadedOnce, isTrue);
    expect(lib.startups, 1);
    await lib.ensureLoaded();
    expect(lib.startups, 1);
  });
}

class _CountingLib extends LibraryProvider {
  int startups = 0;

  @override
  Future<void> startup({String? query}) {
    startups++;
    return super.startup(query: query);
  }
}



