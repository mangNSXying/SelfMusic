/// 悬浮歌词的视觉样式与平台事件模型。
///
/// 独立成文件（不 import `app_settings.dart`）是为了打破循环依赖：
/// `app_settings.dart` 需要 `LyricsStyle` 做持久化，而 `lyrics_frame.dart`
/// 需要 `app_settings.dart` 里的 `DesktopLyricHighlight` 枚举。
///
/// 高亮模式在这里用 int 表达（0=整行，1=伪逐字），避免本文件反向依赖
/// 枚举定义；控制器负责把枚举转换成 int。
library;

import '../../theme/app_spacing.dart';

/// 悬浮层工具栏按钮。
///
/// 原生侧只回传「用户点了哪个」，不判断业务；Dart 侧统一分发
/// （见 `DesktopLyricsController.listenPlatformEvents`）。
///
/// [id] 是跨平台通道上的稳定字符串，改 enum 名不影响已发布的原生端。
enum LyricsToolbarAction {
  previous('prev', '上一首'),
  playPause('playPause', '播放/暂停'),
  next('next', '下一首'),
  favorite('favorite', '喜欢'),
  settings('settings', '歌词设置'),
  close('close', '关闭歌词'),
  lock('lock', '锁定');

  const LyricsToolbarAction(this.id, this.label);

  /// 通道上的稳定标识（原生侧按此回传）。
  final String id;

  /// 设置页展示用的中文名。
  final String label;

  /// 由通道标识解析；未知 id 返回 null（原生版本比 Dart 新时不崩）。
  static LyricsToolbarAction? fromId(String? id) {
    if (id == null || id.isEmpty) return null;
    for (final v in values) {
      if (v.id == id) return v;
    }
    return null;
  }

  /// 解析逗号分隔的配置串（设置页多选存的值）。
  ///
  /// 空串视为「未配置」，返回默认集合；非法 id 忽略。
  static List<LyricsToolbarAction> parseList(String? raw) {
    if (raw == null || raw.isEmpty) return defaultActions;
    final out = <LyricsToolbarAction>[];
    for (final part in raw.split(',')) {
      final v = fromId(part.trim());
      if (v != null && !out.contains(v)) out.add(v);
    }
    return out.isEmpty ? defaultActions : out;
  }

  /// 默认显示的按钮：播控三键 + 设置 + 关闭。
  ///
  /// 喜欢与锁定是低频操作，默认不占位（可在设置里开启）。
  static const List<LyricsToolbarAction> defaultActions = [
    previous,
    playPause,
    next,
    settings,
    close,
  ];

  /// 序列化为配置串。
  static String encodeList(List<LyricsToolbarAction> actions) =>
      actions.map((e) => e.id).join(',');
}

/// 悬浮歌词的视觉样式（桌面自绘层用；Android 悬浮层部分字段生效）。
///
/// 鸿蒙走系统组件，样式由系统决定，`apply` 的样式部分为 no-op。
///
/// 默认值针对「双行（当前句 + 译文 + 下一句）」排版调过：早期单行时代的
/// 34 号字/写死行距会把副行压没。
class LyricsStyle {
  final double fontSize;

  /// 主句字重（100–900，CSS/Flutter 口径）。
  ///
  /// Windows 映射到 `DWRITE_FONT_WEIGHT`、Linux 直接给
  /// `pango_font_description_set_weight`；译文/下一句固定常规字重，
  /// 靠字号与透明度拉开层级，不跟着变粗。
  final int fontWeight;

  /// 主句已唱/整行高亮色（ARGB 整数，原生层直接用）。
  final int textColor;

  /// 未唱部分颜色（伪逐字模式的淡化色；也是译文/下一句的基色）。
  final int inactiveColor;

  final int strokeColor;
  final double strokeWidth;
  final int backgroundColor;

  /// 背景不透明度（0..1）；同时作为「整条歌词面板」的显隐权重。
  final double opacity;

  final double backgroundRadius;

  /// 背景内边距（纵向）。
  final double backgroundPadding;

  final String? fontFamily;

  /// 自定义字体文件的绝对路径（原生侧自行加载）。
  ///
  /// 为什么需要它：Flutter 的 `FontLoader` 注册家族名是虚拟名
  /// （`SelfMusicCustomFont_<digest>`），DirectWrite / pango **看不到**，
  /// 只传 [fontFamily] 会让原生退回系统字体。所以连同文件路径一起下发，
  /// 原生按路径加载后用 [fontFamily]（文件内真实家族名）排版。
  final String? fontFilePath;

  final double? overlayWidth;

  /// 高亮模式（渲染分叉用；鸿蒙忽略）。
  final int highlightMode;

  /// 是否显示译文行 / 下一句预览。
  final bool showTranslation;
  final bool showNextLine;

  /// 主句 → 译文 的额外行距（逻辑像素）。
  final double lineGap;

  /// 译文 → 下一句 的额外行距（逻辑像素）。
  final double nextLineGap;

  /// 译文相对主句的字号比例。
  final double translationScale;

  /// 下一句相对主句的字号比例（比译文更小，拉开层级）。
  final double nextLineScale;

  /// 下一句相对 [inactiveColor] 的额外淡化比例（0..1，越小越淡）。
  final double nextLineOpacity;

