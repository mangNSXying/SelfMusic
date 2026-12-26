/// 悬浮歌词的视觉样式与平台事件模型。
///
/// 独立成文件（不 import `app_settings.dart`）是为了打破循环依赖：
/// `app_settings.dart` 需要 `LyricsStyle` 做持久化，而 `lyrics_frame.dart`
/// 需要 `app_settings.dart` 里的 `DesktopLyricHighlight` 枚举。
///
/// 高亮模式在这里用 int 表达（0=整行，1=逐字），避免本文件反向依赖
/// 枚举定义；控制器负责把枚举转换成 int。
library;

import 'package:flutter/painting.dart' show Color;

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
  lock('lock', '锁定'),
  lyricAdvance('lyricAdvance', '快退'),
  lyricDelay('lyricDelay', '快进'),
  close('close', '关闭歌词'),

  // ── 位置工具（系统动作，不进入设置页的按钮多选）──
  //
  // 「窗口位置」按钮常驻在工具栏；点开后第二行出现六个单轴对齐动作。
  // 上下左右只改一个轴，不会顺手把另一个轴居中。
  position('position', '窗口位置'),
  alignTop('alignTop', '靠上'),
  alignBottom('alignBottom', '靠下'),
  alignLeft('alignLeft', '靠左'),
  alignRight('alignRight', '靠右'),
  alignCenterX('alignCenterX', '水平居中'),
  alignCenterY('alignCenterY', '竖直居中');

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
  ///
  /// 输出**按 [userSelectableActions] 的顺序归一化**，不保留串里的先后：
  /// 早期版本的枚举把 `close` 声明在 `lock` 之前，用户点过一次设置页的
  /// 「确定」就会把「关闭在锁定左侧」写进配置并长期留存。归一化后，
  /// 按钮位置只由枚举声明顺序决定，「关闭最右、锁定紧跟设置」始终成立。
  static List<LyricsToolbarAction> parseList(String? raw) {
    if (raw == null || raw.isEmpty) return defaultActions;
    final picked = <LyricsToolbarAction>{};
    for (final part in raw.split(',')) {
      final v = fromId(part.trim());
      // 系统动作由布局自动注入，不能从用户配置串里复活。
      if (v != null && !v.isSystemAction) picked.add(v);
    }
    if (picked.isEmpty) return defaultActions;
    return [
      for (final a in userSelectableActions)
        if (picked.contains(a)) a,
    ];
  }

  /// 第二行的六个对齐动作（顺序即渲染顺序）。
  static const List<LyricsToolbarAction> positionActions = [
    alignTop,
    alignBottom,
    alignLeft,
    alignRight,
    alignCenterX,
    alignCenterY,
  ];

  /// 系统动作：位置入口与六个对齐动作。设置页不展示、用户配置不保存。
  bool get isSystemAction => this == position || positionActions.contains(this);

  /// 用户可在设置页勾选的按钮（不含系统动作）。
  static List<LyricsToolbarAction> get userSelectableActions =>
      values.where((a) => !a.isSystemAction).toList(growable: false);

  /// 把常驻的「窗口位置」按钮插到「关闭」之前（保持关闭按钮在最后）。
  static List<LyricsToolbarAction> withPositionButton(
      List<LyricsToolbarAction> actions) {
    if (actions.isEmpty || actions.contains(position)) return actions;
    final out = [...actions];
    final closeIndex = out.indexOf(close);
    if (closeIndex >= 0) {
      out.insert(closeIndex, position);
    } else {
      out.add(position);
    }
    return out;
  }

  /// 默认显示的按钮：全选（与设置页多选框的默认勾选一致）。
  static const List<LyricsToolbarAction> defaultActions = [
    previous,
    playPause,
    next,
    favorite,
    settings,
    lock,
    lyricAdvance,
    lyricDelay,
    close,
  ];

  /// 旧版默认按钮集合（新增「快退/快进」之前）。
  ///
  /// 仅用于升级迁移：旧安装的样式 JSON 里若仍是这套集合，读取侧一次性
  /// 补成 [defaultActions]，否则老用户看不到新按钮。
  static const List<LyricsToolbarAction> legacyDefaultActions = [
    previous,
    playPause,
    next,
    favorite,
    settings,
    lock,
    close,
  ];

  /// 是否是旧版默认按钮集合（顺序无关）。
  static bool isLegacyDefaultList(List<LyricsToolbarAction> actions) =>
      actions.length == legacyDefaultActions.length &&
      actions.toSet().containsAll(legacyDefaultActions);

  /// 序列化为配置串。
  static String encodeList(List<LyricsToolbarAction> actions) =>
      actions.map((e) => e.id).join(',');
}

