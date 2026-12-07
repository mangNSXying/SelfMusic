import 'dart:async';

import 'package:flutter_overlay_window/flutter_overlay_window.dart';

import 'lyrics_frame.dart';
import 'lyrics_platform.dart';

/// Android 悬浮歌词：`SYSTEM_ALERT_WINDOW` + 前台 Service + 独立 Flutter 引擎。
///
/// 悬浮层跑在独立引擎里（`lyrics_overlay_entry.dart`），**拿不到 provider**，
/// 所以主引擎单向推送：配置走 `showOverlay`/`updateFlag`，帧走 `shareData`。
class AndroidLyricsPlatform implements DesktopLyricsPlatform {
  @override
  bool get isSupported => true;

  @override
  bool get supportsHighlightSetting => true;

  @override
  bool get isSelfDrawn => true;

  bool _showing = false;

  @override
  Future<bool> hasPermission() => FlutterOverlayWindow.isPermissionGranted();

  @override
  Future<bool> requestPermission() async {
    final granted = await FlutterOverlayWindow.requestPermission();
    return granted ?? false;
  }

  @override
  Future<void> apply({
    required bool enabled,
    required bool visible,
    required bool locked,
    required LyricsStyle style,
    bool paused = false,
  }) async {
    // 彻底关闭（或用户手动隐藏）：销毁悬浮层。
    if (!enabled || (!visible && !paused)) {
      if (_showing) {
        try {
          await FlutterOverlayWindow.closeOverlay();
        } catch (_) {}
        _showing = false;
      }
      return;
    }
    if (!_showing) {
      try {
        await FlutterOverlayWindow.showOverlay(
          height: WindowSize.matchParent,
          width: WindowSize.matchParent,
          alignment: OverlayAlignment.bottomCenter,
          // 锁定 = 点击穿透（与桌面端的 clickThrough 语义对齐）。
          flag: locked ? OverlayFlag.clickThrough : OverlayFlag.defaultFlag,
          enableDrag: !locked,
          overlayTitle: '桌面歌词',
          overlayContent: '正在显示歌词',
        );
        _showing = true;
      } catch (_) {
        return;
      }
    }
    // 样式随控制消息下发，由悬浮层自行应用（含高亮模式与锁定态）。
    await _send({
      'type': 'style',
      ...style.toMap(),
      // 字体：悬浮层跑在独立引擎，拿不到主引擎的字体设置，只能随消息带过去。
      'fontFamily': style.fontFamily,
      // 锁定 = 悬浮层不响应任何点击（与桌面端「点击穿透」同语义）。
      'locked': locked,
      // 暂停隐藏：悬浮层收到后自行收起，不销毁引擎（恢复时无需重建）。
      'pausedHidden': paused,
    });
  }

  @override
  Future<void> renderFrame(LyricsFrame frame) async {
    if (!_showing) return;
    await _send({'type': 'frame', ...frame.toMap()});
  }

  Future<void> _send(Map<String, Object?> payload) async {
    try {
      await FlutterOverlayWindow.shareData(payload);
    } catch (_) {
      // 悬浮层消失（用户手动关闭/系统回收）时忽略。
    }
  }

  @override
  Stream<LyricsPlatformEvent> get events =>
      FlutterOverlayWindow.overlayListener.map((event) {
        if (event is Map) {
          // 悬浮层工具栏点击：`{type: 'action', action: '<id>'}`。
          if (event['type'] == 'action') {
            return LyricsPlatformEvent(
              action: LyricsToolbarAction.fromId(event['action'] as String?),
            );
          }
          return LyricsPlatformEvent(
            x: (event['x'] as num?)?.toDouble(),
            y: (event['y'] as num?)?.toDouble(),
            width: (event['width'] as num?)?.toDouble(),
          );
        }
        return const LyricsPlatformEvent();
      });

  @override
  Future<void> dispose() async {
    if (!_showing) return;
    try {
      await FlutterOverlayWindow.closeOverlay();
    } catch (_) {}
    _showing = false;
  }
}
