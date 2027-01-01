import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/gestures.dart'
    show kDoubleTapTimeout, PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/models/album.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/screens/player/player_credits.dart';
import 'package:selfmusic/screens/player/player_now_playing.dart';
import 'package:selfmusic/services/artist_resolver.dart';
import 'package:selfmusic/theme/app_metrics.dart';
import 'package:selfmusic/widgets/app_icons.dart';
import 'package:selfmusic/widgets/app_toast.dart';
import 'package:selfmusic/widgets/online_meta_dialog.dart';
import 'package:selfmusic/widgets/song_info_dialog.dart';
import 'package:selfmusic/widgets/song_media_edit_dialog.dart';
import 'package:sqlite3/open.dart';

/// 歌曲信息弹窗布局回归：
/// - 四栏齐全（基本信息 / 音频信息 / 播放统计 / 来源），封面置顶居中；
/// - 基本信息字段块按内容宽度 Wrap 排列，长值完整显示、不省略号截断；
/// - 点击字段块就地变输入框，回车/点别处收起；未改动只有「关闭」，
///   改动后出现「保存」。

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

class _TitleFakeSource extends MusicSource {
  @override
  String get key => 'local:info';
  @override
  String get name => '本地';
  @override
  SourceKind get kind => SourceKind.local;
  @override
  bool get supportsDirect => true;
  @override
  DirectStream? directStream(Song song) =>
      const DirectStream('https://example.com/a.flac');
}

const _longTitle =
    'Symphony No. 9 in D minor, Op. 125 Choral — IV. Presto: Allegro assai';

Song _song({String title = '千里之外'}) => Song.direct(
      id: 1,
      sourceKey: 'local:info',
      title: title,
      artist: '周杰伦、费玉清',
      albumName: '依然范特西',
      albumArtist: '周杰伦',
      genre: '流行',
      year: 2006,
      duration: 254,
      source: 'local',
      sourceRef: '/music/a.flac',
      fileSize: 29779558,
      format: 'flac',
    );

Future<DirectSourceManager> _openDirect() async {
  open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
  final dir = await Directory.systemTemp.createTemp('selfmusic_info_');
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final direct = DirectSourceManager();
  await direct.init();
  return direct;
}

Widget _host(DirectSourceManager direct, Song song,
        {Future<String?> Function()? pickLyricsFile}) =>
    MultiProvider(
      providers: [
        ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
        ChangeNotifierProvider<PlayerProvider>(create: (_) => PlayerProvider()),
      ],
      child: MaterialApp(
        navigatorKey: appNavigatorKey,
        home: Scaffold(
          body: SongInfoDialog(song: song, pickLyricsFile: pickLyricsFile),
        ),
      ),
    );

/// 以路由方式打开弹窗：关闭保护用例需要 `Navigator.pop` 只关弹窗不关首页。
Widget _dialogHost(DirectSourceManager direct, Song song,
        {Future<String?> Function()? pickLyricsFile}) =>
    MultiProvider(
      providers: [
        ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
        ChangeNotifierProvider<PlayerProvider>(create: (_) => PlayerProvider()),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (c) => Center(
              child: TextButton(
                onPressed: () => showDialog<void>(
                  context: c,
                  builder: (_) => SongInfoDialog(
                      song: song, pickLyricsFile: pickLyricsFile),
                ),
                child: const Text('打开歌曲信息'),
              ),
            ),
          ),
        ),
      ),
    );

Future<void> _openDialog(
    WidgetTester tester, DirectSourceManager direct, Song song,
    {Future<String?> Function()? pickLyricsFile}) async {
  await tester
      .pumpWidget(_dialogHost(direct, song, pickLyricsFile: pickLyricsFile));
  await tester.tap(find.text('打开歌曲信息'));
  await tester.pumpAndSettle();
}

/// 以路由方式打开弹窗并回传 `showDialog` 结果，验证窗内跳转请求。
Widget _resultDialogHost(
  DirectSourceManager direct,
  Song song,
  void Function(SongInfoJump? result) onResult,
) =>
    MultiProvider(
      providers: [
        ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
        ChangeNotifierProvider<PlayerProvider>(create: (_) => PlayerProvider()),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (c) => Center(
              child: TextButton(
                onPressed: () async {
                  final result = await showDialog<SongInfoJump>(
                    context: c,
                    builder: (_) => SongInfoDialog(song: song),
                  );
                  onResult(result);
                },
                child: const Text('打开歌曲信息'),
              ),
            ),
          ),
        ),
      ),
    );

