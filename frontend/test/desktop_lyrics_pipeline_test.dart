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

  group('伪逐字分层快速路径（CPU 占用回归）', () {
    // 这是本次优化的核心：行内进度变化**不能再触发光栅化与位图传输**，
    // 只允许一次轻量的 progress 调用。退化回去就会重现「播放时 CPU 拉满」。
    test('换句时出双图，行内进度只发 progress', () async {
      var layerCount = 0;
      var progressCount = 0;
      var singleCount = 0;
      final progresses = <double>[];

      final pipeline = DesktopLyricsBitmapPipeline(
        present: (rgba, w, h) async => singleCount++,
        presentLayers: (base, top, w, h, progress, bands, lw, lh) async =>
            layerCount++,
        updateProgress: (progress, bands) async {
          progressCount++;
          progresses.add(progress);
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
        presentLayers: (base, top, w, h, progress, bands, lw, lh) async =>
            layerCount++,
        updateProgress: (progress, bands) async {},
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

    test('整行模式仍走单图路径（不受分层优化影响）', () async {
      var layerCount = 0;
      var singleCount = 0;
      final pipeline = DesktopLyricsBitmapPipeline(
        present: (rgba, w, h) async => singleCount++,
        presentLayers: (base, top, w, h, progress, bands, lw, lh) async =>
            layerCount++,
        updateProgress: (progress, bands) async {},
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
}
