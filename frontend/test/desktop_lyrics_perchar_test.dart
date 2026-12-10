import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_controller.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_frame.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_platform_stub.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_style.dart';
import 'package:selfmusic/platform/desktop_lyrics/render/lyrics_render.dart';
import 'package:selfmusic/utils/lrc_parser.dart';

/// 桌面歌词的「真·逐字」：帧协议、控制器算进度、渲染几何。
///
/// 与「伪逐字」（按行内进度线性插值）的区别在于：字级时间轴的每个字时长
/// 不等，填充分界要查字素边界，而不是 `宽度 × 进度`。
void main() {
  // 三个字，时长刻意不等：500ms / 2000ms / 500ms。
  final tokens = [
    const LyricToken(Duration.zero, '一'),
    const LyricToken(Duration(milliseconds: 500), '二'),
    const LyricToken(Duration(milliseconds: 2500), '三'),
  ];
  final lineWithTokens = LyricLine(
    Duration.zero,
    '一二三',
    null,
    null,
    tokens,
  );
  final lineWithout = const LyricLine(Duration.zero, '无逐字');

  group('控制器：字级进度', () {
    DesktopLyricsController controller() =>
        DesktopLyricsController(platform: const LyricsPlatformStub());

    test('有 tokens 时标 perChar 并算字素进度', () {
      final c = controller();
      // 第 2 个字（「二」）从 500ms 到 2500ms，取中点 1500ms → 1.5 个字。
      final frame = c.buildFrameFor(
        lines: [lineWithTokens],
        plain: null,
        pos: const Duration(milliseconds: 1500),
        playing: true,
        fallbackTitle: '',
      );
      expect(frame.perChar, isTrue);
      expect(frame.charProgress, closeTo(1.5, 1e-9));
      // 行级进度仍按「行起点 → 下一行起点」算，末行视为 1.0。
      expect(frame.lineProgress, 1.0);
      c.dispose();
    });

    test('无 tokens 时退回行级进度', () {
      final c = controller();
      final frame = c.buildFrameFor(
        lines: [lineWithout],
        plain: null,
        pos: const Duration(milliseconds: 1500),
        playing: true,
        fallbackTitle: '',
      );
      expect(frame.perChar, isFalse);
      expect(frame.charProgress, 0);
      c.dispose();
    });

    test('逐字每帧都要重绘：字级进度变化不被判成同帧', () {
      const a = LyricsFrame(current: 'x', perChar: true, charProgress: 1.0);
      const b = LyricsFrame(current: 'x', perChar: true, charProgress: 1.5);
      // 1/8 字阈值内才算同帧。
      expect(DesktopLyricsController.needsRepaint(a, b, karaoke: true), isTrue);
      const c = LyricsFrame(current: 'x', perChar: true, charProgress: 1.05);
      expect(DesktopLyricsController.needsRepaint(a, c, karaoke: true), isFalse);
    });

    test('整行模式忽略进度（逐字数据也不触发重绘）', () {
      const a = LyricsFrame(current: 'x', perChar: true, charProgress: 1.0);
      const b = LyricsFrame(current: 'x', perChar: true, charProgress: 2.0);
      expect(DesktopLyricsController.needsRepaint(a, b, karaoke: false), isFalse);
    });
  });

  group('渲染：字素边界与分界', () {
    LyricsRenderSpec spec({required bool perChar, double charProgress = 0}) =>
        LyricsRenderSpec(
          style: const LyricsStyle(),
          current: '一二三',
          lineProgress: 0.5,
          charProgress: charProgress,
          perChar: perChar,
          karaoke: true,
        );

    testWidgets('有字级数据时产出字素边界', (tester) async {
      final layout = buildLyricsLayout(spec(perChar: true), width: 900);
      final column = layout.columns.single;
      expect(column.charEdges, hasLength(3), reason: '三个字三个右边界');
      // 边界单调递增。
      expect(column.charEdges[0], lessThan(column.charEdges[1]));
      expect(column.charEdges[1], lessThan(column.charEdges[2]));
    });

    testWidgets('无字级数据时不产边界（退回线性）', (tester) async {
      final layout = buildLyricsLayout(spec(perChar: false), width: 900);
      expect(layout.columns.single.charEdges, isEmpty);
    });

    testWidgets('分界按字边界查表，不与宽度成正比', (tester) async {
      // 三个字宽度相近时，线性 0.5 会落在第 1.5 个字；逐字 1.0 应落在第 1 个字
      // 的右边界，两者必须不同——否则说明还在走线性。
      final layout = buildLyricsLayout(spec(perChar: true), width: 900);
      final band = layout.caughtBands.first;
      final edges = layout.columns.single.charEdges;

      final atOne = band
          .resolved(lineProgress: 0.5, charProgress: 1.0)
          .splitX;
      // 第 2 个字的中点（1.5）：落在 edges[0] 与 edges[1] 之间，而不是边界上。
      final atMid = band
          .resolved(lineProgress: 0.5, charProgress: 1.5)
          .splitX;
      final atTwo = band
          .resolved(lineProgress: 0.5, charProgress: 2.0)
          .splitX;

      // 整字进度落在该字的右边界。
      expect(atOne, closeTo(band.textLeft + edges[0], 1e-6));
      expect(atTwo, closeTo(band.textLeft + edges[1], 1e-6));
      // 字内小数按该字自身宽度推进。
      expect(
        atMid,
        closeTo(
          band.textLeft + (edges[0] + edges[1]) / 2,
          1e-6,
        ),
      );
      // 与线性结果（宽度 × 0.5）显著不同。
      expect(atOne, isNot(closeTo(band.textLeft + band.textWidth * 0.5, 1.0)));
    });

    testWidgets('译文带仍走线性（译文没有字级时间轴）', (tester) async {
      final layout = buildLyricsLayout(
        LyricsRenderSpec(
          style: const LyricsStyle(),
          current: '一二三',
          translation: '译文',
          lineProgress: 0.5,
          charProgress: 1.0,
          perChar: true,
          karaoke: true,
        ),
        width: 900,
      );
      expect(layout.caughtBands, hasLength(2), reason: '主句 + 译文各一条');
      final subBand = layout.caughtBands.last;
      expect(subBand.charEdges, isEmpty, reason: '译文没有字级数据');
      final split = subBand.resolved(lineProgress: 0.5, charProgress: 1.0).splitX;
      expect(split, closeTo(subBand.textLeft + subBand.textWidth * 0.5, 1e-6));
    });
  });
}
