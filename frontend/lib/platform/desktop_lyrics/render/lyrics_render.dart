import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../../theme/app_spacing.dart';
import '../lyrics_style.dart';

/// 三端共用的悬浮歌词绘制实现（**唯一一份样式代码**）。
///
/// 分工：
/// - 本文件决定「歌词长什么样」——排版、字号字重、颜色、双栏对齐、
///   伪逐字裁剪、工具栏外观；
/// - 平台层只决定「画在哪」：
///   - Android：`CustomPaint(painter: LyricsPainter(...))`；
///   - Windows/Linux：`renderLyricsBitmap()` 出 RGBA，交给原生贴到分层窗口。
///
/// 之所以先算 [LyricsLayout] 再画：悬浮层高度必须**先于**绘制确定
/// （窗口按内容高度自适应），而高度依赖文本度量结果。

/// 文字区相对**面板外沿**的内边距（4pt 网格 [kSpace24]）。
///
/// 必须大于 [LyricsStyle.backgroundPadding]（默认 [kSpace16]），否则文字会
/// 画到背景矩形的**外面**——这正是「背景比文字矮」的成因（旧实现纵向
/// 内边距只有 [kSpace8]）。
const double kLyricsPaddingH = kSpace24;
const double kLyricsPaddingV = kSpace24;

/// 左右双栏之间的间距（[kSpace24]）。
const double kLyricsColumnGap = kSpace24;

/// 工具栏单键的命中区尺寸。
///
/// 属**命中区尺寸**而非间距，与 Flutter 最小可点区域（48）同源的思路，
/// 不进 4pt 网格。
const double kLyricsToolbarButton = 40;

/// 工具栏占用的纵向高度（键高 + 上沿 [kSpace8]）。
const double kLyricsToolbarHeight = kLyricsToolbarButton + kSpace8;

/// 工具栏独立图层的逻辑高度（含上方内边距）。
///
/// 桌面端把工具栏从歌词内容图里拆出来单独下发：显隐/锁定/播放图标变化
/// 只需重传这一条窄带，不再重传 MB 级的整块歌词位图。
const double kLyricsToolbarStripHeight = kLyricsPaddingV + kLyricsToolbarHeight;

/// 工具栏独立图层的动态高度：位置行始终预留，展开时复用这一行。
double lyricsToolbarStripHeight({
  bool reservePositionRow = false,
  bool positionMenuOpen = false,
}) =>
    kLyricsPaddingV +
    kLyricsToolbarHeight * (reservePositionRow || positionMenuOpen ? 2 : 1);

/// 超长句的镜头偏移（内容相对可见栏左侧的平移量）。
///
/// 镜头与高亮共用同一个内容坐标 [focus]（0=句首，1=句尾）：
/// - `focus = 0` 露出句首；
/// - `focus = 1` 句尾正好贴住栏右缘；
/// - 线性进度下偏移与进度成正比，不做分段动画。
///
/// 内容未超出栏宽时始终返回 0。
double lyricsCameraOffset({
  required double contentWidth,
  required double viewportWidth,
  required double focus,
}) {
  final overflow = contentWidth - viewportWidth;
  if (overflow <= 0.01) return 0;
  return overflow * focus.clamp(0.0, 1.0);
}

/// 求出滚动镜头应使用的高亮坐标（0..1）。
///
/// 线性填充直接用行内进度；逐字模式用字素边界把「第几个字」换算成
/// 连续的内容坐标。高亮裁剪与镜头都消费这个值，所以逐字时间不均匀时
/// 两者也不会各走各的。
double lyricsScrollFocus({
  required double lineProgress,
  required double charProgress,
  required List<double> charEdges,
  required double contentWidth,
  required bool charDriven,
}) {
  final linear = lineProgress.clamp(0.0, 1.0);
  if (!charDriven || charEdges.isEmpty || contentWidth <= 0.01) {
    return linear;
  }
  final n = charEdges.length;
  final cp = charProgress.clamp(0.0, n.toDouble());
  if (cp <= 0) return 0;
  if (cp >= n) return 1;
  final full = cp.floor();
  final frac = cp - full;
  final x0 = full == 0 ? 0.0 : charEdges[full - 1];
  final x1 = charEdges[full];
  final x = x0 + (x1 - x0) * frac;
  return (x / contentWidth).clamp(0.0, 1.0);
}

/// 工具栏图标（与播放页、Android 悬浮层同一套 Material 图标）。
///
/// [locked] 只影响锁按钮：已锁显示实心锁、未锁显示开锁
/// （点它即在两态间切换，见控制器的 `handleToolbarAction`）。
IconData lyricsToolbarIcon(
  LyricsToolbarAction action, {
  required bool playing,
  bool locked = false,
}) {
  switch (action) {
    case LyricsToolbarAction.previous:
      return Icons.skip_previous_rounded;
    case LyricsToolbarAction.playPause:
      return playing ? Icons.pause_rounded : Icons.play_arrow_rounded;
    case LyricsToolbarAction.next:
      return Icons.skip_next_rounded;
    case LyricsToolbarAction.favorite:
      return Icons.favorite_border_rounded;
    case LyricsToolbarAction.settings:
      return Icons.tune_rounded;
    case LyricsToolbarAction.close:
      return Icons.close_rounded;
    case LyricsToolbarAction.lock:
      return locked ? Icons.lock_rounded : Icons.lock_open_rounded;
    case LyricsToolbarAction.lyricAdvance:
      return Icons.fast_rewind_rounded;
    case LyricsToolbarAction.lyricDelay:
      return Icons.fast_forward_rounded;
    case LyricsToolbarAction.position:
      return Icons.open_with_rounded;
    case LyricsToolbarAction.alignTop:
      return Icons.vertical_align_top_rounded;
    case LyricsToolbarAction.alignBottom:
      return Icons.vertical_align_bottom_rounded;
    case LyricsToolbarAction.alignLeft:
      return Icons.align_horizontal_left_rounded;
    case LyricsToolbarAction.alignRight:
      return Icons.align_horizontal_right_rounded;
    case LyricsToolbarAction.alignCenterX:
      return Icons.align_horizontal_center_rounded;
    case LyricsToolbarAction.alignCenterY:
      return Icons.align_vertical_center_rounded;
  }
}

