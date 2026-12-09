/// 全 App 阴影 token。
///
/// 规则：
/// 1. 阴影只在三档里选（soft/medium/high），调用点不写 `BoxShadow` 字面量
///    （`no_raw_shadow_test` 会拦）。
/// 2. 颜色不是死灰：浅色模式下阴影带极淡的强调色倾向，换主题色时阴影跟着变。
/// 3. 深色模式下阴影几乎不可见，**层次不能只靠阴影**——浮起的面同时提亮
///    `surfaceRaised`，hairline 也保留。这是深色模式的正确性前提，不是补丁。
library;

import 'package:flutter/material.dart';

// ── 规格：模糊半径与纵向偏移 ─────────────────────────────────

/// 小面：统计卡、信息卡、提示块。
const double kShadowSoftBlur = 12;
const double kShadowSoftOffset = 2;

/// 大面：迷你条、顶栏、侧栏、右队列。
const double kShadowMediumBlur = 24;
const double kShadowMediumOffset = 6;

/// 浮层：拖拽窗口、弹窗、菜单。
const double kShadowHighBlur = 32;
const double kShadowHighOffset = 10;

/// 侧栏/队列与内容区之间的接缝。
///
/// 这一档不用模糊半径，改由宽度明确的渐变遮罩铺在内容区一侧：
/// `BoxShadow` 的可见浓度与投射面积成正比，画在窄带上会被模糊稀释掉。
///
/// **浓度按迷你播放条那一档折算**：模糊阴影落在面板边缘的覆盖率约 50%
/// （另一半被面板自身盖住），所以分界处的浓度应取 [kShadowMediumAlpha] 的
/// 一半；直接给满 alpha 会让同样宽的带子明显更重（实测即"侧栏比迷你条深"）。
/// 宽度取 16，对应 blur 12 的实际可见衰减距离（约 1.5σ）；再宽只是稀释。
const double kShadowEdgeWidth = 16;
const double kShadowEdgeAlpha = kShadowMediumAlpha * 0.5;
const double kShadowEdgeAlphaDark = kShadowDarkMediumAlpha * 0.5;

/// 深色模式模糊半径放大：暗背景下近黑阴影的可见度更依赖扩散范围。
const double kShadowDarkBlurScale = 1.4;

// ── 强度（浅色）──────────────────────────────────────────────

const double kShadowSoftAlpha = 0.06;
const double kShadowMediumAlpha = 0.10;
const double kShadowHighAlpha = 0.16;

/// 阴影色里掺入强调色的比例：让阴影是「本主题的暗部」而不是通用灰。
const double kShadowAccentTint = 0.10;

// ── 强度（深色）──────────────────────────────────────────────

const double kShadowDarkSoftAlpha = 0.50;
const double kShadowDarkMediumAlpha = 0.60;
const double kShadowDarkHighAlpha = 0.70;

/// 阴影基色：浅色模式用 key 色（黑掺强调色），深色模式用纯黑。
Color shadowBaseOf({required Brightness brightness, required Color accent}) =>
    brightness == Brightness.light
        ? Color.alphaBlend(
            accent.withValues(alpha: kShadowAccentTint), Colors.black)
        : Colors.black;

double _blur(Brightness brightness, double base) =>
    brightness == Brightness.light ? base : base * kShadowDarkBlurScale;

/// 构建某一档阴影。
BoxShadow buildShadow({
  required Brightness brightness,
  required Color accent,
  required double blur,
  required double offsetY,
  required double lightAlpha,
  required double darkAlpha,
  double offsetX = 0,
}) {
  final isLight = brightness == Brightness.light;
  return BoxShadow(
    color: shadowBaseOf(brightness: brightness, accent: accent)
        .withValues(alpha: isLight ? lightAlpha : darkAlpha),
    blurRadius: _blur(brightness, blur),
    offset: Offset(offsetX, offsetY),
  );
}

/// 小面阴影（统计卡、信息卡、提示块）。
List<BoxShadow> buildShadowSoft({
  required Brightness brightness,
  required Color accent,
}) =>
    [
      buildShadow(
        brightness: brightness,
        accent: accent,
        blur: kShadowSoftBlur,
        offsetY: kShadowSoftOffset,
        lightAlpha: kShadowSoftAlpha,
        darkAlpha: kShadowDarkSoftAlpha,
      ),
    ];

/// 大面阴影（迷你条、顶栏、侧栏、右队列）。
List<BoxShadow> buildShadowMedium({
  required Brightness brightness,
  required Color accent,
}) =>
    [
      buildShadow(
        brightness: brightness,
        accent: accent,
        blur: kShadowMediumBlur,
        offsetY: kShadowMediumOffset,
        lightAlpha: kShadowMediumAlpha,
        darkAlpha: kShadowDarkMediumAlpha,
      ),
    ];

/// 浮层阴影（拖拽窗口、弹窗、菜单）。
List<BoxShadow> buildShadowHigh({
  required Brightness brightness,
  required Color accent,
}) =>
    [
      buildShadow(
        brightness: brightness,
        accent: accent,
        blur: kShadowHighBlur,
        offsetY: kShadowHighOffset,
        lightAlpha: kShadowHighAlpha,
        darkAlpha: kShadowDarkHighAlpha,
      ),
    ];

/// 向上投影：迷你条贴在内容区下沿，阴影只朝上扩散。
///
/// 之所以要单独一档，是因为通用阴影带纵向偏移又朝下扩散，会在屏幕底边
/// 外侧留下一条永远看不见、却仍要绘制的模糊带。
BoxShadow buildShadowUpward({
  required Brightness brightness,
  required Color accent,
}) =>
    buildShadow(
      brightness: brightness,
      accent: accent,
      blur: kShadowSoftBlur,
      offsetY: -kShadowSoftOffset,
      lightAlpha: kShadowMediumAlpha,
      darkAlpha: kShadowDarkMediumAlpha,
    );

/// 侧向接缝阴影：画在侧栏/队列与内容区的分界上，向两侧对称扩散。
///
/// 只有一档（不分左右）——两个边界必须完全一致，任何差异都会被读成
/// "一边重一边轻"。实际落地由 [AppSurfaces.edgeScrim] 的渐变承载，
/// 这里只提供颜色（`blurRadius` 不参与绘制）。
BoxShadow buildShadowEdge({
  required Brightness brightness,
  required Color accent,
}) =>
    BoxShadow(
      color: shadowBaseOf(brightness: brightness, accent: accent).withValues(
        alpha: brightness == Brightness.light
            ? kShadowEdgeAlpha
            : kShadowEdgeAlphaDark,
      ),
    );
