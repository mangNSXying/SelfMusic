import 'dart:async';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/screens/player/player_now_playing.dart';
import 'package:selfmusic/utils/lyric_scale.dart' show kLyricUnsungAlpha;
import 'package:selfmusic/widgets/lyrics_view.dart' show perCharFillPath;
import 'package:sqlite3/open.dart';

/// 歌词页逐字高亮：按字点亮、行高不变（跟焦依赖）。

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
  String get key => 'webdav:perchar';
  @override
  String get name => 'perchar';
  @override
  SourceKind get kind => SourceKind.webdav;
  @override
  bool get supportsDirect => true;
  @override
  DirectStream? directStream(Song song) =>
      const DirectStream('https://example.com/a.mp3');
}

Song _song() => Song(
      id: 0,
      sourceKey: 'webdav:perchar',
      title: '逐字测试曲目',
      source: 'webdav',
      sourceRef: 'a.mp3',
      fileSize: 0,
    );

Future<DirectSourceManager> _openDirect() async {
  open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
  final dir = await Directory.systemTemp.createTemp('selfmusic_perchar_');
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final direct = DirectSourceManager();
  await direct.init();
  return direct;
}

Future<PlayerProvider> _playerWithCurrent() async {
  final p = PlayerProvider();
  p.loadOverride = (s, src) async {};
  await p.playQueue([_song()], source: _FakeSource());
  return p;
}

Future<Widget> _host(
        DirectSourceManager direct, PlayerProvider player) async =>
    MaterialApp(
      home: MultiProvider(
        providers: [
          ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
          ChangeNotifierProvider<PlayerProvider>.value(value: player),
        ],
        child: const Scaffold(body: LyricsPage()),
      ),
    );

