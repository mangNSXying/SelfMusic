import 'dart:async';
import 'dart:ui' show Color;

import 'package:flutter/foundation.dart';
import 'package:screen_retriever/screen_retriever.dart';

import '../lyrics_frame.dart';
import '../lyrics_style.dart';
import 'lyrics_render.dart';

/// 一次超长句分层下发：固定底图 + 正文宽条带 + 首帧镜头几何。
///
/// 全部像素都是预乘 RGBA、物理像素；dest / scrollLeft / bands 是逻辑像素。
class LyricsScrollingLayers {
  const LyricsScrollingLayers({
    required this.base,
    required this.top,
    required this.width,
    required this.height,
    required this.scrollBase,
    required this.scrollTop,
    required this.stripWidth,
    required this.stripHeight,
    required this.destLeft,
    required this.destTop,
    required this.destWidth,
    required this.destHeight,
    required this.scrollLeft,
    required this.bands,
    required this.fixedBands,
    required this.logicalWidth,
    required this.logicalHeight,
  });

  final Uint8List base;

  /// 固定内容的已唱覆盖层（视口尺寸）：当前滚动栏的译文等不滚动部分。
  final Uint8List top;
  final int width;
  final int height;
  final Uint8List scrollBase;
  final Uint8List scrollTop;
  final int stripWidth;
  final int stripHeight;
  final double destLeft;
  final double destTop;
  final double destWidth;
  final double destHeight;

  /// 条带本地 x：从这一列开始取样到 dest 宽度。已包含左右字形余量。
  final double scrollLeft;

  /// 滚动条带的已唱带（条带本地坐标）。
  final List<LyricsCaughtBand> bands;

  /// 固定视口 top 的已唱带（面板坐标）。
  final List<LyricsCaughtBand> fixedBands;
  final double logicalWidth;
  final double logicalHeight;
}

/// 只改进度时发给原生的镜头偏移与高亮分界（逻辑像素，条带本地坐标）。
class LyricsScrollingProgress {
  const LyricsScrollingProgress({
    required this.scrollLeft,
    required this.bands,
    required this.fixedBands,
  });

