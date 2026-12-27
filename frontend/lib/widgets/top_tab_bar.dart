import 'package:flutter/material.dart';

import '../theme/app_spacing.dart';
import 'app_icons.dart';

/// 顶栏页签栏高度（内容页分组导航 / 歌曲信息页签共用）。
const double kTopTabBarHeight = 40;

/// 页签前图标尺寸与图标→文字间距。
const double kTopTabIconSize = 18;
const double kTopTabIconGap = kSpace8;

/// 顶栏页签栏里的一个页签。
class TopTab {
  const TopTab({
    required this.label,
    required this.onTap,
    this.icon,
    this.appIcon,
    this.tooltip,
    this.key,
  });

  final String label;
  final VoidCallback onTap;

  /// 可选的前图标；歌曲信息页签不带图标。
  final IconData? icon;

  /// 统一矢量图标；非空时优先于 [icon]。
  final AppIconData? appIcon;

  /// 可选 tooltip（挂在页签本体上）。
  final String? tooltip;

  /// 页签 InkWell 的 key（测试/定位用）。
  final Key? key;
}

/// 顶栏页签栏的统一实现。
///
/// 内容页分组导航与歌曲信息页签共用同一套视觉：条高 40、条带左右 12、
/// 项内左右 16、项间 4、下划线贴底（bottom 0）高 3、选中主色加粗。
/// [activePage] 为连续页码（0 基）：整数 = 静止选中；小数 = 跟手拖拽/跨项
/// 切换时两项之间的插值高亮。
class TopTabBar extends StatelessWidget {
  const TopTabBar({
    super.key,
    required this.tabs,
    required this.activePage,
    this.controller,
    this.trailing,
    this.trailingGap = kSpace8,
    this.indicatorDuration = Duration.zero,
  });

  final List<TopTab> tabs;

  /// 连续页码（0 基）；相邻两项按距离插值高亮。
  final double activePage;

  final ScrollController? controller;

  /// 页签列表右侧的常驻控件（如歌曲信息的表格/卡片开关）。
  final Widget? trailing;
  final double trailingGap;

  /// 下划线淡入淡出时长；`Duration.zero` 表示直接跟 [activePage] 逐帧更新。
  final Duration indicatorDuration;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SizedBox(
      height: kTopTabBarHeight,
      child: Row(
        children: [
          Expanded(
            child: ListView.separated(
              controller: controller,
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: kSpace12),
              itemCount: tabs.length,
              separatorBuilder: (_, __) => const SizedBox(width: kSpace4),
              itemBuilder: (context, i) {
                final w = (1 - (activePage - i).abs()).clamp(0.0, 1.0);
                return _tab(context, cs, tabs[i], w);
              },
            ),
          ),
          if (trailing != null) ...[
            SizedBox(width: trailingGap),
            trailing!,
            SizedBox(width: trailingGap),
          ],
        ],
      ),
    );
  }

  Widget _tab(BuildContext context, ColorScheme cs, TopTab tab, double w) {
    final selected = w > 0.5;
    final color =
        Color.lerp(cs.onSurface.withValues(alpha: 0.75), cs.primary, w)!;
    final iconColor =
        Color.lerp(cs.onSurface.withValues(alpha: 0.6), cs.primary, w)!;
    final indicator = Container(
      height: 3,
      decoration: BoxDecoration(
        color: cs.primary,
        borderRadius: BorderRadius.circular(kRadius4),
      ),
    );
    Widget widget = InkWell(
      key: tab.key,
      borderRadius: BorderRadius.circular(kRadius8),
      onTap: tab.onTap,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: kSpace16),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (tab.appIcon != null) ...[
                  AppIcon(
                    icon: tab.appIcon!,
                    size: kTopTabIconSize,
                    color: iconColor,
                  ),
                  const SizedBox(width: kTopTabIconGap),
                ] else if (tab.icon != null) ...[
                  Icon(tab.icon, size: kTopTabIconSize, color: iconColor),
                  const SizedBox(width: kTopTabIconGap),
                ],
                Text(
                  tab.label,
                  style: TextStyle(
                    color: color,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                  ),
                ),
              ],
            ),
          ),
          // 选中下划线：与文字同色、宽度贴合图标+文字。
          Positioned(
            left: kSpace16,
            right: kSpace16,
            bottom: 0,
            child: IgnorePointer(
              child: indicatorDuration == Duration.zero
                  ? Opacity(opacity: w, child: indicator)
                  : AnimatedOpacity(
                      opacity: w,
                      duration: indicatorDuration,
                      child: indicator,
                    ),
            ),
          ),
        ],
      ),
    );
    final tooltip = tab.tooltip;
    if (tooltip != null) {
      widget = Tooltip(message: tooltip, child: widget);
    }
    return widget;
  }
}
