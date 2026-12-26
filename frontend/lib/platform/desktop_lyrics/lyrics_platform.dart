import 'lyrics_frame.dart';
import 'lyrics_style.dart';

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

  /// 是否支持「高亮方式」设置项。
  ///
  /// 只管高亮这一项。**不要**拿它当「是否自绘」的代理——那是
  /// [isSelfDrawn] 的职责，两者在四端恰好恒等纯属巧合。
  bool get supportsHighlightSetting;

  /// 桌面歌词的外观与交互是否由本应用自绘并负责。
  ///
  /// - Windows / Linux / Android：自绘，为 true。样式、工具栏、位置、
  ///   锁定交互全部由我们的 Dart 代码决定。
  /// - HarmonyOS：系统 AVSession 桌面歌词组件承载，为 false。样式与位置
  ///   由系统决定，我们只能开关显隐与下发锁定态。
  ///
  /// 用途：决定「样式类设置」是否可用、以及是否展示锁定开关这类与自绘
  /// chrome 绑定的入口。注意鸿蒙的 `locked` **本身是生效的**（会下发到
  /// `setDesktopLyricState`），只是锁定 UI 归系统所有，我们再放一个开关
  /// 只会与系统重复。
  bool get isSelfDrawn;

  /// 是否支持「多栏 / 显示下一句」这类横向排版设置。
  ///
  /// Android 悬浮层是**铺满屏幕**的透明窗口，双栏排版会让字幕区又窄又容易
  /// 截断，而且窗口越大，透明区域吃掉触摸的范围越大。因此 Android 固定为
  /// **单句模式**：
  /// - 渲染时强制 `showNextLine = false`（覆盖样式，不写回设置，避免污染
  ///   跨端同步的值）；
  /// - 设置页把「显示下一句」「当前句位置」置灰。
  ///
  /// 其余自绘平台为 true。
  bool get supportsMultiColumn;

  /// 是否支持「超长歌词按进度横向滚动」。
  ///
  /// 滚动要求整行文字都在可见画布内。Android 悬浮层的窗口是 matchParent
  /// 全屏、绘制是真实 Canvas（`CustomPaint` 默认不裁剪溢出内容），因此可以
  /// 直接在 Dart 侧平移绘制。
  ///
  /// Windows / Linux 走「Dart 出位图 → 原生贴图」：位图尺寸就是面板尺寸，
  /// 超出部分在光栅化时就被画布裁掉，滚动只会露出空白。要让它们支持滚动，
  /// 必须让位图比窗口宽、由原生按偏移采样——那是原生侧的改造，本期不做，
  /// 这两端继续用省略号截断。
  bool get supportsTextScroll;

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
