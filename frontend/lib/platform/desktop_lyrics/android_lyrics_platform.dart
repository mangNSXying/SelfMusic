import 'dart:async';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_overlay_window/flutter_overlay_window.dart';

import 'lyrics_frame.dart';
import 'lyrics_overlay_entry.dart' show kOverlayBottomInset;
import 'lyrics_platform.dart';

/// Android 悬浮歌词：`SYSTEM_ALERT_WINDOW` + 前台 Service + 独立 Flutter 引擎。
///
/// 悬浮层跑在独立引擎里（`lyrics_overlay_entry.dart`），**拿不到 provider**，
/// 所以主引擎单向推送：生命周期/样式走 `showOverlay`/`shareData`，帧走
/// `shareData`；窗口 resize 与触摸 flag 由悬浮层引擎直接调原生（插件的
/// 这两个方法只接在悬浮层引擎通道上，主引擎调用会 MissingPluginException）。
class AndroidLyricsPlatform
    implements DesktopLyricsPlatform, DesktopLyricsInitialPositioning {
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

  /// 悬浮窗**初始**高度（逻辑像素）。
  ///
  /// 真实高度由悬浮层算完布局后自己调 `resizeOverlay` 调整，这里只是创建
  /// 窗口时的占位值——首次 `showOverlay` 必须给一个尺寸，不能等回报。
  /// 取单句带译文的上界附近，避免首帧比内容矮。
  static const int _initialOverlayHeightDp = 190;

  /// 每次 `showOverlay` 递增的会话号。
  ///
  /// 插件会缓存悬浮层引擎（关闭窗口不销毁 Dart 状态），悬浮层靠会话号
  /// 识别「重新打开」，清掉上次成功的高度并重新测量。
  int _session = 0;

  /// 窗口尚未显示时到达的最新帧。
  ///
  /// 开启桌面歌词时控制器先推帧、再 apply（showOverlay）；此时 `_showing`
  /// 仍为 false。以前直接丢弃会让第一帧丢失，必须暂存到窗口创建后补发。
  LyricsFrame? _pendingFrame;

  /// 暂停隐藏时把原生窗口真正收起（宽高置 0 + GONE）的尝试令牌。
  ///
  /// 悬浮层收到 `pausedHidden` 只会把自己画成空内容，原生窗口仍会占着
  /// 歌词条带拦截触摸；必须让 Service 把窗口也隐藏。
  int _visibilityToken = 0;

  /// 上次拖动记住的窗口坐标（逻辑像素，插件 Gravity.BOTTOM 语义）。
  ///
  /// 只在冷启动 restore 时由控制器写入，之后每次 showOverlay 作为
  /// startPosition 传回原生；拖动结束的位置由原生事件回传并落盘。
  double? _savedX;
  double? _savedY;

  @override
  Future<void> setInitialPosition(double x, double y) async {
    _savedX = x;
    _savedY = y;
  }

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
    //
    // 暂停隐藏时：
    // - 窗口已在显示：保留 Service/引擎，只把原生窗口收起来（恢复更快）；
    // - 窗口还没显示：根本不要创建，等恢复播放时再 show。
    // 注意控制器传进来的 visible 是「有效可见性」（暂停时恒为 false），
    // 不能用 `!visible` 一刀切，否则暂停时也会先 show 再隐藏。
    if (!enabled || (!paused && !visible) || (paused && !_showing)) {
      _visibilityToken++;
      _pendingFrame = null;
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
        // 插件首次创建窗口时把 height 当**物理像素**用（只有 resizeOverlay
        // 才按 dp 换算），这里先按设备密度换算，避免首帧窗口比底部留白还矮。
        final views = PlatformDispatcher.instance.views;
        final dpr = views.isEmpty ? 1.0 : views.first.devicePixelRatio;
        await FlutterOverlayWindow.showOverlay(
          // **不要用 matchParent**：那会创建一个铺满屏幕的透明窗口。
          // 高度取「单句歌词 + 工具栏」的估算值，配合下方 Alignment 贴底，
          // 把窗口限制在真正有内容的条带内；精确高度由悬浮层测量后自己
          // 调 resizeOverlay 调整（见 lyrics_overlay_entry.dart）。
          height: (_initialOverlayHeightDp * dpr).round(),
          width: WindowSize.matchParent,
          alignment: OverlayAlignment.bottomCenter,
          // 离屏底偏移交给原生窗口 y：窗口只包内容，不在面板下方留透明死区。
          // 有记住的拖动位置时优先恢复，否则回到底部偏移 96dp。
          startPosition: OverlayPosition(
            _savedX ?? 0,
            _savedY ?? kOverlayBottomInset,
          ),
          // 未锁定：defaultFlag（本地插件补丁 = FLAG_NOT_FOCUSABLE |
          // FLAG_NOT_TOUCH_MODAL）不抢键盘/按键焦点，窗口内仍可点（展开工具栏），
          // 窗口本身只有歌词条带高，条带外透传；显式 NOT_TOUCH_MODAL 兼容
          // Honor 等只认该标志的 ROM。
          // 锁定：clickThrough（FLAG_NOT_TOUCHABLE），完全穿透。
          // 不用 focusPointer：插件给它的 flag 缺 FLAG_NOT_FOCUSABLE，会抢焦点。
          flag: locked ? OverlayFlag.clickThrough : OverlayFlag.defaultFlag,
          enableDrag: !locked,
          overlayTitle: '桌面歌词',
          overlayContent: '正在显示歌词',
        );
        _showing = true;
        _session++;
      } catch (e) {
        debugPrint('[dl-platform] showOverlay 失败（忽略）: $e');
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
      // 悬浮层据此识别每次重新显示，重置高度缓存并重新测量。
      'session': _session,
    });
    // 补发 showOverlay 之前到达的首帧（首帧丢失会导致开启后要等下一句）。
    final pending = _pendingFrame;
    if (pending != null) {
      _pendingFrame = null;
      await _send(_framePayload(pending));
    }
    // 原生窗口显隐：暂停时收起（成功前可能 Service 尚未就绪，带令牌重试），
    // 非暂停时确保恢复显示；首次 show 本来就是可见，调用是无害的幂等操作。
    if (paused) {
      unawaited(_hideNativeOverlay());
    } else {
      _visibilityToken++;
      await _setNativeVisible(true);
    }
  }

  Future<void> _setNativeVisible(bool visible) async {
    try {
      await FlutterOverlayWindow.setOverlayVisible(visible: visible);
    } catch (e) {
      // Service 已销毁 / 尚未就绪：忽略。
      debugPrint('[dl-platform] setOverlayVisible($visible) 失败（忽略）: $e');
    }
  }

  /// 收起原生窗口。Service 刚创建时 `instance` 可能还没赋值，短延迟重试。
  Future<void> _hideNativeOverlay() async {
    final token = ++_visibilityToken;
    for (var attempt = 0; attempt < 20; attempt++) {
      if (token != _visibilityToken || !_showing) return;
      try {
        final hidden =
            await FlutterOverlayWindow.setOverlayVisible(visible: false);
        if (hidden == true) return;
      } catch (_) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  @override
  Future<void> renderFrame(LyricsFrame frame) async {
    if (!_showing) {
      // 先暂存：setEnabled(true) 是「先推帧、再 apply(showOverlay)」。
      _pendingFrame = frame;
      return;
    }
    await _send(_framePayload(frame));
  }

  Map<String, Object?> _framePayload(LyricsFrame frame) => {
        'type': 'frame',
        ...frame.toMap(),
      };

  Future<void> _send(Map<String, Object?> payload) async {
    try {
      await FlutterOverlayWindow.shareData(payload);
    } catch (e) {
      // 悬浮层消失（用户手动关闭/系统回收）时忽略。
      debugPrint('[dl-platform] shareData(${payload['type']}) 失败（忽略）: $e');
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
          if (event['type'] == 'scroll') {
            return LyricsPlatformEvent(
              scrollActive: event['active'] as bool?,
            );
          }
          final x = (event['x'] as num?)?.toDouble();
          final y = (event['y'] as num?)?.toDouble();
          // 拖动结束的坐标既交给控制器落盘（跨重启），也立刻更新本进程的
          // 初始位置缓存——否则「关闭再开启」仍用启动时读到的旧坐标。
          if (x != null && y != null) {
            _savedX = x;
            _savedY = y;
          }
          return LyricsPlatformEvent(
            x: x,
            y: y,
            width: (event['width'] as num?)?.toDouble(),
          );
        }
        return const LyricsPlatformEvent();
      });

  @override
  Future<void> dispose() async {
    _visibilityToken++;
    _pendingFrame = null;
    if (!_showing) return;
    try {
      await FlutterOverlayWindow.closeOverlay();
    } catch (_) {}
    _showing = false;
  }
}
