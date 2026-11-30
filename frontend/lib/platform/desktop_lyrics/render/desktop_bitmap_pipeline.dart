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
/// ## 伪逐字的传输优化
///
/// 伪逐字模式行内进度只改变「已唱段裁剪到哪里」，文字/排版/颜色都没变。
/// 若每帧重传整块位图，2x 屏下约 2.5MB/帧 × 30fps，CPU 会被光栅化与
/// GPU→CPU 回读吃满（改造前原生画字没有这笔开销，所以曾「不卡」）。
///
/// 因此这里分两条路：
/// - **内容变化**（换句/样式/工具栏/锁定）→ 光栅化 base + top 两张并下发；
/// - **纯进度变化** → 只把 `progress` 与已唱带几何发给原生，由它按缓存
///   的两张图合成。传输量从 MB 级降到几十字节。
class DesktopLyricsBitmapPipeline {
  DesktopLyricsBitmapPipeline({
    required Future<void> Function(Uint8List rgba, int width, int height)
        present,
    Future<void> Function(
      Uint8List base,
      Uint8List top,
      int width,
      int height,
      double progress,
      List<LyricsCaughtBand> bands,
      double logicalWidth,
      double logicalHeight,
    )? presentLayers,
    Future<void> Function(double progress, List<LyricsCaughtBand> bands)?
        updateProgress,
    this.onLayout,
  })  : _present = present,
        _presentLayers = presentLayers,
        _updateProgress = updateProgress;

  final Future<void> Function(Uint8List rgba, int width, int height) _present;

  /// 分层下发（base + top 两张预乘 RGBA）。
  ///
  /// [bands] 是已唱带几何：原生首次合成就要用它，不能等后续进度帧再补，
  /// 否则会先闪一帧「全未唱」。
  ///
  /// [logicalWidth] / [logicalHeight] 是面板的**逻辑尺寸**：原生用它把
  /// 鼠标坐标换算到与 [bands] 同一坐标系。不要让原生用 DPI 反推——窗口
  /// DPI 与 Dart 的 `pixelRatio` 来源不同，可能差一两个像素，工具栏在
  /// 面板顶部，这点误差会被放大成「点不准」。
  final Future<void> Function(
    Uint8List base,
    Uint8List top,
    int width,
    int height,
    double progress,
    List<LyricsCaughtBand> bands,
    double logicalWidth,
    double logicalHeight,
  )? _presentLayers;

  /// 纯进度更新：原生用缓存的两张图按 [progress] 合成。
  final Future<void> Function(double progress, List<LyricsCaughtBand> bands)?
      _updateProgress;

  /// 下次内容重绘一定走完整光栅化（分层图缓存失效）。
  bool _layersDirty = true;

  /// 上次真正下发的已唱带（进度更新要复用，避免重复排版）。
  List<LyricsCaughtBand> _caughtBands = const [];

  /// 上次分层下发时的帧（判定「是否只有进度变化」）。
  LyricsFrame? _lastLayerFrame;

  /// 上次分层下发时的样式侧参数（同上判定用）。
  LyricsStyle? _layerStyle;
  bool _layerToolbarVisible = false;
  String? _layerFontFamily;
  bool _layerLocked = false;
  List<LyricsToolbarAction> _layerActions = const [];

  /// 样式侧参数是否与上次分层下发一致（不比较进度）。
  bool _layerStyleMatches(
    LyricsStyle style,
    bool toolbarVisible,
    List<LyricsToolbarAction> actions,
    String? fontFamily,
    bool locked,
  ) {
    final last = _layerStyle;
    if (last == null) return false;
    return locked == _layerLocked &&
        toolbarVisible == _layerToolbarVisible &&
        fontFamily == _layerFontFamily &&
        last.fontSize == style.fontSize &&
        last.fontWeight == style.fontWeight &&
        last.textColor == style.textColor &&
        last.inactiveColor == style.inactiveColor &&
        last.backgroundColor == style.backgroundColor &&
        last.opacity == style.opacity &&
        last.backgroundRadius == style.backgroundRadius &&
        last.backgroundPadding == style.backgroundPadding &&
        last.strokeColor == style.strokeColor &&
        last.strokeWidth == style.strokeWidth &&
        last.widthPercent == style.widthPercent &&
        last.highlightMode == style.highlightMode &&
        last.showTranslation == style.showTranslation &&
        last.showNextLine == style.showNextLine &&
        last.lineGap == style.lineGap &&
        last.translationScale == style.translationScale &&
        last.nextLineOpacity == style.nextLineOpacity &&
        last.currentSide == style.currentSide &&
        LyricsToolbarAction.encodeList(actions) ==
            LyricsToolbarAction.encodeList(_layerActions);
  }

  /// 每次算出布局后回调（工具栏命中矩形要同步给原生做点击测试）。
  final void Function(LyricsLayout layout)? onLayout;

  /// 缓存的面板逻辑宽度 / 物理像素比（来自显示器信息，惰性刷新）。
  double? _logicalWidth;
  double _pixelRatio = 1.0;

  /// 正在转换的帧；新帧到来时覆盖（只保最新）。
  _PendingFrame? _pending;

  /// 被普通帧覆盖时暂存的「用户操作帧」（priority）。
  ///
  /// 只保最新对**歌词进度**是对的（旧的没必要画），但对**离散操作**
  /// （点锁定、切开关）是错的：那次重绘承载的是图标状态变化，一旦被
  /// 紧随其后的进度帧覆盖就永远不显示——表现就是「点锁定点了没反应，
  /// 得再点一次」。所以这里单独留一格。
  _PendingFrame? _pendingUrgent;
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
  ///
  /// 同时让分层缓存失效：样式变了，缓存在原生的 base/top 两张图就不能再用。
  void invalidateFrame() {
    _lastSignature = null;
    _layersDirty = true;
  }

