import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/audio_metadata.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/services/online_meta/online_meta_models.dart';
import 'package:selfmusic/services/online_meta/online_meta_service.dart';
import 'package:selfmusic/widgets/app_toast.dart';
import 'package:selfmusic/widgets/edit_song_meta_dialog.dart';
import 'package:selfmusic/widgets/embed_progress_dialog.dart';
import 'package:selfmusic/widgets/online_meta_dialog.dart';
import 'package:selfmusic/widgets/song_info_dialog.dart';
import 'package:selfmusic/widgets/song_media_edit_dialog.dart';
import 'package:sqlite3/open.dart';

ffi.DynamicLibrary _openSqlite() {
  try {
    return ffi.DynamicLibrary.open('libsqlite3.so');
  } on ArgumentError {
    return ffi.DynamicLibrary.open('libsqlite3.so.0');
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

Uint8List _flacFixture() => Uint8List.fromList([
      ...'fLaC'.codeUnits,
      0, 0, 0, 34,
      0x10, 0, 0x10, 0,
      ...Uint8List(6),
      0x0a, 0xc4, 0x42, 0xf0,
      0, 0, 0xac, 0x44,
      ...Uint8List(16),
      0x81, 0, 0, 16,
      ...Uint8List(16),
    ]);


const List<int> _k1x1Png = [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
];

Future<AudioMeta?> _readBack(String path, String format) async {
  final f = File(path);
  final raf = await f.open();
  try {
    Future<Uint8List> readRange(int start, int length) async {
      await raf.setPosition(start);
      return raf.read(length);
    }

    return await readAudioMeta(
      readRange: readRange,
      format: format,
      fileSize: await f.length(),
    );
  } finally {
    await raf.close();
  }
}

Future<void> _settle(WidgetTester tester, {int rounds = 18}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.pump();
    await tester.pump();
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
  }
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

class _StubMetaService extends OnlineMetaService {
  _StubMetaService({required super.index, required super.settings});
  @override
  Future<List<OnlineLyricCandidate>> searchLyrics(Song song,
      {String? titleOverride,
      String? artistOverride,
      String? albumOverride}) async {
    return [
      OnlineLyricCandidate(
        onlineId: 'stub-1',
        source: OnlineMetaSource.lrclib,
        trackName: '候选歌曲',
        artistName: '候选歌手',
        albumName: '候选专辑',
        syncedLyrics: '[00:01.00]标准',
        plainLyrics: null,
        romaLyrics: '[00:01.00]romaji',
        tokenLyrics: '[00:01.00]<00:01.00>标<00:01.20>准',
        matchWeight: 0.9,
      )
    ];
  }

  @override
  Future<List<MbRecordingCandidate>> searchRecordings(Song song,
      {String? titleOverride, String? artistOverride}) async {
    return [
      const MbRecordingCandidate(
        recordingId: 'rec-1',
        title: '封面候选',
        artist: '封面歌手',
        releaseId: 'rel-1',
        releaseTitle: '封面专辑',
        matchWeight: 0.9,
      )
    ];
  }

  @override
  Future<OnlineCoverCandidate?> fetchCover(MbRecordingCandidate rec) async {
    return OnlineCoverCandidate(
      releaseMbid: rec.releaseId,
      label: '封面',
      bytes: _k1x1Png,
      matchWeight: rec.matchWeight,
    );
  }
}

class _Env {
  final Directory appDir;
  final Directory root;
  final DirectSourceManager direct;
  _Env(this.appDir, this.root, this.direct);

  static Future<_Env> create({bool createAudio = true}) async {
    open.overrideFor(OperatingSystem.linux, () => _openSqlite());
    final appDir = await Directory.systemTemp.createTemp('selfmusic_ui_meta_');
    PathProviderPlatform.instance = _FakePathProvider(appDir.path);
    final root = await Directory.systemTemp.createTemp('selfmusic_ui_root_');
    if (createAudio) await File('${root.path}/s.flac').writeAsBytes(_flacFixture());
    final direct = DirectSourceManager();
    await direct.init();
    await direct.addLocal(name: 't', path: root.path);
    await direct.index.upsertSongs([
      DirectSongRow(
        sourceKey: 'local:t',
        ref: 's.flac',
        title: 's',
        duration: 30,
        format: 'flac',
        size: (await File('${root.path}/s.flac').exists())
            ? await File('${root.path}/s.flac').length()
            : 3,
        mtime: 1,
      ),
    ]);
    return _Env(appDir, root, direct);
  }

  Future<void> dispose() async {
    direct.dispose();
    try {
      root.deleteSync(recursive: true);
      appDir.deleteSync(recursive: true);
    } catch (_) {}
  }
}

Future<void> _pumpDialog(WidgetTester tester, DirectSourceManager direct,
    WidgetBuilder builder) async {
  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
        ChangeNotifierProvider<PlayerProvider>(create: (_) => PlayerProvider()),
      ],
      child: MaterialApp(
        navigatorKey: appNavigatorKey,
        home: Scaffold(
          body: Builder(
            builder: (c) => Center(
              child: TextButton(
                onPressed: () => showDialog<void>(
                  context: c,
                  barrierDismissible: false,
                  builder: builder,
                ),
                child: const Text('打开弹窗'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开弹窗'));
  await tester.pumpAndSettle();
}

Future<void> _drainToast(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 7));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    FlutterSecureStoragePlatform.instance =
        TestFlutterSecureStoragePlatform(<String, String>{});
  });

  testWidgets('歌词子窗 sidecar 保存：三轨独立文件 + 既有成功 toast', (tester) async {
    late _Env env;
    late Song song;
    await tester.runAsync(() async {
      env = await _Env.create();
      env.direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.sidecar;
      final idx = env.direct.index;
      await idx.setLyrics('local:t', 's.flac', '[00:01.00]新');
      await idx.setRomaji('local:t', 's.flac', '[00:01.00]r');
      await idx.setTokens('local:t', 's.flac', '[00:01.00]<00:01.00>新');
      song = idx.songByRef('local:t', 's.flac')!;
    });
    addTearDown(env.dispose);
    await _pumpDialog(tester, env.direct, (_) => LyricsEditWindow(song: song));
    await tester.enterText(find.byType(TextField).first, '[00:00.50]新\n');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await _settle(tester);
    expect(File('${env.root.path}/s.lrc').existsSync(), isTrue);
    expect(File('${env.root.path}/s.romaji.lrc').readAsStringSync(),
        contains('r'));
    expect(File('${env.root.path}/s.tokens.lrc').existsSync(), isTrue);
    expect(find.textContaining('歌词已保存并覆盖'), findsOneWidget);
    await _drainToast(tester);
  });

  testWidgets('歌词子窗 embed 保存：只写应用缓存并提示待写入', (tester) async {
    late _Env env;
    late Song song;
    await tester.runAsync(() async {
      env = await _Env.create();
      env.direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.embed;
      song = env.direct.index.songByRef('local:t', 's.flac')!;
    });
    addTearDown(env.dispose);
    await _pumpDialog(tester, env.direct, (_) => LyricsEditWindow(song: song));
    await tester.enterText(find.byType(TextField).first, '[00:01.00]标准\n');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await _settle(tester, rounds: 25);
    final meta = await tester.runAsync(
        () => _readBack('${env.root.path}/s.flac', 'flac'));
    expect(meta?.lyrics, isNull, reason: '子窗保存只写缓存，不改音频文件');
    expect(env.direct.index.lyricsOf('local:t', 's.flac'), contains('标准'));
    expect(find.textContaining('待写入音频文件'), findsOneWidget);
    await _drainToast(tester);
  });

  testWidgets('歌词子窗 sidecar 部分失败：toast 明确列出未成功项', (tester) async {
    late _Env env;
    late Song song;
    await tester.runAsync(() async {
      env = await _Env.create(createAudio: false);
      env.direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.sidecar;
      final idx = env.direct.index;
      await idx.setLyrics('local:t', 's.flac', '[00:01.00]旧');
      song = idx.songByRef('local:t', 's.flac')!;
    });
    addTearDown(env.dispose);
    await _pumpDialog(tester, env.direct, (_) => LyricsEditWindow(song: song));
    await tester.enterText(find.byType(TextField).first, '[00:01.00]新\n');
    // 把源根目录移走，让 sidecar 写入失败。
    await tester.runAsync(() async {
      env.root.deleteSync(recursive: true);
    });
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await _settle(tester, rounds: 25);
    expect(find.textContaining('未成功：标准歌词'), findsOneWidget);
    await _drainToast(tester);
  });

  testWidgets('内嵌确认页：逐项展示真实状态与不写入项', (tester) async {
    late _Env env;
    late Song song;
    await tester.runAsync(() async {
      env = await _Env.create();
      final idx = env.direct.index;
      await idx.setLyrics('local:t', 's.flac', '[00:01.00]L');
      await idx.setRomaji('local:t', 's.flac', '[00:01.00]R');
      await idx.updateSongUserMeta('local:t', 's.flac', title: '新标题');
      song = idx.songByRef('local:t', 's.flac')!;
    });
    addTearDown(env.dispose);
    await _pumpDialog(tester, env.direct,
        (_) => EmbedProgressDialog(song: song, autoStart: false));
    await _settle(tester, rounds: 8);
    expect(find.text('标准歌词'), findsOneWidget);
    expect(find.text('罗马音'), findsOneWidget);
    expect(find.text('逐字歌词（不写入）'), findsOneWidget);
    expect(find.text('封面（不写入）'), findsOneWidget);
    expect(find.text('元数据'), findsOneWidget);
  });

  testWidgets('手动嵌入预检：不支持格式在弹窗内直接拒绝', (tester) async {
    late _Env env;
    late Song song;
    await tester.runAsync(() async {
      env = await _Env.create();
      final idx = env.direct.index;
      await idx.upsertSongs([
        DirectSongRow(
            sourceKey: 'local:t',
            ref: 's.ogg',
            title: 'ogg',
            format: 'ogg',
            size: 3,
            mtime: 1),
      ]);
      await idx.setLyrics('local:t', 's.ogg', '[00:01.00]L');
      song = idx.songByRef('local:t', 's.ogg')!;
    });
    addTearDown(env.dispose);
    await _pumpDialog(tester, env.direct,
        (_) => EmbedProgressDialog(song: song, autoStart: false));
    await _settle(tester, rounds: 8);
    expect(find.textContaining('OGG 暂不支持内嵌'), findsOneWidget);
  });

  testWidgets('在线歌词页 sidecar 保存：三轨写回并展示成功 toast', (tester) async {
    late _Env env;
    late Song song;
    await tester.runAsync(() async {
      env = await _Env.create();
      env.direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.sidecar;
      final idx = env.direct.index;
      await idx.setLyrics('local:t', 's.flac', '[00:01.00]旧');
      song = idx.songByRef('local:t', 's.flac')!;
    });
    addTearDown(env.dispose);
    final svc = _StubMetaService(
        index: env.direct.index, settings: env.direct.settings);
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await _pumpDialog(tester, env.direct,
        (_) => OnlineMetaDialog(song: song, service: svc));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存歌词'));
    await _settle(tester, rounds: 20);
    expect(File('${env.root.path}/s.lrc').existsSync(), isTrue);
    expect(File('${env.root.path}/s.romaji.lrc').existsSync(), isTrue);
    expect(File('${env.root.path}/s.tokens.lrc').existsSync(), isTrue);
    expect(find.textContaining('歌词已保存并覆盖'), findsOneWidget);
    await _drainToast(tester);
  });

  testWidgets('在线歌词页 embed 保存：只写应用缓存并提示待写入', (tester) async {
    late _Env env;
    late Song song;
    await tester.runAsync(() async {
      env = await _Env.create();
      env.direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.embed;
      song = env.direct.index.songByRef('local:t', 's.flac')!;
    });
    addTearDown(env.dispose);
    final svc = _StubMetaService(
        index: env.direct.index, settings: env.direct.settings);
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await _pumpDialog(tester, env.direct,
        (_) => OnlineMetaDialog(song: song, service: svc));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存歌词'));
    await _settle(tester, rounds: 30);
    final meta = await tester.runAsync(
        () => _readBack('${env.root.path}/s.flac', 'flac'));
    expect(meta?.lyrics, isNull, reason: '在线保存只写缓存，不立即内嵌三轨');
    final idx = env.direct.index;
    expect(idx.lyricsOf('local:t', 's.flac'), contains('标准'));
    expect(idx.romajiOf('local:t', 's.flac'), contains('romaji'));
    expect(idx.tokensOf('local:t', 's.flac'), contains('标'));
    expect(find.textContaining('待写入音频文件'), findsOneWidget);
    await _drainToast(tester);
  });

  testWidgets('在线封面目 sidecar 保存：cover.png 与成功 toast', (tester) async {
    late _Env env;
    late Song song;
    await tester.runAsync(() async {
      env = await _Env.create();
      env.direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.sidecar;
      song = env.direct.index.songByRef('local:t', 's.flac')!;
    });
    addTearDown(env.dispose);
    final svc = _StubMetaService(
        index: env.direct.index, settings: env.direct.settings);
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await _pumpDialog(tester, env.direct,
        (_) => OnlineMetaDialog(song: song, initialTab: 1, service: svc));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存封面'));
    await _settle(tester, rounds: 30);
    expect(File('${env.root.path}/cover.png').existsSync(), isTrue);
    expect(find.textContaining('封面已保存并覆盖'), findsOneWidget);
    await _drainToast(tester);
  });

  testWidgets('在线标签回填 sidecar 模式：提示文本元数据未写回源文件', (tester) async {
    late _Env env;
    late Song song;
    await tester.runAsync(() async {
      env = await _Env.create();
      env.direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.sidecar;
      song = env.direct.index.songByRef('local:t', 's.flac')!;
    });
    addTearDown(env.dispose);
    final svc = _StubMetaService(
        index: env.direct.index, settings: env.direct.settings);
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await _pumpDialog(tester, env.direct,
        (_) => OnlineMetaDialog(song: song, initialTab: 2, service: svc));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存标签'));
    await _settle(tester, rounds: 30);
    expect(find.textContaining('未写回源文件：文本元数据'), findsOneWidget);
    await _drainToast(tester);
  });

  testWidgets('封面子窗 sidecar 保存：cover.png 与既有 toast', (tester) async {
    late _Env env;
    late Song song;
    await tester.runAsync(() async {
      env = await _Env.create();
      env.direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.sidecar;
      song = env.direct.index.songByRef('local:t', 's.flac')!;
    });
    addTearDown(env.dispose);
    await _pumpDialog(
        tester,
        env.direct,
        (_) => CoverEditWindow(
            song: song,
            pickCoverBytes: () async => Uint8List.fromList(_k1x1Png)));
    await tester.tap(find.text('选择封面'));
    await _settle(tester, rounds: 6);
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await _settle(tester, rounds: 30);
    expect(File('${env.root.path}/cover.png').existsSync(), isTrue);
    expect(find.textContaining('封面已保存并覆盖'), findsOneWidget);
    await _drainToast(tester);
  });

  testWidgets('封面子窗 embed 保存：只写应用缓存并提示待写入', (tester) async {
    late _Env env;
    late Song song;
    await tester.runAsync(() async {
      env = await _Env.create();
      env.direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.embed;
      song = env.direct.index.songByRef('local:t', 's.flac')!;
    });
    addTearDown(env.dispose);
    await _pumpDialog(
        tester,
        env.direct,
        (_) => CoverEditWindow(
            song: song,
            pickCoverBytes: () async => Uint8List.fromList(_k1x1Png)));
    await tester.tap(find.text('选择封面'));
    await _settle(tester, rounds: 6);
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await _settle(tester, rounds: 30);
    final meta = await tester.runAsync(
        () => _readBack('${env.root.path}/s.flac', 'flac'));
    expect(meta?.cover, isNull, reason: '子窗保存只写缓存，不立即内嵌封面');
    final row = env.direct.index.songByRef('local:t', 's.flac')!;
    expect(row.coverPath, isNotNull);
    expect(find.textContaining('待写入音频文件'), findsOneWidget);
    await _drainToast(tester);
  });

  testWidgets('修改信息窗 sidecar 保存：文本元数据明确提示未写回源文件', (tester) async {
    late _Env env;
    late Song song;
    await tester.runAsync(() async {
      env = await _Env.create();
      env.direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.sidecar;
      song = env.direct.index.songByRef('local:t', 's.flac')!;
    });
    addTearDown(env.dispose);
    await _pumpDialog(tester, env.direct,
        (_) => EditSongMetaDialog(song: song));
    await tester.enterText(find.byType(TextField).first, '新标题');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await _settle(tester, rounds: 25);
    expect(env.direct.index.songByRef('local:t', 's.flac')!.title, '新标题');
    expect(find.textContaining('未写回源文件：文本元数据'), findsOneWidget);
    await _drainToast(tester);
  });

  testWidgets('修改信息窗 embed 保存：文本元数据真实写入音频文件', (tester) async {
    late _Env env;
    late Song song;
    await tester.runAsync(() async {
      env = await _Env.create();
      env.direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.embed;
      song = env.direct.index.songByRef('local:t', 's.flac')!;
    });
    addTearDown(env.dispose);
    await _pumpDialog(tester, env.direct,
        (_) => EditSongMetaDialog(song: song));
    await tester.enterText(find.byType(TextField).first, '新标题');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await _settle(tester, rounds: 140);
    final meta = await tester.runAsync(
        () => _readBack('${env.root.path}/s.flac', 'flac'));
    expect(meta?.title, '新标题');
    expect(find.textContaining('并已将修改的元数据内嵌'), findsOneWidget);
    await _drainToast(tester);
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(seconds: 3)));
  });

  testWidgets('封面子窗 sidecar 被同名图遮蔽时提示原因', (tester) async {
    late _Env env;
    late Song song;
    await tester.runAsync(() async {
      env = await _Env.create();
      env.direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.sidecar;
      await File('${env.root.path}/s.png')
          .writeAsBytes(Uint8List.fromList(_k1x1Png));
      song = env.direct.index.songByRef('local:t', 's.flac')!;
    });
    addTearDown(env.dispose);
    await _pumpDialog(
        tester,
        env.direct,
        (_) => CoverEditWindow(
            song: song,
            pickCoverBytes: () async => Uint8List.fromList(_k1x1Png)));
    await tester.tap(find.text('选择封面'));
    await _settle(tester, rounds: 6);
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await _settle(tester, rounds: 30);
    expect(find.textContaining('同名图片优先'), findsOneWidget);
    await _drainToast(tester);
  });

  testWidgets('在线封面 embed 保存：只写应用缓存并提示待写入', (tester) async {
    late _Env env;
    late Song song;
    await tester.runAsync(() async {
      env = await _Env.create();
      env.direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.embed;
      song = env.direct.index.songByRef('local:t', 's.flac')!;
    });
    addTearDown(env.dispose);
    final svc = _StubMetaService(
        index: env.direct.index, settings: env.direct.settings);
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await _pumpDialog(tester, env.direct,
        (_) => OnlineMetaDialog(song: song, initialTab: 1, service: svc));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存封面'));
    await _settle(tester, rounds: 30);
    final meta = await tester.runAsync(
        () => _readBack('${env.root.path}/s.flac', 'flac'));
    expect(meta?.cover, isNull);
    expect(env.direct.index.songByRef('local:t', 's.flac')!.coverPath,
        isNotNull);
    expect(find.textContaining('待写入音频文件'), findsOneWidget);
    await _drainToast(tester);
  });

  testWidgets('在线标签 embed 回填：只写应用缓存并提示待写入', (tester) async {
    late _Env env;
    late Song song;
    await tester.runAsync(() async {
      env = await _Env.create();
      env.direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.embed;
      song = env.direct.index.songByRef('local:t', 's.flac')!;
    });
    addTearDown(env.dispose);
    final svc = _StubMetaService(
        index: env.direct.index, settings: env.direct.settings);
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await _pumpDialog(tester, env.direct,
        (_) => OnlineMetaDialog(song: song, initialTab: 2, service: svc));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存标签'));
    await _settle(tester, rounds: 30);
    final meta = await tester.runAsync(
        () => _readBack('${env.root.path}/s.flac', 'flac'));
    expect(meta?.title, isNot('候选歌曲'));
    expect(env.direct.index.songByRef('local:t', 's.flac')!.title,
        '候选歌曲');
    expect(find.textContaining('待写入音频文件'), findsOneWidget);
    await _drainToast(tester);
  });

  testWidgets('修改信息窗 embed：子窗歌词先缓存，保存时一次内嵌歌词与元数据',
      (tester) async {
    late _Env env;
    late Song song;
    await tester.runAsync(() async {
      env = await _Env.create();
      env.direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.embed;
      song = env.direct.index.songByRef('local:t', 's.flac')!;
    });
    addTearDown(env.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await _pumpDialog(tester, env.direct,
        (_) => EditSongMetaDialog(song: song));

    // 先进歌词子窗保存：只缓存，不改音频。
    await tester.ensureVisible(find.text('歌词').last);
    await tester.tap(find.text('歌词').last);
    await tester.pumpAndSettle();
    await tester.enterText(
        find
            .descendant(
                of: find.byType(LyricsEditWindow),
                matching: find.byType(TextField))
            .first,
        '[00:01.00]第一行\n');
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(
        of: find.byType(LyricsEditWindow),
        matching: find.widgetWithText(FilledButton, '保存')));
    await _settle(tester, rounds: 25);
    final before = await tester.runAsync(
        () => _readBack('${env.root.path}/s.flac', 'flac'));
    expect(before?.lyrics, isNull);
    expect(before?.title, isNot('新标题'));

    // 回到修改信息窗改标题，再点保存：一次内嵌歌词 + 文本元数据。
    await tester.enterText(find.byType(TextField).first, '新标题');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await _settle(tester, rounds: 220);
    final after = await tester.runAsync(
        () => _readBack('${env.root.path}/s.flac', 'flac'));
    expect(after?.title, '新标题');
    expect(after?.lyrics, contains('第一行'));
    expect(find.textContaining('并已将修改的元数据内嵌'), findsOneWidget);
    await _drainToast(tester);
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(seconds: 3)));
  });

  testWidgets('歌曲信息窗：重开后仍识别待内嵌，保存一次写入全部缓存改动',
      (tester) async {
    late _Env env;
    late Song song;
    await tester.runAsync(() async {
      env = await _Env.create();
      env.direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.embed;
      final idx = env.direct.index;
      await idx.setLyrics('local:t', 's.flac', '[00:01.00]缓存歌词');
      await idx.updateSongUserMeta('local:t', 's.flac', title: '缓存标题');
      song = idx.songByRef('local:t', 's.flac')!;
    });
    addTearDown(env.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await _pumpDialog(tester, env.direct, (_) => SongInfoDialog(song: song));
    await _settle(tester, rounds: 20);
    expect(find.widgetWithText(FilledButton, '保存'), findsOneWidget,
        reason: '缓存与文件不一致，重开后应仍提示待写入');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await _settle(tester, rounds: 220);
    final meta = await tester.runAsync(
        () => _readBack('${env.root.path}/s.flac', 'flac'));
    expect(meta?.title, '缓存标题');
    expect(meta?.lyrics, contains('缓存歌词'));
    await _drainToast(tester);
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(seconds: 3)));
  });
}