const _plainLrc = '[00:01.00]Hello world\n[00:05.00]Second line';
const _enhanced =
    '[00:01.00]<00:01.00>He<00:01.30>llo<00:02.00> world\n'
    '[00:05.00]Second line';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('逐字开启时行高与无逐字一致（跟焦依赖布局稳定）', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    // 无逐字：整行 Text。
    player.debugApplyLyrics(_plainLrc);
    await tester.runAsync(() async {});
    await tester.pumpWidget(await _host(direct, player));
    await tester.pump();
    // 用「歌词行容器」对比：InkWell 是每行的根，包住 Padding + 文本。
    final baseline = tester.getSize(find.byType(InkWell).first).height;

    // 有逐字：同样一行改成 RichText 分段。只换 color，行高必须一致。
    player.debugApplyLyrics(_plainLrc);
    await tester.runAsync(() async {
      await player.debugApplyTokens(_enhanced);
    });
    await tester.pumpWidget(await _host(direct, player));
    await tester.pump();
    expect(player.lyricLines.first.hasTokens, isTrue, reason: '先确认真的逐字');

    final perChar = tester.getSize(find.byType(InkWell).first).height;
    expect(perChar, closeTo(baseline, 0.5),
        reason: '逐字只改颜色，不得改变行高');
  });

  testWidgets('逐字数据缺失时退化为整行高亮（不崩、不显示标签）', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    player.debugApplyLyrics(_plainLrc);
    await tester.runAsync(() async {});
    await tester.pumpWidget(await _host(direct, player));
    await tester.pump();

    expect(find.text('Hello world'), findsOneWidget);
    // 绝不能把尖括号标签当正文显示出来。
    expect(find.textContaining('<00:'), findsNothing);
  });

  testWidgets('文本对不上时丢弃逐字（宁可退化也不出错）', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    addTearDown(() {
      player.dispose();
      direct.dispose();
    });
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    player.debugApplyLyrics(_plainLrc);
    await tester.runAsync(() async {
      await player.debugApplyTokens(
          '[00:01.00]<00:01.00>完全不同的文字\n[00:05.00]Second line');
    });
    expect(player.lyricLines.first.hasTokens, isFalse,
        reason: '文本不一致必须丢弃 tokens');
  });

  testWidgets('当前行未唱色取桌面歌词「当前句未唱」档（0x88）', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      player = await _playerWithCurrent();
    });
    final pos = StreamController<Duration>.broadcast();
    player.lyricsPositionOverride = pos.stream;
    addTearDown(() {
      pos.close();
      player.dispose();
      direct.dispose();
    });
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    player.debugApplyLyrics(_plainLrc);
    await tester.runAsync(() async {
      await player.debugApplyTokens(_enhanced);
    });
    await tester.pumpWidget(await _host(direct, player));
    await tester.pump();

    // 位置推到第一行中间 → 该行成为当前行并进入逐字绘制。
    pos.add(const Duration(milliseconds: 1500));
    await tester.pump();
    await tester.pump();

    final perChar = tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .where((c) => c.painter.runtimeType.toString() == '_PerCharPainter')
        .toList();
    expect(perChar, isNotEmpty, reason: '当前行应走逐字绘制');

    final painter = perChar.first.painter as dynamic;
    final sungColor =
        (painter.sung as TextPainter).text!.style!.color!;
    final unsungColor =
        (painter.unsung as TextPainter).text!.style!.color!;
    expect(sungColor.a, closeTo(1.0, 0.01), reason: '已唱是主色全亮');
    expect(unsungColor.a, closeTo(kLyricUnsungAlpha, 0.01),
        reason: '未唱应取桌面歌词「当前句未唱」档');
    expect(unsungColor.a, greaterThan(0.38), reason: '比原先的下一句档更亮');
  });

  testWidgets('重载歌词：列表换新且保留播放位置（暂停也能重算）', (tester) async {
    late final DirectSourceManager direct;
    late final PlayerProvider player;
    await tester.runAsync(() async {
      direct = await _openDirect();
      await direct.index.setLyrics(
          'webdav:perchar', 'a.mp3', '[00:01.00]Hello\n[00:09.00]World');
      await direct.index.setTokens('webdav:perchar', 'a.mp3',
          '[00:01.00]<00:01.00>He<00:03.00>llo\n[00:09.00]<00:09.00>Wo<00:09.60>rld');
      player = PlayerProvider();
      player.attachPersistence(index: direct.index, weight: direct.weight);
      player.loadOverride = (s, src) async {};
      await player.playQueue([_song()], source: _FakeSource());
    });
    final pos = StreamController<Duration>.broadcast();
    player.lyricsPositionOverride = pos.stream;
    final sub = player.lyricPositionStream.listen((_) {});
    addTearDown(() {
      sub.cancel();
      pos.close();
      player.dispose();
      direct.dispose();
    });

    pos.add(const Duration(milliseconds: 2000));
    await tester.pump();
    expect(player.lastLyricPosition, const Duration(milliseconds: 2000),
        reason: '歌词口径的位置要留住，重载后重算才能用');

    final beforeLines = player.lyricLines;
    await tester.runAsync(() async {
      await direct.index.setLyrics(
          'webdav:perchar', 'a.mp3', '[00:01.50]Hello\n[00:09.50]World');
      await direct.index.setTokens('webdav:perchar', 'a.mp3',
          '[00:01.50]<00:01.50>He<00:03.50>llo\n[00:09.50]<00:09.50>Wo<00:10.10>rld');
      player.reloadLyricsIfCurrent(_song());
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pump();

    expect(identical(player.lyricLines, beforeLines), isFalse,
        reason: '列表必须换新对象，视图据此按当前位置重算（暂停无位置事件）');
    expect(player.lyricLines.first.time, const Duration(milliseconds: 1500));
    expect(player.lyricLines.first.hasTokens, isTrue);
    expect(player.lastLyricPosition, const Duration(milliseconds: 2000),
        reason: '位置不因重载而丢失');
  });

  group('逐字填充区域', () {
    // 回归：曾把 getBoxesForSelection 的盒子下标当字素下标用，而它按**行**
    // 返回盒子（单行只有 1 个整行盒子），导致整行在第一个字的时长内就填满。
    TextPainter layout(String text) => TextPainter(
          text: TextSpan(text: text, style: const TextStyle(fontSize: 20)),
          textDirection: TextDirection.ltr,
        )..layout();

    List<int> endsOf(String text) {
      final out = <int>[];
      var acc = 0;
      for (final c in text.characters) {
        acc += c.length;
        out.add(acc);
      }
      return out;
    }

    test('进度 0.5 只填第一个字的一半', () {
      const text = '一二三四';
      final p = layout(text);
      final w = p.width / 4;
      final path = perCharFillPath(
          p, endsOf(text), 0.5, Size(p.width, p.height));
      expect(path.getBounds().width, closeTo(w * 0.5, 0.5),
          reason: '半个字就是半个字宽，不是半行');
    });

    test('进度 1.0 只填满第一个字', () {
      const text = '一二三四';
      final p = layout(text);
      final w = p.width / 4;
      final path = perCharFillPath(
          p, endsOf(text), 1.0, Size(p.width, p.height));
      expect(path.getBounds().width, closeTo(w, 0.5));
    });

    test('进度 2.5 填两个字加半个', () {
      const text = '一二三四';
      final p = layout(text);
      final w = p.width / 4;
      final path = perCharFillPath(
          p, endsOf(text), 2.5, Size(p.width, p.height));
      expect(path.getBounds().width, closeTo(w * 2.5, 0.5));
    });

    test('进度 0 为空，满进度为整行', () {
      const text = '一二三四';
      final p = layout(text);
      final zero =
          perCharFillPath(p, endsOf(text), 0, Size(p.width, p.height));
      expect(zero.getBounds().isEmpty, isTrue);
      final full =
          perCharFillPath(p, endsOf(text), 4, Size(p.width, p.height));
      expect(full.getBounds().width, closeTo(p.width, 0.5));
    });

    test('进度超过字数时按整行处理', () {
      const text = '一二';
      final p = layout(text);
      final path =
          perCharFillPath(p, endsOf(text), 9, Size(p.width, p.height));
      expect(path.getBounds().width, closeTo(p.width, 0.5));
    });

    // 回归：排版时若只给 maxWidth 不给 minWidth，段落宽度会收缩到文字自身
    // 宽度，TextAlign.center 无处可中，逐字行会贴左边（普通行走 Column 居中
    // 所以看起来正常，两者对不齐）。
    test('窄文字在可用宽度内水平居中', () {
      const text = '一二三';
      const canvasWidth = 400.0;
      final p = TextPainter(
        text: const TextSpan(text: text, style: TextStyle(fontSize: 20)),
        textDirection: TextDirection.ltr,
        textAlign: TextAlign.center,
      )..layout(minWidth: canvasWidth, maxWidth: canvasWidth);

      // 取前两个字（未满，避免走「整行 = 整个画布」的短路）。
      final path = perCharFillPath(
          p, endsOf(text), 2, Size(canvasWidth, p.height));
      final bounds = path.getBounds();
      final textWidth = 3 * 20.0;
      expect(bounds.left, closeTo((canvasWidth - textWidth) / 2, 1.0),
          reason: '应从居中位置开始，而不是 x=0');
      expect(bounds.width, closeTo(2 * 20.0, 1.0));
    });
  });
}