/// 某个字段块的「值」文本组件（按可见文字定位其祖先 Text）。
Text _valueTextOf(WidgetTester tester, String value) {
  final finder = find.text(value);
  expect(finder, findsWidgets, reason: '应完整显示：$value');
  return tester.widget<Text>(finder.first);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('歌曲信息：四栏齐全，封面置顶居中', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_host(direct, _song()));
    await tester.pumpAndSettle();

    expect(find.text('基本信息'), findsOneWidget);
    expect(find.text('音频信息'), findsOneWidget);
    expect(find.text('播放统计'), findsOneWidget);
    expect(find.text('来源'), findsOneWidget);

    // 标题/歌手/专辑进基本信息，不再出现在头部。
    expect(find.text('千里之外'), findsOneWidget);
    expect(find.text('周杰伦、费玉清'), findsOneWidget);
    expect(find.text('依然范特西'), findsOneWidget);

    // 音频信息独立成栏。
    expect(find.text('时长'), findsOneWidget);
    expect(find.text('格式'), findsOneWidget);
    expect(find.text('FLAC'), findsOneWidget);

    // 未改动：只有「关闭」，没有「保存」。
    expect(find.text('关闭'), findsOneWidget);
    expect(find.text('保存'), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('路径字段双击复制到剪贴板并弹出 toast', (tester) async {
    final calls = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') calls.add(call);
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_host(direct, _song()));
    await tester.pumpAndSettle();

    final path = find.text('/music/a.flac');
    expect(path, findsOneWidget);
    expect(calls, isEmpty);
    await tester.ensureVisible(path);
    await tester.pumpAndSettle();

    // 单击高亮立即响应（无需等待双击超时）。
    await tester.tap(path);
    await tester.pump();
    final cs = Theme.of(tester.element(path)).colorScheme;
    expect(tester.widget<Text>(path).style?.color, cs.primary);

    // 等待超过双击窗口后再双击复制。
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    await tester.tap(path);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(path);
    await tester.pump();

    expect(calls, hasLength(1));
    expect((calls.single.arguments as Map)['text'], '/music/a.flac');
    expect(find.text('路径已复制'), findsOneWidget);

    // 等 toast 自然过期，避免遗留计时器。
    await tester.pump(const Duration(milliseconds: 3000));
    expect(find.text('路径已复制'), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('基本信息长值完整显示：不截断、不省略号', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_host(direct, _song(title: _longTitle)));
    await tester.pumpAndSettle();

    final title = _valueTextOf(tester, _longTitle);
    expect(title.maxLines, isNull, reason: '长标题不应限制行数');
    expect(title.overflow, isNot(TextOverflow.ellipsis));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('点击字段就地编辑：出现输入框，回车收起', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_host(direct, _song()));
    await tester.pumpAndSettle();

    expect(find.byType(TextField), findsNothing, reason: '查看态无输入框');

    await tester.tap(find.text('千里之外'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget, reason: '点击后就地变输入框');
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '千里之外');

    // 回车收起回到查看态。
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('编辑框为圆角矩形描边，失焦后复原为查看态', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_host(direct, _song()));
    await tester.pumpAndSettle();

    await tester.tap(find.text('千里之外'));
    await tester.pumpAndSettle();

    final decoration =
        tester.widget<TextField>(find.byType(TextField)).decoration!;
    for (final border in [decoration.border, decoration.enabledBorder]) {
      expect(border, isA<OutlineInputBorder>(), reason: '圆角矩形描边，不是下划线');
      expect(
        (border! as OutlineInputBorder).borderRadius,
        BorderRadius.circular(kButtonRadius),
        reason: '与全 App 输入框同一圆角',
      );
    }
    expect(decoration.filled, isFalse, reason: '字段区保持平面，不铺底色');

    // 键盘 Tab 等路径失焦 → 不做额外处理也要复原成查看态。
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing, reason: '失焦后收起输入框');
    expect(find.text('千里之外'), findsOneWidget, reason: '值原样回到查看态');

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('改动后出现可点保存；清空标题则保存禁用', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_host(direct, _song()));
    await tester.pumpAndSettle();

    await tester.tap(find.text('千里之外'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '新标题');
    await tester.pumpAndSettle();

    expect(find.text('歌曲信息 •未保存'), findsOneWidget);
    expect(find.text('保存'), findsOneWidget);
    var save =
        tester.widget<FilledButton>(find.widgetWithText(FilledButton, '保存'));
    expect(save.onPressed, isNotNull, reason: '有改动且标题非空 → 可保存');

    // 清空标题 → 保存禁用。
    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      isEmpty,
      reason: '标题已清空',
    );
    save = tester.widget<FilledButton>(find.widgetWithText(FilledButton, '保存'));
    expect(save.onPressed, isNull, reason: '标题必填');

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('有未保存修改时点取消 → 二次确认放弃', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());

    await tester.tap(find.text('千里之外'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '新标题');
    await tester.pumpAndSettle();

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('放弃未保存的修改？'), findsOneWidget);

    // 继续编辑：确认框消失，主窗仍在，改动保留。
    await tester.tap(find.text('继续编辑'));
    await tester.pumpAndSettle();
    expect(find.text('放弃未保存的修改？'), findsNothing);
    expect(find.text('歌曲信息 •未保存'), findsOneWidget);
    expect(find.text('新标题'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('未改动时点关闭：直接关，不弹二次确认', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());

    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(SongInfoDialog), findsNothing);
    expect(find.text('放弃未保存的修改？'), findsNothing);
    expect(find.text('打开歌曲信息'), findsOneWidget, reason: '只关弹窗，首页仍在');
  });

  testWidgets('内嵌模式：歌词子窗写入缓存后，保存按钮出现', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      // 保存方式＝内嵌到歌曲：在线/子窗只写缓存，写进文件要再点一次保存。
      direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.embed;
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());
    expect(find.text('保存'), findsNothing, reason: '尚未有任何改动');

    // 进歌词子窗写一首歌词（等价于在线获取/选择文件后的缓存结果）。
    await tester.ensureVisible(find.text('无（点击设置）'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('无（点击设置）'));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byType(TextField), '[00:01.00]第一行\n[00:02.00]第二行\n');
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)));
    await tester.pumpAndSettle();

    // 回到主窗：文本字段没变，但缓存里有了待写回文件的内容 → 必须能保存。
    expect(find.text('歌曲信息 •未保存'), findsOneWidget);
    expect(find.text('保存'), findsOneWidget);
    final save =
        tester.widget<FilledButton>(find.widgetWithText(FilledButton, '保存'));
    expect(save.onPressed, isNotNull, reason: '待内嵌内容要能点保存写进文件');

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('非内嵌模式：歌词子窗写入缓存后不冒出保存按钮', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      // 默认 appCache：缓存即最终结果，不存在「还要再点一次保存」。
      direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.appCache;
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());

    await tester.ensureVisible(find.text('无（点击设置）'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('无（点击设置）'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '[00:01.00]第一行\n');
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)));
    await tester.pumpAndSettle();

    expect(find.text('保存'), findsNothing, reason: '缓存已是最终结果');
    expect(find.text('关闭'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('仅待内嵌、字段未改时保存：不把该行标成 user_edited', (tester) async {
    late final DirectSourceManager direct;
    late final Directory dir;
    await tester.runAsync(() async {
      open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
      dir = await Directory.systemTemp.createTemp('selfmusic_info_noedit_');
      PathProviderPlatform.instance = _FakePathProvider(dir.path);
      direct = DirectSourceManager();
      await direct.init();
      await direct.index.upsertSource('local:info', 'local', '本地', '{}');
      await direct.index.upsertSongs([
        DirectSongRow(
            sourceKey: 'local:info',
            ref: '/music/a.flac',
            title: '千里之外',
            artist: '周杰伦、费玉清',
            duration: 254,
            format: 'flac',
            size: 100,
            mtime: 1),
      ]);
      direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.embed;
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final song = await tester.runAsync(
        () async => direct.index.songByRef('local:info', '/music/a.flac')!);
    await _openDialog(tester, direct, song!);

    // 子窗写歌词 → 主窗进入「待内嵌」。
    await tester.ensureVisible(find.text('无（点击设置）'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('无（点击设置）'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '[00:01.00]第一行\n');
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)));
    await tester.pumpAndSettle();
    expect(find.text('保存'), findsOneWidget);

    // 不碰任何字段，直接保存：源不可写 → 内嵌 skipped，但绝不能写库。
    await tester.tap(find.text('保存'));
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)));
    await tester.pumpAndSettle();

    // 用「扫描回填能否覆盖标题」间接判定 user_edited 是否被置位：
    // enrichSong 对 user_edited=1 的行只补技术字段、不动文本。
    await tester.runAsync(() async {
      await direct.index
          .enrichSong('local:info', '/music/a.flac', title: '扫描标题');
    });
    final after = await tester.runAsync(
        () async => direct.index.songByRef('local:info', '/music/a.flac'));
    expect(after!.title, '扫描标题', reason: '没改字段就不该标成用户已编辑，扫描仍应能覆盖标题');

    await tester.pumpWidget(const SizedBox());
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });

  testWidgets('歌词子窗：有逐字数据时出现「逐字歌词」页签并可切换', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      await direct.index
          .setLyrics('local:info', '/music/a.flac', '[00:01.00]Hello\n');
      await direct.index.setTokens(
          'local:info', '/music/a.flac', '[00:01.00]<00:01.00>He<00:01.30>llo');
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());
    await tester.tap(find.textContaining('点击查看/编辑'));
    await tester.pumpAndSettle();

    expect(find.text('逐字歌词'), findsOneWidget, reason: '有数据时页签应出现');
    await tester.tap(find.text('逐字歌词'));
    await tester.pumpAndSettle();
    expect(find.textContaining('<00:01.00>He'), findsOneWidget,
        reason: '切到逐字页应看到 Enhanced LRC');
  });

  testWidgets('歌词子窗：无逐字数据时不出现「逐字歌词」页签', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      await direct.index
          .setLyrics('local:info', '/music/a.flac', '[00:01.00]只有正文\n');
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());
    await tester.tap(find.textContaining('点击查看/编辑'));
    await tester.pumpAndSettle();

    expect(find.text('逐字歌词'), findsNothing, reason: '没有数据就不该出现页签');
  });

  testWidgets('歌词子窗：有罗马音时可编辑并保存', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      await direct.index
          .setLyrics('local:info', '/music/a.flac', '[00:01.00]Hello\n');
      await direct.index
          .setRomaji('local:info', '/music/a.flac', '[00:01.00]hai\n');
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());
    await tester.tap(find.textContaining('点击查看/编辑'));
    await tester.pumpAndSettle();

    // 罗马音页签应与浏览窗一致地出现。
    expect(find.text('罗马音'), findsOneWidget, reason: '编辑窗也要有罗马音入口');
    await tester.tap(find.text('罗马音'));
    await tester.pumpAndSettle();
    expect(find.textContaining('hai'), findsOneWidget);

    // 改成新内容并保存。
    await tester.enterText(
        find.byType(TextField).first, '[00:01.00]hello-romaji\n');
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)));
    await tester.pumpAndSettle();

    expect(direct.index.romajiOf('local:info', '/music/a.flac'),
        contains('hello-romaji'),
        reason: '罗马音编辑应落库');
    expect(
        direct.index.lyricsOf('local:info', '/music/a.flac'), contains('Hello'),
        reason: '正文不应被罗马音页的编辑影响');
  });

  testWidgets('歌词子窗：整体平移时间轴不清空逐字', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      await direct.index.setLyrics(
          'local:info', '/music/a.flac', '[00:01.00]Hello\n[00:05.00]World\n');
      await direct.index.setTokens('local:info', '/music/a.flac',
          '[00:01.00]<00:01.00>He<00:01.30>llo\n[00:05.00]<00:05.00>Wo<00:05.30>rld');
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());
    await tester.tap(find.textContaining('点击查看/编辑'));
    await tester.pumpAndSettle();

    // 默认步长 500ms，点一次「整体快进」。
    await tester.tap(find.byIcon(Icons.fast_forward_rounded));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)));
    await tester.pumpAndSettle();

    final lyrics = direct.index.lyricsOf('local:info', '/music/a.flac') ?? '';
    final tokens = direct.index.tokensOf('local:info', '/music/a.flac') ?? '';
    expect(lyrics, contains('[00:00.50]Hello'), reason: '正文应整体提前 0.5s');
    expect(tokens, isNotEmpty, reason: '平移时间轴不应清空逐字');
    expect(tokens, contains('[00:00.50]<00:00.50>He<00:00.80>llo'),
        reason: '逐字行时间与内联时间要同步快进');
  });

  testWidgets('歌词子窗：按行微调只动当前行，三份一起走', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      await direct.index.setLyrics(
          'local:info', '/music/a.flac', '[00:01.00]Hello\n[00:05.00]World\n');
      await direct.index.setTokens('local:info', '/music/a.flac',
          '[00:01.00]<00:01.00>He<00:01.30>llo\n[00:05.00]<00:05.00>Wo<00:05.30>rld');
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());
    await tester.tap(find.textContaining('点击查看/编辑'));
    await tester.pumpAndSettle();

    // 光标放到第 1 行。
    final field = tester.widget<TextField>(find.byType(TextField).first);
    field.controller!.selection = const TextSelection.collapsed(offset: 1);
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.keyboard_double_arrow_right_rounded));
    await tester.pumpAndSettle();

    final body = field.controller!.text;
    expect(body, contains('[00:00.50]Hello'), reason: '第 1 行快进 0.5s（提前）');
    expect(body, contains('[00:05.00]World'), reason: '第 2 行不动');

    await tester.tap(find.text('保存'));
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)));
    await tester.pumpAndSettle();

    final tokens = direct.index.tokensOf('local:info', '/music/a.flac') ?? '';
    expect(tokens, contains('[00:00.50]<00:00.50>He<00:00.80>llo'),
        reason: '第 1 行逐字同样提前');
    expect(tokens, contains('[00:05.00]<00:05.00>Wo'), reason: '第 2 行逐字不动');
  });

  testWidgets('歌词子窗：库里新增逐字后重新打开可见（对应在线获取回填）', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      await direct.index
          .setLyrics('local:info', '/music/a.flac', '[00:01.00]Hello\n');
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    // 首次打开：没有逐字，页签不应出现。
    await _openDialog(tester, direct, _song());
    await tester.tap(find.textContaining('点击查看/编辑'));
    await tester.pumpAndSettle();
    expect(find.text('逐字歌词'), findsNothing);

    // 模拟「在线获取」写入逐字后返回：关掉子窗、写库、再打开。
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      await direct.index.setTokens(
          'local:info', '/music/a.flac', '[00:01.00]<00:01.00>He<00:01.30>llo');
    });

    await _openDialog(tester, direct, _song());
    await tester.tap(find.textContaining('点击查看/编辑'));
    await tester.pumpAndSettle();

    expect(find.text('逐字歌词'), findsOneWidget, reason: '库里有了逐字，重新打开应看到页签');
    await tester.tap(find.text('逐字歌词'));
    await tester.pumpAndSettle();
    expect(find.textContaining('<00:01.00>He'), findsOneWidget);
  });

  testWidgets('宽屏左右分栏：左栏封面与歌词直接编辑，右栏元数据；窄屏保持单列', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      await direct.index.setLyrics(
          'local:info', '/music/a.flac', '[00:01.00]第一行\n[00:02.00]第二行\n');
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());

    expect(find.widgetWithText(OutlinedButton, '选择歌词'), findsOneWidget,
        reason: '选择歌词沿用歌词编辑窗的描边按钮样式');
    expect(
        find.byWidgetPredicate(
            (w) => w is AppIcon && w.icon == AppIconData.folderOpen),
        findsWidgets,
        reason: '选择歌词沿用文件夹图标');
    expect(find.text('在线获取'), findsOneWidget, reason: '复用原动作行按钮');
    final editor = find.byKey(const ValueKey('song-info-lyrics-editor'));
    expect(editor, findsOneWidget, reason: '宽屏左栏直接显示歌词编辑框');
    final field = tester.widget<TextField>(editor);
    expect(field.controller!.text, contains('第一行'));
    expect(field.style?.fontSize, 15.5, reason: '歌词字号放大到 15.5');
    expect(find.textContaining('点击查看/编辑'), findsNothing,
        reason: '宽屏不再用旧的可点击歌词行');

    expect(find.text('基本信息'), findsOneWidget);
    expect(find.text('音频信息'), findsOneWidget);
    expect(find.text('播放统计'), findsOneWidget);
    expect(find.text('来源'), findsOneWidget);
    expect(find.text('FLAC'), findsOneWidget);

    // 分栏：歌词编辑框在左，基本信息在右。
    final editorLeft = tester.getTopLeft(editor).dx;
    final basicLeft = tester.getTopLeft(find.text('基本信息')).dx;
    expect(basicLeft, greaterThan(editorLeft));
    expect(tester.takeException(), isNull);

    // 窄屏（1000×900）仍是原单列：没有歌词编辑框，歌词行点击开子窗。
    tester.view.physicalSize = const Size(1000, 900);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(_host(direct, _song()));
    await tester.pumpAndSettle();
    expect(find.text('选择歌词'), findsNothing);
    expect(find.byKey(const ValueKey('song-info-lyrics-editor')), findsNothing);
    expect(find.textContaining('点击查看/编辑'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('宽屏歌词直改：进未保存态，保存落库并只保留仍匹配的逐字', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.appCache;
      await direct.index.setLyrics(
          'local:info', '/music/a.flac', '[00:01.00]Hello\n[00:05.00]World\n');
      await direct.index.setTokens('local:info', '/music/a.flac',
          '[00:01.00]<00:01.00>He<00:01.30>llo\n[00:05.00]<00:05.00>Wo<00:05.30>rld');
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());
    final editor = find.byKey(const ValueKey('song-info-lyrics-editor'));
    expect(find.text('歌曲信息 •未保存'), findsNothing, reason: '未改动不应出现未保存标题');
    expect(find.text('关闭'), findsOneWidget);

    await tester.enterText(editor, '[00:01.00]Hello\n[00:05.00]Changed\n');
    await tester.pumpAndSettle();
    expect(find.text('歌曲信息 •未保存'), findsOneWidget, reason: '手改歌词后进入未保存态');
    expect(find.widgetWithText(FilledButton, '保存'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    // 保存要顺序写歌词与逐字两列（DB 写隔离），分两轮让真实异步完成。
    for (var i = 0; i < 3; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(find.byType(SongInfoDialog), findsNothing, reason: '保存成功后关窗');
    expect(direct.index.lyricsOf('local:info', '/music/a.flac'),
        '[00:01.00]Hello\n[00:05.00]Changed\n');
    final tokens = direct.index.tokensOf('local:info', '/music/a.flac') ?? '';
    expect(tokens, contains('[00:01.00]<00:01.00>He'), reason: '行文本未变的逐字保留');
    expect(tokens, isNot(contains('rld')), reason: '行文本已变的逐字丢弃，避免高亮错位');

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('宽屏歌词草稿缩窄后：歌词行提示有未保存修改，不会绕过草稿开子窗，保存仍落草稿', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.appCache;
      await direct.index
          .setLyrics('local:info', '/music/a.flac', '[00:01.00]原词\n');
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());
    final editor = find.byKey(const ValueKey('song-info-lyrics-editor'));
    await tester.enterText(editor, '[00:02.00]草稿\n');
    await tester.pumpAndSettle();

    // 未保存就缩窄成单列：草稿仍在内存，歌词行必须提示未保存修改。
    tester.view.physicalSize = const Size(1000, 900);
    await tester.pumpAndSettle();
    expect(find.text('选择歌词'), findsNothing);
    expect(find.text('歌曲信息 •未保存'), findsOneWidget);
    final draftRow = find.textContaining('有未保存歌词修改');
    expect(draftRow, findsOneWidget);

    // 点歌词行不能打开读库基线的子窗（否则会与草稿打架）。
    await tester.ensureVisible(draftRow);
    await tester.pumpAndSettle();
    await tester.tap(draftRow);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(LyricsEditWindow), findsNothing);
    await tester.pump(const Duration(seconds: 5)); // 等 toast 退场
    await tester.pumpAndSettle();

    // 直接点保存：仍按内存草稿落库，不丢宽屏里的修改。
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    for (var i = 0; i < 3; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(find.byType(SongInfoDialog), findsNothing);
    expect(
        direct.index.lyricsOf('local:info', '/music/a.flac'), '[00:02.00]草稿\n');

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('宽屏「选择歌词」载入本地 .lrc 到编辑框而不是打开在线窗；取消保留当前内容；在线获取仍走原窗',
      (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    String? picked = '[00:10.00]文件歌词\n';
    await _openDialog(tester, direct, _song(),
        pickLyricsFile: () async => picked);
    final editor = find.byKey(const ValueKey('song-info-lyrics-editor'));
    await tester.enterText(editor, '本地未保存草稿\n');
    await tester.pumpAndSettle();

    // 选择歌词＝选本地 .lrc 并载入编辑框，绝不打开在线获取窗。
    await tester.tap(find.text('选择歌词'));
    await tester.pumpAndSettle();
    expect(find.byType(OnlineMetaDialog), findsNothing);
    expect(
        tester.widget<TextField>(editor).controller!.text, '[00:10.00]文件歌词\n');
    expect(find.text('歌曲信息 •未保存'), findsOneWidget);

    // 再次打开选择器但取消：当前编辑内容原样保留。
    picked = null;
    await tester.tap(find.text('选择歌词'));
    await tester.pumpAndSettle();
    expect(
        tester.widget<TextField>(editor).controller!.text, '[00:10.00]文件歌词\n');

    // 原「在线获取」按钮仍走原在线窗（默认歌词页），不改原入口语义。
    await tester.ensureVisible(find.text('在线获取'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('在线获取'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(OnlineMetaDialog), findsOneWidget);
    expect(
        tester
            .widget<OnlineMetaDialog>(find.byType(OnlineMetaDialog))
            .initialTab,
        0,
        reason: '复用原在线获取窗，仍默认歌词页');
    Navigator.of(tester.element(find.byType(OnlineMetaDialog))).pop();
    await tester.pumpAndSettle();
    expect(
        tester.widget<TextField>(editor).controller!.text, '[00:10.00]文件歌词\n',
        reason: '在线窗未保存歌词，返回后保留当前编辑内容');
    // 测试环境的 HTTP 会立即失败，清掉流量统计采样定时器再结束用例。
    await tester.pump(const Duration(seconds: 3));

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('宽屏歌词分组：罗马音与逐字可预览编辑，保存三份各自落库并提示其他分组未保存', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.appCache;
      await direct.index.setLyrics(
          'local:info', '/music/a.flac', '[00:01.00]Hello\n[00:05.00]World\n');
      await direct.index
          .setRomaji('local:info', '/music/a.flac', '[00:01.00]hai\n');
      await direct.index.setTokens('local:info', '/music/a.flac',
          '[00:01.00]<00:01.00>He<00:01.30>llo\n[00:05.00]<00:05.00>Wo<00:05.30>rld');
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());
    final editor = find.byKey(const ValueKey('song-info-lyrics-editor'));
    expect(find.text('罗马音'), findsOneWidget, reason: '有罗马音时应出现分组页签');
    expect(find.text('逐字歌词'), findsOneWidget, reason: '有逐字时应出现分组页签');
    expect(
        tester.widget<TextField>(editor).controller!.text, contains('Hello'));

    // 罗马音：切到分组看到原文并直接修改。
    await tester.tap(find.text('罗马音'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(editor).controller!.text, contains('hai'));
    await tester.enterText(editor, '[00:01.00]hai-edited');
    await tester.pumpAndSettle();

    // 逐字：切到分组看到 Enhanced LRC 并直接修改。
    await tester.tap(find.text('逐字歌词'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(editor).controller!.text,
        contains('<00:01.00>He'));
    const editedTokens =
        '[00:01.00]<00:01.00>He<00:01.30>llo\n[00:05.00]<00:05.00>Wo<00:05.30>rld-edited';
    await tester.enterText(editor, editedTokens);
    await tester.pumpAndSettle();

    // 切回歌词正文：当前分组未改，但其他分组有改动 → 提示不能丢。
    await tester.tap(
        find.descendant(of: find.byType(TabBar), matching: find.text('歌词')));
    await tester.pumpAndSettle();
    expect(find.text('其他分组也有未保存改动'), findsOneWidget);
    expect(
        tester.widget<TextField>(editor).controller!.text, contains('World'));

    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    for (var i = 0; i < 4; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(find.byType(SongInfoDialog), findsNothing);
    expect(direct.index.lyricsOf('local:info', '/music/a.flac'),
        '[00:01.00]Hello\n[00:05.00]World\n',
        reason: '只改罗马音/逐字时正文保持不变');
    expect(direct.index.romajiOf('local:info', '/music/a.flac'),
        '[00:01.00]hai-edited');
    expect(direct.index.tokensOf('local:info', '/music/a.flac'), editedTokens);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('宽屏歌词工具：整体平移三份同步、撤回反撤回、按行微调，保存保留逐字', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      direct.settings.onlineMetaSaveMode = OnlineMetaSaveMode.appCache;
      await direct.index.setLyrics(
          'local:info', '/music/a.flac', '[00:01.00]Hello\n[00:05.00]World\n');
      await direct.index
          .setRomaji('local:info', '/music/a.flac', '[00:01.00]hai\n');
      await direct.index.setTokens('local:info', '/music/a.flac',
          '[00:01.00]<00:01.00>He<00:01.30>llo\n[00:05.00]<00:05.00>Wo<00:05.30>rld');
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());
    final editor = find.byKey(const ValueKey('song-info-lyrics-editor'));

    // 整体快进 0.5 秒：三份一起提前。
    await tester.tap(find.byIcon(Icons.fast_forward_rounded));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(editor).controller!.text,
        contains('[00:00.50]Hello'));
    expect(tester.widget<TextField>(editor).controller!.text,
        contains('[00:04.50]World'));

    // 撤回 → 恢复原时间；反撤回 → 再回到平移后的时间。
    await tester.tap(find.byIcon(Icons.undo));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(editor).controller!.text,
        contains('[00:01.00]Hello'));
    await tester.tap(find.byIcon(Icons.redo));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(editor).controller!.text,
        contains('[00:00.50]Hello'));

    // 罗马音与逐字也同步提前（逐字的内联 <> 时间一起改）。
    await tester.tap(find.text('罗马音'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(editor).controller!.text,
        contains('[00:00.50]hai'));
    await tester.tap(find.text('逐字歌词'));
    await tester.pumpAndSettle();
    final tokensField = tester.widget<TextField>(editor);
    expect(tokensField.controller!.text,
        contains('[00:00.50]<00:00.50>He<00:00.80>llo'));
    expect(tokensField.controller!.text,
        contains('[00:04.50]<00:04.50>Wo<00:04.80>rld'));

    // 回到正文，把光标放在第一行，再单独按行快进 0.5 秒。
    await tester.tap(
        find.descendant(of: find.byType(TabBar), matching: find.text('歌词')));
    await tester.pumpAndSettle();
    final contentField = tester.widget<TextField>(editor);
    contentField.controller!.selection =
        const TextSelection.collapsed(offset: 1);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.keyboard_double_arrow_right_rounded));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(editor).controller!.text,
        contains('[00:00.00]Hello'));
    expect(tester.widget<TextField>(editor).controller!.text,
        contains('[00:04.50]World'));

    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    for (var i = 0; i < 4; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(find.byType(SongInfoDialog), findsNothing);
    final lyrics = direct.index.lyricsOf('local:info', '/music/a.flac') ?? '';
    final romaji = direct.index.romajiOf('local:info', '/music/a.flac') ?? '';
    final tokens = direct.index.tokensOf('local:info', '/music/a.flac') ?? '';
    expect(lyrics, contains('[00:00.00]Hello'));
    expect(lyrics, contains('[00:04.50]World'));
    expect(romaji, contains('[00:00.00]hai'), reason: '按行微调也同步罗马音的同时间行');
    expect(tokens, contains('[00:00.00]<00:00.00>He'),
        reason: '只平移时间轴时逐字保留并同步提前');
    expect(tokens, contains('[00:04.50]<00:04.50>Wo'));

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('宽屏只改罗马音后缩窄：歌词行同样提示未保存并阻止子窗绕过', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      await direct.index
          .setLyrics('local:info', '/music/a.flac', '[00:01.00]Hello\n');
      await direct.index
          .setRomaji('local:info', '/music/a.flac', '[00:01.00]hai\n');
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());
    final editor = find.byKey(const ValueKey('song-info-lyrics-editor'));
    await tester.tap(find.text('罗马音'));
    await tester.pumpAndSettle();
    await tester.enterText(editor, '[00:01.00]hai-draft');
    await tester.pumpAndSettle();

    tester.view.physicalSize = const Size(1000, 900);
    await tester.pumpAndSettle();
    expect(find.text('歌曲信息 •未保存'), findsOneWidget);
    final draftRow = find.textContaining('有未保存歌词修改');
    expect(draftRow, findsOneWidget, reason: '只改罗马音也算歌词未保存草稿');

    await tester.ensureVisible(draftRow);
    await tester.pumpAndSettle();
    await tester.tap(draftRow);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(LyricsEditWindow), findsNothing,
        reason: '不能打开读库基线的歌词子窗绕过罗马音草稿');
    await tester.pump(const Duration(seconds: 5)); // 等 toast 退场
    await tester.pumpAndSettle();

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('宽屏常见尺寸不溢出：三份歌词页签+工具行+分栏与底部动作条始终可见', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      await direct.index.setLyrics(
          'local:info', '/music/a.flac', '[00:01.00]Hello\n[00:05.00]World\n');
      await direct.index
          .setRomaji('local:info', '/music/a.flac', '[00:01.00]hai\n');
      await direct.index.setTokens('local:info', '/music/a.flac',
          '[00:01.00]<00:01.00>He<00:01.30>llo\n[00:05.00]<00:05.00>Wo<00:05.30>rld');
    });
    addTearDown(direct.dispose);
    addTearDown(tester.view.reset);

    for (final size in const [
      Size(1180, 700),
      Size(1280, 720),
      Size(1366, 768),
      Size(1600, 1000),
      Size(1920, 1080),
    ]) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      await tester.pumpWidget(_host(direct, _song()));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '$size 不应溢出');
      expect(find.text('选择歌词'), findsOneWidget, reason: '$size 应走左右分栏');
      final close = find.widgetWithText(TextButton, '关闭');
      expect(close, findsOneWidget);
      expect(tester.getBottomLeft(close).dy, lessThanOrEqualTo(size.height),
          reason: '$size 底部动作条应在视口内');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });

  testWidgets('宽屏双栏：AlertDialog 不启用外层整窗滚动，右栏可滚到底部动作行', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      await direct.index.setLyrics('local:info', '/music/a.flac',
          List.generate(40, (i) => '[00:${i % 60}.00]第$i行歌词').join('\n'));
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1180, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    // 放大字号模拟标题/动作条高于 220 的估算：内容应由 Flexible 压缩到
    // 可用高度，而不是让外层把右栏底部裁到视口外。
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
        ChangeNotifierProvider<PlayerProvider>(create: (_) => PlayerProvider()),
      ],
      child: MaterialApp(
        home: Builder(
          builder: (c) => MediaQuery(
            data: MediaQuery.of(c)
                .copyWith(textScaler: const TextScaler.linear(1.35)),
            child: Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => showDialog<void>(
                    context: c,
                    builder: (_) => SongInfoDialog(song: _song()),
                  ),
                  child: const Text('打开歌曲信息'),
                ),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('打开歌曲信息'));
    await tester.pumpAndSettle();

    final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
    expect(dialog.scrollable, isFalse,
        reason: '显式关闭 AlertDialog 外层滚动，HarmonyOS 默认 scrollable=true 才会假双栏');
    // 宽屏只有右栏一个 SingleChildScrollView；左栏是歌词 TextField 内部滚动。
    final scv = find.byType(SingleChildScrollView);
    expect(scv, findsOneWidget);
    expect(tester.takeException(), isNull);

    // 滚到右栏底部：在线获取应完整落在右栏视口与屏幕内，而不是被外层裁掉。
    await tester.drag(scv, const Offset(0, -4000));
    await tester.pumpAndSettle();
    final scvRect = tester.getRect(scv);
    final btnRect = tester.getRect(find.text('在线获取'));
    expect(btnRect.top, greaterThanOrEqualTo(scvRect.top));
    expect(btnRect.bottom, lessThanOrEqualTo(scvRect.bottom));
    expect(btnRect.bottom, lessThanOrEqualTo(700));
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('宽屏歌词区按三份歌词最长内容定高：长歌词更高，切换页签不改变高度', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      await direct.index.setLyrics('local:info', '/music/a.flac',
          List.generate(20, (i) => '[00:${i % 60}.00]第$i行歌词').join('\n'));
      await direct.index
          .setRomaji('local:info', '/music/a.flac', '[00:01.00]hai\n');
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());
    final editor = find.byKey(const ValueKey('song-info-lyrics-editor'));
    final leftView = find.byType(CustomScrollView);
    expect(tester.takeException(), isNull);
    final longHeight = tester.getRect(leftView).height;

    // 切到只有 1 行的罗马音：高度按三份里最长的正文算，不缩、不跳。
    await tester.tap(find.text('罗马音'));
    await tester.pumpAndSettle();
    expect(tester.getRect(leftView).height, closeTo(longHeight, 0.01));
    expect(tester.getSize(editor).height, greaterThan(150));
    expect(tester.takeException(), isNull);

    // 同一窗口下只有 2 行歌词的歌曲明显更矮，但编辑框仍有保底可用高度。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      await direct.index.setLyrics(
          'local:info', '/music/a.flac', '[00:01.00]第一行\n[00:02.00]第二行\n');
      await direct.index.setRomaji('local:info', '/music/a.flac', '');
    });
    await _openDialog(tester, direct, _song());
    final shortHeight = tester.getRect(leftView).height;
    expect(shortHeight, lessThan(longHeight - 20));
    expect(tester.getSize(editor).height, greaterThan(150),
        reason: '短歌词仍保底足够行高，不缩成小框');
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('宽屏歌词区：打字不实时变高；选择文件只增不减，重开按当前内容恢复', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      await direct.index.setLyrics(
          'local:info', '/music/a.flac', '[00:01.00]第一行\n[00:02.00]第二行\n');
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    var picked = List.generate(20, (i) => '[00:${i % 60}.00]文件$i').join('\n');
    await _openDialog(tester, direct, _song(),
        pickLyricsFile: () async => picked);
    final editor = find.byKey(const ValueKey('song-info-lyrics-editor'));
    final leftView = find.byType(CustomScrollView);
    final initialHeight = tester.getRect(leftView).height;

    // 普通打字塞进 30 行：编辑框自己长高、左栏可滚，但弹窗外框高度不变。
    await tester.enterText(
        editor, List.generate(30, (i) => '[00:${i % 60}.00]手改$i').join('\n'));
    await tester.pumpAndSettle();
    expect(tester.getRect(leftView).height, closeTo(initialHeight, 0.01));
    expect(find.text('歌曲信息 •未保存'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 选择本地 .lrc（显式换内容）且内容更长：弹窗长高。
    await tester.tap(find.text('选择歌词'));
    await tester.pumpAndSettle();
    final grownHeight = tester.getRect(leftView).height;
    expect(grownHeight, greaterThan(initialHeight + 10));
    expect(tester.takeException(), isNull);

    // 再换一份很短的：打开期间不收缩。
    picked = '[00:01.00]短歌词\n';
    await tester.tap(find.text('选择歌词'));
    await tester.pumpAndSettle();
    expect(tester.getRect(leftView).height, closeTo(grownHeight, 0.01));

    // 关闭重开（库内仍是初始 2 行）：恢复按当前内容定高。
    await tester.pumpWidget(const SizedBox.shrink());
    await _openDialog(tester, direct, _song());
    expect(tester.getRect(leftView).height, closeTo(initialHeight, 0.01));
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('宽屏歌词定高计入自动换行；封面保持完整尺寸由左栏滚动让位', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      await direct.index.setLyrics(
          'local:info', '/music/a.flac', List.filled(400, '长').join());
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());
    final leftView = find.byType(CustomScrollView);
    final wrappedHeight = tester.getRect(leftView).height;

    // 只有 1 个换行符但折成多行，应比保底 8 行更高。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      await direct.index.setLyrics(
          'local:info', '/music/a.flac', '[00:01.00]第一行\n[00:02.00]第二行\n');
    });
    await _openDialog(tester, direct, _song());
    final shortHeight = tester.getRect(leftView).height;
    expect(wrappedHeight, greaterThan(shortHeight + 10),
        reason: '自动换行后的视觉行数要计入定高，不能只数换行符');

    // 高度受限窗口封面保持完整尺寸（80% 左栏宽），由左栏整体滚动让出空间。
    await tester.pumpWidget(const SizedBox.shrink());
    tester.view.physicalSize = const Size(1180, 700);
    await tester.runAsync(() async {
      await direct.index.setLyrics('local:info', '/music/a.flac',
          List.generate(40, (i) => '[00:${i % 60}.00]第$i行歌词').join('\n'));
    });
    await tester.pumpWidget(_host(direct, _song()));
    await tester.pumpAndSettle();
    final leftWidth = tester.getRect(find.byType(CustomScrollView)).width;
    final coverWidth = tester.getSize(find.byTooltip('查看/更换封面')).width;
    expect(coverWidth, closeTo(leftWidth * 0.8, 0.5),
        reason: '宽屏封面占左栏宽度的 80%，不再为高度缩小');
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('宽屏左栏整体滚动：封面滚出、歌词操作区吸顶，滚轮在歌词上仍滚动左栏', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      await direct.index.setLyrics('local:info', '/music/a.flac',
          List.generate(40, (i) => '[00:${i % 60}.00]第$i行歌词').join('\n'));
      await direct.index
          .setRomaji('local:info', '/music/a.flac', '[00:01.00]hai\n');
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());
    final left = find.byType(CustomScrollView);
    expect(left, findsOneWidget);
    ScrollPosition leftPosition() => tester
        .state<ScrollableState>(
            find.descendant(of: left, matching: find.byType(Scrollable)).first)
        .position;
    final leftRect = tester.getRect(left);
    final editor = find.byKey(const ValueKey('song-info-lyrics-editor'));
    final cover = find.byTooltip('查看/更换封面');
    final coverTop0 = tester.getRect(cover).top;
    final undo = find.byIcon(Icons.undo);
    expect(coverTop0, greaterThanOrEqualTo(leftRect.top));

    // 在歌词输入框可见区域滚轮：输入框没有内部滚动，应滚动左栏整体把封面移出。
    final point = Offset(leftRect.center.dx, leftRect.bottom - 30);
    final pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.hover(point));
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, 300)));
    await tester.pumpAndSettle();
    expect(leftPosition().pixels, greaterThan(220),
        reason: '滚轮在歌词上也应滚动左栏，把封面带出窗口');

    // 继续滚到吸顶：标题行 + 页签 + 工具栏固定在左栏顶部。
    for (var i = 0; i < 4; i++) {
      await tester.sendEventToBinding(pointer.scroll(const Offset(0, 300)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    final undoRect = tester.getRect(undo);
    expect(undoRect.top, greaterThanOrEqualTo(leftRect.top));
    expect(undoRect.bottom, lessThanOrEqualTo(leftRect.top + 160),
        reason: '操作区滚到左栏顶部后吸顶，不再继续上移');
    final pinnedY = undoRect.top;

    // 吸顶后继续滚：操作区位置不动，歌词继续滚动直到末行贴到视口底部。
    for (var i = 0; i < 10; i++) {
      await tester.sendEventToBinding(pointer.scroll(const Offset(0, 600)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(leftPosition().pixels, closeTo(leftPosition().maxScrollExtent, 1));
    expect(tester.getTopLeft(undo).dy, closeTo(pinnedY, 0.01),
        reason: '吸顶后继续滚动，操作区保持固定');
    final editorRect = tester.getRect(editor);
    expect(editorRect.bottom, lessThanOrEqualTo(leftRect.bottom + 1.5),
        reason: '继续滚动左栏可到达歌词末尾');
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('宽屏左栏：短歌词也可滚出封面，滚出后编辑框铺满吸顶头下方剩余区域', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      await direct.index.setLyrics(
          'local:info', '/music/a.flac', '[00:01.00]第一行\n[00:02.00]第二行\n');
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1180, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());
    final left = find.byType(CustomScrollView);
    ScrollPosition leftPosition() => tester
        .state<ScrollableState>(
            find.descendant(of: left, matching: find.byType(Scrollable)).first)
        .position;
    final leftRect = tester.getRect(left);
    final editor = find.byKey(const ValueKey('song-info-lyrics-editor'));
    final cover = find.byTooltip('查看/更换封面');

    // 在封面/空白区域向下滚，封面完整移出左栏（封面块 212 + 间距 8）。
    final pointer = TestPointer(2, PointerDeviceKind.mouse);
    final coverCenter = tester.getCenter(cover);
    await tester.sendEventToBinding(pointer.hover(coverCenter));
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, 500)));
    await tester.pumpAndSettle();
    expect(leftPosition().pixels, closeTo(leftPosition().maxScrollExtent, 1));
    expect(leftPosition().pixels, greaterThanOrEqualTo(219.5),
        reason: '即使歌词很短，封面也能完整从左栏滚出');

    // 无页签时吸顶头高 104（标题 56 + 工具栏 40 + 留白 8）。
    const headerExtent = 104.0;
    final editorRect = tester.getRect(editor);
    expect(
        editorRect.top, greaterThanOrEqualTo(leftRect.top + headerExtent - 1));
    expect(editorRect.bottom, lessThanOrEqualTo(leftRect.bottom + 1.5));
    expect(editorRect.height,
        greaterThanOrEqualTo(leftRect.height - headerExtent - 15),
        reason: '滚出封面后编辑框铺满吸顶头下方的剩余高度');
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('宽屏左栏：输入到末尾时自动滚动让光标保持可见', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
      await direct.index.setLyrics(
          'local:info', '/music/a.flac', '[00:01.00]第一行\n[00:02.00]第二行\n');
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1180, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openDialog(tester, direct, _song());
    final left = find.byType(CustomScrollView);
    ScrollPosition leftPosition() => tester
        .state<ScrollableState>(
            find.descendant(of: left, matching: find.byType(Scrollable)).first)
        .position;
    final leftRect = tester.getRect(left);
    final editor = find.byKey(const ValueKey('song-info-lyrics-editor'));
    final cover = find.byTooltip('查看/更换封面');

    // 先滚到编辑框可见（大封面时编辑框在首屏下方），再输入触发光标跟随。
    final scrollPointer = TestPointer(3, PointerDeviceKind.mouse);
    await tester
        .sendEventToBinding(scrollPointer.hover(tester.getCenter(cover)));
    await tester.sendEventToBinding(scrollPointer.scroll(const Offset(0, 500)));
    await tester.pumpAndSettle();

    await tester.enterText(
        editor, List.generate(30, (i) => '[00:${i % 60}.00]输入$i').join('\n'));
    await tester.pumpAndSettle();

    // 光标在末行超出视口时，左栏自动滚动跟随，字段底部/末行进入视口。
    expect(leftPosition().pixels, greaterThan(50),
        reason: '输入到末行超出可视区域时应滚动左栏跟随光标');
    final editorRect = tester.getRect(editor);
    expect(editorRect.bottom, lessThanOrEqualTo(leftRect.bottom + 12),
        reason: '末行光标所在区域应滚入左栏可视范围');
    final undoRect = tester.getRect(find.byIcon(Icons.undo));
    expect(undoRect.top, greaterThanOrEqualTo(leftRect.top));
    expect(undoRect.top, lessThanOrEqualTo(leftRect.top + 120),
        reason: '跟随滚动后操作区仍吸顶可见');
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('歌手/专辑外链图标显示；点字段仍就地编辑，占位值无入口', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_host(direct, _song()));
    await tester.pumpAndSettle();
    expect(find.byTooltip('查看歌手详情'), findsOneWidget);
    expect(find.byTooltip('查看专辑详情'), findsOneWidget);

    // 点字段值仍进入就地编辑，编辑态隐藏该字段外链图标。
    await tester.tap(find.text('周杰伦、费玉清'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    expect(find.byTooltip('查看歌手详情'), findsNothing);
    expect(find.byTooltip('查看专辑详情'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    final unknown = Song(
      id: 2,
      sourceKey: 'local:info',
      title: '未知歌',
      artist: 'Unknown',
      albumName: 'Unknown Album',
      source: 'local',
      sourceRef: '/music/b.flac',
      fileSize: 1,
    );
    await tester.pumpWidget(_host(direct, unknown));
    await tester.pumpAndSettle();
    expect(find.byTooltip('查看歌手详情'), findsNothing);
    expect(find.byTooltip('查看专辑详情'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('点击外链图标关窗并回传歌手/专辑跳转请求', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    SongInfoJump? result;
    await tester
        .pumpWidget(_resultDialogHost(direct, _song(), (r) => result = r));
    await tester.tap(find.text('打开歌曲信息'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('查看歌手详情'));
    await tester.pumpAndSettle();
    expect(find.byType(SongInfoDialog), findsNothing);
    expect(result?.kind, SongInfoDetailKind.artist);
    expect(result?.song.sourceRef, '/music/a.flac');

    result = null;
    await tester.tap(find.text('打开歌曲信息'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('查看专辑详情'));
    await tester.pumpAndSettle();
    expect(find.byType(SongInfoDialog), findsNothing);
    expect(result?.kind, SongInfoDetailKind.album);
    expect(result?.song.albumName, '依然范特西');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('跳转遇未保存修改先确认；手改歌手字段时该字段外链图标隐藏', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    SongInfoJump? result;
    await tester
        .pumpWidget(_resultDialogHost(direct, _song(), (r) => result = r));
    await tester.tap(find.text('打开歌曲信息'));
    await tester.pumpAndSettle();

    // 先改歌手字段：未保存时该字段不再显示指向旧值的跳转图标。
    await tester.tap(find.text('周杰伦、费玉清'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '新歌手');
    await tester.pumpAndSettle();
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    expect(find.text('歌曲信息 •未保存'), findsOneWidget);
    expect(find.byTooltip('查看歌手详情'), findsNothing);
    expect(find.byTooltip('查看专辑详情'), findsOneWidget);

    // 点专辑外链：先确认放弃修改，取消留在窗内。
    await tester.tap(find.byTooltip('查看专辑详情'));
    await tester.pumpAndSettle();
    expect(find.text('放弃未保存的修改？'), findsOneWidget);
    expect(find.text('跳转后当前修改不会保留。'), findsOneWidget);
    await tester.tap(find.text('继续编辑'));
    await tester.pumpAndSettle();
    expect(find.byType(SongInfoDialog), findsOneWidget);
    expect(result, isNull);

    // 确认放弃后关窗并返回跳转请求，快照仍是原曲目（未保存的新歌手不生效）。
    await tester.tap(find.byTooltip('查看专辑详情'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('放弃'));
    await tester.pumpAndSettle();
    expect(find.byType(SongInfoDialog), findsNothing);
    expect(result?.kind, SongInfoDetailKind.album);
    expect(result?.song.albumName, '依然范特西');
    expect(result?.song.artist, '周杰伦、费玉清');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('歌曲信息跳转按入口决定落点：播放页临时覆盖 / 列表内容导航', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final nav = NavigationProvider();
    final resolver = ArtistResolver(LocalIndex());
    addTearDown(nav.dispose);
    addTearDown(resolver.dispose);
    final song = _song();
    late BuildContext hostContext;
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
        ChangeNotifierProvider<NavigationProvider>.value(value: nav),
        ChangeNotifierProvider<ArtistResolver>.value(value: resolver),
        ChangeNotifierProvider<PlayerProvider>(create: (_) => PlayerProvider()),
      ],
      child: MaterialApp(
        home: Builder(builder: (c) {
          hostContext = c;
          return const Scaffold(body: SizedBox.shrink());
        }),
      ),
    ));

    // 播放页入口：专辑详情进临时覆盖层，不替换底层内容。
    await openSongInfoJump(
      hostContext,
      SongInfoJump(SongInfoDetailKind.album, song),
      fromPlayer: true,
    );
    await tester.pump();
    final albumTop = nav.contentTop as AlbumDetailRoute;
    expect(albumTop.album.groupKey, Album.fromSongs([song]).single.groupKey);
    expect(nav.isPlayerDetail(nav.contentRoutes.length - 1), isTrue);
    expect(nav.playerView, isFalse);

    nav.exitDetail();
    await tester.pump();

    // 列表入口：多歌手先走选择歌手，再进普通内容栈（不是播放页覆盖层）。
    final pending = openSongInfoJump(
      hostContext,
      SongInfoJump(SongInfoDetailKind.artist, song),
      fromPlayer: false,
    );
    await tester.pumpAndSettle();
    expect(find.text('选择歌手'), findsOneWidget);
    await tester.tap(find.widgetWithText(SimpleDialogOption, '周杰伦'));
    await tester.pumpAndSettle();
    await pending;
    final artistTop = nav.contentTop as ArtistDetailRoute;
    expect(artistTop.artist.name, '周杰伦');
    expect(nav.isPlayerDetail(nav.contentRoutes.length - 1), isFalse);

    // 播放统计/流量：进普通资料统计页；同页已在栈顶时从播放页跳转也会切回。
    await openSongInfoJump(
      hostContext,
      SongInfoJump(SongInfoDetailKind.playStats, song),
      fromPlayer: true,
    );
    await tester.pump();
    expect(nav.contentTop, isA<LibraryInfoRoute>());
    expect((nav.contentTop as LibraryInfoRoute).page, LibraryInfoPage.play);
    await openSongInfoJump(
      hostContext,
      SongInfoJump(SongInfoDetailKind.traffic, song),
      fromPlayer: true,
    );
    await tester.pump();
    expect((nav.contentTop as LibraryInfoRoute).page, LibraryInfoPage.traffic);
    nav.openPlayer();
    expect(nav.playerView, isTrue);
    var notified = 0;
    nav.addListener(() => notified++);
    await openSongInfoJump(
      hostContext,
      SongInfoJump(SongInfoDetailKind.traffic, song),
      fromPlayer: true,
    );
    await tester.pump();
    expect(nav.playerView, isFalse);
    expect(notified, greaterThan(0));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('播放源未配置时来源区不显示外链图标；统计/流量入口仍在', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_host(direct, _song()));
    await tester.pumpAndSettle();
    expect(find.byTooltip('查看播放数据'), findsOneWidget);
    expect(find.byTooltip('查看流量统计'), findsOneWidget);
    expect(find.byTooltip('查看播放源详情'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('统计/流量/播放源图标点击关窗并回传对应跳转请求', (tester) async {
    late final DirectSourceManager direct;
    late final Directory musicDir;
    await tester.runAsync(() async {
      FlutterSecureStoragePlatform.instance =
          TestFlutterSecureStoragePlatform(<String, String>{});
      direct = await _openDirect();
      musicDir = Directory.systemTemp.createTempSync('selfmusic_info_src_');
      await direct.addLocal(name: 'info', path: musicDir.path);
    });
    addTearDown(() {
      direct.dispose();
      try {
        musicDir.deleteSync(recursive: true);
      } catch (_) {}
    });
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    SongInfoJump? result;
    await tester
        .pumpWidget(_resultDialogHost(direct, _song(), (r) => result = r));
    await tester.tap(find.text('打开歌曲信息'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('查看播放数据'), findsOneWidget);
    expect(find.byTooltip('查看流量统计'), findsOneWidget);
    expect(find.byTooltip('查看播放源详情'), findsOneWidget);

    await tester.tap(find.byTooltip('查看播放数据'));
    await tester.pumpAndSettle();
    expect(find.byType(SongInfoDialog), findsNothing);
    expect(result?.kind, SongInfoDetailKind.playStats);
    expect(result?.song.sourceRef, '/music/a.flac');

    result = null;
    await tester.tap(find.text('打开歌曲信息'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('查看流量统计'));
    await tester.pumpAndSettle();
    expect(result?.kind, SongInfoDetailKind.traffic);

    result = null;
    await tester.tap(find.text('打开歌曲信息'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byTooltip('查看播放源详情'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('查看播放源详情'));
    await tester.pumpAndSettle();
    expect(find.byType(SongInfoDialog), findsNothing);
    expect(result?.kind, SongInfoDetailKind.source);
    expect(result?.song.sourceKey, 'local:info');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('播放源跳转进入该源详情页（普通内容栈）', (tester) async {
    late final DirectSourceManager direct;
    late final Directory musicDir;
    await tester.runAsync(() async {
      FlutterSecureStoragePlatform.instance =
          TestFlutterSecureStoragePlatform(<String, String>{});
      direct = await _openDirect();
      musicDir = Directory.systemTemp.createTempSync('selfmusic_info_jump_');
      await direct.addLocal(name: 'info', path: musicDir.path);
    });
    addTearDown(() {
      direct.dispose();
      try {
        musicDir.deleteSync(recursive: true);
      } catch (_) {}
    });
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final nav = NavigationProvider();
    addTearDown(nav.dispose);
    late BuildContext hostContext;
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
        ChangeNotifierProvider<NavigationProvider>.value(value: nav),
      ],
      child: MaterialApp(
        home: Builder(builder: (c) {
          hostContext = c;
          return const Scaffold(body: SizedBox.shrink());
        }),
      ),
    ));

    await openSongInfoJump(
      hostContext,
      SongInfoJump(SongInfoDetailKind.source, _song()),
      fromPlayer: true,
    );
    await tester.pump();
    final top = nav.contentTop as SourceBrowseRoute;
    expect(top.sourceKey, 'local:info');
    expect(top.dir, '');
    expect(nav.playerView, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('播放页标题双击打开歌曲信息窗，单击不打开', (tester) async {
    late final DirectSourceManager direct;
    await tester.runAsync(() async {
      direct = await _openDirect();
    });
    addTearDown(direct.dispose);
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final song = _song();
    late final PlayerProvider player;
    await tester.runAsync(() async {
      player = PlayerProvider();
      player.loadOverride = (s, src) async {};
      await player.playQueue([song], source: _TitleFakeSource());
    });
    addTearDown(player.dispose);

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
        ChangeNotifierProvider<PlayerProvider>.value(value: player),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) =>
                Center(child: TitleBlock(player: player, direct: direct)),
          ),
        ),
      ),
    ));
    await tester.pump();
    expect(find.text('千里之外'), findsOneWidget);

    await tester.tap(find.text('千里之外'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(SongInfoDialog), findsNothing);

    await tester.tap(find.text('千里之外'));
    await tester.pump(const Duration(milliseconds: 90));
    await tester.tap(find.text('千里之外'));
    await tester.pumpAndSettle();
    expect(find.byType(SongInfoDialog), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
