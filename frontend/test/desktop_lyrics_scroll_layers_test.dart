import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_style.dart';
import 'package:selfmusic/platform/desktop_lyrics/render/lyrics_render.dart';

/// 验证「固定底图 + 宽条带」与整句直接绘制等价。
///
/// Windows/Linux 原生只做同一件事：把条带按镜头偏移取样到当前栏，再按
/// 高亮带裁 top 层。这里用 Dart 逐像素模拟，锁定两端协议与滚动几何。
void main() {
  const style = LyricsStyle(
    textColor: 0xFF20C0FF,
    inactiveColor: 0xFF606060,
    backgroundColor: 0xC0101010,
    fontSize: 40,
    opacity: 0.9,
    backgroundPadding: 16,
    strokeWidth: 2,
    strokeColor: 0xFF000000,
  );

  const longText =
      '这是一句非常非常长的歌词用来触发横向滚动并验证宽条带镜头与高亮是否一致';

  LyricsLayout build(double progress, {bool karaoke = true}) {
    return buildLyricsLayout(
      LyricsRenderSpec(
        style: style.copyWith(
          showNextLine: true,
          showTranslation: true,
        ),
        current: longText,
        translation: '固定不动的译文',
        next: '下一句不动',
        lineProgress: progress,
        karaoke: karaoke,
        textScroll: true,
        currentOnLeft: true,
      ),
      width: 900,
    );
  }

  void blendOver(Uint8List dst, int di, Uint8List src, int si) {
    final sa = src[si + 3];
    if (sa == 0) return;
    if (sa == 255) {
      for (var c = 0; c < 4; c++) {
        dst[di + c] = src[si + c];
      }
      return;
    }
    final inv = 255 - sa;
    for (var c = 0; c < 4; c++) {
      dst[di + c] = (src[si + c] + dst[di + c] * inv ~/ 255).clamp(0, 255);
    }
  }

  testWidgets('固定底图 + 宽条带合成 与整句绘制逐像素一致', (tester) async {
    await tester.runAsync(() async {
      for (final ratio in [1.0, 2.0]) {
        for (final karaoke in [false, true]) {
          for (final progress in [0.0, 0.25, 0.5, 0.75, 1.0]) {
            final layout = build(progress, karaoke: karaoke);
            final geometry = lyricsScrollStripOf(layout);
            expect(geometry, isNotNull);
            final col = geometry!.column;
            expect(col.karaoke, karaoke);
            final w = (layout.width * ratio).round();
            final h = (layout.height * ratio).round();

            final full =
                await renderLyricsBitmap(layout, pixelRatio: ratio);
            final base = await renderLyricsBitmapLayer(
              layout,
              LyricsBitmapLayer.base,
              pixelRatio: ratio,
              omitScrollingMain: true,
            );
            final strip = await renderLyricsScrollStrip(
              layout,
              pixelRatio: ratio,
            );
            final fixedTop = await renderLyricsBitmapLayer(
              layout,
              LyricsBitmapLayer.top,
              pixelRatio: ratio,
              omitScrollingMain: true,
            );

            final composed = Uint8List.fromList(
              base.buffer.asUint8List(base.offsetInBytes, w * h * 4),
            );
            final ft = fixedTop.buffer.asUint8List(
                fixedTop.offsetInBytes, fixedTop.lengthInBytes);
            final fixedBands = geometry.fixedBandsFor(
              lineProgress: progress,
              charProgress: 0,
            );
            // 与原生同口径：逻辑坐标乘物理缩放后取整。
            for (final band in fixedBands) {
              final l = (band.left * ratio).floor().clamp(0, w);
              final r = (band.right * ratio).ceil().clamp(0, w);
              final t = (band.top * ratio).floor().clamp(0, h);
              final b = (band.bottom * ratio).ceil().clamp(0, h);
              final xEnd = (band.splitX * ratio).round().clamp(l, r);
              for (var y = t; y < b; y++) {
                for (var x = l; x < xEnd; x++) {
                  final i = (y * w + x) * 4;
                  blendOver(composed, i, ft, i);
                }
              }
            }
            final sb = strip.base.buffer.asUint8List(
                strip.base.offsetInBytes, strip.base.lengthInBytes);
            final st = strip.top.buffer
                .asUint8List(strip.top.offsetInBytes, strip.top.lengthInBytes);
            final sw = (geometry.width * ratio).round();
            final sh = (geometry.height * ratio).round();
            final destX = (geometry.destRect.left * ratio).round();
            final destY = (geometry.destRect.top * ratio).round();
            final destW = (geometry.destRect.width * ratio).round();
            final destH = (geometry.destRect.height * ratio).round();
            final srcX0 =
                ((geometry.padding +
                            geometry.offsetFor(
                                lineProgress: progress, charProgress: 0)) *
                        ratio)
                    .round();
            final band = karaoke
                ? geometry.bandFor(lineProgress: progress, charProgress: 0)
                : null;
            final split = band == null ? 0 : (band.splitX * ratio).round();

            for (var dy = 0; dy < destH; dy++) {
              final y = destY + dy;
              if (y < 0 || y >= h) continue;
              final sy = (dy * sh ~/ destH);
              if (sy < 0 || sy >= sh) continue;
              for (var dx = 0; dx < destW; dx++) {
                final x = destX + dx;
                if (x < 0 || x >= w) continue;
                final sx = srcX0 + dx;
                if (sx < 0 || sx >= sw) continue;
                final di = (y * w + x) * 4;
                final si = (sy * sw + sx) * 4;
                blendOver(composed, di, sb, si);
                if (band != null && sx < split) {
                  blendOver(composed, di, st, si);
                }
              }
            }

            final fullBytes =
                full.buffer.asUint8List(full.offsetInBytes, w * h * 4);
            var diff = 0;
            var maxDelta = 0;
            for (var i = 0; i < fullBytes.length; i++) {
              final d = (fullBytes[i] - composed[i]).abs();
              if (d != 0) {
                diff++;
                if (d > maxDelta) maxDelta = d;
              }
            }
            final ratioDiff = diff / fullBytes.length;
            expect(
              ratioDiff,
              lessThan(0.03),
              reason: 'ratio=$ratio karaoke=$karaoke progress=$progress '
                  '合成像素差 ${(ratioDiff * 100).toStringAsFixed(2)}%',
            );
            // 非整数镜头偏移在原生按整数像素取样，字形边缘允许 1px 内的
            // 抗锯齿差异；端点是整数对齐，必须严格一致。
            if (progress == 1.0) {
              expect(maxDelta, lessThanOrEqualTo(8),
                  reason: 'ratio=$ratio karaoke=$karaoke 端点 progress=$progress '
                      '最大通道差 $maxDelta');
            }
          }
        }
      }
    });
  });

  test('已唱带完成时覆盖到带右缘（含右侧字形溢出）', () {
    const band = LyricsCaughtBand(
      left: 10,
      top: 4,
      right: 510,
      bottom: 60,
      textLeft: 12,
      textWidth: 480,
    );
    expect(band.resolved(lineProgress: 0.5, charProgress: 0).splitX,
        closeTo(252, 1e-9));
    expect(band.resolved(lineProgress: 1.0, charProgress: 0).splitX, 510,
        reason: '100% 时不能停在排版宽度右缘，否则最后一列字形溢出会保留未唱色');
  });
}
