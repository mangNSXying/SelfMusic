import 'dart:async';

import 'lyrics_frame.dart';
import 'lyrics_platform.dart';

/// HarmonyOS 悬浮歌词：系统 AVSession 桌面歌词组件（API 23+）。
///
/// 与三端自绘完全不同：系统自己承载悬浮窗、自己解析 LRC、自己跟进度。
/// 因此：
/// - [renderFrame] / [apply] 的样式部分都是 no-op；
/// - [supportsHighlightSetting] 为 false（设置页据此隐藏「桌面歌词高亮」项）；
/// - 开关通过 AVSession 桥（`selfmusic/avsession`）下发，不新建通道。
///
/// 能力探测必须**运行时**进行（`isDesktopLyricSupported`），不能用版本号
/// 硬判断。
class OhosLyricsPlatform implements DesktopLyricsPlatform {
  OhosLyricsPlatform({
    this.probeSupport,
    this.applyToSession,
    this.eventSource,
  });

  /// 运行时探测系统是否支持桌面歌词组件（由 `OhosMediaSessionBridge` 提供）。
  final Future<bool> Function()? probeSupport;

  /// 下发开关到系统会话（由 `OhosMediaSessionBridge` 提供）。
  final Future<void> Function(bool enabled, bool visible, bool locked)?
      applyToSession;

  /// 系统侧状态回传（可见性/锁定变化），由桥的事件流注入。
  final Stream<LyricsPlatformEvent>? eventSource;

  /// 探测完成回调（控制器据此刷新依赖 [isSupported] 的界面监听者）。
  void Function()? onSupportChanged;

  bool _supported = false;
  bool _probed = false;

  final _events = StreamController<LyricsPlatformEvent>.broadcast();
  StreamSubscription<LyricsPlatformEvent>? _eventSub;

  /// 供 ArkTS → Dart 回推系统侧状态变化（也可经 [eventSource] 注入）。
  void emitEvent(LyricsPlatformEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  @override
  bool get isSupported => _supported;

  @override
  bool get supportsHighlightSetting => false;

  /// 系统 AVSession 组件承载：观感与位置都不由我们决定。
  ///
  /// `locked` 本身是生效的（下发到 `setDesktopLyricState`，系统侧锁定
  /// 按钮的变化也会回传同步），所以设置页的锁定开关对鸿蒙开放；但样式类
  /// 设置与锁定 UI 的呈现仍归系统所有。
  @override
  bool get isSelfDrawn => false;

  /// 系统组件排版由系统决定，多栏设置不可用。
  @override
  bool get supportsMultiColumn => false;

  /// 系统组件自绘，无滚动可调。
  @override
  bool get supportsTextScroll => false;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<bool> requestPermission() async => true;

  /// 运行时探测（幂等）。
  ///
  /// 探测失败或系统不支持时保持 false，设置页随之隐藏相关项。
  Future<bool> probe() async {
    if (_probed) return _supported;
    _probed = true;
    final probe = probeSupport;
    if (probe == null) {
      _supported = false;
    } else {
      try {
        _supported = await probe();
      } catch (_) {
        _supported = false;
      }
    }
    final source = eventSource;
    if (source != null && _eventSub == null) {
      _eventSub = source.listen(emitEvent);
    }
    // 能力探测完成：通知控制器监听者重建依赖 isSupported 的界面。
    onSupportChanged?.call();
    return _supported;
  }

  @override
  Future<void> apply({
    required bool enabled,
    required bool visible,
    required bool locked,
    required LyricsStyle style,
    bool paused = false,
  }) async {
    // 样式由系统决定，只下发三态。暂停隐藏对系统组件等同于不可见。
    final apply = applyToSession;
    if (apply == null) return;
    try {
      await apply(enabled, visible && !paused, locked);
    } catch (_) {
      // 系统组件不可用（低版本/系统侧限制）时静默降级。
    }
  }

  @override
  Future<void> renderFrame(LyricsFrame frame) async {
    // 系统自己解析 metadata.lyric 并跟进度，此处无需下发。
  }

  @override
  Stream<LyricsPlatformEvent> get events => _events.stream;

  @override
  Future<void> dispose() async {
    await _eventSub?.cancel();
    _eventSub = null;
    await _events.close();
  }
}
