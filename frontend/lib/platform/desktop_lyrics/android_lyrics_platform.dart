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

  /// 单句模式：悬浮窗铺满屏幕，双栏会让字幕区变窄且加大透明遮挡范围。
  @override
  bool get supportsMultiColumn => false;

  /// 真实 Canvas 绘制，可在栏内平移超长文字。
  @override
  bool get supportsTextScroll => true;

  bool _showing = false;

  /// 当前锁定态（resize 时需与之一致）。
  bool _locked = false;

  /// 悬浮窗**初始**高度（逻辑像素）。
  ///
  /// 真实高度由悬浮层算完布局后自报（见 [_resizeTo]），这里只是创建窗口
  /// 时的占位值——首次 `showOverlay` 必须给一个尺寸，不能等回报。
  ///
  /// 取单句带译文的上界附近，避免首帧比内容矮导致文字被临时裁掉；
  /// 随后一帧内就会被 resize 到精确值。
  static const int _initialOverlayHeight = 190;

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
    // 记录锁定态：resize 时要与它保持一致（漏传会把可拖动行为改回默认）。
    _locked = locked;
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
          // **不要用 matchParent**：那会创建一个铺满屏幕的透明窗口，
          // `defaultFlag` 只含 FLAG_NOT_FOCUSABLE（不含 NOT_TOUCHABLE），
          // 整块透明区域都会吃掉触摸——用户点哪里都没反应。
          //
          // 高度取「单句歌词 + 工具栏」的估算值，配合下方 Alignment 贴底，
          // 把窗口限制在真正有内容的条带内。
          height: _initialOverlayHeight,
          width: WindowSize.matchParent,
          alignment: OverlayAlignment.bottomCenter,
          // 未锁定：FLAG_NOT_TOUCH_MODAL，窗口内可点（展开工具栏）、
          // 窗口外透传给下层应用。
          // 锁定：clickThrough（FLAG_NOT_TOUCHABLE），完全穿透。
          flag: locked ? OverlayFlag.clickThrough : OverlayFlag.focusPointer,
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
          // 悬浮层自报窗口高度：独立引擎算完布局才知道真实需要多高
          // （字号、译文、工具栏显隐都会影响）。窗口必须跟着变——留大了
          // 就是一大块透明死区吃掉触摸，留小了会裁掉文字。
          if (event['type'] == 'resize') {
            final h = (event['height'] as num?)?.toDouble();
            if (h != null && h > 0) {
              unawaited(_resizeTo(h));
            }
            return const LyricsPlatformEvent();
          }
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

  /// 已应用的窗口高度，避免重复 resize（插件调用跨平台通道，不便宜）。
  int? _appliedHeight;

  /// 按悬浮层自报的高度调整原生窗口（逻辑像素，插件内部转 dp）。
  ///
  /// 宽度保持 matchParent：贴底居中，宽度交满屏不会挡住别的区域（高度
  /// 才是决定遮挡范围的因素）。`enableDrag` 与当前锁定态保持一致——
  /// 漏传会把手势行为意外改回默认可拖动。
  Future<void> _resizeTo(double logicalHeight) async {
    final h = logicalHeight.round();
    if (h <= 0 || h == _appliedHeight) return;
    _appliedHeight = h;
    try {
      await FlutterOverlayWindow.resizeOverlay(
        WindowSize.matchParent,
        h,
        !_locked,
      );
    } catch (_) {
      // 悬浮层已销毁：忽略，下次 showOverlay 会用新高度重来。
      _appliedHeight = null;
    }
  }

  @override
  Future<void> dispose() async {
    if (!_showing) return;
    try {
      await FlutterOverlayWindow.closeOverlay();
    } catch (_) {}
    _showing = false;
  }
}
