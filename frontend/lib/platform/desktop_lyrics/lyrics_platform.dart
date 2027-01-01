import 'lyrics_capabilities.dart';
import 'lyrics_frame.dart';
import 'lyrics_style.dart';

export 'lyrics_capabilities.dart';
export 'lyrics_style.dart';

/// 桌面悬浮歌词的平台实现接口。
///
/// 语义在四端必须一致：`enabled`（是否启用）/ `visible`（用户是否让窗口
/// 可见）/ `locked`（锁定后不可拖动，工具栏只剩锁按钮）。差异只在承载方式：
/// - Windows/Linux：原生分层窗口自绘
/// - Android：SYSTEM_ALERT_WINDOW 悬浮层（独立 Flutter 引擎）
/// - HarmonyOS：系统 AVSession 桌面歌词组件（不可自绘）
///
/// 约定：
/// - 所有方法都必须**幂等**，重复调用不报错；
/// - 任何平台异常都不应向上抛（音画不同步的歌词不该有能力影响播放），
///   失败只记日志；
/// - [renderFrame] 在鸿蒙是 no-op（系统自己解析 LRC 并跟进度）。
abstract class DesktopLyricsPlatform {
  /// 当前平台是否具备桌面歌词能力。
  ///
  /// 注意：鸿蒙必须**运行时探测**（API 23+ 才有系统组件），不能用版本号
  /// 硬判断。
  bool get isSupported;

  /// 当前呈现端的能力声明。
  ///
  /// 设置页、控制器和帧泵只读这里，不判断平台名称，也不再把「是否自绘」
  /// 「能否滚动」拆成多个可能互相矛盾的布尔开关。
  LyricsCapabilities get capabilities;

  /// 是否需要（以及是否已获得）跨应用悬浮权限。
  ///
  /// 桌面端恒为 true（无需权限）；Android 需 SYSTEM_ALERT_WINDOW。
  Future<bool> hasPermission();

  /// 请求悬浮权限。返回用户是否授予。
  ///
  /// 桌面端直接返回 true；鸿蒙走系统组件无需权限，返回 true。
  Future<bool> requestPermission();

  /// 同步完整配置：启用态 + 可见性 + 锁定 + 样式。
  ///
  /// [visible] 是**用户意图**（手动开关），[paused] 是当前是否因「暂停时隐藏」
  /// 而临时不可见。两者分开传是因为平台处理方式不同：
  /// - Windows/Linux：都是隐藏窗口，无差别；
  /// - Android：用户隐藏要销毁悬浮层，暂停隐藏只需清空内容（避免恢复时
  ///   重建独立引擎造成闪白）。
  Future<void> apply({
    required bool enabled,
    required bool visible,
    required bool locked,
    required LyricsStyle style,
    bool paused = false,
  });

  /// 下发一帧歌词。
  Future<void> renderFrame(LyricsFrame frame);

  /// 平台侧事件（拖动位置、系统开关变化）。
  Stream<LyricsPlatformEvent> get events;

  /// 释放原生资源（窗口销毁、服务停止）。
  Future<void> dispose();
}

/// 可选能力：平台能接收一次「下次显示时的初始位置」（逻辑像素）。
///
/// Android 悬浮层没有完整的窗口对齐/位置菜单能力，但拖拽后原生会回传
/// 位置；下次 showOverlay 时需要把记住的坐标作为 startPosition 传回去。
/// 与 [DesktopLyricsPositioning] 分开，避免 Android 被迫实现不支持的
/// 位置菜单/对齐方法。
abstract interface class DesktopLyricsInitialPositioning {
  Future<void> setInitialPosition(double x, double y);
}

/// 可选能力：桌面悬浮窗支持显式定位（逻辑像素）。
///
/// 仅 Windows/Linux 的窗口级实现实现该接口；Android 用
/// [DesktopLyricsInitialPositioning] 只恢复拖动位置，鸿蒙由系统承载不参与
/// 本地位置记忆。控制器用 capability 接口探测，避免给所有平台加空实现。
abstract interface class DesktopLyricsPositioning {
  /// 恢复上次保存的窗口左上角位置；[x]/[y] 为空时不做任何事。
  Future<void> setPosition(double? x, double? y);

  /// 展开/收起工具栏第二行的六个对齐动作。
  Future<void> togglePositionMenu();

  /// 执行一次单轴对齐；另一轴保持当前坐标不变。
  Future<void> align(LyricsWindowAlign align);
}

/// 窗口的单轴对齐动作。
enum LyricsWindowAlign {
  /// 顶边贴工作区顶部，x 不变。
  top,

  /// 底边贴工作区底部，x 不变。
  bottom,

  /// 左边贴工作区左侧，y 不变。
  left,

  /// 右边贴工作区右侧，y 不变。
  right,

  /// x 居中，y 不变。
  centerX,

  /// y 居中，x 不变。
  centerY,
}