  /// 提交一帧。相同时自动跳过；转换期间的新帧会覆盖未完成的旧帧。
  ///
  /// [urgent] 用于**离散的用户操作**（点锁定、切开关等）：这类重绘不能被
  /// 紧随其后的进度帧覆盖掉，否则图标状态变化永远不显示。
  Future<void> submit({
    required LyricsStyle style,
    required LyricsFrame frame,
    required bool toolbarVisible,
    required List<LyricsToolbarAction> toolbarActions,
    String? fontFamily,
    bool locked = false,
    bool urgent = false,
  }) async {
    if (_disposed) return;
    await _ensureDisplayInfo();

    final width = (_logicalWidth ?? 1920) * style.widthPercent.clamp(0.3, 1.0);
    final karaoke = style.highlightMode == 1;

    // ── 伪逐字快速路径 ──
    //
    // 只要「除进度外的一切」都没变，就说明文字/排版/工具栏/锁定态全都没动，
    // 画面差异仅在于已唱段裁到哪里。此时只把 progress 发给原生，让它按
    // 缓存的两张图合成，完全跳过光栅化与位图传输。
    //
    // urgent / 分层缓存失效 / 未接入分层回调时一律走完整路径。
    if (karaoke &&
        !urgent &&
        !_layersDirty &&
        _presentLayers != null &&
        _updateProgress != null &&
        _lastLayerFrame != null &&
        _lastLayerFrame!.sameAs(frame, ignoreProgress: true) &&
        _layerStyleMatches(style, toolbarVisible, toolbarActions, fontFamily,
            locked)) {
      final progress = frame.lineProgress.clamp(0.0, 1.0);
      try {
        await _updateProgress(progress, _caughtBands);
      } catch (e) {
        debugPrint('[desktop-lyrics] 进度更新失败（忽略）：$e');
      }
      return;
    }

    final signature = _signatureOf(
      frame: frame,
      style: style,
      width: width,
      toolbarVisible: toolbarVisible,
      toolbarActions: toolbarActions,
      fontFamily: fontFamily,
      locked: locked,
      // 伪逐字下进度不参与内容指纹（走上面的快速路径），
      // 整行高亮下进度同样不影响画面。
      includeProgress: false,
    );
    // 用户操作帧**不参与去重**：它的签名可能与被随后进度帧覆盖的
    // `_lastSignature` 撞车，从而被误判成「已画过」而跳过。
    if (!urgent && signature == _lastSignature) return;

    final pending = _PendingFrame(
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
        locked: locked,
      ),
      logicalWidth: width,
      pixelRatio: _pixelRatio,
      signature: signature,
      frame: frame,
      // 伪逐字且接入分层时走双图下发。
      layered: karaoke && _presentLayers != null,
    );

    if (urgent) {
      _pendingUrgent = pending;
    } else {
      _pending = pending;
    }

    if (_working) return; // 正在转换：已覆盖 _pending，等它接下一轮。
    _working = true;
    try {
      while (!_disposed) {
        // 用户操作优先；没有就退回「只保最新」的进度帧。
        // 注意只取走要画的那一格：另一格是排队中的新帧，不能连带丢弃。
        _PendingFrame? job;
        if (_pendingUrgent != null) {
          job = _pendingUrgent;
          _pendingUrgent = null;
        } else if (_pending != null) {
          job = _pending;
          _pending = null;
        }
        if (job == null) break;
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
      final widthPx =
          (job.logicalWidth * job.pixelRatio).round().clamp(1, 1 << 14);
      final heightPx =
          (layout.height * job.pixelRatio).round().clamp(1, 1 << 14);
      final presentLayers = _presentLayers;

      if (job.layered && presentLayers != null) {
        final layers =
            await renderLyricsBitmapLayers(layout, pixelRatio: job.pixelRatio);
        if (_disposed) return false;
        await presentLayers(
          Uint8List.view(layers.base.buffer),
          Uint8List.view(layers.top.buffer),
          widthPx,
          heightPx,
          job.spec.lineProgress.clamp(0.0, 1.0),
          layout.caughtBands,
          layout.width,
          layout.height,
        );
        // 记住这次的帧与样式侧参数：之后行内进度变化就能走快速路径。
        _lastLayerFrame = job.frame;
        _layerStyle = job.spec.style;
        _layerToolbarVisible = job.spec.toolbarVisible;
        _layerFontFamily = job.spec.fontFamily;
        _layerLocked = job.spec.locked;
        _layerActions = job.spec.toolbarActions;
        _caughtBands = layout.caughtBands;
        _layersDirty = false;
        return true;
      }

      final data = await renderLyricsBitmap(layout, pixelRatio: job.pixelRatio);
      if (_disposed) return false;
      await _present(Uint8List.view(data.buffer), widthPx, heightPx);
      // 单图路径下分层缓存失效：下次若切到伪逐字必须重新出双图。
      _layersDirty = true;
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
    required bool locked,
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
      ..write(locked)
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
    required this.frame,
    this.layered = false,
  });

  final LyricsRenderSpec spec;
  final double logicalWidth;
  final double pixelRatio;
  final String signature;

  /// 原始帧：分层成功后要记下来，供后续「只有进度变化」的判定。
  final LyricsFrame frame;

  /// 是否走 base + top 双图下发（伪逐字 + 平台已接入分层）。
  final bool layered;
}
