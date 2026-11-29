import 'dart:async';

import 'package:flutter/services.dart';

import 'lyrics_frame.dart';
import 'lyrics_platform.dart';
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
class WindowsLyricsPlatform implements DesktopLyricsPlatform {
  static const _channel = MethodChannel('desktop_lyrics');

  WindowsLyricsPlatform() {
    _channel.setMethodCallHandler(_onNativeCall);
    _pipeline = DesktopLyricsBitmapPipeline(
      present: _presentBitmap,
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
        // 原生侧判定鼠标进入/离开或超时：显隐由 Dart 决定（样式与命中
        // 矩形都在这边），所以这里只是「请重画一帧」的信号。
        final args = call.arguments;
        final visible = args is Map ? (args['visible'] as bool?) : null;
        if (visible != null) await _setToolbarVisible(visible);
    }
    return null;
  }

  /// 工具栏是否可见（由原生 hover 事件驱动）。
  bool _toolbarVisible = false;

  Future<void> _setToolbarVisible(bool visible) async {
    if (_toolbarVisible == visible) return;
    _toolbarVisible = visible;
    _pipeline.invalidateFrame();
    // 用当前帧立即重画（工具栏本身不改变歌词内容）。
    final frame = _lastFrame;
    if (frame != null) {
      await _pipeline.submit(
        style: _lastStyle,
        frame: frame,
        toolbarVisible: _toolbarVisible,
        toolbarActions: _lastStyle.toolbarActions,
        fontFamily: _lastStyle.fontFamily,
      );
    }
  }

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
    if (_sameHitTest(_lastHitTest, rects)) return;
    _lastHitTest = rects;
    // 命中区随布局变化，且原生要靠它做点击测试——异步发，失败忽略。
    unawaited(_invoke('updateToolbarHitTest', {
      'buttons': rects,
      'toolbarVisible': _toolbarVisible,
    }));
  }

  List<Map<String, Object?>> _lastHitTest = const [];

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
  bool get supportsHighlightSetting => true;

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
      await _invoke('hide');
      return;
    }
    final styleChanged = !_sameStyle(_lastStyle, style);
    _lastStyle = style;
    _lastLocked = locked;
    if (styleChanged) _pipeline.invalidateFrame();
    // 只下发**窗口级**参数：文字样式全在 Dart 绘制里，原生不再需要。
    await _invoke('updateConfig', {
      'enabled': true,
      'clickThrough': locked,
      'widthPercent': style.widthPercent,
      'toolbarActions': LyricsToolbarAction.encodeList(style.toolbarActions),
      'toolbarAutoHideSec': style.toolbarAutoHideSec,
      'playing': _lastPlaying ?? false,
    });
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
      );
    }
  }

  @override
  Future<void> renderFrame(LyricsFrame frame) async {
    _lastFrame = frame;
    // 播放态变化时补发配置（工具栏播放/暂停图标要跟着切）。
    if (_lastPlaying != frame.playing) {
      _lastPlaying = frame.playing;
      await _invoke('updateConfig', {
        'enabled': true,
        'clickThrough': _lastLocked,
        'widthPercent': _lastStyle.widthPercent,
        'toolbarActions':
            LyricsToolbarAction.encodeList(_lastStyle.toolbarActions),
        'toolbarAutoHideSec': _lastStyle.toolbarAutoHideSec,
        'playing': frame.playing,
      });
      _pipeline.invalidateFrame();
    }
    await _pipeline.submit(
      style: _lastStyle,
      frame: frame,
      toolbarVisible: _toolbarVisible,
      toolbarActions: _lastStyle.toolbarActions,
      fontFamily: _lastStyle.fontFamily,
    );
  }

  Future<void> _presentBitmap(Uint8List rgba, int width, int height) async {
    await _invoke('presentBitmap', {
      'rgba': rgba,
      'width': width,
      'height': height,
    });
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
