import 'dart:async';

import 'package:flutter/services.dart';

import 'lyrics_frame.dart';
import 'lyrics_platform.dart';

/// Windows 悬浮歌词：原生分层窗口（D2D + DirectWrite）。
///
/// 通道协议由 vendored 插件 `third_party/desktop_lyrics` 提供：
/// `show` / `hide` / `dispose` / `updateConfig` / `updateLyricFrame`。
///
/// 双行与高亮模式是本项目的补丁（见该目录 PATCHES.md）：
/// - `updateLyricFrame` 额外带 `translation` / `nextLine`；
/// - `updateConfig` 额外带 `highlightMode` / `inactiveColorArgb` /
///   `showTranslation` / `showNextLine`。
class WindowsLyricsPlatform implements DesktopLyricsPlatform {
  static const _channel = MethodChannel('desktop_lyrics');

  /// 原生 → Dart 的事件流（工具栏点击、拖动后位置）。
  final _events = StreamController<LyricsPlatformEvent>.broadcast();

  WindowsLyricsPlatform() {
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

  @override
  bool get isSupported => true;

  @override
  bool get supportsHighlightSetting => true;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<bool> requestPermission() async => true;

  /// 上帧的播放态：工具栏「播放/暂停」图标要跟着切。
  ///
  /// 只有播放态变化时才补发一次 updateConfig（避免每帧都发配置）。
  bool? _lastPlaying;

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
      // 锁定 = 点击穿透（与托盘/设置里的语义一致）。
      'clickThrough': locked,
      ...style.toMap(),
      'playing': _lastPlaying ?? false,
    };
    await _invoke('updateConfig', map);
    await _invoke('show');
  }

  /// 最近一次下发的样式（播放态变化时重发配置用）。
  LyricsStyle _lastStyle = const LyricsStyle();
  bool _lastLocked = false;

  @override
  Future<void> renderFrame(LyricsFrame frame) async {
    // 播放态变化时补发配置：工具栏「播放/暂停」图标要跟着切。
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
