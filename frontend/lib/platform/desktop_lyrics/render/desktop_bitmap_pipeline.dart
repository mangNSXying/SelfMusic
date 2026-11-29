import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:screen_retriever/screen_retriever.dart';

import '../lyrics_frame.dart';
import '../lyrics_style.dart';
import 'lyrics_render.dart';

/// 桌面端（Windows/Linux）共享的「Dart 出图 → 原生贴图」管线。
///
/// 三端样式代码收敛在 [lyrics_render.dart] 一份；本文件只负责桌面特有的
/// 两件事：
/// 1. **尺寸**：面板逻辑宽度 = 显示器可用宽度 × `widthPercent`，
///    物理像素 = 逻辑尺寸 × `scaleFactor`（避免 2x 屏发糊）；
/// 2. **传输节奏**：`toImage`/`toByteData` 是异步的，上一帧没转完就来新帧
///    时必须**丢弃旧帧、只保最新**（视频编码的丢帧策略），否则会积压出
///    越来越大的延迟。
///
/// 高亮模式决定重绘频率：整行高亮时进度不影响画面（只有换句要重绘），
/// 伪逐字时进度决定裁剪位置，需要持续重绘。
class DesktopLyricsBitmapPipeline {
  DesktopLyricsBitmapPipeline({
    required Future<void> Function(Uint8List rgba, int width, int height)
        present,
    this.onLayout,
  }) : _present = present;

  final Future<void> Function(Uint8List rgba, int width, int height) _present;

  /// 每次算出布局后回调（工具栏命中矩形要同步给原生做点击测试）。
  final void Function(LyricsLayout layout)? onLayout;

  /// 缓存的面板逻辑宽度 / 物理像素比（来自显示器信息，惰性刷新）。
  double? _logicalWidth;
  double _pixelRatio = 1.0;

  /// 正在转换的帧；新帧到来时覆盖（只保最新）。
  _PendingFrame? _pending;
  bool _working = false;

  /// 上次真正成功下发的画面指纹（用来跳过无意义重绘）。
  String? _lastSignature;

  /// 最近一次失败的错误（只记日志，不向上抛）。
  bool _disposed = false;

  /// 读取显示器尺寸与缩放。失败时退回 1920 × 1.0（宁可尺寸保守）。
  Future<void> _ensureDisplayInfo() async {
    if (_logicalWidth != null) return;
    try {
      final display = await screenRetriever.getPrimaryDisplay();
      final size = display.visibleSize ?? display.size;
      final scale = display.scaleFactor;
      _logicalWidth = size.width;
      _pixelRatio = scale == null ? 1.0 : scale.toDouble();
    } catch (e) {
      debugPrint('[desktop-lyrics] 读取显示器信息失败，按 1920×1.0：$e');
      _logicalWidth = 1920;
      _pixelRatio = 1.0;
    }
  }

  /// 显示器/缩放变化后调用，下次绘制重新取尺寸。
  void invalidateDisplayInfo() => _logicalWidth = null;

  /// 强制下一帧重绘（样式或高亮模式变化时用）。
  void invalidateFrame() => _lastSignature = null;

  /// 提交一帧。相同时自动跳过；转换期间的新帧会覆盖未完成的旧帧。
  Future<void> submit({
    required LyricsStyle style,
    required LyricsFrame frame,
    required bool toolbarVisible,
    required List<LyricsToolbarAction> toolbarActions,
    String? fontFamily,
  }) async {
    if (_disposed) return;
    await _ensureDisplayInfo();

    final width = (_logicalWidth ?? 1920) * style.widthPercent.clamp(0.3, 1.0);
    final karaoke = style.highlightMode == 1;

    final signature = _signatureOf(
      frame: frame,
      style: style,
      width: width,
      toolbarVisible: toolbarVisible,
      toolbarActions: toolbarActions,
      fontFamily: fontFamily,
      // 整行高亮时进度不影响画面，指纹里不带进度（否则每帧都重绘）。
      includeProgress: karaoke,
    );
    if (signature == _lastSignature) return;

    _pending = _PendingFrame(
      spec: LyricsRenderSpec(
        style: style,
        current: frame.current,
        translation: frame.translation,
        next: frame.next,
        nextTranslation: frame.nextTranslation,
        lineProgress: frame.lineProgress,
        playing: frame.playing,
        karaoke: karaoke,
        currentOnLeft: frame.currentOnLeft,
        fontFamily: fontFamily,
        toolbarVisible: toolbarVisible,
        toolbarActions: toolbarActions,
      ),
      logicalWidth: width,
      pixelRatio: _pixelRatio,
      signature: signature,
    );

    if (_working) return; // 正在转换：已覆盖 _pending，等它接下一轮。
    _working = true;
    try {
      while (_pending != null && !_disposed) {
        final job = _pending!;
        _pending = null;
        final ok = await _renderAndPresent(job);
        // 只有真正送达才记为「已画过」，失败要允许下轮重试。
        if (ok) _lastSignature = job.signature;
      }
    } finally {
      _working = false;
    }
  }

