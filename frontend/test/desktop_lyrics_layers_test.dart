import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_style.dart';
import 'package:selfmusic/platform/desktop_lyrics/render/lyrics_render.dart';

/// 分层位图（base + top）与单图（full）的等价性。
///
/// 桌面伪逐字模式为降 CPU 改成了「换句传两张、行内只传进度」：
/// 原生把 `top` 裁到 `[0, split)` 覆盖到 `base` 上。这个优化的**前提**
/// 是合成结果与原来的单图逐像素一致——否则用户会看到颜色/描边差异。
///
/// 这里直接模拟原生那一步合成，与 `full` 逐点比对。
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

  LyricsRenderSpec spec({
    double progress = 0.5,
    bool toolbarVisible = false,
  }) =>
      LyricsRenderSpec(
        style: style.copyWith(showNextLine: true, showTranslation: true),
        current: '当前这一句歌词',
        translation: '这是译文的示例',
        next: '这是下一句',
        nextTranslation: 'next translation',
        lineProgress: progress,
        karaoke: true,
        currentOnLeft: true,
        toolbarVisible: toolbarVisible,
        toolbarActions:
            toolbarVisible ? const [LyricsToolbarAction.playPause] : const [],
      );

  /// 按原生侧同口径把 top 的 `[0, split)` 合成到 base 上（预乘 RGBA）。
  void composeInPlace(
    Uint8List base,
    Uint8List top,
    int width,
    int height,
    List<LyricsCaughtBand> bands,
    double progress,
  ) {
    final b32 =
        ByteData.view(base.buffer, base.offsetInBytes, base.lengthInBytes);
    final t32 = ByteData.view(top.buffer, top.offsetInBytes, top.lengthInBytes);
    for (final band in bands) {
      final split = (band.textLeft + band.textWidth * progress).round();
      final l = band.left.floor().clamp(0, width);
      final r = band.right.ceil().clamp(0, width);
      final t = band.top.floor().clamp(0, height);
      final b = band.bottom.ceil().clamp(0, height);
      final xEnd = split.clamp(l, r);
      for (var y = t; y < b; y++) {
        for (var x = l; x < xEnd; x++) {
          final i = (y * width + x) * 4;
          final sa = t32.getUint8(i + 3);
          if (sa == 0) continue;
          if (sa == 255) {
            for (var c = 0; c < 4; c++) {
              b32.setUint8(i + c, t32.getUint8(i + c));
            }
            continue;
          }
          final inv = 255 - sa;
          for (var c = 0; c < 4; c++) {
            final sv = t32.getUint8(i + c);
            final dv = b32.getUint8(i + c);
            b32.setUint8(i + c, (sv + dv * inv ~/ 255).clamp(0, 255));
          }
        }
      }
    }
  }

  Future<ByteData> raster(
      LyricsLayout layout, LyricsBitmapLayer layer, double ratio) async {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.scale(ratio);
    paintLyricsLayout(canvas, layout, layer: layer);
    final pic = recorder.endRecording();
    final w = (layout.width * ratio).round();
    final h = (layout.height * ratio).round();
    final img = await pic.toImage(w, h);
    final data = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    img.dispose();
    pic.dispose();
    return data!;
  }

  testWidgets('base + top 裁剪合成 与 full 逐像素一致', (tester) async {
    await tester.runAsync(() async {
      const ratio = 1.0;
      for (final progress in [0.0, 0.15, 0.5, 0.83, 1.0]) {
        final layout = buildLyricsLayout(spec(progress: progress), width: 900);
        final w = (layout.width * ratio).round();
        final h = (layout.height * ratio).round();

        final full = await raster(layout, LyricsBitmapLayer.full, ratio);
        final base = await raster(layout, LyricsBitmapLayer.base, ratio);
        final top = await raster(layout, LyricsBitmapLayer.top, ratio);

        final composed = Uint8List.fromList(
            base.buffer.asUint8List(base.offsetInBytes, w * h * 4));
        composeInPlace(
          composed,
          top.buffer.asUint8List(top.offsetInBytes, w * h * 4),
          w,
          h,
          layout.caughtBands,
          progress,
        );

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
        // 允许极少量边缘像素因浮点取整差 1（抗锯齿边界），但绝不接受
        // 成片差异或明显的颜色偏差。
        final ratioDiff = diff / fullBytes.length;
        expect(ratioDiff, lessThan(0.01),
            reason:
                'progress=$progress 时合成与单图差 ${(ratioDiff * 100).toStringAsFixed(2)}% 像素');
        expect(maxDelta, lessThanOrEqualTo(2),
            reason: 'progress=$progress 时最大通道差 $maxDelta');
      }
    });
  });

  testWidgets('top 层不含背景与工具栏（这些只在 base/full 里）', (tester) async {
    await tester.runAsync(() async {
      final layout = buildLyricsLayout(
        spec(progress: 0.5, toolbarVisible: true),
        width: 900,
      );
      expect(layout.buttons, isNotEmpty, reason: '工具栏应可见，否则测不到');

      // 采样背景矩形左上角（在文字之外）与工具栏按钮中心。
      final bgPoint = (layout.background.left + 4).round();
      final bgY = (layout.background.top + 4).round();
      final btn = layout.buttons.first.rect.center;

      final top = await raster(layout, LyricsBitmapLayer.top, 1.0);
      final w = layout.width.round();
      final bytes = top.buffer.asUint8List(top.offsetInBytes);

      int alphaAt(int x, int y) => bytes[(y * w + x) * 4 + 3];

      expect(alphaAt(bgPoint, bgY), 0, reason: 'top 层不应包含背景');
      expect(alphaAt(btn.dx.round(), btn.dy.round()), 0,
          reason: 'top 层不应包含工具栏');
    });
  });

  testWidgets('已唱带几何与 karaoke 栏一一对应', (tester) async {
    final layout = buildLyricsLayout(spec(progress: 0.4), width: 900);
    final karaokeColumns = layout.columns.where((c) => c.karaoke).length;
    expect(karaokeColumns, 1, reason: '双栏里只有当前句是 karaoke');

    // 有译文时主句 + 译文各一条带。
    expect(layout.caughtBands.length, 2);
    for (final band in layout.caughtBands) {
      expect(band.right, greaterThan(band.left));
      expect(band.bottom, greaterThan(band.top));
      expect(band.textWidth, greaterThan(0));
    }
  });

  testWidgets('无 karaoke 栏时不产生已唱带', (tester) async {
    final layout = buildLyricsLayout(
      LyricsRenderSpec(
        style: style.copyWith(showNextLine: false, showTranslation: false),
        current: '整行模式',
        lineProgress: 0.5,
        karaoke: false,
      ),
      width: 900,
    );
    expect(layout.caughtBands, isEmpty);
  });

  testWidgets('布局逻辑尺寸可用于把物理坐标映射回按钮矩形', (tester) async {
    // 原生命中测试依赖：鼠标物理坐标 ×(面板逻辑尺寸 / 客户区物理尺寸)
    // = 与工具栏矩形同一坐标系。若这个换算错了，表现就是「点不准」。
    const ratio = 2.0; // 模拟 2x 屏
    final layout = buildLyricsLayout(
      spec(progress: 0.5, toolbarVisible: true),
      width: 900,
    );
    final button = layout.buttons.first;
    final clientW = (layout.width * ratio).round();
    final clientH = (layout.height * ratio).round();

    // 取按钮中心（逻辑），转成物理坐标，再按原生公式映射回来。
    final cxPhysical = (button.rect.center.dx * ratio).round();
    final cyPhysical = (button.rect.center.dy * ratio).round();
    final backX = cxPhysical * layout.width / clientW;
    final backY = cyPhysical * layout.height / clientH;

    expect(button.rect.contains(Offset(backX, backY)), isTrue,
        reason: '物理坐标映射回逻辑后应仍落在按钮内');

    // 反向验证：面板顶部之外的点不应命中任何按钮。
    final outside = Offset(backX, -10.0);
    expect(layout.hitTestToolbar(outside), isNull);
  });

  testWidgets('工具栏独立窄带：base 不含按钮，窄带单独绘制', (tester) async {
    await tester.runAsync(() async {
      final layout = buildLyricsLayout(
        LyricsRenderSpec(
          style: style.copyWith(showNextLine: false, showTranslation: false),
          current: '当前这一句歌词',
          toolbarVisible: true,
          toolbarActions: const [LyricsToolbarAction.playPause],
        ),
        width: 900,
      );
      final button = layout.buttons.single.rect.center;
      final w = layout.width.round();

      int alphaAt(ByteData data, int x, int y) {
        final bytes = data.buffer.asUint8List(data.offsetInBytes);
        return bytes[(y * w + x) * 4 + 3];
      }

      // 内容层（base）不能含工具栏，否则显隐仍要重传整块歌词图。
      final base = await raster(layout, LyricsBitmapLayer.base, 1.0);
      expect(alphaAt(base, button.dx.round(), button.dy.round()), 0,
          reason: 'base 层不应包含工具栏按钮');

      // 独立窄带里应真的画出图标。
      final strip = await renderLyricsToolbarStrip(
        width: layout.width,
        actions: const [LyricsToolbarAction.playPause],
        playing: false,
        locked: false,
        color: Color(style.textColor),
      );
      final stripBytes = strip.buffer.asUint8List(strip.offsetInBytes);
      final stripH = kLyricsToolbarStripHeight.round();
      var painted = 0;
      for (var y = 0; y < stripH; y++) {
        for (var x = 0; x < w; x++) {
          if (stripBytes[(y * w + x) * 4 + 3] != 0) painted++;
        }
      }
      expect(painted, greaterThan(0), reason: '工具栏窄带应有按钮像素');
    });
  });

  testWidgets('锁定态工具栏收起时不绘制锁图标，且高度不变', (tester) async {
    await tester.runAsync(() async {
      LyricsRenderSpec locked({required bool visible}) => LyricsRenderSpec(
            style: style.copyWith(showNextLine: false, showTranslation: false),
            current: '当前这一句歌词',
            toolbarVisible: visible,
            toolbarActions: LyricsToolbarAction.defaultActions,
            locked: true,
          );

      final hidden = buildLyricsLayout(locked(visible: false), width: 900);
      final shown = buildLyricsLayout(locked(visible: true), width: 900);
      expect(hidden.buttons, hasLength(1), reason: '收起时仍保留锁按钮热区');
      expect(hidden.toolbarVisible, isFalse);
      expect(shown.toolbarVisible, isTrue);
      expect(hidden.height, closeTo(shown.height, 0.01), reason: '显隐不应改变面板高度');

      final rect = hidden.buttons.single.rect;
      final hiddenImg = await raster(hidden, LyricsBitmapLayer.full, 1.0);
      final shownImg = await raster(shown, LyricsBitmapLayer.full, 1.0);
      final w = hidden.width.round();

      int opaqueIn(ByteData data, int width, Rect r) {
        final bytes = data.buffer.asUint8List(data.offsetInBytes);
        var count = 0;
        for (var y = r.top.ceil(); y < r.bottom.floor(); y++) {
          for (var x = r.left.ceil(); x < r.right.floor(); x++) {
            if (bytes[(y * width + x) * 4 + 3] != 0) count++;
          }
        }
        return count;
      }

      expect(opaqueIn(hiddenImg, w, rect), 0, reason: '收起时不应绘制锁图标');
      expect(opaqueIn(shownImg, w, rect), greaterThan(0), reason: '展开时应绘制锁图标');
    });
  });

  testWidgets('超长句滚动裁剪不会裁掉工具栏按钮（save/restore 配平）', (tester) async {
    await tester.runAsync(() async {
      // 没有译文 + 超长句：走 `_paintColumn` 里 `sub == null` 的提前返回分支；
      // 该分支漏 restore 会把随后绘制的工具栏一起裁进当前句文字区域。
      final longLayout = buildLyricsLayout(
        LyricsRenderSpec(
          style: style.copyWith(showTranslation: false, showNextLine: false),
          current: '这是一句非常非常长的歌词，用来确保滚动裁剪矩形一定生效，'
              '否则工具栏被裁掉的问题根本复现不出来，所以还要再长一点再长一点',
          lineProgress: 0.5,
          textScroll: true,
          toolbarVisible: true,
          toolbarActions: const [LyricsToolbarAction.playPause],
        ),
        width: 280,
      );
      expect(longLayout.columns.single.clipRect, isNotNull);
      final image = await raster(longLayout, LyricsBitmapLayer.full, 1.0);
      final bytes = image.buffer.asUint8List(image.offsetInBytes);
      final w = longLayout.width.round();
      final rect = longLayout.buttons.single.rect;
      var painted = 0;
      for (var y = rect.top.ceil(); y < rect.bottom.floor(); y++) {
        for (var x = rect.left.ceil(); x < rect.right.floor(); x++) {
          if (bytes[(y * w + x) * 4 + 3] != 0) painted++;
        }
      }
      expect(painted, greaterThan(0), reason: '工具栏按钮应绘制在自身命中矩形内');
    });
  });
}
