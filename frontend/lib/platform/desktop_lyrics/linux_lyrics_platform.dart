import 'dart:async';

import 'package:flutter/services.dart';

import 'lyrics_frame.dart';
import 'lyrics_platform.dart';
import 'render/desktop_bitmap_pipeline.dart';
import 'render/lyrics_render.dart';

/// Linux 悬浮歌词：原生分层窗口（GTK + cairo）+ Dart 位图。
///
/// 与 Windows 走**同一条** Dart 出图管线
/// （`render/desktop_bitmap_pipeline.dart`）：样式代码只有一份，
/// 平台差异仅下限在位图层。
///
/// 已知限制（插件上游）：
/// - Wayland 下点击穿透可能无效（`gdk_window_set_pass_through` 在部分
///   合成器上不生效）；同理 hover 事件可能不稳，降级为「单击出工具栏」；
/// - 窗口不跟随系统缩放/分辨率变化（本层已按 `scaleFactor` 出图，
///   但窗口移动仍需原生配合）。
class LinuxLyricsPlatform implements DesktopLyricsPlatform {
  static const _channel = MethodChannel('desktop_lyrics');

  LinuxLyricsPlatform() {
    _channel.setMethodCallHandler(_onNativeCall);
    _pipeline = DesktopLyricsBitmapPipeline(
      present: _presentBitmap,
      presentLayers: _presentBitmapLayers,
      updateProgress: _updateProgress,
      onLayout: _syncToolbarHitTest,
    );
  }

  late final DesktopLyricsBitmapPipeline _pipeline;

  /// 原生 → Dart 的事件流（工具栏点击、拖动后位置）。
  final _events = StreamController<LyricsPlatformEvent>.broadcast();

  Future<Object?> _onNativeCall(MethodCall call) async {
    switch (call.method) {
      case 'toolbarAction':
        final args = call.arguments;
        if (args is Map) {
          _events.add(LyricsPlatformEvent(
            action: LyricsToolbarAction.fromId(args['action'] as String?),
          ));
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
      case 'toolbarVisibilityRequest':
        // 同 Windows 侧：**不能 await**，否则整块光栅化会占住 channel
        // handler，紧随其后的工具栏点击要排队等它画完。
        final args = call.arguments;
        final visible = args is Map ? (args['visible'] as bool?) : null;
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
  bool get isSupported => true;

  @override
  bool get supportsHighlightSetting => true;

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
    // 窗口级平台：暂停隐藏与用户隐藏都是隐藏窗口，语义无差别。
    if (!enabled || !visible) {
      await _invoke('hide');
      return;
    }
    _lastStyle = style;
    _lastLocked = locked;
    _pipeline.invalidateFrame();
    await _invoke('updateConfig', _windowConfig());
    await _invoke('show');
    // 样式变化后必须重画当前帧：画面由 Dart 出图，配置本身不改像素。
    // 锁定态工具栏常驻，由 Dart 自己定，不等原生回传（见 Windows 侧同处注释）。
    final frame = _lastFrame;
    if (frame != null) {
      await _pipeline.submit(
        style: style,
        frame: frame,
        toolbarVisible: locked || _toolbarVisible,
        toolbarActions: style.toolbarActions,
        fontFamily: style.fontFamily,
        locked: locked,
        // 这是用户操作触发的重绘，不能被紧随的进度帧覆盖。
        urgent: true,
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
        'playing': _lastPlaying ?? false,
      };

  @override
  Future<void> renderFrame(LyricsFrame frame) async {
    _lastFrame = frame;
    // 播放态变化时补发配置（工具栏播放/暂停图标要跟着切）。
    if (_lastPlaying != frame.playing) {
      _lastPlaying = frame.playing;
      await _invoke('updateConfig', _windowConfig());
      _pipeline.invalidateFrame();
    }
    await _pipeline.submit(
      style: _lastStyle,
      frame: frame,
      // 与 apply() 同口径：锁定态工具栏常驻。
      toolbarVisible: _lastLocked || _toolbarVisible,
      toolbarActions: _lastStyle.toolbarActions,
      fontFamily: _lastStyle.fontFamily,
      locked: _lastLocked,
    );
  }

  Future<void> _setToolbarVisible(bool visible) async {
    if (_toolbarVisible == visible) return;
    _toolbarVisible = visible;
    _pipeline.invalidateFrame();
    final frame = _lastFrame;
    if (frame != null) {
      await _pipeline.submit(
        style: _lastStyle,
        frame: frame,
        toolbarVisible: _lastLocked || _toolbarVisible,
        toolbarActions: _lastStyle.toolbarActions,
        fontFamily: _lastStyle.fontFamily,
        locked: _lastLocked,
        // 显隐是离散操作：被进度帧吃掉就等于「鼠标移上去工具栏不出现」。
        urgent: true,
      );
    }
  }

  Future<void> _presentBitmap(Uint8List rgba, int width, int height) async {
    await _invoke('presentBitmap', {
      'rgba': rgba,
      'width': width,
      'height': height,
    });
  }

  /// 分层下发：base（未唱底图）+ top（已唱覆盖层）。
  Future<void> _presentBitmapLayers(
    Uint8List base,
    Uint8List top,
    int width,
    int height,
    double progress,
    List<LyricsCaughtBand> bands,
    double logicalWidth,
    double logicalHeight,
  ) async {
    await _invoke('presentBitmapLayers', {
      'base': base,
      'top': top,
      'width': width,
      'height': height,
      'progress': progress,
      'bands': [for (final b in bands) b.toMap()],
      'logicalWidth': logicalWidth,
      'logicalHeight': logicalHeight,
    });
  }

  /// 纯进度更新：原生用缓存的两张图合成，不重传像素。
  Future<void> _updateProgress(
    double progress,
    List<LyricsCaughtBand> bands,
  ) async {
    await _invoke('updateProgress', {
      'progress': progress,
      'bands': [for (final b in bands) b.toMap()],
    });
  }

  /// 把工具栏按钮命中矩形同步给原生（逻辑像素）。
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
    // 可见性参与去重：锁定前后矩形完全相同，只比矩形会吞掉「该可点」的
    // 这次更新，原生输入区域就一直是空的（点不动）。
    final visible = _lastLocked || _toolbarVisible;
    if (visible == _lastHitTestVisible && _sameHitTest(_lastHitTest, rects)) {
      return;
    }
    _lastHitTest = rects;
    _lastHitTestVisible = visible;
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
    try {
      await _channel.invokeMethod<void>(method, args);
    } catch (_) {
      // 原生窗口失败不应影响播放。
    }
  }
}
