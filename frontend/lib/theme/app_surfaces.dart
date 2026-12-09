/// 全 App「面的层次」token：描边、行线、面板填充、阴影。
///
/// 为什么是 [ThemeExtension] 而不是一堆顶层常量：
/// 这些值都依赖亮暗模式与强调色（阴影要掺强调色、选中底要在强调色上取淡值），
/// 只有挂在主题上才能跟着 `ThemeProvider` 的缓存一起失效重建。
/// 调用点统一 `surfacesOf(context)`，不手写颜色。
library;

import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';

import 'app_shadows.dart';
import 'app_spacing.dart';

@immutable
class AppSurfaces extends ThemeExtension<AppSurfaces> {
  /// 结构描边：区域边界、卡片外框、表格冻结列/表头线。
  final Color hairline;

  /// 行分隔线：列表行之间（弱一档，只在扫视时起作用）。
  final Color dividerSubtle;

  /// 面板填充：侧栏、右队列、迷你条、卡片。
  final Color raised;

  final List<BoxShadow> shadowSoft;
  final List<BoxShadow> shadowMedium;
  final List<BoxShadow> shadowHigh;

  /// 向上投的大面阴影（迷你条专用）。
  final BoxShadow shadowUpward;

  /// 侧栏/队列与内容区之间的接缝阴影。左右共用同一个值（对称）。
  final BoxShadow shadowEdge;

  /// 接缝遮罩的宽度：投影从面板边缘向内铺开这么宽。
  final double edgeWidth;

  /// 分界遮罩：铺在面板靠内容区的一侧，从接缝处最浓、向外衰减到 0。
  ///
  /// 为什么不用 `BoxShadow`：它的可见浓度与投射面积成正比，画在窄带上会被
  /// 模糊半径稀释到看不见（1px 带 + 24px 模糊 ≈ 1% 不透明度）。渐变直接
  /// 铺在内容上，浓度就是给定的 alpha，不随宽度衰减。
  ///
  /// **接缝一侧必须是峰值（stop 0），不能是 0**：曾用「0 → 峰值 → 0」三段色标
  /// 去模拟模糊的两侧衰减，结果接缝处完全透明、最暗点被推到内侧约 8px，
  /// 跨过边界时出现一个「先变亮再变暗」的台阶，看上去就是阴影没接上。
  /// 真实的投影在贴合处最浓，只朝外衰减，所以是单边斜坡。
  BoxDecoration edgeScrim({required bool atRight}) {
    final c = shadowEdge.color;
    return BoxDecoration(
      gradient: LinearGradient(
        // atRight = 面板在右（右队列）：接缝在遮罩的右端。
        begin: atRight ? Alignment.centerRight : Alignment.centerLeft,
        end: atRight ? Alignment.centerLeft : Alignment.centerRight,
        colors: [c, c.withValues(alpha: 0)],
      ),
    );
  }

  /// 列表「当前项」卡片底的填充。不浮起（无阴影），只靠一层极淡的
  /// 强调色把自己读成一张贴着的卡片。
  final Color selectedFill;

  /// 与 [selectedFill] 配套的圆角。
  final double selectedRadius;

  const AppSurfaces({
    required this.hairline,
    required this.dividerSubtle,
    required this.raised,
    required this.shadowSoft,
    required this.shadowMedium,
    required this.shadowHigh,
    required this.shadowUpward,
    required this.shadowEdge,
    required this.edgeWidth,
    required this.selectedFill,
    required this.selectedRadius,
  });

  /// 列表行的圆角（选中态卡片底用）。
  ///
  /// 底色由 `SelectedRow` 画在行背后：行盒本身的底色是满行的，
  /// 内缩与圆角只能在行**外面**做，`ListTile.tileColor` 做不出这个形状。
  BorderRadius get selectedBorderRadius =>
      BorderRadius.circular(selectedRadius);