  Future<bool> _renderAndPresent(_PendingFrame job) async {
    try {
      final layout = buildLyricsLayout(job.spec, width: job.logicalWidth);
      onLayout?.call(layout);
      final data = await renderLyricsBitmap(layout, pixelRatio: job.pixelRatio);
      if (_disposed) return false;
      final widthPx =
          (job.logicalWidth * job.pixelRatio).round().clamp(1, 1 << 14);
      final heightPx =
          (layout.height * job.pixelRatio).round().clamp(1, 1 << 14);
      await _present(Uint8List.view(data.buffer), widthPx, heightPx);
      return true;
    } catch (e) {
      debugPrint('[desktop-lyrics] 位图渲染/下发失败（忽略）：$e');
      return false;
    }
  }

  void dispose() {
    _disposed = true;
    _pending = null;
  }

  /// 画面指纹：内容 + 影响显示的样式字段。
  static String _signatureOf({
    required LyricsFrame frame,
    required LyricsStyle style,
    required double width,
    required bool toolbarVisible,
    required List<LyricsToolbarAction> toolbarActions,
    required String? fontFamily,
    required bool includeProgress,
  }) {
    final b = StringBuffer()
      ..write(frame.current)
      ..write('\u0001')
      ..write(frame.translation ?? '')
      ..write('\u0001')
      ..write(frame.next ?? '')
      ..write('\u0001')
      ..write(frame.nextTranslation ?? '')
      ..write('\u0001')
      ..write(frame.playing)
      ..write('\u0001')
      ..write(frame.currentOnLeft)
      ..write('\u0001')
      ..write(width.round())
      ..write('\u0001')
      ..write(fontFamily ?? '')
      ..write('\u0001')
      ..write(toolbarVisible)
      ..write('\u0001')
      ..write(LyricsToolbarAction.encodeList(toolbarActions))
      ..write('\u0001')
      ..write(style.fontSize)
      ..write(',')
      ..write(style.fontWeight)
      ..write(',')
      ..write(style.textColor)
      ..write(',')
      ..write(style.inactiveColor)
      ..write(',')
      ..write(style.backgroundColor)
      ..write(',')
      ..write(style.opacity)
      ..write(',')
      ..write(style.backgroundRadius)
      ..write(',')
      ..write(style.backgroundPadding)
      ..write(',')
      ..write(style.strokeColor)
      ..write(',')
      ..write(style.strokeWidth)
      ..write(',')
      ..write(style.lineGap)
      ..write(',')
      ..write(style.translationScale)
      ..write(',')
      ..write(style.nextLineOpacity)
      ..write(',')
      ..write(style.showTranslation)
      ..write(',')
      ..write(style.showNextLine)
      ..write(',')
      ..write(style.highlightMode);
    if (includeProgress) {
      // 量化到 1/256，避免浮点抖动造成「每帧都不同」。
      b.write('\u0001');
      b.write((frame.lineProgress * 256).round());
    }
    return b.toString();
  }
}

class _PendingFrame {
  _PendingFrame({
    required this.spec,
    required this.logicalWidth,
    required this.pixelRatio,
    required this.signature,
  });

  final LyricsRenderSpec spec;
  final double logicalWidth;
  final double pixelRatio;
  final String signature;
}