/// 计算工具栏按钮的命中矩形与图标（不含歌词排版）。
///
/// 桌面端工具栏独立成层后，悬停/锁定/播放态变化只需要这一份布局来重画
/// 一条窄带，不必再为整块歌词做 TextPainter 排版。
List<LyricsButtonBox> buildToolbarButtons({
  required double width,
  required List<LyricsToolbarAction> actions,
  required bool playing,
  required bool locked,
  required Color color,
  bool positionMenuOpen = false,
  bool reservePositionRow = false,
}) {
  if (actions.isEmpty) return const [];
  // 位置行始终预留，收起时为空白；展开时六个对齐动作出现在上方。
  // 位置行计入面板高度，所以展开/收起只改这一行的像素，不重排歌词，
  // 也不会移动窗口。
  final rows = <List<LyricsToolbarAction>>[
    if (reservePositionRow)
      (positionMenuOpen && !locked)
          ? LyricsToolbarAction.positionActions
          : const <LyricsToolbarAction>[],
    actions,
  ];

  final buttons = <LyricsButtonBox>[];
  for (var rowIndex = 0; rowIndex < rows.length; rowIndex++) {
    final rowActions = rows[rowIndex];
    if (rowActions.isEmpty) continue;
    final count = rowActions.length;
    // 按钮数多 + 面板窄时（例如全选 9 个按钮、宽度只设 30%），按 40px 排会
    // 溢出面板两侧。这里把单键尺寸压到能放下为止，并相应缩小图标。
    final available = math.max(width - kLyricsPaddingH * 2, 1.0);
    final natural = count * kLyricsToolbarButton + (count - 1) * kSpace4;
    final scale = natural <= available ? 1.0 : available / natural;
    final buttonSize = kLyricsToolbarButton * scale;
    final gap = kSpace4 * scale;
    final total = count * buttonSize + (count - 1) * gap;
    var x = (width - total) / 2;
    final y = kLyricsPaddingV + rowIndex * kLyricsToolbarHeight;

    for (final action in rowActions) {
      final rect = Rect.fromLTWH(x, y, buttonSize, buttonSize);
      final iconData =
          lyricsToolbarIcon(action, playing: playing, locked: locked);
      final icon = TextPainter(
        text: TextSpan(
          text: String.fromCharCode(iconData.codePoint),
          style: TextStyle(
            fontFamily: iconData.fontFamily,
            package: iconData.fontPackage,
            fontSize: 22 * scale,
            color: color,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      buttons.add(LyricsButtonBox(
        action: action,
        rect: rect,
        icon: icon,
        iconOffset: Offset(
          rect.center.dx - icon.width / 2,
          rect.center.dy - icon.height / 2,
        ),
        active: positionMenuOpen && action == LyricsToolbarAction.position,
      ));
      x += buttonSize + gap;
    }
  }
  return buttons;
}

/// 绘制输入：样式 + 本帧内容 + 字体 + 工具栏状态。
///
/// 刻意只用基础字段（不引用 `LyricsFrame` / 设置层枚举）：Android 悬浮层跑在
/// **独立引擎**里，若依赖设置层会把整棵依赖树一起打进悬浮层。控制器负责把
/// 帧摊平后传进来。
class LyricsRenderSpec {
  const LyricsRenderSpec({
    required this.style,
    required this.current,
    this.translation,
    this.next,
    this.nextTranslation,
    this.lineProgress = 0,
    this.charProgress = 0,
    this.perChar = false,
    this.playing = false,
    this.karaoke = false,
    this.currentOnLeft = true,
    this.textScroll = false,
    this.fontFamily,
    this.toolbarVisible = false,
    this.toolbarActions = const [],
    this.locked = false,
    this.showPositionButton = false,
    this.positionMenuOpen = false,
  });

  final LyricsStyle style;

  final String current;
  final String? translation;
  final String? next;
  final String? nextTranslation;

  /// 当前句行内进度（0..1）。
  final double lineProgress;

  /// 当前句字级进度（单位：字素簇，0..字数）。仅 [perChar] 为 true 时有效。
  final double charProgress;

  /// 当前句是否有字级时间轴（有则按字填充，否则退回 [lineProgress]）。
  final bool perChar;

  final bool playing;

  /// 是否逐字高亮（`highlightMode == 1`）。
  final bool karaoke;

  /// 当前句在左（「自动交替」由控制器按句翻转后随帧下发）。
  final bool currentOnLeft;

  /// 是否允许超长句横向滚动（由端侧能力 `LyricsCapabilities.textScroll`
  /// 决定，见 `lyrics_capabilities.dart`）。
  ///
  /// 为 false 时走省略号截断——位图管线会把超出画布的部分裁掉，硬滚只会
  /// 露出空白。
  final bool textScroll;

  /// Flutter 侧家族名（自定义字体为 `SelfMusicCustomFont_<digest>`）。
  ///
  /// 改造后由 Dart 绘制，**不再需要原生家族名 + 字体路径**那条链路。
  final String? fontFamily;

  final bool toolbarVisible;
  final List<LyricsToolbarAction> toolbarActions;

  /// 是否已锁定：决定锁按钮显示开锁还是闭锁，同时让工具栏只保留锁按钮。
  ///
  /// 是否「可交互」由平台层单独处理（桌面端收窄穿透区域、Android 保持
  /// 整窗穿透），绘制层不参与该决策。
  final bool locked;

  /// 是否显示常驻的「窗口位置」按钮（仅桌面窗口级平台）。
  final bool showPositionButton;

  /// 「窗口位置」第二行是否展开；展开时六个对齐动作显示在原工具栏上方。
  final bool positionMenuOpen;

  /// 超长句后备策略：像素运输层放不下宽条带时，退回单行截断。
  ///
  /// 只改呈现策略，不动时间轴、样式或用户设置；调用方不会把降级写回配置。
  LyricsRenderSpec withoutTextScroll() => LyricsRenderSpec(
        style: style,
        current: current,
        translation: translation,
        next: next,
        nextTranslation: nextTranslation,
        lineProgress: lineProgress,
        charProgress: charProgress,
        perChar: perChar,
        playing: playing,
        karaoke: karaoke,
        currentOnLeft: currentOnLeft,
        textScroll: false,
        fontFamily: fontFamily,
        toolbarVisible: toolbarVisible,
        toolbarActions: toolbarActions,
        locked: locked,
        showPositionButton: showPositionButton,
        positionMenuOpen: positionMenuOpen,
      );
}

/// 一栏：原文（可能带按进度裁剪的已唱层）+ 可选译文。
class LyricsColumnBox {
  const LyricsColumnBox({
    required this.main,
    required this.mainDim,
    required this.mainOffset,
    this.sub,
    this.subDim,
    this.subOffset,
    required this.karaoke,
    this.clipRect,
    this.charEdges = const [],
    this.charDriven = false,
    this.scrollBaseDx,
    this.scrollOverflow = 0,
  });

  /// 主色文字（已唱/整行高亮）。
  final TextPainter main;

  /// 淡化色文字（未唱段、下一句），与 [main] 同字形同灰度位置。
  final TextPainter mainDim;

  final Offset mainOffset;
  final TextPainter? sub;

  /// 译文的淡化版本（当前句栏的译文也要跟着高亮走，见 [karaokeSub]）。
  final TextPainter? subDim;

  final Offset? subOffset;

  /// 是否按进度裁剪（只有当前句 + 逐字高亮为 true）。
  final bool karaoke;

  /// 主句的可见窗口：非空时绘制主句需裁到这个矩形内。
  ///
  /// 仅当文字超出栏宽、需要横向滚动时才有值。译文不参与滚动（它按栏宽
  /// 独立排版，超长仍是省略号）。
  final Rect? clipRect;

  /// 每个字素簇的**右边界 x**（相对主句排版的左原点，即 0 起算）。
  ///
  /// 空 = 本栏走线性填充（无字级时间轴，或是译文）。
  /// 长度可能小于文本字数：超长句被省略号截断时，只保留可见那几个字的边界。
  final List<double> charEdges;

  /// 滚动镜头是否由字级进度驱动（逐字高亮且本句有字素边界）。
  final bool charDriven;

  /// 横向镜头几何：`focus=0` 时的主句 x、可滚动溢出量。
  ///
  /// [mainOffset] 本身是按 build 时的进度算好的；有了这两个值，绘制层可以
  /// 只改进度重建一份轻量 column（复用全部 TextPainter），不必每帧重新排版。
  /// 可滚动栏统一从句首贴栏左缘开始，`scrollDirection` 恒为 +1（向右推进
  /// 镜头等于文字向左移），不再跟随静态对齐方向。`scrollOverflow == 0`
  /// 表示该栏不滚动。
  final double? scrollBaseDx;
  final double scrollOverflow;

  bool get scrollable => scrollOverflow > 0.01;

  /// 当前进度下本栏的镜头偏移。
  double scrollOffsetFor({
    required double lineProgress,
    required double charProgress,
  }) {
    if (!scrollable) return 0;
    final focus = lyricsScrollFocus(
      lineProgress: lineProgress,
      charProgress: charProgress,
      charEdges: charEdges,
      contentWidth: main.width,
      charDriven: charDriven,
    );
    return scrollOverflow * focus;
  }

  /// 按新的行/字进度重算镜头与高亮；不滚动时原样返回，不复制对象。
  LyricsColumnBox withProgress({
    required double lineProgress,
    required double charProgress,
  }) {
    if (!scrollable) return this;
    final dx = (scrollBaseDx ?? mainOffset.dx) -
        scrollOffsetFor(
          lineProgress: lineProgress,
          charProgress: charProgress,
        );
    return LyricsColumnBox(
      main: main,
      mainDim: mainDim,
      mainOffset: Offset(dx, mainOffset.dy),
      sub: sub,
      subDim: subDim,
      subOffset: subOffset,
      karaoke: karaoke,
      clipRect: clipRect,
      charEdges: charEdges,
      charDriven: charDriven,
      scrollBaseDx: scrollBaseDx,
      scrollOverflow: scrollOverflow,
    );
  }

  double get height => main.height + (sub == null ? 0 : sub!.height);
}

/// 工具栏一个按钮：命中矩形 + 图标。
class LyricsButtonBox {
  const LyricsButtonBox({
    required this.action,
    required this.rect,
    required this.icon,
    required this.iconOffset,
    this.active = false,
  });

  final LyricsToolbarAction action;

  /// 逻辑像素矩形；桌面端会换算成物理像素下发给原生做命中测试。
  final Rect rect;
  final TextPainter icon;
  final Offset iconOffset;

  /// 工具入口当前是否处于展开态（位置按钮用）。
  final bool active;
}

/// 一条「已唱带」：逐字高亮时按进度从左往右填充的矩形区域。
///
/// 原生拿到 `top` 图后，只需在这些带的 `[left, split_x)` 区间内把 `top`
/// 覆盖到 `base` 上，就能得到与 `full` 相同的画面。
///
/// 之所以要显式几何、而不是让原生「按整张图某个 x 阈值裁」：
/// 主句与译文的宽度不同（居中/右对齐时起点也不同），各自的进度分界
/// 必须分别计算，单一 x 阈值会算错。
class LyricsCaughtBand {
  const LyricsCaughtBand({
    required this.left,
    required this.top,
    required this.right,
    required this.bottom,
    required this.textLeft,
    required this.textWidth,
    this.charEdges = const [],
    this.splitX = 0,
  });

  /// 覆盖区域（含字形溢出的一点点余量，与 `full` 的 clipRect 一致）。
  final double left;
  final double top;
  final double right;
  final double bottom;

  /// 文字起点与宽度（线性填充时用：`split = textLeft + textWidth * progress`）。
  final double textLeft;
  final double textWidth;

  /// 字素右边界（相对 [textLeft]）。空 = 线性填充。
  final List<double> charEdges;

  /// 本帧已唱的绝对 x 分界（由 [resolved] 算好）。
  ///
  /// 原生只认这个值：它不需要知道进度语义（线性 / 逐字），也不必重复做
  /// 一遍字符查表——几何与时间轴都只存在 Dart 一侧。
  final double splitX;

  /// 按当前进度算出一条可下发的带。
  LyricsCaughtBand resolved({
    required double lineProgress,
    required double charProgress,
  }) {
    final edges = charEdges;
    double split;
    if (edges.isEmpty) {
      final p = lineProgress.clamp(0.0, 1.0);
      // 唱满时把分界放到带右缘：字形可能向排版宽度右侧溢出，仍应全部
      // 属于已唱段（层合成时 top 在文字外是透明的，不影响其它区域）。
      split = p >= 0.999 ? right : textLeft + textWidth * p;
    } else {
      // 逐字：进度单位是「第几个字」。整字前缀直接取边界，当前字按小数
      // 比例在它自己的宽度内推进——这就是与线性插值的本质区别。
      final n = edges.length;
      final p = charProgress.clamp(0.0, n.toDouble());
      if (p >= n) {
        split = right;
      } else {
        final full = p.floor();
        final frac = p - full;
        final x0 = full == 0 ? 0.0 : edges[full - 1];
        final x1 = edges[full];
        split = textLeft + x0 + (x1 - x0) * frac;
      }
    }
    return LyricsCaughtBand(
      left: left,
      top: top,
      right: right,
      bottom: bottom,
      textLeft: textLeft,
      textWidth: textWidth,
      charEdges: edges,
      splitX: split,
    );
  }

  Map<String, Object?> toMap() => {
        'left': left,
        'top': top,
        'right': right,
        'bottom': bottom,
        'textLeft': textLeft,
        'textWidth': textWidth,
        // 原生只用这个：绝对 x 分界，不再自己按进度算。
        'splitX': splitX,
      };
}

/// 一帧的完整绘制指令。
class LyricsLayout {
  const LyricsLayout({
    required this.size,
    required this.background,
    required this.backgroundRadius,
    required this.backgroundColor,
    required this.columns,
    required this.buttons,
    required this.progress,
    this.charProgress = 0,
    this.strokeColor,
    required this.strokeWidth,
    required this.semanticLabel,
    this.caughtBands = const [],
    this.toolbarVisible = false,
    this.positionMenuOpen = false,
  });

  /// 面板逻辑尺寸（含工具栏）。
  final Size size;
  final Rect background;
  final double backgroundRadius;
  final Color backgroundColor;
  final List<LyricsColumnBox> columns;
  final List<LyricsButtonBox> buttons;

  /// 当前句行内进度（0..1）。用于线性填充、横向滚动。
  final double progress;

  /// 当前句字级进度（单位：字素簇）。有字级时间轴时优先用它填充。
  final double charProgress;

  final Color? strokeColor;
  final double strokeWidth;

  /// 无障碍语义（整个悬浮层读作一句歌词）。
  final String semanticLabel;

  /// 伪逐字时的已唱带（无 karaoke 栏时为空）。
  ///
  /// 桌面端分层模式下，原生按这些带 + `progress` 把 `top` 合成到 `base`
  /// 上，等价于 [LyricsBitmapLayer.full] 的裁剪结果。
  final List<LyricsCaughtBand> caughtBands;

  /// 工具栏图标是否绘制。
  ///
  /// 与 [buttons] 故意分开：桌面端锁定后工具栏不再常驻，但原生仍需要一个
  /// 按钮热区来「悬停唤出」锁图标。因此 [buttons] 可以在隐藏时保留（供
  /// 命中测试），而绘制只看这个标志。
  final bool toolbarVisible;

  /// 布局生成时「窗口位置」第二行是否展开。
  ///
  /// 平台层用它丢弃过期的 onLayout 回调：展开/收起是异步的，旧内容帧可能
  /// 在第二行已展开后才完成，若照单全收会把新命中矩形覆盖回单行。
  final bool positionMenuOpen;

  double get width => size.width;
  double get height => size.height;

  /// 当前布局里是否存在需要横向滚动的栏（仅真实 Canvas 平台会置位）。
  bool get hasScrollOverflow => columns.any((c) => c.scrollable);

  /// 按新的行/字进度生成轻量绘制布局：复用全部已排版 TextPainter，
  /// 只重算可滚动栏的镜头与高亮进度，不重新做任何文字排版。
  ///
  /// 逐帧绘制必须同时传行进度与字进度：只改行进度会让逐字高亮停在旧帧，
  /// 而镜头已经按新进度移动，两者就会错位。
  LyricsLayout withProgress({
    required double lineProgress,
    required double charProgress,
  }) {
    if (!hasScrollOverflow) return this;
    final p = lineProgress.clamp(0.0, 1.0);
    final cp = charProgress.clamp(0.0, charEdgesMax);
    return LyricsLayout(
      size: size,
      background: background,
      backgroundRadius: backgroundRadius,
      backgroundColor: backgroundColor,
      columns: [
        for (final c in columns)
          c.withProgress(lineProgress: p, charProgress: cp),
      ],
      buttons: buttons,
      progress: p,
      charProgress: cp,
      strokeColor: strokeColor,
      strokeWidth: strokeWidth,
      semanticLabel: semanticLabel,
      caughtBands: caughtBands,
      toolbarVisible: toolbarVisible,
      positionMenuOpen: positionMenuOpen,
    );
  }

  /// 兼容旧调用：只更新行进度，字进度沿用布局自带的值。
  LyricsLayout withScrollProgress(double progress) => withProgress(
        lineProgress: progress,
        charProgress: charProgress,
      );

  double get charEdgesMax {
    var max = 0;
    for (final c in columns) {
      if (c.charEdges.length > max) max = c.charEdges.length;
    }
    return max.toDouble();
  }

  /// 工具栏按钮命中矩形。
  ///
  /// 即使工具栏当前不绘制也会给出（见 [toolbarVisible]）：桌面端需要用这些
  /// 矩形在悬停时第一时间接收点击，避免「移上去马上点」落空。
  List<Rect> get buttonRects => [for (final b in buttons) b.rect];

  /// 命中的按钮（无命中返回 null）。
  LyricsToolbarAction? hitTestToolbar(Offset point) {
    for (final b in buttons) {
      if (b.rect.contains(point)) return b.action;
    }
    return null;
  }
}

/// 按与旧原生实现一致的规则算出布局。
///
/// [width] 为面板逻辑宽度（= 屏幕可用宽度 × `widthPercent`）。
LyricsLayout buildLyricsLayout(LyricsRenderSpec spec, {required double width}) {
  final style = spec.style;
  final mainText = spec.current.isEmpty ? '♪' : spec.current;

  final hasNext = style.showNextLine && (spec.next?.isNotEmpty ?? false);
  final hasTranslation =
      style.showTranslation && (spec.translation?.isNotEmpty ?? false);
  final nextHasTranslation =
      style.showTranslation && (spec.nextTranslation?.isNotEmpty ?? false);

  final areaW = math.max(width - kLyricsPaddingH * 2, 8.0);
  final colW = hasNext ? math.max((areaW - kLyricsColumnGap) / 2, 40.0) : areaW;

  final mainStyle = TextStyle(
    fontFamily: spec.fontFamily,
    fontSize: style.fontSize,
    fontWeight: _weightOf(style.fontWeight),
    height: 1.25,
  );
  final subStyle = mainStyle.copyWith(
    fontSize: style.fontSize * style.translationScale,
    fontWeight: FontWeight.normal,
    height: 1.25,
  );
  // 下一句与当前句同字号同字重，只靠透明度淡化区分主次
  // （文档口径：相对 inactiveColor 的**额外**淡化比例）。
  final nextColor = _fade(Color(style.inactiveColor), style.nextLineOpacity);

  TextPainter layoutText(String text, TextStyle st,
          {bool allowOverflow = false}) =>
      TextPainter(
        text: TextSpan(text: text, style: st),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        // 允许溢出的栏不做省略号截断：完整排版后由绘制阶段做横向滚动。
        ellipsis: allowOverflow ? null : '…',
        textWidthBasis: TextWidthBasis.longestLine,
      )..layout(maxWidth: allowOverflow ? double.infinity : colW);

  final mainColor = Color(style.textColor);
  final dimColor = Color(style.inactiveColor);

  // 当前句是否完整排版（不截断）：只有真实 Canvas 平台能滚动，位图管线
  // 必须继续截断，否则超出画布的部分在光栅化时就被裁掉。
  final allowOverflow = spec.textScroll;
  final curMain = layoutText(mainText, mainStyle.copyWith(color: mainColor),
      allowOverflow: allowOverflow);
  final curDim = layoutText(mainText, mainStyle.copyWith(color: dimColor),
      allowOverflow: allowOverflow);
  // 当前句的译文跟随高亮：整行模式下直接用主色；伪逐字模式下也有一份
  // 主色版本，由绘制阶段按行内进度做同样的裁剪（与主句口径一致）。
  final curSub = hasTranslation
      ? layoutText(spec.translation!, subStyle.copyWith(color: mainColor))
      : null;
  final curSubDim = hasTranslation
      ? layoutText(spec.translation!, subStyle.copyWith(color: dimColor))
      : null;

  final nextMain = hasNext
      ? layoutText(spec.next!, mainStyle.copyWith(color: nextColor))
      : null;
  final nextSub = nextMain != null && nextHasTranslation
      ? layoutText(spec.nextTranslation!, subStyle.copyWith(color: dimColor))
      : null;

  // 字素右边界：只有「逐字高亮 + 本帧有字级时间轴」才需要。
  //
  // 在布局阶段算一次（每行只算一次，不是每帧），之后绘制与原生合成都只
  // 用这组固定边界 + 一个标量进度。
  final curCharEdges = (spec.karaoke && spec.perChar)
      ? _charEdgesOf(curMain, mainText)
      : const <double>[];

  double columnHeight(TextPainter main, TextPainter? sub) =>
      main.height + (sub == null ? 0 : style.lineGap + sub.height);

  final contentH = math.max(
    columnHeight(curMain, curSub),
    nextMain == null ? 0.0 : columnHeight(nextMain, nextSub),
  );

  // 工具栏区**恒定预留**：桌面平台始终给位置行留一行，另有普通工具栏行。
  // 这个高度计入面板，与位置菜单是否展开无关；展开/收起只重画位置行，
  // 不会重排歌词或改变窗口尺寸。
  // 锁定态只保留锁按钮：其它按钮既不生成也不可点，避免锁定后误触。
  var toolbarActions =
      spec.locked ? const [LyricsToolbarAction.lock] : spec.toolbarActions;
  if (!spec.locked && spec.showPositionButton) {
    toolbarActions = LyricsToolbarAction.withPositionButton(toolbarActions);
  }
  // 桌面窗口级平台始终给「位置行」留一行：收起时该行完全透明，展开时
  // 复用同一行画六个对齐动作。这样展开/收起不会重排歌词，也不会移动窗口。
  final reserveToolbar = toolbarActions.isNotEmpty || spec.showPositionButton;
  final toolbarRows = spec.showPositionButton ? 2 : 1;
  final toolbarH = reserveToolbar ? kLyricsToolbarHeight * toolbarRows : 0.0;
  final contentTop = kLyricsPaddingV + toolbarH;
  final height = contentTop + contentH + kLyricsPaddingV;

  // 背景只包歌词区，**不包工具栏那一行**。
  //
  // 顶部：理想位置是歌词区上方留出 [pad]，但工具栏占着
  // [kLyricsPaddingV, contentTop)，两者重叠时以上者的下沿为准——否则
  // 背景色会盖住工具栏按钮（`backgroundPadding` 比工具栏高度小，直接
  // 用 `contentTop - pad` 会侵入按钮行）。
  // 底部：面板底边留 [kLyricsPaddingV]，背景到它上方为止。
  final pad = style.backgroundPadding;
  final toolbarBottom = reserveToolbar
      ? kLyricsPaddingV +
          (toolbarRows - 1) * kLyricsToolbarHeight +
          kLyricsToolbarButton
      : 0.0;
  final bgTop = math.max(contentTop - pad, toolbarBottom);
  final background = Rect.fromLTWH(
    pad,
    bgTop,
    math.max(width - pad * 2, 0),
    math.max(height - bgTop - pad, 0),
  );

  final currentOnLeft = spec.currentOnLeft || !hasNext;
  final columns = <LyricsColumnBox>[];

  void addColumn({
    required TextPainter main,
    required TextPainter dim,
    required TextPainter? sub,
    required TextPainter? subDim,
    required bool karaoke,
    required bool alignLeft,
    required double colX,
    bool scrollable = false,
    bool charDriven = false,
    List<double> charEdges = const [],
  }) {
    // 可滚动栏：整句完整排版后可能超出栏宽。镜头与高亮共用同一个内容
    // 坐标（句首=0、句尾=1）：0% 句首贴栏左缘，100% 句尾正好露出。
    // 超出后不再沿用静态居中/右对齐——否则开头或结尾会一开始就被裁掉。
    final overflow = scrollable ? math.max(main.width - colW, 0.0) : 0.0;
    final progress = spec.lineProgress.clamp(0.0, 1.0);
    final alignX = alignLeft ? colX : colX + colW - main.width;
    final focus = lyricsScrollFocus(
      lineProgress: progress,
      charProgress: spec.charProgress,
      charEdges: charEdges,
      contentWidth: main.width,
      charDriven: charDriven,
    );
    final baseX = overflow > 0.01 ? colX : alignX;
    final mainX = baseX - overflow * focus;
    final mainY = contentTop + (contentH - columnHeight(main, sub)) / 2;
    columns.add(LyricsColumnBox(
      main: main,
      mainDim: dim,
      mainOffset: Offset(mainX, mainY),
      sub: sub,
      subDim: subDim,
      subOffset: sub == null
          ? null
          : Offset(
              alignLeft ? colX : colX + colW - sub.width,
              mainY + main.height + style.lineGap,
            ),
      karaoke: karaoke,
      // 栏内可见区：绘制时裁到这个矩形，滚动才有「窗口」效果。
      clipRect: overflow > 0.01
          ? Rect.fromLTWH(colX, mainY - 2, colW, main.height + 4)
          : null,
      charEdges: charEdges,
      charDriven: charDriven,
      scrollBaseDx: baseX,
      scrollOverflow: overflow,
    ));
  }

  if (hasNext && nextMain != null) {
    const leftX = kLyricsPaddingH;
    final rightX = kLyricsPaddingH + areaW - colW;
    addColumn(
      main: curMain,
      dim: curDim,
      sub: curSub,
      subDim: curSubDim,
      karaoke: spec.karaoke,
      alignLeft: currentOnLeft,
      colX: currentOnLeft ? leftX : rightX,
      scrollable: allowOverflow,
      charDriven: spec.karaoke && spec.perChar,
      charEdges: curCharEdges,
    );
    addColumn(
      main: nextMain,
      dim: nextMain,
      // 下一句的译文保持淡化，不参与高亮。
      sub: nextSub,
      subDim: null,
      karaoke: false,
      alignLeft: !currentOnLeft,
      colX: currentOnLeft ? rightX : leftX,
    );
  } else {
    // 单句：短句整行居中；超长句句首贴文字区左缘，随进度滚动到句尾贴右缘。
    final overflow = allowOverflow ? math.max(curMain.width - areaW, 0.0) : 0.0;
    final progress = spec.lineProgress.clamp(0.0, 1.0);
    final charDriven = spec.karaoke && spec.perChar;
    final focus = lyricsScrollFocus(
      lineProgress: progress,
      charProgress: spec.charProgress,
      charEdges: curCharEdges,
      contentWidth: curMain.width,
      charDriven: charDriven,
    );
    final alignX = kLyricsPaddingH + (areaW - curMain.width) / 2;
    final baseX = overflow > 0.01 ? kLyricsPaddingH : alignX;
    final mainX = baseX - overflow * focus;
    // 单句居中必须按「主句 + 译文」整栏高度居中，不能只看主句：否则带译文
    // 时整栏会向下溢出 contentH，译文底边贴到面板边缘、底边距消失。
    final mainY = contentTop + (contentH - columnHeight(curMain, curSub)) / 2;
    columns.add(LyricsColumnBox(
      main: curMain,
      mainDim: curDim,
      mainOffset: Offset(mainX, mainY),
      sub: curSub,
      subDim: curSubDim,
      subOffset: curSub == null
          ? null
          : Offset(
              kLyricsPaddingH + (areaW - curSub.width) / 2,
              mainY + curMain.height + style.lineGap,
            ),
      karaoke: spec.karaoke,
      clipRect: overflow > 0.01
          ? Rect.fromLTWH(kLyricsPaddingH, mainY - 2, areaW, curMain.height + 4)
          : null,
      charEdges: curCharEdges,
      charDriven: charDriven,
      scrollBaseDx: baseX,
      scrollOverflow: overflow,
    ));
  }

  // 无论工具栏是否绘制都生成按钮：桌面端要靠这些命中矩形在悬停时立即
  // 接收点击（平台线程忙时，等 Dart 回传矩形会让首次点击落空）。
  // 高度已由上面的 reserveToolbar 恒定预留，显隐不再影响布局。
  final buttons = reserveToolbar
      ? buildToolbarButtons(
          width: width,
          actions: toolbarActions,
          playing: spec.playing,
          locked: spec.locked,
          color: mainColor,
          positionMenuOpen: spec.positionMenuOpen,
          reservePositionRow: spec.showPositionButton,
        )
      : const <LyricsButtonBox>[];

  // 伪逐字进度带：原生按这些几何把 top 图裁到「已唱」区间覆盖 base。
  // 几何与 _paintColumn 的 clipRect 保持完全一致（含 ±1/±2 的溢出余量），
  // 否则合成结果会和单图模式对不上。
  final caughtBands = <LyricsCaughtBand>[];
  for (final column in columns) {
    if (!column.karaoke) continue;
    void addBand(TextPainter painter, Offset offset,
        {List<double> charEdges = const []}) {
      caughtBands.add(LyricsCaughtBand(
        left: offset.dx - 1,
        top: offset.dy - 2,
        right: offset.dx + painter.width + 1,
        bottom: offset.dy + painter.height + 2,
        textLeft: offset.dx,
        textWidth: painter.width,
        charEdges: charEdges,
      ));
    }

    // 主句带字素边界（逐字时），译文没有字级时间轴，走线性。
    addBand(column.main, column.mainOffset, charEdges: column.charEdges);
    final sub = column.sub;
    final subOffset = column.subOffset;
    if (sub != null && subOffset != null) addBand(sub, subOffset);
  }

  return LyricsLayout(
    size: Size(width, height),
    background: background,
    backgroundRadius: style.backgroundRadius,
    backgroundColor: _fade(Color(style.backgroundColor), style.opacity),
    columns: columns,
    buttons: buttons,
    progress: spec.lineProgress.clamp(0.0, 1.0),
    charProgress: spec.charProgress,
    strokeColor: style.strokeWidth > 0 ? Color(style.strokeColor) : null,
    strokeWidth: style.strokeWidth,
    semanticLabel: mainText,
    caughtBands: caughtBands,
    toolbarVisible: spec.toolbarVisible,
    positionMenuOpen: spec.positionMenuOpen,
  );
}

/// 算出每个字素簇的右边界 x（相对排版左原点）。
///
/// 用「累计前缀选区」而不是遍历盒子：`getBoxesForSelection` 是**按行**
/// 返回盒子的，单行时只有一个整行盒子，拿盒子下标当字素下标会让整行在
/// 第一个字的时长内就填满（播放页的 `perCharFillPath` 注释里记录过这个坑）。
///
/// 超长句被省略号截断时，截断之后的字素取不到盒子，这里直接停下——
/// 返回的边界数少于字数，对应「可见的那几个字」。它们本来就是看不见的，
/// 不参与填充不影响观感。
List<double> _charEdgesOf(TextPainter painter, String text) {
  final out = <double>[];
  var acc = 0;
  for (final c in text.characters) {
    acc += c.length;
    final List<TextBox> boxes;
    try {
      boxes = painter.getBoxesForSelection(
        TextSelection(baseOffset: 0, extentOffset: acc),
      );
    } catch (_) {
      break; // 选区超出已排版范围（截断/异常）时停止。
    }
    if (boxes.isEmpty) break;
    out.add(boxes.last.right);
  }
  return out;
}

/// 逐字填充区域：已唱满的字整段 + 当前字按小数比例横切。
///
/// 返回**画布坐标**下的 Path（已叠加 [offset]）。用一个 Path 而不是单矩形，
/// 是为了给后续支持折行留口子——现在桌面端是单行，退化成若干个横向矩形。
Path _charFillPath(
  List<double> edges,
  double charProgress,
  Offset offset,
  double height,
) {
  final path = Path();
  final n = edges.length;
  if (n == 0) return path;

  final top = offset.dy - 2;
  final bottom = offset.dy + height + 2;
  final p = charProgress.clamp(0.0, n.toDouble());

  if (p >= n) {
    path.addRect(Rect.fromLTRB(offset.dx, top, offset.dx + edges.last, bottom));
    return path;
  }

  final full = p.floor();
  final frac = p - full;

  // 已唱满的前缀：一个字素到它的右边界为止。
  if (full > 0) {
    path.addRect(
        Rect.fromLTRB(offset.dx, top, offset.dx + edges[full - 1], bottom));
  }
  // 当前字按小数比例推进。
  if (frac > 0) {
    final x0 = full == 0 ? 0.0 : edges[full - 1];
    final x1 = edges[full];
    path.addRect(Rect.fromLTRB(
      offset.dx + x0,
      top,
      offset.dx + x0 + (x1 - x0) * frac,
      bottom,
    ));
  }
  return path;
}

/// 位图分层（桌面端伪逐字优化用）。
///
/// 伪逐字模式下，行内进度只改变**已唱段的裁剪位置**，文字/排版/颜色/
/// 工具栏都不变。若每帧重传整块像素，成本全花在重复内容上（见
/// `PATCHES.md` 的性能说明）。
///
/// 拆成两张后，换句时各传一次，行内只传一个 progress，由原生裁剪合成：
/// - [base]：完整画面，但当前句用未唱色（含背景、下一句、工具栏、描边）；
/// - [top]：**只有**当前句文字与其译文（已唱色），其余全透明。
///
/// `base` 打底 + `top` 裁到 `[0, split)` 覆盖，与 [full] 的像素结果一致。
enum LyricsBitmapLayer {
  /// 单图模式：与改造前完全相同的完整画面（Android 与整行高亮用它）。
  full,

  /// 分层模式的底图：背景 + 各栏未唱色文字 + 工具栏 + 描边。
  base,

  /// 分层模式的覆盖图：只有当前句栏的文字（已唱色），无背景/工具栏/描边。
  top,
}

/// 把布局画到画布上（三端共用）。
///
/// [layer] 默认为 [LyricsBitmapLayer.full]，行为与拆分前完全一致。
void paintLyricsLayout(
  Canvas canvas,
  LyricsLayout layout, {
  LyricsBitmapLayer layer = LyricsBitmapLayer.full,
  bool omitScrollingMain = false,
}) {
  // top 层是纯覆盖层：背景、工具栏、描边、下一句都不能出现，否则合成时
  // 会把这些内容重复叠加一遍。
  final paintBackground =
      layer != LyricsBitmapLayer.top && layout.backgroundColor.a > 0;
  // 工具栏是独立图层（桌面端由原生单独合成，Android 仍并入 full）。
  // base/top 都不能画按钮，否则显隐工具栏仍要重传整块歌词图。
  final paintButtons = layer == LyricsBitmapLayer.full;

  if (paintBackground) {
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        layout.background,
        Radius.circular(layout.backgroundRadius),
      ),
      Paint()..color = layout.backgroundColor,
    );
  }

  for (final column in layout.columns) {
    _paintColumn(
      canvas,
      layout,
      column,
      layer,
      omitScrollingMain: omitScrollingMain,
    );
  }

  if (paintButtons && layout.toolbarVisible) {
    _paintToolbarButtons(canvas, layout.buttons);
  }
}

/// 画工具栏按钮；激活项先垫一层淡色圆角底。
void _paintToolbarButtons(Canvas canvas, List<LyricsButtonBox> buttons) {
  for (final button in buttons) {
    final iconColor = button.icon.text?.style?.color ?? const Color(0xFFFFFFFF);
    if (button.active) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          button.rect.deflate(2),
          const Radius.circular(10),
        ),
        Paint()..color = iconColor.withValues(alpha: 0.16),
      );
    }
    button.icon.paint(canvas, button.iconOffset);
  }
}

