import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';

import 'lyrics_frame.dart';
import 'lyrics_platform.dart';
import 'lyrics_trace.dart';
import 'render/desktop_bitmap_pipeline.dart';
import 'render/lyrics_render.dart';

/// Linux 悬浮歌词：原生分层窗口（GTK + cairo）+ Dart 位图。
///
/// 与 Windows 走**同一条** Dart 出图管线
/// （`render/desktop_bitmap_pipeline.dart`）：样式代码只有一份，
/// 平台差异仅下限在位图层。
///
/// 已知限制（插件上游）：
/// - Wayland 下点击穿透/置顶不可用：`gtk_window_set_keep_above` 无对应协议，
///   `gdk_window_set_pass_through` 在部分合成器上也无效。Linux runner 会在
///   Wayland+XWayland 会话默认切到 `GDK_BACKEND=x11`（见 `linux/runner/main.cc`）；
///   若最终仍运行在 Wayland（无 XWayland 或用户显式指定 wayland），这里直接
///   禁用悬浮歌词，避免透明窗口挡住主界面/吞掉鼠标事件；
/// - 窗口不跟随系统缩放/分辨率变化（本层已按 `scaleFactor` 出图，
///   但窗口移动仍需原生配合）。
class LinuxLyricsPlatform
    implements DesktopLyricsPlatform, DesktopLyricsPositioning {
  static const _channel = MethodChannel('desktop_lyrics');

  LinuxLyricsPlatform() : _supported = !_waylandUnsupported {
    if (!_supported) {
      debugPrint(
          '[desktop-lyrics] 当前 Wayland 会话缺少可用的 X11 窗口语义，桌面歌词已禁用；'
          '可设置 GDK_BACKEND=x11 使用 XWayland 启用');
    }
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

  /// 是否处于「Wayland 且没有切到 X11 后端」的降级环境。
  ///
  /// runner 在 Wayland + XWayland 会话会提前写入 GDK_BACKEND=x11，因此正常情况下
  /// 这里为 false；用户显式 GDK_BACKEND=wayland 或无 XWayland 时才是 true。
  static bool get _waylandUnsupported {
    if (!Platform.isLinux) return false;
    final env = Platform.environment;
    final wayland = env['WAYLAND_DISPLAY'] ?? '';
    if (wayland.isEmpty) return false;
    final backend = (env['GDK_BACKEND'] ?? '').toLowerCase();
    if (backend.contains('x11')) return false;
    if (backend.contains('wayland')) return true;
    // 未显式指定 GDK_BACKEND 时：有 DISPLAY（XWayland）说明 runner 会自动切
    // X11；只有连 DISPLAY 都没有（无 XWayland）才真正降级禁用。
    return (env['DISPLAY'] ?? '').isEmpty;
  }

  final bool _supported;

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
        // 同 Windows 侧：**不能 await**，否则整块光栅化会占住 channel
        // handler，紧随其后的工具栏点击要排队等它画完。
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

  LyricsStyle _lastStyle = const LyricsStyle();
  bool _lastLocked = false;
  bool? _lastPlaying;
  LyricsFrame? _lastFrame;
  bool _toolbarVisible = false;

  List<Map<String, Object?>> _lastHitTest = const [];

  @override
  bool get isSupported => _supported;

  @override
  LyricsCapabilities get capabilities =>
      _supported ? LyricsCapabilities.selfDrawnScroll : LyricsCapabilities.none;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<bool> requestPermission() async => true;

  @override
  Future<void> apply({
    required bool enabled,
    required bool visible,
    required bool locked,
    required LyricsStyle style,
    bool paused = false,
  }) async {
    if (!_supported) return;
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
    // 内容图与锁定/播放态无关（工具栏已独立成层），只有样式变化才失效。
    if (styleChanged) _pipeline.invalidateFrame();
    await _invoke('updateConfig', _windowConfig());
    await _invoke('show');
    // 样式变化后必须重画当前帧：画面由 Dart 出图，配置本身不改像素。
    final frame = _lastFrame;
    if (styleChanged && frame != null) {
      await _pipeline.submit(
        style: style,
        frame: frame,
        toolbarVisible: _toolbarVisible,
        toolbarActions: style.toolbarActions,
        fontFamily: style.fontFamily,
        locked: locked,
        // 这是用户操作触发的重绘，不能被紧随的进度帧覆盖。
        urgent: true,
        positionMenuOpen: _positionMenuOpen,
      );
    }
    if (styleChanged || lockedChanged) await _refreshToolbar();
    // 锁定态按钮集合/位置变了（只剩居中的锁按钮），内容图不重绘，
    // 单独同步命中矩形，保证点得到可见的锁图标。
    if (lockedChanged && frame != null) {
      await _pipeline.refreshHitTest(
        style: style,
        frame: frame,
        toolbarVisible: _toolbarVisible,
        actions: style.toolbarActions,
        fontFamily: style.fontFamily,
        locked: locked,
        positionMenuOpen: _positionMenuOpen,
      );
    }
  }

  Map<String, Object?> _windowConfig() => {
        'enabled': true,
        'clickThrough': _lastLocked,
        'widthPercent': _lastStyle.widthPercent,
        'toolbarActions':
            LyricsToolbarAction.encodeList(_lastStyle.toolbarActions),
        'toolbarAutoHideSec': _lastStyle.toolbarAutoHideSec,
      };

  @override
  Future<void> renderFrame(LyricsFrame frame) async {
    if (!_supported) return;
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
    if (!_supported || !_toolbarVisible) return;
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
    if (!_supported) return;
    await _invoke('alignWindow', {'anchor': align.index});
  }

  Future<void> _setToolbarVisible(bool visible) async {
    if (!_supported || _toolbarVisible == visible) return;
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
  Future<void> _refreshToolbar() {
    if (!_supported) return Future<void>.value();
    return _pipeline.submitToolbar(
      style: _lastStyle,
      playing: _lastPlaying ?? false,
      actions: _lastStyle.toolbarActions,
      locked: _lastLocked,
      visible: _toolbarVisible,
      positionMenuOpen: _positionMenuOpen,
    );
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

  /// 把工具栏按钮命中矩形同步给原生（逻辑像素）。
  void _syncToolbarHitTest(LyricsLayout layout) {
    if (!_supported) return;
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
    // 展开/收起是异步的：旧内容帧可能在第二行已展开后才完成，不能拿它
    // 把新命中矩形覆盖回单行。
    if (layout.positionMenuOpen != _positionMenuOpen) return;
    // 可见性与绘制同一口径（锁定态同样收起，只留锁按钮热区）。
    // 必须参与去重：可见性变化时矩形可能完全相同，只比矩形会吞掉显隐更新。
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
    unawaited(_invoke('updateToolbarHitTest', {
      'buttons': rects,
      'toolbarVisible': visible,
    }));
  }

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

  @override
  Future<void> setPosition(double? x, double? y) async {
    if (!_supported || x == null || y == null) return;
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
    if (!_supported) return;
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
}