  /// 工具栏要显示哪些按钮（空 = 不显示工具栏）。
  final List<LyricsToolbarAction> toolbarActions;

  /// 工具栏自动隐藏时长（秒）；0 = 不自动隐藏。
  final int toolbarAutoHideSec;

  const LyricsStyle({
    this.fontSize = 30,
    this.fontWeight = 600,
    this.textColor = 0xFFF6F7FF,
    this.inactiveColor = 0x88F6F7FF,
    this.strokeColor = 0x00000000,
    this.strokeWidth = 0,
    this.backgroundColor = 0x7A220A35,
    this.opacity = 0.96,
    this.backgroundRadius = kRadius16,
    this.backgroundPadding = kSpace16,
    this.fontFamily,
    this.fontFilePath,
    this.overlayWidth = 980,
    this.highlightMode = 0,
    this.showTranslation = true,
    this.showNextLine = true,
    this.lineGap = kSpace4,
    this.nextLineGap = kSpace8,
    this.translationScale = 0.60,
    this.nextLineScale = 0.58,
    this.nextLineOpacity = 0.45,
    this.toolbarActions = LyricsToolbarAction.defaultActions,
    this.toolbarAutoHideSec = 3,
  });

  Map<String, Object?> toMap() => {
        'fontSize': fontSize,
        'fontWeightValue': fontWeight,
        'textColorArgb': textColor,
        'inactiveColorArgb': inactiveColor,
        'strokeColorArgb': strokeColor,
        'strokeWidth': strokeWidth,
        'backgroundColorArgb': backgroundColor,
        'opacity': opacity,
        'backgroundRadius': backgroundRadius,
        'backgroundPadding': backgroundPadding,
        'fontFamily': fontFamily,
        'fontFilePath': fontFilePath,
        'overlayWidth': overlayWidth,
        'highlightMode': highlightMode,
        'showTranslation': showTranslation,
        'showNextLine': showNextLine,
        'lineGap': lineGap,
        'nextLineGap': nextLineGap,
        'translationScale': translationScale,
        'nextLineScale': nextLineScale,
        'nextLineOpacity': nextLineOpacity,
        'toolbarActions':
            LyricsToolbarAction.encodeList(toolbarActions),
        'toolbarAutoHideSec': toolbarAutoHideSec,
      };

  LyricsStyle copyWith({
    double? fontSize,
    int? fontWeight,
    int? textColor,
    int? inactiveColor,
    int? strokeColor,
    double? strokeWidth,
    int? backgroundColor,
    double? opacity,
    double? backgroundRadius,
    double? backgroundPadding,
    String? fontFamily,
    String? fontFilePath,
    double? overlayWidth,
    int? highlightMode,
    bool? showTranslation,
    bool? showNextLine,
    double? lineGap,
    double? nextLineGap,
    double? translationScale,
    double? nextLineScale,
    double? nextLineOpacity,
    List<LyricsToolbarAction>? toolbarActions,
    int? toolbarAutoHideSec,
  }) {
    return LyricsStyle(
      fontSize: fontSize ?? this.fontSize,
      fontWeight: fontWeight ?? this.fontWeight,
      textColor: textColor ?? this.textColor,
      inactiveColor: inactiveColor ?? this.inactiveColor,
      strokeColor: strokeColor ?? this.strokeColor,
      strokeWidth: strokeWidth ?? this.strokeWidth,
      backgroundColor: backgroundColor ?? this.backgroundColor,
      opacity: opacity ?? this.opacity,
      backgroundRadius: backgroundRadius ?? this.backgroundRadius,
      backgroundPadding: backgroundPadding ?? this.backgroundPadding,
      fontFamily: fontFamily ?? this.fontFamily,
      fontFilePath: fontFilePath ?? this.fontFilePath,
      overlayWidth: overlayWidth ?? this.overlayWidth,
      highlightMode: highlightMode ?? this.highlightMode,
      showTranslation: showTranslation ?? this.showTranslation,
      showNextLine: showNextLine ?? this.showNextLine,
      lineGap: lineGap ?? this.lineGap,
      nextLineGap: nextLineGap ?? this.nextLineGap,
      translationScale: translationScale ?? this.translationScale,
      nextLineScale: nextLineScale ?? this.nextLineScale,
      nextLineOpacity: nextLineOpacity ?? this.nextLineOpacity,
      toolbarActions: toolbarActions ?? this.toolbarActions,
      toolbarAutoHideSec: toolbarAutoHideSec ?? this.toolbarAutoHideSec,
    );
  }
}

/// 平台侧回传的事件（用户在系统 UI 上操作悬浮层）。
class LyricsPlatformEvent {
  /// 用户把悬浮层拖到了新位置（逻辑像素）。
  final double? x;
  final double? y;
  final double? width;

  /// 系统侧改变了可见性（鸿蒙系统设置的开关）。
  final bool? visible;

  /// 系统侧改变了锁定状态。
  final bool? locked;

  /// 用户点了悬浮层工具栏的某个按钮。
  final LyricsToolbarAction? action;

  const LyricsPlatformEvent({
    this.x,
    this.y,
    this.width,
    this.visible,
    this.locked,
    this.action,
  });
}