  final double scrollLeft;
  final List<LyricsCaughtBand> bands;
  final List<LyricsCaughtBand> fixedBands;
}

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
      List<LyricsCaughtBand> bands,
      double logicalWidth,
      double logicalHeight,
    )? presentLayers,
    Future<void> Function(List<LyricsCaughtBand> bands)? updateProgress,
    Future<void> Function(
      Uint8List?
          rgba, int width, int height, bool visible)?
        presentToolbar,
    Future<void> Function(LyricsScrollingLayers layers)?
        presentScrollingLayers,
    Future<void> Function(LyricsScrollingProgress progress)?
        updateScrollingProgress,
    this.onScrollActive,
    this.onLayout,
    this.showPositionButton = false,
  })  : _present = present,
        _presentLayers = presentLayers,
        _updateProgress = updateProgress,
        _presentToolbar = presentToolbar,
        _presentScrollingLayers = presentScrollingLayers,
        _updateScrollingProgress = updateScrollingProgress;

  /// 桌面窗口级平台显示常驻的「窗口位置」按钮；Android 独立引擎不显示。
  final bool showPositionButton;

  final Future<void> Function(Uint8List rgba, int width, int height) _present;

  /// 分层下发（base + top 两张预乘 RGBA）。
  ///
  /// [bands] 是已唱带几何：原生首次合成就要用它，不能等后续进度帧再补，
  /// 否则会先闪一帧「全未唱」。每条带已带 `splitX`（本帧的绝对分界）。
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
    List<LyricsCaughtBand> bands,
    double logicalWidth,
    double logicalHeight,
  )? _presentLayers;

  /// 纯进度更新：原生用缓存的两张图按 [bands] 里的 `splitX` 合成。
  final Future<void> Function(List<LyricsCaughtBand> bands)? _updateProgress;

  /// 工具栏独立图层（窄带）。`rgba == null` 表示沿用原生缓存，仅改可见性。
  final Future<void> Function(
          Uint8List? rgba, int width, int height, bool visible)?
      _presentToolbar;

  /// 超长句宽条带下发：固定底图 + 可横向取样的正文条带。
  final Future<void> Function(LyricsScrollingLayers layers)?
      _presentScrollingLayers;

  /// 超长句纯进度更新：原生用缓存的条带按新镜头偏移/高亮分界重新合成。
  final Future<void> Function(LyricsScrollingProgress progress)?
      _updateScrollingProgress;

  /// 上次下发工具栏图片时的签名（动作/锁定/播放/颜色/尺寸）。
  String? _toolbarSignature;
  bool _toolbarPixelsReady = false;

  /// 下次内容重绘一定走完整光栅化（分层图缓存失效）。
  bool _layersDirty = true;

  /// 当前分层缓存是否属于「超长句宽条带」路径；是的话进度帧只发镜头。
  LyricsScrollStripGeometry? _scrollGeometry;

  /// 上次真正下发的已唱带（进度更新要复用，避免重复排版）。
  List<LyricsCaughtBand> _caughtBands = const [];

  /// 上次分层下发时的帧（判定「是否只有进度变化」）。
  LyricsFrame? _lastLayerFrame;

  /// 上次分层下发时的样式侧参数（同上判定用）。
  LyricsStyle? _layerStyle;
  String? _layerFontFamily;
  List<LyricsToolbarAction> _layerActions = const [];

  /// 内容侧参数是否与上次分层下发一致（不比较进度）。
  ///
  /// 工具栏显隐 / 锁定 / 播放态不再影响歌词内容像素（工具栏已独立成层），
  /// 所以这里不比较它们；动作列表仍要比较——它决定是否预留工具栏高度。
  bool _layerStyleMatches(
    LyricsStyle style,
    List<LyricsToolbarAction> actions,
    String? fontFamily,
  ) {
    final last = _layerStyle;
    if (last == null) return false;
    return fontFamily == _layerFontFamily &&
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

  /// 当前句是否正由宽条带镜头驱动（变化时回调）。
  ///
  /// 整行高亮模式下，主引擎默认忽略纯进度；收到 true 后才会继续推帧，
  /// 让整行模式下的超长句也能随进度滚动。false 表示当前句不滚动。
  final void Function(bool active)? onScrollActive;

  bool? _reportedScrollActive;

  void _reportScrollActive(bool active) {
    if (_reportedScrollActive == active) return;
    _reportedScrollActive = active;
    onScrollActive?.call(active);
  }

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
    // 分层缓存要重建，尚未发出的旧进度作废（否则会按旧已唱带合成新图）。
    _pendingProgressFrame = null;
    _pendingScrollFrame = null;
    _scrollGeometry = null;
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
    bool positionMenuOpen = false,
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
    // 自绘桌面端的快速路径：只要「除进度外的一切」都没变，画面差异就只
    // 在于镜头偏移/已唱分界。此时只把数值发给原生，完全跳过光栅化与位图
    // 传输。超长句优先走宽条带；普通伪逐字继续走 base/top 裁剪。
    final cacheMatches = !_layersDirty &&
        _lastLayerFrame != null &&
        _lastLayerFrame!.sameAs(frame,
            ignoreProgress: true, ignorePlaying: true) &&
        _layerStyleMatches(style, toolbarActions, fontFamily);
    if (!urgent && cacheMatches) {
      if (_scrollGeometry != null && _updateScrollingProgress != null) {
        // **单飞**：原生 updateProgress 在平台线程同步做整图拷贝/合成/贴图。
        // 只保留最新进度，等上一条回包后再补发，避免通道消息无界积压。
        _enqueueScrollingProgress(frame);
        return;
      }
      if (karaoke &&
          _presentLayers != null &&
          _updateProgress != null) {
        _enqueueProgress(frame, _caughtBands);
        return;
      }
    }

    final signature = _signatureOf(
      frame: frame,
      style: style,
      width: width,
      toolbarActions: toolbarActions,
      fontFamily: fontFamily,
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
        charProgress: frame.charProgress,
        perChar: frame.perChar,
        playing: frame.playing,
        karaoke: karaoke,
        textScroll: true,
        currentOnLeft: frame.currentOnLeft,
        fontFamily: fontFamily,
        toolbarVisible: toolbarVisible,
        toolbarActions: toolbarActions,
        locked: locked,
        showPositionButton: showPositionButton,
        positionMenuOpen: positionMenuOpen,
      ),
      logicalWidth: width,
      pixelRatio: _pixelRatio,
      signature: signature,
      frame: frame,
      // 伪逐字且接入分层时走双图下发。
      layered: karaoke && _presentLayers != null,
    );

    // 新的内容帧会重建缓存：此前尚未发出的旧进度必须丢弃，
    // 否则它会在新图落地后按旧几何/旧分界合成，出现一瞬间的错误画面。
    _pendingProgressFrame = null;
    _pendingScrollFrame = null;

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

  /// 只刷新工具栏图层（显隐 / 锁定 / 播放图标变化）。
  ///
  /// 工具栏是独立窄带：图片签名未变时只发一条几十字节的可见性消息；
  /// 需要重画时也只传 KB 级小图，完全不动整块歌词位图。
  Future<void> submitToolbar({
    required LyricsStyle style,
    required bool playing,
    required List<LyricsToolbarAction> actions,
    required bool locked,
    required bool visible,
    bool positionMenuOpen = false,
  }) async {
    if (_disposed) return;
    final present = _presentToolbar;
    if (present == null) return;
    await _ensureDisplayInfo();
    final width = (_logicalWidth ?? 1920) * style.widthPercent.clamp(0.3, 1.0);
    // 锁定态只保留锁按钮（与歌词布局同一规则）。
    final effectiveActions = locked
        ? const [LyricsToolbarAction.lock]
        : (showPositionButton
            ? LyricsToolbarAction.withPositionButton(actions)
            : actions);
    final menuOpen = positionMenuOpen && !locked;
    final signature =
        '${LyricsToolbarAction.encodeList(effectiveActions)}\u0001'
        '$locked\u0001$playing\u0001${style.textColor}\u0001'
        '${width.round()}\u0001$_pixelRatio\u0001$menuOpen';

    Uint8List? rgba;
    if (visible && (signature != _toolbarSignature || !_toolbarPixelsReady)) {
      try {
        final data = await renderLyricsToolbarStrip(
          width: width,
          actions: effectiveActions,
          playing: playing,
          locked: locked,
          color: Color(style.textColor),
          pixelRatio: _pixelRatio,
          showPositionButton: false, // effectiveActions 已包含位置按钮
          positionMenuOpen: menuOpen,
          reservePositionRow: showPositionButton,
        );
        if (_disposed) return;
        rgba = Uint8List.view(data.buffer);
        _toolbarSignature = signature;
        _toolbarPixelsReady = true;
      } catch (e) {
        debugPrint('[desktop-lyrics] 工具栏渲染失败（忽略）：$e');
        return;
      }
    }

    final widthPx = rgba == null
        ? 0
        : (width * _pixelRatio).round().clamp(1, 1 << 14);
    final heightPx = rgba == null
        ? 0
        : (lyricsToolbarStripHeight(
                  reservePositionRow: showPositionButton,
                  positionMenuOpen: menuOpen,
                ) *
                _pixelRatio)
            .round()
            .clamp(1, 1 << 14);
    try {
      await present(rgba, widthPx, heightPx, visible);
    } catch (e) {
      debugPrint('[desktop-lyrics] 工具栏下发失败（忽略）：$e');
    }
  }

  /// 只重算布局并同步工具栏命中矩形（不光栅化）。
  ///
  /// 锁定态切换会改变按钮集合（只剩锁按钮、位置居中），但内容图不重绘；
  /// 必须单独把新的命中矩形下发，否则悬停唤出后点不到可见的锁图标。
  Future<void> refreshHitTest({
    required LyricsStyle style,
    required LyricsFrame frame,
    required bool toolbarVisible,
    required List<LyricsToolbarAction> actions,
    required String? fontFamily,
    required bool locked,
    bool positionMenuOpen = false,
  }) async {
    if (_disposed) return;
    final callback = onLayout;
    if (callback == null) return;
    await _ensureDisplayInfo();
    final width = (_logicalWidth ?? 1920) * style.widthPercent.clamp(0.3, 1.0);
    final layout = buildLyricsLayout(
      LyricsRenderSpec(
        style: style,
        current: frame.current,
        translation: frame.translation,
        next: frame.next,
        nextTranslation: frame.nextTranslation,
        lineProgress: frame.lineProgress,
        charProgress: frame.charProgress,
        perChar: frame.perChar,
        playing: frame.playing,
        karaoke: style.highlightMode == 1,
        textScroll: true,
        currentOnLeft: frame.currentOnLeft,
        fontFamily: fontFamily,
        toolbarVisible: toolbarVisible,
        toolbarActions: actions,
        locked: locked,
        showPositionButton: showPositionButton,
        positionMenuOpen: positionMenuOpen,
      ),
      width: width,
    );
    if (_disposed) return;
    callback(layout);
  }

  /// 条带像素上限：单边不超过 16384，双图层总像素不超过 600 万
  /// （RGBA 两张约 48 MB）。超过后由调用方降级为省略号截断。
  static const int _kMaxStripDimension = 1 << 14;
  static const int _kMaxStripPixels = 6000000;

  static bool _scrollStripTooLarge(
      LyricsScrollStripGeometry scroll, double pixelRatio) {
    final w = (scroll.width * pixelRatio).ceil();
    final h = (scroll.height * pixelRatio).ceil();
    return w > _kMaxStripDimension ||
        h > _kMaxStripDimension ||
        w * h > _kMaxStripPixels;
  }

  Future<bool> _renderAndPresent(_PendingFrame job) async {
    try {
      final presentLayers = _presentLayers;
      final presentScrolling = _presentScrollingLayers;
      final updateScrolling = _updateScrollingProgress;
      var layout = buildLyricsLayout(job.spec, width: job.logicalWidth);
      var scroll = lyricsScrollStripOf(layout);

      // 像素运输层的兜底：整句条带过大时不做宽条带，改为截断。只有接入
      // 了宽条带回调的自绘端才需要降级；Android 直接画 Canvas，不受此限。
      if (scroll != null &&
          presentScrolling != null &&
          updateScrolling != null &&
          _scrollStripTooLarge(scroll, job.pixelRatio)) {
        layout = buildLyricsLayout(
          job.spec.withoutTextScroll(),
          width: job.logicalWidth,
        );
        scroll = null;
      }
      onLayout?.call(layout);
      final widthPx =
          (job.logicalWidth * job.pixelRatio).round().clamp(1, 1 << 14);
      final heightPx =
          (layout.height * job.pixelRatio).round().clamp(1, 1 << 14);

      // ── 超长句：固定底图 + 宽条带 ──
      //
      // 只要布局里有可滚动栏且原生接入宽条带，就优先走这条路径。换句/改
      // 样式才重传像素；行内进度只更新 scrollLeft 与高亮分界。
      if (scroll != null &&
          presentScrolling != null &&
          updateScrolling != null) {
        _reportScrollActive(true);
        final base = await renderLyricsBitmapLayer(
          layout,
          LyricsBitmapLayer.base,
          pixelRatio: job.pixelRatio,
          omitScrollingMain: true,
        );
        final strip = await renderLyricsScrollStrip(
          layout,
          pixelRatio: job.pixelRatio,
        );
        final fixedTop = await renderLyricsBitmapLayer(
          layout,
          LyricsBitmapLayer.top,
          pixelRatio: job.pixelRatio,
          omitScrollingMain: true,
        );
        if (_disposed) return false;
        final stripWidthPx =
            (scroll.width * job.pixelRatio).round().clamp(1, 1 << 14);
        final stripHeightPx =
            (scroll.height * job.pixelRatio).round().clamp(1, 1 << 14);
        final lineProgress = job.spec.lineProgress;
        final charProgress = job.spec.charProgress;
        final resolved = <LyricsCaughtBand>[
          if (scroll.column.karaoke)
            scroll.bandFor(
              lineProgress: lineProgress,
              charProgress: charProgress,
            ),
        ];
        final fixedBands = scroll.fixedBandsFor(
          lineProgress: lineProgress,
          charProgress: charProgress,
        );
        await presentScrolling(
          LyricsScrollingLayers(
            base: Uint8List.view(base.buffer),
            top: Uint8List.view(fixedTop.buffer),
            width: widthPx,
            height: heightPx,
            scrollBase: Uint8List.view(strip.base.buffer),
            scrollTop: Uint8List.view(strip.top.buffer),
            stripWidth: stripWidthPx,
            stripHeight: stripHeightPx,
            destLeft: scroll.destRect.left,
            destTop: scroll.destRect.top,
            destWidth: scroll.destRect.width,
            destHeight: scroll.destRect.height,
            scrollLeft: scroll.padding +
                scroll.offsetFor(
                  lineProgress: lineProgress,
                  charProgress: charProgress,
                ),
            bands: resolved,
            fixedBands: fixedBands,
            logicalWidth: layout.width,
            logicalHeight: layout.height,
          ),
        );
        _lastLayerFrame = job.frame;
        _layerStyle = job.spec.style;
        _layerFontFamily = job.spec.fontFamily;
        _layerActions = job.spec.toolbarActions;
        _caughtBands = const [];
        _scrollGeometry = scroll;
        _layersDirty = false;
        return true;
      }
      _reportScrollActive(false);

      if (job.layered && presentLayers != null) {
        final layers =
            await renderLyricsBitmapLayers(layout, pixelRatio: job.pixelRatio);
        if (_disposed) return false;
        // 首次下发就带上本帧分界，避免先闪一帧「全未唱」。
        final resolved = [
          for (final b in layout.caughtBands)
            b.resolved(
              lineProgress: job.spec.lineProgress,
              charProgress: job.spec.charProgress,
            ),
        ];
        await presentLayers(
          Uint8List.view(layers.base.buffer),
          Uint8List.view(layers.top.buffer),
          widthPx,
          heightPx,
          resolved,
          layout.width,
          layout.height,
        );
        // 记住这次的帧与样式侧参数：之后行内进度变化就能走快速路径。
        _lastLayerFrame = job.frame;
        _layerStyle = job.spec.style;
        _layerFontFamily = job.spec.fontFamily;
        _layerActions = job.spec.toolbarActions;
        _caughtBands = layout.caughtBands;
        _scrollGeometry = null;
        _layersDirty = false;
        return true;
      }

      // 整行模式且无超长滚动：只需要 base（内容图）；工具栏已独立成层。
      final data = await renderLyricsBitmapLayer(
        layout,
        LyricsBitmapLayer.base,
        pixelRatio: job.pixelRatio,
      );
      if (_disposed) return false;
      await _present(Uint8List.view(data.buffer), widthPx, heightPx);
      // 单图路径下分层缓存失效：下次若切到伪逐字或超长滚动必须重新出图。
      _layersDirty = true;
      _scrollGeometry = null;
      return true;
    } catch (e) {
      debugPrint('[desktop-lyrics] 位图渲染/下发失败（忽略）：$e');
      return false;
    }
  }

  /// ── 进度更新单飞状态 ──
  ///
  /// 同一时刻最多只有一条 `updateProgress` 在途；期间到来的新进度只覆盖
  /// 「待发」那一格。这样平台线程的消息队列不会被 30fps 的进度帧灌满，
  /// 工具栏点击不必排在长队后面。
  LyricsFrame? _pendingProgressFrame;
  List<LyricsCaughtBand> _pendingProgressBands = const [];
  bool _progressInFlight = false;

  void _enqueueProgress(LyricsFrame frame, List<LyricsCaughtBand> bands) {
    _pendingProgressFrame = frame;
    _pendingProgressBands = bands;
    if (_progressInFlight) {
      return;
    }
    _progressInFlight = true;
    unawaited(_drainProgress());
  }

  Future<void> _drainProgress() async {
    try {
      while (!_disposed) {
        final frame = _pendingProgressFrame;
        if (frame == null) break;
        final geometry = _pendingProgressBands;
        _pendingProgressFrame = null;
        // 带几何是每行固定的，分界每帧都要按进度重算——原生只吃绝对
        // `splitX`，不认识「线性 / 逐字」两种进度语义。
        final resolved = [
          for (final b in geometry)
            b.resolved(
              lineProgress: frame.lineProgress,
              charProgress: frame.charProgress,
            ),
        ];
        try {
          await _updateProgress?.call(resolved);
        } catch (e) {
          debugPrint('[desktop-lyrics] 进度更新失败（忽略）：$e');
        }
      }
    } finally {
      _progressInFlight = false;
      // 收尾瞬间若又来了新进度，重新启动一轮，避免停在旧画面。
      if (_pendingProgressFrame != null && !_disposed) {
        _progressInFlight = true;
        unawaited(_drainProgress());
      }
    }
  }

  /// ── 超长句镜头单飞状态 ──
  ///
  /// 同一时刻最多只有一条 `updateScrollingProgress` 在途；期间到来的新
  /// 进度只覆盖待发值。只发数值，原生按缓存的宽条带重新取样合成。
  LyricsFrame? _pendingScrollFrame;
  bool _scrollInFlight = false;

  void _enqueueScrollingProgress(LyricsFrame frame) {
    _pendingScrollFrame = frame;
    if (_scrollInFlight) return;
    _scrollInFlight = true;
    unawaited(_drainScrollingProgress());
  }

  Future<void> _drainScrollingProgress() async {
    try {
      while (!_disposed) {
        final frame = _pendingScrollFrame;
        final geometry = _scrollGeometry;
        final update = _updateScrollingProgress;
        if (frame == null || geometry == null || update == null) break;
        _pendingScrollFrame = null;
        final progress = LyricsScrollingProgress(
          scrollLeft: geometry.padding +
              geometry.offsetFor(
                lineProgress: frame.lineProgress,
                charProgress: frame.charProgress,
              ),
          bands: [
            if (geometry.column.karaoke)
              geometry.bandFor(
                lineProgress: frame.lineProgress,
                charProgress: frame.charProgress,
              ),
          ],
          fixedBands: geometry.fixedBandsFor(
            lineProgress: frame.lineProgress,
            charProgress: frame.charProgress,
          ),
        );
        try {
          await update(progress);
        } catch (e) {
          debugPrint('[desktop-lyrics] 滚动进度更新失败（忽略）: $e');
        }
      }
    } finally {
      _scrollInFlight = false;
      if (_pendingScrollFrame != null && !_disposed && _scrollGeometry != null) {
        _scrollInFlight = true;
        unawaited(_drainScrollingProgress());
      }
    }
  }

  void dispose() {
    _disposed = true;
    _pending = null;
    _pendingProgressFrame = null;
    _pendingScrollFrame = null;
  }

  /// 画面指纹：内容 + 影响显示的样式字段。
  static String _signatureOf({
    required LyricsFrame frame,
    required LyricsStyle style,
    required double width,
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
      ..write(frame.currentOnLeft)
      ..write('\u0001')
      ..write(width.round())
      ..write('\u0001')
      ..write(fontFamily ?? '')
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
