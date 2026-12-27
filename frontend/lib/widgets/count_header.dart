import 'package:flutter/material.dart';

import '../theme/app_metrics.dart';
import '../utils/motion.dart';
import '../theme/app_spacing.dart';
import 'app_icons.dart';
import 'row_list.dart' show contentInsetLeft;

/// 内容页共用计数头（改进 B6-U5 / 效果修复）：图标 + 「共 N …」一行。
///
/// 歌曲 / 喜欢 / 歌单详情 / 专辑 / 歌手 / 歌单 / 播放源共用同一套；
/// 样式对齐设计稿（UI-mobile「♪ 共 36 首」）：正文级字号 + 次要前景色，
/// 不用浅灰小字；右侧可挂 [trailing]（列表/卡片切换按钮）。
class CountHeader extends StatelessWidget {
  final int count;

  /// 量词：'首' / '张' / '位' / '个歌单' / '个播放源'。
  final String unit;

  /// 行尾控件（如 ViewModeToggle）；为空时右侧留常规内边距。
  final Widget? trailing;

  /// 自定义文案（如播放源页的「本层 X 首 · N 个文件夹 · 共 Y 首」）；
  /// 为空时按 [unit] 生成「共 N …」。
  final String? label;

  /// 自定义图标（为空时按 [unit] 推导）。
  final IconData? icon;
  final AppIconData? appIcon;

  /// 本栏下方列表的滚动控制器：非空时双击整条计数栏回到列表顶部。
  final ScrollController? scrollCtrl;

  const CountHeader({
    super.key,
    required this.count,
    this.unit = '首',
    this.trailing,
    this.label,
    this.icon,
    this.appIcon,
    this.scrollCtrl,
  });

  String get _label =>
      label ??
      switch (unit) {
        '张' => '共 $count 张专辑',
        '位' => '共 $count 位歌手',
        '个歌单' => '共 $count 个歌单',
        '个播放源' => '共 $count 个播放源',
        _ => '共 $count 首歌曲',
      };

  AppIconData get _unitAppIcon => switch (unit) {
        '张' => AppIconData.albumFilled,
        '位' => AppIconData.personFilled,
        '个播放源' => AppIconData.storageFilled,
        '个歌单' => AppIconData.queueMusicFilled,
        _ => AppIconData.musicNoteFilled,
      };

  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final textTheme = Theme.of(context).textTheme;
    final labelStyle = textTheme.bodyMedium?.copyWith(color: muted);
    // 总高与多选栏一致（[kListHeaderHeight]）：上下内边距 + 工具条按钮。
    const inner = kToolbarButtonSize;
    final ctrl = scrollCtrl;
    final Widget headerIcon;
    if (icon != null) {
      headerIcon = Icon(icon, size: 17, color: muted);
    } else {
      headerIcon = AppIcon(
        icon: appIcon ?? _unitAppIcon,
        size: 17,
        color: muted,
      );
    }
    Widget leading = Row(
      children: [
        headerIcon,
        const SizedBox(width: kSpace8),
        Expanded(
          child: Text(
            _label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: labelStyle,
          ),
        ),
      ],
    );
    // 双击这一行回到列表顶部。双击识别器只包图标 + 计数文字：包住行尾按钮
    // 会让它们的单击进入双击等待（第一次点击要等 300ms 超时才生效）。
    if (ctrl != null) {
      leading = GestureDetector(
        behavior: HitTestBehavior.opaque,
        onDoubleTap: () => _scrollToTop(ctrl),
        child: leading,
      );
    }
    return Padding(
      // 上下 6 不归并到 4pt 网格：计数头与多选栏必须等高，
      // content_layout_test 断言了这个几何（改 8 会高 4px）。
      // 左边与列表行/卡片共用同一个内容左缘（[contentInsetLeft]），
      // 否则切换列表/卡片视图时，表头会比内容多缩进一截。
      padding: EdgeInsets.fromLTRB(
        contentInsetLeft(context),
        6,
        trailing == null ? kSpace16 : kSpace8,
        6,
      ),
      child: SizedBox(
        height: inner,
        child: Row(
          children: [
            Expanded(child: leading),
            if (trailing != null) trailing!,
          ],
        ),
      ),
    );
  }

  /// 平滑回顶（与页面切换同一动效口径）；列表未挂载时静默忽略。
  static void _scrollToTop(ScrollController ctrl) {
    if (!ctrl.hasClients) return;
    final position = ctrl.position;
    if (position.pixels <= 0) return;
    ctrl.animateTo(
      0,
      duration: kPageMotion,
      curve: kPageMotionCurve,
    );
  }
}
