import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_frame.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_style.dart';
import 'package:selfmusic/platform/desktop_lyrics/render/desktop_bitmap_pipeline.dart';

/// 桌面位图管线的排队语义。
///
/// 关键不变量：**离散的用户操作（点锁定、切工具栏显隐）不能被紧随其后的
/// 进度帧覆盖**。这条规则一旦退化，现象是「点锁定点了没反应，得再点一次」，
/// 而单测很难从视觉上发现，所以在这里锁死。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  LyricsFrame frameWith(String current, {double progress = 0}) => LyricsFrame(
        current: current,
        lineProgress: progress,
        highlight: DesktopLyricHighlight.line,
      );

  const style = LyricsStyle(textColor: 0xFFFFFFFF, backgroundColor: 0x00000000);

  /// 伪逐字用的样式（highlightMode = 1）。
  const karaokeStyle = LyricsStyle(
    textColor: 0xFFFFFFFF,
    backgroundColor: 0x00000000,
    highlightMode: 1,
  );

  test('urgent 帧在忙碌期不会被后续普通帧覆盖', () async {
    final presented = <int>[];
    var gate = Completer<void>();

    final pipeline = DesktopLyricsBitmapPipeline(
      present: (rgba, w, h) async {
        presented.add(w);
        // 第一帧故意卡住，让后续 submit 落在「忙碌期」。
        if (presented.length == 1) await gate.future;
      },
    );

    // 第一帧开始转换并挂住。
    final first = pipeline.submit(
      style: style,
      frame: frameWith('第一句', progress: 0.1),
      toolbarVisible: false,
      toolbarActions: const [],
      fontFamily: null,
    );
    await Future<void>.delayed(Duration.zero);

    // 忙碌期间：先来一个用户操作（urgent），再来一个进度帧。
    final urgent = pipeline.submit(
      style: style,
      frame: frameWith('第一句', progress: 0.1),
      toolbarVisible: true,
      toolbarActions: const [LyricsToolbarAction.lock],
      fontFamily: null,
      locked: true,
      urgent: true,
    );
    final progress = pipeline.submit(
      style: style,
      frame: frameWith('第一句', progress: 0.2),
      toolbarVisible: true,
      toolbarActions: const [LyricsToolbarAction.lock],
      fontFamily: null,
      locked: true,
    );

    gate.complete();
    await Future.wait([first, urgent, progress]);
    await Future<void>.delayed(Duration.zero);

    // 三帧都应落地：普通帧覆盖普通帧，但 urgent 不能被吞。
    expect(presented.length, 3,
        reason: 'urgent 帧被进度帧覆盖了：锁定图标将永远不显示');
    pipeline.dispose();
  });

  test('普通帧仍然只保最新（进度帧不需要全部画）', () async {
    final presented = <int>[];
    var gate = Completer<void>();

    final pipeline = DesktopLyricsBitmapPipeline(
      present: (rgba, w, h) async {
        presented.add(w);
        if (presented.length == 1) await gate.future;
      },
    );

    final first = pipeline.submit(
      style: style,
      frame: frameWith('第一句', progress: 0.1),
      toolbarVisible: false,
      toolbarActions: const [],
      fontFamily: null,
    );
    await Future<void>.delayed(Duration.zero);

    for (var i = 2; i <= 6; i++) {
      pipeline.submit(
        style: style,
        frame: frameWith('第一句', progress: i / 10),
        toolbarVisible: false,
        toolbarActions: const [],
        fontFamily: null,
      );
    }

    gate.complete();
    await first;
    await Future<void>.delayed(Duration.zero);

    // 首帧 + 忙碌期最后一帧 = 2，中间的被丢弃是设计意图。
    expect(presented.length, 2);
    pipeline.dispose();
  });

  test('refreshHitTest 只同步命中矩形，不触发位图渲染', () async {
    var layoutCalls = 0;
    var presentCalls = 0;
    final pipeline = DesktopLyricsBitmapPipeline(
      present: (rgba, w, h) async => presentCalls++,
      onLayout: (layout) => layoutCalls++,
    );

    await pipeline.refreshHitTest(
      style: style,
      frame: frameWith('第一句'),
      toolbarVisible: true,
      actions: const [LyricsToolbarAction.lock],
      fontFamily: null,
      locked: true,
    );

    expect(layoutCalls, 1);
    expect(presentCalls, 0, reason: '只同步命中区，不应光栅化/传输位图');
    pipeline.dispose();
  });

  test('工具栏独立图层：签名未变时只发可见性，不重传像素', () async {
    final calls = <({bool visible, bool hasPixels})>[];
    final pipeline = DesktopLyricsBitmapPipeline(
      present: (rgba, w, h) async {},
      presentToolbar: (rgba, w, h, visible) async {
        calls.add((visible: visible, hasPixels: rgba != null));
      },
    );

    const toolbarStyle =
        LyricsStyle(textColor: 0xFFFFFFFF, backgroundColor: 0x00000000);
    Future<void> send({required bool visible, bool locked = false}) =>
        pipeline.submitToolbar(
          style: toolbarStyle,
          playing: false,
          actions: const [LyricsToolbarAction.lock],
          locked: locked,
          visible: visible,
        );

    await send(visible: true);
    expect(calls, hasLength(1));
    expect(calls.last.hasPixels, isTrue, reason: '首次显示需要下发窄带像素');

    await send(visible: true);
    expect(calls, hasLength(2));
    expect(calls.last.hasPixels, isFalse, reason: '签名未变时只发可见性');

    await send(visible: false);
    expect(calls.last.visible, isFalse);
    expect(calls.last.hasPixels, isFalse);

    // 锁定态改变图标 → 需要重新下发窄带。
    await send(visible: true, locked: true);
    expect(calls.last.hasPixels, isTrue, reason: '图标状态变化必须重发窄带');

    pipeline.dispose();
  });

  group('伪逐字分层快速路径（CPU 占用回归）', () {
    // 这是本次优化的核心：行内进度变化**不能再触发光栅化与位图传输**，
    // 只允许一次轻量的 progress 调用。退化回去就会重现「播放时 CPU 拉满」。
    test('换句时出双图，行内进度只发 progress', () async {
      var layerCount = 0;
      var progressCount = 0;
      var singleCount = 0;
      final progresses = <double>[];

      // 原生只吃 `splitX`，测试把它折回 0..1 的进度便于断言。
      double progressOf(List<dynamic> bands) {
        if (bands.isEmpty) return 0;
        final b = bands.first;
        if (b.textWidth == 0) return 0;
        return (b.splitX - b.textLeft) / b.textWidth;
      }

      final pipeline = DesktopLyricsBitmapPipeline(
        present: (rgba, w, h) async => singleCount++,
        presentLayers: (base, top, w, h, bands, lw, lh) async => layerCount++,
        updateProgress: (bands) async {
          progressCount++;
          progresses.add(progressOf(bands));
        },
      );

      // 第一帧：换句 → 必须出双图。
      await pipeline.submit(
        style: karaokeStyle,
        frame: frameWith('第一句', progress: 0.0),
        toolbarVisible: false,
        toolbarActions: const [],
        fontFamily: null,
      );
      expect(layerCount, 1, reason: '换句应触发一次分层下发');
      expect(singleCount, 0, reason: '伪逐字不应走单图路径');

      // 后续 10 帧：只有进度变化 → 只发 progress。
      for (var i = 1; i <= 10; i++) {
        await pipeline.submit(
          style: karaokeStyle,
          frame: frameWith('第一句', progress: i / 20),
          toolbarVisible: false,
          toolbarActions: const [],
          fontFamily: null,
        );
      }
      expect(layerCount, 1, reason: '行内进度不应再出图（这正是 CPU 高的原因）');
      expect(progressCount, 10, reason: '每帧应只有一次轻量 progress 调用');
      expect(singleCount, 0);
      expect(progresses.last, closeTo(0.5, 1e-9));

      // 换句：内容变了 → 再出一次双图。
      await pipeline.submit(
        style: karaokeStyle,
        frame: frameWith('第二句', progress: 0.0),
        toolbarVisible: false,
        toolbarActions: const [],
        fontFamily: null,
      );
      expect(layerCount, 2, reason: '换句必须重新出图');

      pipeline.dispose();
    });

    test('样式变化会让分层缓存失效，必须重新出图', () async {
      var layerCount = 0;
      final pipeline = DesktopLyricsBitmapPipeline(
        present: (rgba, w, h) async {},
        presentLayers: (base, top, w, h, bands, lw, lh) async => layerCount++,
        updateProgress: (bands) async {},
      );

      await pipeline.submit(
        style: karaokeStyle,
        frame: frameWith('第一句', progress: 0.1),
        toolbarVisible: false,
        toolbarActions: const [],
        fontFamily: null,
      );
      expect(layerCount, 1);

      // 字号变了：缓存的两张图作废。
      await pipeline.submit(
        style: karaokeStyle.copyWith(fontSize: 60),
        frame: frameWith('第一句', progress: 0.2),
        toolbarVisible: false,
        toolbarActions: const [],
        fontFamily: null,
      );
      expect(layerCount, 2, reason: '样式变化必须重新出图');
      pipeline.dispose();
    });

    test('进度更新单飞：忙碌期间只保留最新值（防止平台线程积压）', () async {
      var progressCount = 0;
      final sent = <double>[];
      final gate = Completer<void>();

      final pipeline = DesktopLyricsBitmapPipeline(
        present: (rgba, w, h) async {},
        presentLayers: (base, top, w, h, bands, lw, lh) async {},
        updateProgress: (bands) async {
          progressCount++;
          if (bands.isEmpty) {
            sent.add(0);
          } else {
            final b = bands.first;
            sent.add(b.textWidth == 0 ? 0 : (b.splitX - b.textLeft) / b.textWidth);
          }
          // 第一条故意卡住，模拟原生单帧耗时超过刷新间隔。
          if (progressCount == 1) await gate.future;
        },
      );

      // 先建立分层缓存（换句 → 出双图）。
      await pipeline.submit(
        style: karaokeStyle,
        frame: frameWith('第一句', progress: 0.0),
        toolbarVisible: false,
        toolbarActions: const [],
        fontFamily: null,
      );

      // 连续 10 次进度更新：第一条在途，其余只保留最新。
      for (var i = 1; i <= 10; i++) {
        unawaited(pipeline.submit(
          style: karaokeStyle,
          frame: frameWith('第一句', progress: i / 20),
          toolbarVisible: false,
          toolbarActions: const [],
          fontFamily: null,
        ));
      }
      await Future<void>.delayed(Duration.zero);
      expect(progressCount, 1, reason: '第一条应在途，其余只覆盖待发值');

      gate.complete();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(progressCount, 2, reason: '在途期间的多条进度应合并成一条');
      expect(sent.last, closeTo(0.5, 1e-9), reason: '补发的必须是最新进度');
      pipeline.dispose();
    });

    test('整行模式仍走单图路径（不受分层优化影响）', () async {
      var layerCount = 0;
      var singleCount = 0;
      final pipeline = DesktopLyricsBitmapPipeline(
        present: (rgba, w, h) async => singleCount++,
        presentLayers: (base, top, w, h, bands, lw, lh) async => layerCount++,
        updateProgress: (bands) async {},
      );

      await pipeline.submit(
        style: style, // highlightMode = 0
        frame: frameWith('第一句', progress: 0.1),
        toolbarVisible: false,
        toolbarActions: const [],
        fontFamily: null,
      );
      expect(singleCount, 1);
      expect(layerCount, 0);
      pipeline.dispose();
    });
  });

  group('超长句宽条带', () {
    const longLine =
        '这是一句非常非常长的歌词用来触发横向滚动并验证宽条带镜头只更新数值而不重传像素'
        '这是一句非常非常长的歌词用来触发横向滚动并验证宽条带镜头只更新数值而不重传像素'
        '这是一句非常非常长的歌词用来触发横向滚动并验证宽条带镜头只更新数值而不重传像素';

    test('整行高亮：首帧出宽条带，行内进度只发镜头偏移', () async {
      var scrollLayers = 0;
      var singleCount = 0;
      final offsets = <double>[];
      final pipeline = DesktopLyricsBitmapPipeline(
        present: (rgba, w, h) async => singleCount++,
        presentScrollingLayers: (layers) async {
          scrollLayers++;
          offsets.add(layers.scrollLeft);
          expect(layers.scrollBase, isNotEmpty);
          expect(layers.stripWidth, greaterThan(layers.width),
              reason: '整句条带应比窗口视口宽');
          expect(layers.bands, isEmpty, reason: '整行高亮没有 top 裁剪带');
        },
        updateScrollingProgress: (progress) async {
          offsets.add(progress.scrollLeft);
          expect(progress.bands, isEmpty);
        },
      );

      await pipeline.submit(
        style: style,
        frame: frameWith(longLine, progress: 0),
        toolbarVisible: false,
        toolbarActions: const [],
        fontFamily: null,
      );
      expect(scrollLayers, 1);
      expect(singleCount, 0, reason: '超长句应走固定底图 + 宽条带');

      for (var i = 1; i <= 5; i++) {
        await pipeline.submit(
          style: style,
          frame: frameWith(longLine, progress: i / 10),
          toolbarVisible: false,
          toolbarActions: const [],
          fontFamily: null,
        );
      }
      expect(scrollLayers, 1, reason: '行内进度不能重传宽条带');
      expect(offsets, hasLength(6));
      for (var i = 1; i < offsets.length; i++) {
        expect(offsets[i], greaterThan(offsets[i - 1]),
            reason: '镜头偏移应随进度单调增加');
      }
      pipeline.dispose();
    });

    test('逐字高亮：进度更新同时携带递增的高亮分界', () async {
      var scrollLayers = 0;
      final splits = <double>[];
      final pipeline = DesktopLyricsBitmapPipeline(
        present: (rgba, w, h) async {},
        presentScrollingLayers: (layers) async {
          scrollLayers++;
          expect(layers.bands, hasLength(1));
          splits.add(layers.bands.single.splitX);
        },
        updateScrollingProgress: (progress) async {
          expect(progress.bands, hasLength(1));
          splits.add(progress.bands.single.splitX);
        },
      );

      await pipeline.submit(
        style: karaokeStyle,
        frame: frameWith(longLine, progress: 0),
        toolbarVisible: false,
        toolbarActions: const [],
        fontFamily: null,
      );
      for (var i = 1; i <= 3; i++) {
        await pipeline.submit(
          style: karaokeStyle,
          frame: frameWith(longLine, progress: i / 4),
          toolbarVisible: false,
          toolbarActions: const [],
          fontFamily: null,
        );
      }
      expect(scrollLayers, 1);
      expect(splits, hasLength(4));
      for (var i = 1; i < splits.length; i++) {
        expect(splits[i], greaterThan(splits[i - 1]));
      }
      pipeline.dispose();
    });

    test('短句仍走单图路径，不受宽条带影响', () async {
      var scrollLayers = 0;
      var singleCount = 0;
      final pipeline = DesktopLyricsBitmapPipeline(
        present: (rgba, w, h) async => singleCount++,
        presentScrollingLayers: (layers) async => scrollLayers++,
        updateScrollingProgress: (progress) async {},
      );
      await pipeline.submit(
        style: style,
        frame: frameWith('短句', progress: 0.2),
        toolbarVisible: false,
        toolbarActions: const [],
        fontFamily: null,
      );
      expect(singleCount, 1);
      expect(scrollLayers, 0);
      pipeline.dispose();
    });

    test('滚动状态变化上报：整行模式据此决定是否持续推进度帧', () async {
      final active = <bool>[];
      final pipeline = DesktopLyricsBitmapPipeline(
        present: (rgba, w, h) async {},
        presentScrollingLayers: (layers) async {},
        updateScrollingProgress: (progress) async {},
        onScrollActive: active.add,
      );
      Future<void> submit(String text) => pipeline.submit(
            style: style,
            frame: frameWith(text, progress: 0.3),
            toolbarVisible: false,
            toolbarActions: const [],
            fontFamily: null,
          );

      await submit(longLine);
      await submit('短句');
      await submit(longLine);
      expect(active, [true, false, true],
          reason: '镜头启停变化应通知主引擎，且不因连续长句重复上报');
      pipeline.dispose();
    });

    test('逐字滚动句的译文仍留在固定视口并按行进度高亮', () async {
      final fixedSplits = <double>[];
      final pipeline = DesktopLyricsBitmapPipeline(
        present: (rgba, w, h) async {},
        presentScrollingLayers: (layers) async {
          expect(layers.fixedBands, hasLength(1));
          fixedSplits.add(layers.fixedBands.single.splitX);
        },
        updateScrollingProgress: (progress) async {
          expect(progress.fixedBands, hasLength(1));
          fixedSplits.add(progress.fixedBands.single.splitX);
        },
      );
      Future<void> submit(double p) => pipeline.submit(
            style: karaokeStyle,
            frame: LyricsFrame(
              current: longLine,
              translation: '这是一句不跟着滚动的长译文',
              lineProgress: p,
              highlight: DesktopLyricHighlight.karaoke,
            ),
            toolbarVisible: false,
            toolbarActions: const [],
            fontFamily: null,
          );

      await submit(0.1);
      await submit(0.6);
      expect(fixedSplits, hasLength(2));
      expect(fixedSplits[1], greaterThan(fixedSplits[0]),
          reason: '译文高亮分界应随进度前进，不能卡在未唱色');
      pipeline.dispose();
    });
  });
}