  factory AppSurfaces.build({
    required Brightness brightness,
    required Color accent,
    required Color hairline,
    required Color raised,
  }) {
    return AppSurfaces(
      hairline: hairline,
      dividerSubtle: hairline.withValues(alpha: 0.4),
      raised: raised,
      shadowSoft: buildShadowSoft(brightness: brightness, accent: accent),
      shadowMedium: buildShadowMedium(brightness: brightness, accent: accent),
      shadowHigh: buildShadowHigh(brightness: brightness, accent: accent),
      shadowUpward: buildShadowUpward(brightness: brightness, accent: accent),
      shadowEdge: buildShadowEdge(brightness: brightness, accent: accent),
      edgeWidth: kShadowEdgeWidth,
      selectedFill: accent.withValues(alpha: 0.10),
      selectedRadius: kRadius12,
    );
  }

  @override
  AppSurfaces copyWith({
    Color? hairline,
    Color? dividerSubtle,
    Color? raised,
    List<BoxShadow>? shadowSoft,
    List<BoxShadow>? shadowMedium,
    List<BoxShadow>? shadowHigh,
    BoxShadow? shadowUpward,
    BoxShadow? shadowEdge,
    double? edgeWidth,
    Color? selectedFill,
    double? selectedRadius,
  }) {
    return AppSurfaces(
      hairline: hairline ?? this.hairline,
      dividerSubtle: dividerSubtle ?? this.dividerSubtle,
      raised: raised ?? this.raised,
      shadowSoft: shadowSoft ?? this.shadowSoft,
      shadowMedium: shadowMedium ?? this.shadowMedium,
      shadowHigh: shadowHigh ?? this.shadowHigh,
      shadowUpward: shadowUpward ?? this.shadowUpward,
      shadowEdge: shadowEdge ?? this.shadowEdge,
      edgeWidth: edgeWidth ?? this.edgeWidth,
      selectedFill: selectedFill ?? this.selectedFill,
      selectedRadius: selectedRadius ?? this.selectedRadius,
    );
  }

  @override
  AppSurfaces lerp(covariant AppSurfaces? other, double t) {
    if (other == null) return this;
    return AppSurfaces(
      hairline: Color.lerp(hairline, other.hairline, t)!,
      dividerSubtle: Color.lerp(dividerSubtle, other.dividerSubtle, t)!,
      raised: Color.lerp(raised, other.raised, t)!,
      shadowSoft: BoxShadow.lerpList(shadowSoft, other.shadowSoft, t)!,
      shadowMedium: BoxShadow.lerpList(shadowMedium, other.shadowMedium, t)!,
      shadowHigh: BoxShadow.lerpList(shadowHigh, other.shadowHigh, t)!,
      shadowUpward: BoxShadow.lerp(shadowUpward, other.shadowUpward, t)!,
      shadowEdge: BoxShadow.lerp(shadowEdge, other.shadowEdge, t)!,
      edgeWidth: lerpDouble(edgeWidth, other.edgeWidth, t)!,
      selectedFill: Color.lerp(selectedFill, other.selectedFill, t)!,
      selectedRadius: lerpDouble(selectedRadius, other.selectedRadius, t)!,
    );
  }
}

/// 便捷取值。
///
/// 主题一定带 [AppSurfaces]（`AppTheme.build` 无条件挂上），正常路径直接命中。
/// 但独立 widget 测试/单测里经常只给一个裸 `MaterialApp`，此时按当前
/// ColorScheme 现算一份——取值方都不该关心自己是跑在完整主题里还是测试里。
AppSurfaces surfacesOf(BuildContext context) {
  final theme = Theme.of(context);
  final attached = theme.extension<AppSurfaces>();
  if (attached != null) return attached;
  final cs = theme.colorScheme;
  return AppSurfaces.build(
    brightness: theme.brightness,
    accent: cs.primary,
    hairline: cs.outlineVariant,
    raised: cs.surface,
  );
}