/// 双句左右布局里，当前句固定在哪侧。
///
/// 歌词是「左右两栏各一组原文 + 译文」，当前句不一定在左：
/// - [left] / [right]：当前句固定在指定侧（另一侧是下一句）；
/// - [auto]：每换一句就左右互换（当前句总落在上一句不在的那侧）。
///
/// 单句场景（末句之后没有下一句）不适用左右布局，始终居中单列。
enum LyricsCurrentSide {
  left('left', '当前句在左'),
  right('right', '当前句在右'),
  auto('auto', '自动交替');

  const LyricsCurrentSide(this.id, this.label);

  /// 通道上的稳定标识。
  final String id;

  /// 设置页展示名。
  final String label;

  static LyricsCurrentSide parse(String? v) {
    if (v == null || v.isEmpty) return LyricsCurrentSide.auto;
    for (final s in values) {
      if (s.id == v) return s;
    }
    return LyricsCurrentSide.auto;
  }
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

  /// 主句已唱/整行高亮色（ARGB 整数）。
  ///
  /// 默认值只是「跟随强调色」的兜底；真正生效的颜色见
  /// [textColorCustom] 与 `LyricsStyle.resolveColors()`。
  final int textColor;

  /// 未唱部分颜色（伪逐字模式的淡化色；也是译文/下一句的基色）。
  final int inactiveColor;

  /// 用户是否手动指定过主句颜色。
  ///
  /// false 时主句色跟随全局强调色（强调色改了歌词也跟着变）；
  /// true 时锁定用户选的颜色，调强调色不再覆盖。
  final bool textColorCustom;

  /// 用户是否手动指定过未唱颜色（语义同 [textColorCustom]）。
  final bool inactiveColorCustom;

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

  /// 悬浮层宽度占屏幕可用宽度的比例（0.30–1.00）。
  ///
  /// 早期是固定像素（980），换成百分比后能自适应不同分辨率——左右双栏
  /// 布局在 1080p 与 4K 上都需要「相对屏幕」的宽度才合理。
  final double widthPercent;

  /// 双句左右布局里当前句固定在哪侧。
  final LyricsCurrentSide currentSide;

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

  /// 下一句相对 [inactiveColor] 的额外淡化比例（0..1，越小越淡）。
  ///
  /// 左右双栏下下一句与当前句同字号同字重，只靠这个淡化色区分主次。
  final double nextLineOpacity;

  /// 工具栏要显示哪些按钮（空 = 不显示工具栏）。
  final List<LyricsToolbarAction> toolbarActions;

  /// 工具栏自动隐藏时长（秒）；0 = 不自动隐藏。
  final int toolbarAutoHideSec;

  const LyricsStyle({
    this.fontSize = 30,
    this.fontWeight = 400,
    this.textColor = 0xFFF6F7FF,
    this.inactiveColor = 0x88F6F7FF,
    this.textColorCustom = false,
    this.inactiveColorCustom = false,
    this.strokeColor = 0x00000000,
    this.strokeWidth = 0,
    this.backgroundColor = 0x7A220A35,
    this.opacity = 0.6,
    this.backgroundRadius = kRadius16,
    this.backgroundPadding = kSpace16,
    this.fontFamily,
    this.fontFilePath,
    this.widthPercent = 0.70,
    this.currentSide = LyricsCurrentSide.auto,
    this.highlightMode = 0,
    this.showTranslation = true,
    this.showNextLine = true,
    this.lineGap = kSpace4,
    this.nextLineGap = kSpace8,
    this.translationScale = 0.60,
    this.nextLineOpacity = 0.45,
    this.toolbarActions = LyricsToolbarAction.defaultActions,
    this.toolbarAutoHideSec = 1,
  });

  /// 把「跟随强调色」的默认色代入实际颜色。
  ///
  /// - 未手动设置过主句色：[accent] 本身；
  /// - 未手动设置过未唱色：强调色的淡化版（约 55% 不透明度）。
  ///
  /// 用户手动选过的那一项保持原值，所以调全局强调色不会覆盖自定义。
  LyricsStyle resolveColors(Color accent) {
    final accentArgb = accent.toARGB32();
    return copyWith(
      textColor: textColorCustom ? textColor : accentArgb,
      inactiveColor: inactiveColorCustom
          ? inactiveColor
          : _withAlpha(accentArgb, (0x88 * 255 / 0xFF).round()),
    );
  }

