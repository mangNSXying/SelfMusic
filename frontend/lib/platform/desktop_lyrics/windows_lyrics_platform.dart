import 'dart:async';

import 'package:flutter/services.dart';

import 'lyrics_frame.dart';
import 'lyrics_platform.dart';
import 'lyrics_trace.dart';
import 'render/desktop_bitmap_pipeline.dart';
import 'render/lyrics_render.dart';

/// Windows 悬浮歌词：原生分层窗口 + Dart 位图。
///
/// 分工（本次改造后）：
/// - **Dart**：排版/颜色/双栏/伪逐字/工具栏外观全部在
///   `render/lyrics_render.dart` 里画成预乘 RGBA；
/// - **原生**：只把位图贴进分层窗口（`UpdateLayeredWindow`），负责建窗、
///   拖动、置顶、命中测试与悬停状态机。
///
/// 因此改歌词样式**只改 Dart**，不再需要动 C++（详见
/// `third_party/desktop_lyrics/PATCHES.md`）。
///
/// 通道协议：
/// - Dart → 原生：`presentBitmap`（位图）/ `updateConfig`（窗口级参数）/
///   `show` / `hide` / `dispose`；
/// - 原生 → Dart：`toolbarAction` / `boundsChanged`。
class WindowsLyricsPlatform
    implements DesktopLyricsPlatform, DesktopLyricsPositioning {
  static const _channel = MethodChannel('desktop_lyrics');

  WindowsLyricsPlatform() {
    _channel.setMethodCallHandler(_onNativeCall);
    _pipeline = DesktopLyricsBitmapPipeline(
      present: _presentBitmap,
      presentLayers: _presentBitmapLayers,
      updateProgress: _updateProgress,
      presentToolbar: _presentToolbar,
      presentScrollingLayers: _presentScrollingLayers,
      updateScrollingProgress: _updateScrollingProgress,
      onScrollActive: (active) {
        if (!_events.isClosed) {
          _events.add(LyricsPlatformEvent(scrollActive: active));
        }
      },
      onLayout: _syncToolbarHitTest,
      showPositionButton: true,
    );
  }

  /// 「窗口位置」第二行是否展开。只属于运行时状态，不持久化。
  bool _positionMenuOpen = false;

  late final DesktopLyricsBitmapPipeline _pipeline;

  /// 原生 → Dart 的事件流（工具栏点击、拖动后位置）。
  final _events = StreamController<LyricsPlatformEvent>.broadcast();

  Future<Object?> _onNativeCall(MethodCall call) async {
    switch (call.method) {
      case 'toolbarAction':
        final args = call.arguments;
        if (args is Map) {
          final action = LyricsToolbarAction.fromId(args['action'] as String?);
          final nativeUs = (args['t'] as num?)?.toInt();
          LyricsTrace.event('action_rx', fields: {
            'action': action?.id,
            'native_us': nativeUs,
            'lag_us': nativeUs == null ? null : LyricsTrace.nowUs() - nativeUs,
          });
          _events.add(LyricsPlatformEvent(action: action, nativeUs: nativeUs));
        }
      case 'boundsChanged':
        final args = call.arguments;
        if (args is Map) {
          _events.add(LyricsPlatformEvent(
            x: (args['x'] as num?)?.toDouble(),
            y: (args['y'] as num?)?.toDouble(),
            width: (args['width'] as num?)?.toDouble(),
          ));
        }
      case 'boundsReset':
        _events.add(const LyricsPlatformEvent(resetPosition: true));
      case 'toolbarVisibilityRequest':
        // 原生侧判定鼠标进入/离开或超时：显隐由 Dart 决定（样式与命中
        // 矩形都在这边），所以这里只是「请重画一帧」的信号。
        //
        // **不能 await**：`_setToolbarVisible` 内部要做整块光栅化（伪逐字
        // 还要出两张图）。一旦在这里 await，这个 channel handler 就被占住，
        // 紧随其后的 `toolbarAction`（用户点击）会排在它后面——表现就是
        // 「点了没反应，过一会儿才动」。重画与点击分发必须解耦。
        final args = call.arguments;
        final visible = args is Map ? (args['visible'] as bool?) : null;
        final nativeUs =
            args is Map ? (args['t'] as num?)?.toInt() : null;
        LyricsTrace.event('visibility_rx', fields: {
          'visible': visible,
          'native_us': nativeUs,
          'lag_us': nativeUs == null ? null : LyricsTrace.nowUs() - nativeUs,
        });
        if (visible != null) unawaited(_setToolbarVisible(visible));
    }
    return null;
  }

  /// 工具栏是否可见（由原生 hover 事件驱动）。
  bool _toolbarVisible = false;

  Future<void> _setToolbarVisible(bool visible) async {
    if (_toolbarVisible == visible) return;
    final startUs = LyricsTrace.nowUs();
    _toolbarVisible = visible;
    // 鼠标离开/自动收起时第二行一并收起，下次悬停从单行开始。
    if (!visible) {
      _positionMenuOpen = false;
      unawaited(_invoke('setToolbarMenuOpen', {'open': false}));
    }
    // 工具栏已是独立图层：显隐只改一条窄带，不再重传整块歌词位图。
    await _refreshToolbar();
    // 显示时按当前状态重新同步命中矩形：锁定/解锁快速切换后，原生可能
    // 还留着上一状态的按钮矩形（图标正常但点击落空）。
    final frame = _lastFrame;
    if (visible && frame != null) {
      await _pipeline.refreshHitTest(
        style: _lastStyle,
        frame: frame,
        toolbarVisible: true,
        actions: _lastStyle.toolbarActions,
        fontFamily: _lastStyle.fontFamily,
        locked: _lastLocked,
        positionMenuOpen: _positionMenuOpen,
      );
    }
    LyricsTrace.elapsed('toolbar_visible_apply', startUs, fields: {
      'visible': visible,
      'playback': _lastPlaying,
      'locked': _lastLocked,
    });
  }

  /// 只刷新工具栏窄带（显隐 / 锁定 / 播放图标）。
  Future<void> _refreshToolbar() => _pipeline.submitToolbar(
        style: _lastStyle,
        playing: _lastPlaying ?? false,
        actions: _lastStyle.toolbarActions,
        locked: _lastLocked,
        visible: _toolbarVisible,
        positionMenuOpen: _positionMenuOpen,
      );

  LyricsFrame? _lastFrame;

  /// 把工具栏按钮命中矩形同步给原生（逻辑像素；原生按窗口尺寸换算）。
  void _syncToolbarHitTest(LyricsLayout layout) {
    final rects = <Map<String, Object?>>[
      for (final button in layout.buttons)
        {
          'id': button.action.id,
          'left': button.rect.left,
          'top': button.rect.top,
          'right': button.rect.right,
          'bottom': button.rect.bottom,
        },
    ];
    // 可见性与绘制同一口径（锁定态同样收起，只留锁按钮热区，见渲染层）。
    // 必须参与去重：可见性变化时矩形可能完全相同，只比矩形会把显隐更新吞掉。
    // 展开/收起是异步的：旧内容帧可能在第二行已展开后才完成，不能拿它
    // 把新命中矩形覆盖回单行。
    if (layout.positionMenuOpen != _positionMenuOpen) return;
    final visible = _toolbarVisible;
    if (visible == _lastHitTestVisible && _sameHitTest(_lastHitTest, rects)) {
      return;
    }
    _lastHitTest = rects;
    _lastHitTestVisible = visible;
    if (LyricsTrace.enabled) {
      LyricsTrace.event('hit_rects', fields: {
        'buttons': rects.length,
        'visible': visible,
        'locked': _lastLocked,
      });
    }
    // 命中区随布局变化，且原生要靠它做点击测试——异步发，失败忽略。
    unawaited(_invoke('updateToolbarHitTest', {
      'buttons': rects,
      'toolbarVisible': visible,
    }));
  }

  List<Map<String, Object?>> _lastHitTest = const [];
  bool _lastHitTestVisible = false;

  static bool _sameHitTest(
    List<Map<String, Object?>> a,
    List<Map<String, Object?>> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i]['id'] != b[i]['id'] ||
          a[i]['left'] != b[i]['left'] ||
          a[i]['top'] != b[i]['top'] ||
          a[i]['right'] != b[i]['right'] ||
          a[i]['bottom'] != b[i]['bottom']) {
        return false;
      }
    }
    return true;
  }

  @override
  bool get isSupported => true;

  @override
  LyricsCapabilities get capabilities => LyricsCapabilities.selfDrawnScroll;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<bool> requestPermission() async => true;

  LyricsStyle _lastStyle = const LyricsStyle();
  bool _lastLocked = false;
  bool? _lastPlaying;

  @override
  Future<void> apply({
    required bool enabled,
    required bool visible,
    required bool locked,
    required LyricsStyle style,
    bool paused = false,
  }) async {
    // 窗口级平台：暂停隐藏与用户隐藏都是隐藏窗口，语义无差别。
    if (!enabled || !visible) {
      _positionMenuOpen = false;
      await _invoke('hide');
      return;
    }
    final styleChanged = !_sameStyle(_lastStyle, style);
    final lockedChanged = _lastLocked != locked;
    _lastStyle = style;
    _lastLocked = locked;
    // 锁定后工具栏只剩锁按钮，位置菜单必须一起收起。
    if (locked) _positionMenuOpen = false;
    // 锁定/播放态只影响工具栏图标，不影响歌词内容像素（工具栏已独立成层）。
    if (styleChanged) _pipeline.invalidateFrame();
    // 工具栏显隐只看悬停状态：锁定后不再常驻（锁图标按需悬停唤出）。
    final toolbarVisible = _toolbarVisible;
    // 只下发**窗口级**参数：文字样式全在 Dart 绘制里，原生不再需要。
    await _invoke('updateConfig', {
      'enabled': true,
      'clickThrough': locked,
      'widthPercent': style.widthPercent,
      'toolbarActions': LyricsToolbarAction.encodeList(style.toolbarActions),
      'toolbarAutoHideSec': style.toolbarAutoHideSec,
    });
    await _invoke('show');
    // 样式变化后必须重画当前帧：画面由 Dart 出图，配置本身不改像素。
    final frame = _lastFrame;
    if (styleChanged && frame != null) {
      await _pipeline.submit(
        style: style,
        frame: frame,
        toolbarVisible: toolbarVisible,
        toolbarActions: style.toolbarActions,
        fontFamily: style.fontFamily,
        locked: locked,
        // 离散样式变化不能被紧随的进度帧覆盖。
        urgent: true,
        positionMenuOpen: _positionMenuOpen,
      );
    }
    // 工具栏属于独立图层：锁定/配色/尺寸变化只刷这一条小图。
    if (styleChanged || lockedChanged) await _refreshToolbar();
    // 锁定态按钮集合/位置变了（只剩居中的锁按钮），内容图不重绘，
    // 单独同步命中矩形，保证点得到可见的锁图标。
    if (lockedChanged && frame != null) {
      await _pipeline.refreshHitTest(
        style: style,
        frame: frame,
        toolbarVisible: toolbarVisible,
        actions: style.toolbarActions,
        fontFamily: style.fontFamily,
        locked: locked,
        positionMenuOpen: _positionMenuOpen,
      );
    }
  }

  @override
  Future<void> renderFrame(LyricsFrame frame) async {
    _lastFrame = frame;
    // 播放/暂停图标在工具栏图层里；歌词内容与播放态无关，不需要重绘内容图。
    if (_lastPlaying != frame.playing) {
      _lastPlaying = frame.playing;
      unawaited(_refreshToolbar());
    }
    await _pipeline.submit(
      style: _lastStyle,
      frame: frame,
      // 与 apply() 同口径：显隐只由悬停状态决定。
      toolbarVisible: _toolbarVisible,
      toolbarActions: _lastStyle.toolbarActions,
      fontFamily: _lastStyle.fontFamily,
      locked: _lastLocked,
      positionMenuOpen: _positionMenuOpen,
    );
  }

  @override
  Future<void> togglePositionMenu() async {
    if (!_toolbarVisible) return;
    _positionMenuOpen = !_positionMenuOpen;
    // 展开期间暂停原生自动隐藏；收起后重新开始计时。
    await _invoke('setToolbarMenuOpen', {'open': _positionMenuOpen});
    await _refreshToolbar();
    final frame = _lastFrame;
    if (frame != null) {
      await _pipeline.refreshHitTest(
        style: _lastStyle,
        frame: frame,
        toolbarVisible: true,
        actions: _lastStyle.toolbarActions,
        fontFamily: _lastStyle.fontFamily,
        locked: _lastLocked,
        positionMenuOpen: _positionMenuOpen,
      );
    }
  }

  @override
  Future<void> align(LyricsWindowAlign align) async {
    await _invoke('alignWindow', {'anchor': align.index});
  }

  Future<void> _presentBitmap(Uint8List rgba, int width, int height) async {
    await _invoke('presentBitmap', {
      'rgba': rgba,
      'width': width,
      'height': height,
    });
  }

  /// 工具栏独立窄带：`rgba == null` 表示沿用原生缓存，仅改可见性。
  Future<void> _presentToolbar(
    Uint8List? rgba,
    int width,
    int height,
    bool visible,
  ) async {
    await _invoke('presentToolbar', {
      if (rgba != null) 'rgba': rgba,
      'width': width,
      'height': height,
      'visible': visible,
    });
  }

  /// 分层下发：base（未唱底图）+ top（已唱覆盖层）。
  Future<void> _presentBitmapLayers(
    Uint8List base,
    Uint8List top,
    int width,
    int height,
    List<LyricsCaughtBand> bands,
    double logicalWidth,
    double logicalHeight,
  ) async {
    await _invoke('presentBitmapLayers', {
      'base': base,
      'top': top,
      'width': width,
      'height': height,
      // 每条带自带 splitX：原生不解释进度语义（线性/逐字），只管照着裁。
      'bands': [for (final b in bands) b.toMap()],
      'logicalWidth': logicalWidth,
      'logicalHeight': logicalHeight,
    });
  }

  /// 纯进度更新：原生用缓存的两张图合成，不重传像素。
  Future<void> _updateProgress(List<LyricsCaughtBand> bands) async {
    await _invoke('updateProgress', {
      'bands': [for (final b in bands) b.toMap()],
    });
  }

  /// 超长句分层下发：固定底图 + 正文宽条带。
  Future<void> _presentScrollingLayers(LyricsScrollingLayers layers) async {
    await _invoke('presentScrollLayers', {
      'base': layers.base,
      'top': layers.top,
      'width': layers.width,
      'height': layers.height,
      'scrollBase': layers.scrollBase,
      'scrollTop': layers.scrollTop,
      'stripWidth': layers.stripWidth,
      'stripHeight': layers.stripHeight,
      'destLeft': layers.destLeft,
      'destTop': layers.destTop,
      'destWidth': layers.destWidth,
      'destHeight': layers.destHeight,
      'scrollLeft': layers.scrollLeft,
      'bands': [for (final b in layers.bands) b.toMap()],
      'fixedBands': [for (final b in layers.fixedBands) b.toMap()],
      'logicalWidth': layers.logicalWidth,
      'logicalHeight': layers.logicalHeight,
    });
  }

  /// 超长句纯进度更新：原生只重取样，不重传位图。
  Future<void> _updateScrollingProgress(
      LyricsScrollingProgress progress) async {
    await _invoke('updateScrollProgress', {
      'scrollLeft': progress.scrollLeft,
      'bands': [for (final b in progress.bands) b.toMap()],
      'fixedBands': [for (final b in progress.fixedBands) b.toMap()],
    });
  }

  @override
  Future<void> setPosition(double? x, double? y) async {
    if (x == null || y == null) return;
    await _invoke('setPosition', {'x': x.round(), 'y': y.round()});
  }

  @override
  Stream<LyricsPlatformEvent> get events => _events.stream;

  @override
  Future<void> dispose() async {
    _channel.setMethodCallHandler(null);
    _pipeline.dispose();
    await _events.close();
    await _invoke('dispose');
  }

  Future<void> _invoke(String method, [Object? args]) async {
    final startUs = LyricsTrace.enabled ? LyricsTrace.nowUs() : 0;
    try {
      await _channel.invokeMethod<void>(method, args);
    } catch (_) {
      // 原生窗口失败不应影响播放。
    }
    if (LyricsTrace.enabled) {
      final durUs = LyricsTrace.nowUs() - startUs;
      // 进度帧 30fps，只记录明显偏慢的，避免日志本身干扰分析。
      if (method != 'updateProgress' || durUs >= 4000) {
        LyricsTrace.event('channel', fields: {
          'method': method,
          'dur_us': durUs,
        });
      }
    }
  }

  static bool _sameStyle(LyricsStyle a, LyricsStyle b) =>
      a.fontSize == b.fontSize &&
      a.fontWeight == b.fontWeight &&
      a.textColor == b.textColor &&
      a.inactiveColor == b.inactiveColor &&
      a.backgroundColor == b.backgroundColor &&
      a.opacity == b.opacity &&
      a.backgroundRadius == b.backgroundRadius &&
      a.backgroundPadding == b.backgroundPadding &&
      a.strokeColor == b.strokeColor &&
      a.strokeWidth == b.strokeWidth &&
      a.widthPercent == b.widthPercent &&
      a.highlightMode == b.highlightMode &&
      a.showTranslation == b.showTranslation &&
      a.showNextLine == b.showNextLine &&
      a.lineGap == b.lineGap &&
      a.translationScale == b.translationScale &&
      a.nextLineOpacity == b.nextLineOpacity &&
      a.currentSide == b.currentSide &&
      LyricsToolbarAction.encodeList(a.toolbarActions) ==
          LyricsToolbarAction.encodeList(b.toolbarActions);
}
