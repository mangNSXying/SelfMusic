import 'dart:async';

import 'package:flutter/services.dart';

import 'lyrics_frame.dart';
import 'lyrics_platform.dart';

/// Linux 悬浮歌词：原生分层窗口（GTK + cairo/pango，与 Windows 同一通道协议）。
///
/// 已知限制（插件上游）：
/// - Wayland 下点击穿透不可用（`gdk_window_set_pass_through` 在部分合成器
///   上无效）；同理 hover 事件可能不稳，降级为「单击才出现工具栏」；
/// - 窗口不跟随系统缩放/分辨率变化。
class LinuxLyricsPlatform implements DesktopLyricsPlatform {
  static const _channel = MethodChannel('desktop_lyrics');

  /// 原生 → Dart 的事件流（工具栏点击、拖动后位置）。
  final _events = StreamController<LyricsPlatformEvent>.broadcast();

  LinuxLyricsPlatform() {
    _channel.setMethodCallHandler(_onNativeCall);
  }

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
    }
    return null;
  }

  LyricsStyle _lastStyle = const LyricsStyle();
  bool _lastLocked = false;
  bool? _lastPlaying;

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
  }) async {
    if (!enabled || !visible) {
      await _invoke('hide');
      return;
    }
    _lastStyle = style;
    _lastLocked = locked;
    final map = <String, Object?>{
      'enabled': true,
      'clickThrough': locked,
      ...style.toMap(),
      'playing': _lastPlaying ?? false,
    };
    await _invoke('updateConfig', map);
    await _invoke('show');
  }

  @override
  Future<void> renderFrame(LyricsFrame frame) async {
    // 播放态变化时补发配置（工具栏播放/暂停图标要跟着切）。
    if (_lastPlaying != frame.playing) {
      _lastPlaying = frame.playing;
      await _invoke('updateConfig', {
        'enabled': true,
        'clickThrough': _lastLocked,
        ..._lastStyle.toMap(),
        'playing': frame.playing,
      });
    }
    await _invoke('updateLyricFrame', {
      'currentLine': frame.current,
      'translation': frame.translation ?? '',
      'nextLine': frame.next ?? '',
      'lineProgress': frame.lineProgress,
    });
  }

  @override
  Stream<LyricsPlatformEvent> get events => _events.stream;

  @override
  Future<void> dispose() async {
    _channel.setMethodCallHandler(null);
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