  static int _withAlpha(int argb, int alpha) =>
      ((alpha & 0xFF) << 24) | (argb & 0x00FFFFFF);

  Map<String, Object?> toMap() => {
        'fontSize': fontSize,
        'fontWeight': fontWeight,
        'textColorArgb': textColor,
        'inactiveColorArgb': inactiveColor,
        'textColorCustom': textColorCustom,
        'inactiveColorCustom': inactiveColorCustom,
        'strokeColorArgb': strokeColor,
        'strokeWidth': strokeWidth,
        'backgroundColorArgb': backgroundColor,
        'opacity': opacity,
        'backgroundRadius': backgroundRadius,
        'backgroundPadding': backgroundPadding,
        'fontFamily': fontFamily,
        'fontFilePath': fontFilePath,
        'widthPercent': widthPercent,
        'currentSide': currentSide.id,
        'highlightMode': highlightMode,
        'showTranslation': showTranslation,
        'showNextLine': showNextLine,
        'lineGap': lineGap,
        'nextLineGap': nextLineGap,
        'translationScale': translationScale,
        'nextLineOpacity': nextLineOpacity,
        'toolbarActions': LyricsToolbarAction.encodeList(toolbarActions),
        'toolbarAutoHideSec': toolbarAutoHideSec,
      };

  LyricsStyle copyWith({
    double? fontSize,
    int? fontWeight,
    int? textColor,
    int? inactiveColor,
    bool? textColorCustom,
    bool? inactiveColorCustom,
    int? strokeColor,
    double? strokeWidth,
    int? backgroundColor,
    double? opacity,
    double? backgroundRadius,
    double? backgroundPadding,
    String? fontFamily,
    String? fontFilePath,
    double? widthPercent,
    LyricsCurrentSide? currentSide,
    int? highlightMode,
    bool? showTranslation,
    bool? showNextLine,
    double? lineGap,
    double? nextLineGap,
    double? translationScale,
    double? nextLineOpacity,
    List<LyricsToolbarAction>? toolbarActions,
    int? toolbarAutoHideSec,
  }) {
    return LyricsStyle(
      fontSize: fontSize ?? this.fontSize,
      fontWeight: fontWeight ?? this.fontWeight,
      textColor: textColor ?? this.textColor,
      inactiveColor: inactiveColor ?? this.inactiveColor,
      textColorCustom: textColorCustom ?? this.textColorCustom,
      inactiveColorCustom: inactiveColorCustom ?? this.inactiveColorCustom,
      strokeColor: strokeColor ?? this.strokeColor,
      strokeWidth: strokeWidth ?? this.strokeWidth,
      backgroundColor: backgroundColor ?? this.backgroundColor,
      opacity: opacity ?? this.opacity,
      backgroundRadius: backgroundRadius ?? this.backgroundRadius,
      backgroundPadding: backgroundPadding ?? this.backgroundPadding,
      fontFamily: fontFamily ?? this.fontFamily,
      fontFilePath: fontFilePath ?? this.fontFilePath,
      widthPercent: widthPercent ?? this.widthPercent,
      currentSide: currentSide ?? this.currentSide,
      highlightMode: highlightMode ?? this.highlightMode,
      showTranslation: showTranslation ?? this.showTranslation,
      showNextLine: showNextLine ?? this.showNextLine,
      lineGap: lineGap ?? this.lineGap,
      nextLineGap: nextLineGap ?? this.nextLineGap,
      translationScale: translationScale ?? this.translationScale,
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

  /// 用户在悬浮层双击复位了位置，应清空本地保存的坐标。
  final bool resetPosition;

  /// 悬浮层当前句是否需要横向滚动（仅在变化时上报）。
  ///
  /// 整行高亮模式默认忽略纯进度变化以省 CPU；但超长句滚动依赖进度，
  /// 悬浮层检测到溢出后通过此事件让控制器临时恢复进度帧推送。
  final bool? scrollActive;

  /// 原生产生该事件时的 epoch 微秒（用于和原生日志对齐、计算派发延迟）。
  final int? nativeUs;

  const LyricsPlatformEvent({
    this.x,
    this.y,
    this.width,
    this.visible,
    this.locked,
    this.action,
    this.resetPosition = false,
    this.scrollActive,
    this.nativeUs,
  });
}