void _paintColumn(
  Canvas canvas,
  LyricsLayout layout,
  LyricsColumnBox column,
  LyricsBitmapLayer layer, {
  bool omitScrollingMain = false,
}) {
  // top 层只负责「当前句的已唱文字」。非 karaoke 栏（下一句、单句非逐字）
  // 一律不画——它们已经在 base 里了。
  if (layer == LyricsBitmapLayer.top && !column.karaoke) return;

  final main = column.main;
  final offset = column.mainOffset;

  // 超长句走宽条带时，固定底图不再画该栏正文（正文由可横向裁切条带
  // 单独承载）；译文仍留在固定底图里，不跟着镜头滚动。
  final skipMain = omitScrollingMain && column.scrollable;

  if (!skipMain) {
    // 滚动窗口：描边与正文都必须裁到栏内，否则超长句的描边会越过栏界、
    // 画到下一句或面板外（分层/宽条带路径尤其明显）。
    final clip = column.clipRect;
    if (clip != null) {
      canvas.save();
      canvas.clipRect(clip);
    }

    // 描边垫在填充下面（浅色壁纸下更清晰）。
    // top 层不画描边：描边属于 base，重复画会让已唱段边缘变粗。
    final stroke = layout.strokeColor;
    if (layer != LyricsBitmapLayer.top &&
        stroke != null &&
        layout.strokeWidth > 0) {
      final strokePainter = TextPainter(
        text: TextSpan(
          text: main.plainText,
          style: _strokeStyle(main.text!.style!, stroke, layout.strokeWidth),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
        textWidthBasis: TextWidthBasis.longestLine,
      )..layout(maxWidth: main.width);
      strokePainter.paint(canvas, offset);
    }

    switch (layer) {
    case LyricsBitmapLayer.top:
      // 覆盖层只画已唱色文字，**不裁剪**：`[0, split)` 的裁剪由原生按
      // progress 做。这里若自己也裁一次，进度就变成「裁剪的裁剪」。
      main.paint(canvas, offset);

    case LyricsBitmapLayer.base:
      // 底图里当前句一律用未唱色铺满（不画已唱层）。
      if (column.karaoke) {
        column.mainDim.paint(canvas, offset);
      } else {
        main.paint(canvas, offset);
      }

    case LyricsBitmapLayer.full:
      if (column.karaoke && layout.progress < 0.999) {
        // 未唱段：淡化色整段铺底。
        column.mainDim.paint(canvas, offset);
        if (column.charEdges.isNotEmpty) {
          // 逐字：按字素边界填。与线性版的区别就在「分界怎么算」——
          // 每个字的时长方差很大，不能按宽度等比。
          final fill = _charFillPath(
              column.charEdges, layout.charProgress, offset, main.height);
          if (fill.getBounds().isEmpty) {
            // 一个字都没唱到。
          } else {
            canvas.save();
            canvas.clipPath(fill);
            main.paint(canvas, offset);
            canvas.restore();
          }
        } else {
          // 已唱段：裁到进度位置后用主色覆盖。
          //
          // **裁剪位置取整**：原生分层合成只能按整数像素裁剪，若这里用浮点
          // 就会出现「单图与分层合成在交界列差几级 alpha」。取整后两者逐像素
          // 一致（亚像素级的差异在 30fps 填充里不可见）。
          final split =
              (offset.dx + main.width * layout.progress).roundToDouble();
          if (split > offset.dx) {
            canvas.save();
            canvas.clipRect(Rect.fromLTRB(
              offset.dx - 1,
              offset.dy - 2,
              split,
              offset.dy + main.height + 2,
            ));
            main.paint(canvas, offset);
            canvas.restore();
          }
        }
      } else {
        main.paint(canvas, offset);
      }
    }
    if (clip != null) canvas.restore();
  }

  final sub = column.sub;
  final subOffset = column.subOffset;
  final subDim = column.subDim;
  if (sub == null || subOffset == null) return;

  switch (layer) {
    case LyricsBitmapLayer.top:
      if (column.karaoke && subDim != null) sub.paint(canvas, subOffset);

    case LyricsBitmapLayer.base:
      if (column.karaoke && subDim != null) {
        subDim.paint(canvas, subOffset);
      } else {
        sub.paint(canvas, subOffset);
      }

    case LyricsBitmapLayer.full:
      // 当前句的译文也跟随高亮：伪逐字模式下与主句同一条进度分界。
      if (column.karaoke && subDim != null && layout.progress < 0.999) {
        subDim.paint(canvas, subOffset);
        // 与主句同理：裁剪位置取整，保证与原生分层合成逐像素一致。
        final split =
            (subOffset.dx + sub.width * layout.progress).roundToDouble();
        if (split > subOffset.dx) {
          canvas.save();
          canvas.clipRect(Rect.fromLTRB(
            subOffset.dx - 1,
            subOffset.dy - 2,
            split,
            subOffset.dy + sub.height + 2,
          ));
          sub.paint(canvas, subOffset);
          canvas.restore();
        }
      } else {
        sub.paint(canvas, subOffset);
      }
  }
}

/// [CustomPaint] 用的绘制器（Android 悬浮层、预览）。
class LyricsPainter extends CustomPainter {
  LyricsPainter(this.layout);

  final LyricsLayout layout;

  @override
  void paint(Canvas canvas, Size size) => paintLyricsLayout(canvas, layout);

  @override
  bool shouldRepaint(covariant LyricsPainter oldDelegate) =>
      oldDelegate.layout != layout;

  @override
  SemanticsBuilderCallback? get semanticsBuilder => null;
}

/// 把布局栅格化成预乘 RGBA（桌面端贴图用）。
///
/// 返回的字节序为 **row-major top-down RGBA**，每通道预乘 alpha——
/// 与 Windows `UpdateLayeredWindow`（`AC_SRC_ALPHA`）及 cairo `ARGB32`
/// 的语义一致（Linux 端需在原生侧做 R/B 交换，见 `PATCHES.md`）。
Future<ByteData> renderLyricsBitmap(
  LyricsLayout layout, {
  double pixelRatio = 1.0,
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.scale(pixelRatio);
  paintLyricsLayout(canvas, layout);
  final picture = recorder.endRecording();
  final widthPx = math.max((layout.width * pixelRatio).round(), 1);
  final heightPx = math.max((layout.height * pixelRatio).round(), 1);
  final image = await picture.toImage(widthPx, heightPx);
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  picture.dispose();
  return data!;
}

/// 分层位图（桌面伪逐字优化）：一次产出 base 与 top 两张预乘 RGBA。
///
/// 调用方换句时才需要重新调用本函数；行内进度变化只要把新的 `progress`
/// 连同 [LyricsLayout.caughtBands] 发给原生做裁剪合成，**不需要**再光栅化。
/// 这是把伪逐字模式从「每帧 2.5MB 位图」降到「每帧几十字节」的关键。
Future<({ByteData base, ByteData top})> renderLyricsBitmapLayers(
  LyricsLayout layout, {
  double pixelRatio = 1.0,
}) async {
  final base = await renderLyricsBitmapLayer(layout, LyricsBitmapLayer.base,
      pixelRatio: pixelRatio);
  final top = await renderLyricsBitmapLayer(layout, LyricsBitmapLayer.top,
      pixelRatio: pixelRatio);
  return (base: base, top: top);
}

/// 只光栅化一层（桌面整行模式只需要 base，不必产出无用的 top）。
Future<ByteData> renderLyricsBitmapLayer(
  LyricsLayout layout,
  LyricsBitmapLayer layer, {
  double pixelRatio = 1.0,
  bool omitScrollingMain = false,
}) async {
  final widthPx = math.max((layout.width * pixelRatio).round(), 1);
  final heightPx = math.max((layout.height * pixelRatio).round(), 1);
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.scale(pixelRatio);
  paintLyricsLayout(
    canvas,
    layout,
    layer: layer,
    omitScrollingMain: omitScrollingMain,
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(widthPx, heightPx);
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  picture.dispose();
  return data!;
}

/// 超长当前句的宽条带几何（逻辑像素，全部相对条带左上角）。
///
/// 固定底图画其余内容，正文放进这条 [width] × [height] 的透明条带：
/// - 原生每帧按 [offsetFor] 从条带横向取样到 [destRect]；
/// - 句首/句尾由滚动量 `0..overflow` 对齐，窗口大小不变；
/// - 高亮分界由 [bandFor] 给出，仍在条带内容坐标里裁 [top] 层。
class LyricsScrollStripGeometry {
  const LyricsScrollStripGeometry({
    required this.column,
    required this.destRect,
    required this.padding,
  });

  /// 当前滚动栏（完整排版的正文、字边界与镜头几何）。
  final LyricsColumnBox column;

  /// 栏在面板里的可见矩形（条带像素最终贴到这里）。
  final Rect destRect;

  /// 条带四周留出的字形溢出余量。
  final double padding;

  double get width => column.main.width + padding * 2;
  double get height => destRect.height;

  /// 当前进度下应从条带左侧裁掉多少逻辑像素。
  double offsetFor({
    required double lineProgress,
    required double charProgress,
  }) =>
      column.scrollOffsetFor(
        lineProgress: lineProgress,
        charProgress: charProgress,
      );

  /// 高亮带（条带本地坐标）；逐字时带字素边界。
  LyricsCaughtBand bandFor({
    required double lineProgress,
    required double charProgress,
  }) {
    return LyricsCaughtBand(
      left: 0,
      top: 0,
      right: width,
      bottom: height,
      textLeft: padding,
      textWidth: column.main.width,
      charEdges: column.charEdges,
    ).resolved(
      lineProgress: lineProgress,
      charProgress: charProgress,
    );
  }

  /// 当前滚动栏里**不滚动**但仍需跟进度高亮的部分（目前是译文）。
  ///
  /// 它们留在固定底图/top 图里，坐标是面板坐标；只有逐字高亮的当前栏才
  /// 需要，下一句栏本身不参与高亮。
  List<LyricsCaughtBand> fixedBandsFor({
    required double lineProgress,
    required double charProgress,
  }) {
    if (!column.karaoke) return const [];
    final sub = column.sub;
    final subOffset = column.subOffset;
    if (sub == null || subOffset == null) return const [];
    return [
      LyricsCaughtBand(
        left: subOffset.dx - 1,
        top: subOffset.dy - 2,
        right: subOffset.dx + sub.width + 1,
        bottom: subOffset.dy + sub.height + 2,
        textLeft: subOffset.dx,
        textWidth: sub.width,
      ).resolved(
        lineProgress: lineProgress,
        charProgress: charProgress,
      ),
    ];
  }
}

/// 找出当前布局里需要宽条带的栏；没有超长栏时返回 null。
LyricsScrollStripGeometry? lyricsScrollStripOf(LyricsLayout layout) {
  for (final column in layout.columns) {
    final clip = column.clipRect;
    if (!column.scrollable || clip == null) continue;
    return LyricsScrollStripGeometry(
      column: column,
      destRect: clip,
      padding: 2,
    );
  }
  return null;
}

/// 只光栅化超长当前句的宽条带（底图 + 高亮覆盖层）。
///
/// 固定底图另由 `renderLyricsBitmapLayer(..., omitScrollingMain: true)`
/// 生成。两条路径合起来与整句宽幅滚动等价：换句/改样式才重传像素，
/// 行内进度只更新镜头偏移与高亮分界。
Future<({ByteData base, ByteData top})> renderLyricsScrollStrip(
  LyricsLayout layout, {
  double pixelRatio = 1.0,
}) async {
  final geometry = lyricsScrollStripOf(layout);
  if (geometry == null) {
    throw StateError('布局里没有可滚动的超长栏');
  }
  final column = geometry.column;
  final widthPx = math.max((geometry.width * pixelRatio).round(), 1);
  final heightPx = math.max((geometry.height * pixelRatio).round(), 1);
  final origin = Offset(geometry.padding, geometry.padding);

  Future<ByteData> rasterize(void Function(Canvas) draw) async {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.scale(pixelRatio);
    draw(canvas);
    final picture = recorder.endRecording();
    final image = await picture.toImage(widthPx, heightPx);
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    image.dispose();
    picture.dispose();
    return data!;
  }

  final base = await rasterize((canvas) {
    // 描边只垫在底图：top 层只负责高亮色覆盖。
    final stroke = layout.strokeColor;
    if (stroke != null && layout.strokeWidth > 0) {
      final strokePainter = TextPainter(
        text: TextSpan(
          text: column.main.plainText,
          style: _strokeStyle(
            column.main.text!.style!,
            stroke,
            layout.strokeWidth,
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        textWidthBasis: TextWidthBasis.longestLine,
      )..layout(maxWidth: double.infinity);
      strokePainter.paint(canvas, origin);
    }
    if (column.karaoke) {
      column.mainDim.paint(canvas, origin);
    } else {
      column.main.paint(canvas, origin);
    }
  });

  final top = await rasterize((canvas) {
    if (column.karaoke) column.main.paint(canvas, origin);
  });

  return (base: base, top: top);
}

/// 只光栅化工具栏那一条窄带（宽度 = 面板宽，高度 = [kLyricsToolbarStripHeight]）。
///
/// 桌面端显隐/锁定/播放图标变化只需重传这张 KB 级小图；歌词内容图保持不动。
Future<ByteData> renderLyricsToolbarStrip({
  required double width,
  required List<LyricsToolbarAction> actions,
  required bool playing,
  required bool locked,
  required Color color,
  double pixelRatio = 1.0,
  bool showPositionButton = false,
  bool positionMenuOpen = false,
  bool reservePositionRow = false,
}) async {
  final resolvedActions = !locked && showPositionButton
      ? LyricsToolbarAction.withPositionButton(actions)
      : actions;
  final stripHeight = lyricsToolbarStripHeight(
    reservePositionRow: reservePositionRow,
    positionMenuOpen: positionMenuOpen && !locked,
  );
  final widthPx = math.max((width * pixelRatio).round(), 1);
  final heightPx = math.max((stripHeight * pixelRatio).round(), 1);
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.scale(pixelRatio);
  final buttons = buildToolbarButtons(
    width: width,
    actions: resolvedActions,
    playing: playing,
    locked: locked,
    color: color,
    positionMenuOpen: positionMenuOpen && !locked,
    reservePositionRow: reservePositionRow,
  );
  _paintToolbarButtons(canvas, buttons);
  final picture = recorder.endRecording();
  final image = await picture.toImage(widthPx, heightPx);
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  picture.dispose();
  return data!;
}

TextStyle _strokeStyle(TextStyle base, Color color, double width) {
  return TextStyle(
    fontFamily: base.fontFamily,
    fontFamilyFallback: base.fontFamilyFallback,
    fontSize: base.fontSize,
    fontWeight: base.fontWeight,
    height: base.height,
    letterSpacing: base.letterSpacing,
    foreground: Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..strokeJoin = StrokeJoin.round
      ..color = color,
  );
}

FontWeight _weightOf(int value) =>
    FontWeight.values[(value ~/ 100 - 1).clamp(0, 8)];

Color _fade(Color color, double factor) =>
    color.withValues(alpha: color.a * factor.clamp(0.0, 1.0));
