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
}) {
  return buildLyricsLayout(
    LyricsRenderSpec(
      style: const LyricsStyle(),
      current: text,
      lineProgress: progress,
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

    // 单句居中排版：偏移 = 居中位 + overflow * progress。
    expect(atMid.mainOffset.dx, greaterThan(atStart.mainOffset.dx),
        reason: '进度推进应向左滚动（居中偏移增大）');
    expect(atEnd.mainOffset.dx, greaterThan(atMid.mainOffset.dx));

    final overflow = atStart.main.width - (400 - 2 * kLyricsPaddingH);
    expect(overflow, greaterThan(0));
    // 端点精确对齐：0% 与 100% 相差正好一个 overflow。
    expect(
        (atEnd.mainOffset.dx - atStart.mainOffset.dx), closeTo(overflow, 0.01));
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
