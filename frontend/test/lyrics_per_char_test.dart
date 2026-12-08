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

  group('未唱色对比度（与桌面歌词的伪逐字同思路）', () {
    /// WCAG 相对亮度。
    double lum(Color c) {
      double ch(double v) =>
          v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055);
      return 0.2126 * ch(c.r) + 0.7152 * ch(c.g) + 0.0722 * ch(c.b);
    }

    double ratio(Color a, Color b) {
      final l1 = lum(a), l2 = lum(b);
      final hi = l1 > l2 ? l1 : l2, lo = l1 > l2 ? l2 : l1;
      return (hi + 0.05) / (lo + 0.05);
    }

    /// 与 `_LyricRowText._unsungColor` 同算法。
    Color unsung(Color base) {
      final hsl = HSLColor.fromColor(base);
      return hsl
          .withLightness((hsl.lightness - 0.40).clamp(0.0, 1.0))
          .withSaturation((hsl.saturation * 0.72).clamp(0.0, 1.0))
          .toColor();
    }

    test('与已唱色的层次优于原「主色降透明度」方案', () {
      const primary = Color(0xFF7CB8FF);
      const darkSurface = Color(0xFF161C1A);

      // 旧方案：主色 38% 不透明度叠在背景上。
      final oldBlended = Color.alphaBlend(
          primary.withValues(alpha: 0.38), darkSurface);
      final now = unsung(primary);

      // 两个对比度互相制约（提高与已唱的差异就会降低与背景的差异），
      // 所以这里只要求「层次更好」，并单独保证背景可读线不被拉低太多。
      expect(ratio(now, primary), greaterThan(ratio(oldBlended, primary)),
          reason: '未唱与已唱的层次应比旧方案更明显');
      expect(ratio(now, darkSurface), greaterThan(1.8),
          reason: '未唱相对背景仍需可辨（旧方案约 2.05）');
    });

    test('未唱色暗于已唱色（方向不能反）', () {
      for (final base in const [
        Color(0xFF7CB8FF),
        Color(0xFFFF8A65),
        Color(0xFF9CCC65),
      ]) {
        expect(lum(unsung(base)), lessThan(lum(base)),
            reason: '未唱必须比已唱暗：$base');
      }
    });
  });
}
