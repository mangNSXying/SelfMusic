import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_style.dart';
import 'package:selfmusic/platform/desktop_lyrics/render/lyrics_render.dart';

/// 超长歌词的横向滚动：滚动位置由**行内进度**驱动。
///
/// 语义（用户口径）：
/// - 进度的 0%：显示句首
/// - 进度推进：整句向左平移（「播放并滚动」）
/// - 进度 100%：正好露出句尾（「播放并停顿（到头了）」）
/// - 换句：新句从 0% 重新开始（「下一句」）

LyricsLayout _layout({
  required String text,
  required double progress,
  required bool textScroll,
  double width = 400,
  String? next,
  String? translation,
  bool currentOnLeft = true,
  bool karaoke = false,
  bool perChar = false,
  double charProgress = 0,
}) {
  return buildLyricsLayout(
    LyricsRenderSpec(
      style: const LyricsStyle(),
      current: text,
      next: next,
      translation: translation,
      lineProgress: progress,
      charProgress: charProgress,
      perChar: perChar,
      karaoke: karaoke,
      currentOnLeft: currentOnLeft,
      textScroll: textScroll,
    ),
    width: width,
  );
}

void main() {
  // 一句明显超出面板宽度的长歌词。
  const longText = '这是一句非常非常长的歌词用来触发横向滚动的判定逻辑';

  test('可滚动平台：长句完整排版并产生可见窗口', () {
    final layout = _layout(text: longText, progress: 0, textScroll: true);
    final col = layout.columns.first;
    expect(col.clipRect, isNotNull, reason: '超出栏宽时应生成裁剪窗口');
    expect(col.main.width, greaterThan(400 - 2 * kLyricsPaddingH),
        reason: '文字应完整排版，不被省略号截断');
  });

  test('不可滚动平台（位图管线）：仍按栏宽截断，无裁剪窗口', () {
    final layout = _layout(text: longText, progress: 0, textScroll: false);
    final col = layout.columns.first;
    expect(col.clipRect, isNull, reason: '位图管线不能滚动，不该有窗口');
    expect(col.main.width, lessThanOrEqualTo(400), reason: '截断后宽度不超过面板');
  });

  test('滚动位置随进度线性推进：0% 句首，100% 句尾', () {
    final atStart =
        _layout(text: longText, progress: 0, textScroll: true).columns.first;
    final atMid =
        _layout(text: longText, progress: 0.5, textScroll: true).columns.first;
    final atEnd =
        _layout(text: longText, progress: 1, textScroll: true).columns.first;

    // 超长单句统一从句首贴文字区左缘开始；镜头偏移 = 溢出量 × 进度。
    const areaW = 400 - 2 * kLyricsPaddingH;
    final overflow = atStart.main.width - areaW;
    expect(overflow, greaterThan(0));
    expect(atStart.mainOffset.dx, closeTo(kLyricsPaddingH, 0.01),
        reason: '0% 必须完整露出句首');
    expect(atStart.mainOffset.dx - atMid.mainOffset.dx,
        closeTo(overflow * 0.5, 0.01));
    expect(atEnd.mainOffset.dx + atEnd.main.width,
        closeTo(400 - kLyricsPaddingH, 0.01),
        reason: '100% 句尾必须正好贴住文字区右缘');
  });

  test('超长双栏：右栏当前句也从头滚到尾，下一句完全不动', () {
    const next = '下一句固定不动';
    final atStart = _layout(
      text: longText,
      progress: 0,
      textScroll: true,
      next: next,
      currentOnLeft: false,
    );
    final atEnd = _layout(
      text: longText,
      progress: 1,
      textScroll: true,
      next: next,
      currentOnLeft: false,
    );
    final start = atStart.columns[0];
    final end = atEnd.columns[0];
    final colX = start.clipRect!.left;
    expect(start.mainOffset.dx, closeTo(colX, 0.01),
        reason: '右栏超长句仍须先露出句首，不能按静态右对齐把开头裁掉');
    expect(end.mainOffset.dx + end.main.width,
        closeTo(colX + start.clipRect!.width, 0.01));
    expect(atEnd.columns[1].mainOffset, atStart.columns[1].mainOffset,
        reason: '下一句栏不参与当前句镜头');
  });

  test('镜头公式：短句不滚，长句端点严格对齐', () {
    expect(
      lyricsCameraOffset(contentWidth: 300, viewportWidth: 400, focus: 0.5),
      0,
    );
    expect(
      lyricsCameraOffset(contentWidth: 800, viewportWidth: 400, focus: 0),
      0,
    );
    expect(
      lyricsCameraOffset(contentWidth: 800, viewportWidth: 400, focus: 0.25),
      closeTo(100, 0.001),
    );
    expect(
      lyricsCameraOffset(contentWidth: 800, viewportWidth: 400, focus: 1),
      closeTo(400, 0.001),
    );
  });

  test('逐字高亮驱动镜头：withProgress 同时更新行/字进度且复用排版', () {
    final base = _layout(
      text: longText,
      progress: 0,
      textScroll: true,
      karaoke: true,
      perChar: true,
      charProgress: 0,
    );
    final col = base.columns.first;
    expect(col.charEdges, isNotEmpty);
    final cp = (col.charEdges.length - 1) * 0.5 + 0.25;
    final moved = base.withProgress(lineProgress: 0.5, charProgress: cp);
    final direct = _layout(
      text: longText,
      progress: 0.5,
      textScroll: true,
      karaoke: true,
      perChar: true,
      charProgress: cp,
    );

    expect(moved.charProgress, closeTo(cp, 0.0001));
    expect(moved.progress, 0.5);
    expect(moved.columns.first.mainOffset.dx,
        closeTo(direct.columns.first.mainOffset.dx, 0.01),
        reason: '镜头必须按字素边界对应的连续坐标推进');
    expect(identical(moved.columns.first.main, base.columns.first.main), isTrue,
        reason: '60fps 重算不能重新排版 TextPainter');
  });

  test('短句不产生滚动窗口（不受影响）', () {
    final layout = _layout(text: '短句', progress: 0.5, textScroll: true);
    final col = layout.columns.first;
    expect(col.clipRect, isNull, reason: '没超出就不需要裁剪');
    final centered = _layout(text: '短句', progress: 0, textScroll: true);
    expect(col.mainOffset.dx, centered.columns.first.mainOffset.dx,
        reason: '短句不该随进度移动');
  });

  test('本地滚动只平移：withScrollProgress 复用排版结果，不重新创建 TextPainter', () {
    final base = _layout(text: longText, progress: 0.1, textScroll: true);
    final expected = _layout(text: longText, progress: 0.9, textScroll: true);
    final moved = base.withScrollProgress(0.9);

    expect(base.hasScrollOverflow, isTrue);
    expect(identical(moved.columns.first.main, base.columns.first.main), isTrue,
        reason: '滚动帧必须复用已排版的 TextPainter');
    expect(identical(moved.columns.first.mainDim, base.columns.first.mainDim),
        isTrue);
    expect(moved.columns.first.mainOffset.dx,
        closeTo(expected.columns.first.mainOffset.dx, 0.01));
    expect(moved.columns.first.clipRect, base.columns.first.clipRect,
        reason: '裁剪窗口固定，只有文字位置变化');
    // 短句没有滚动溢出，必须原样返回，避免无意义复制。
    final short = _layout(text: '短句', progress: 0.5, textScroll: true);
    expect(identical(short.withScrollProgress(0.9), short), isTrue);
  });

  test('换句重置：同一文本在不同进度下都从同一窗口观察', () {
    // 观察窗口（clipRect）与进度无关，只有文字在其内部滑动。
    final a = _layout(text: longText, progress: 0.1, textScroll: true);
    final b = _layout(text: longText, progress: 0.9, textScroll: true);
    expect(a.columns.first.clipRect, b.columns.first.clipRect,
        reason: '窗口固定，滚动的是内容');
  });
}
