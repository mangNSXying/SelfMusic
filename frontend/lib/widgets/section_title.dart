import 'package:flutter/material.dart';

import '../theme/app_metrics.dart';
import '../theme/app_spacing.dart';
import 'row_list.dart' show contentInsetLeft;

/// 组标题文字样式：全站唯一实现。
///
/// 主色 + `titleSmall` + w600。原先设置页组头、播放源弹窗组头、设备页
/// 分组标题各写了一遍同样的 `copyWith`，改一处就会三处不一致。
///
/// [color] 仅在需区分语义时覆盖（如设备页「已吊销」分组用 error 色）。
TextStyle? groupTitleStyle(BuildContext context, {Color? color}) {
  return Theme.of(context).textTheme.titleSmall?.copyWith(
        color: color ?? Theme.of(context).colorScheme.primary,
        fontWeight: FontWeight.w600,
      );
}

/// 次要说明文字样式：全站唯一实现。
///
/// 用于「主信息下的一行补充」——歌曲行的歌手·专辑、歌单/播放源的
/// 「N 首」、列表副标题、输入框提示语等。相对主信息**更小更浅**：
/// `bodySmall` 字号 + `onSurfaceVariant` 色 + 常规字重。
///
/// 为什么必须在调用点显式用，而不是配 `listTileTheme.subtitleTextStyle`：
/// `ListTile` 会把副标题颜色强行改写成 `onSurface`（见 flutter 的
/// `list_tile.dart` 里 `subtitleStyle.copyWith(color: effectiveColor)`），
/// 主题里配什么颜色都会被覆盖掉，只有写在 `subtitle` 子树的 TextStyle 才算数。
///
/// [color] 用于语义覆盖（如错误态）；[fontSize] 用于需要再小一档的场合
/// （如输入框提示语），默认取 `bodySmall` 的字号。
///
/// 颜色用 `colorScheme.onSurfaceVariant`：主题已把它覆写为调色板里显式
/// 定义的 `textSecondary`（不覆写时它是 seed 派生色，与正文几乎同色）。
TextStyle? secondaryTextStyle(
  BuildContext context, {
  Color? color,
  double? fontSize,
}) {
  final theme = Theme.of(context);
  return theme.textTheme.bodySmall?.copyWith(
        color: color ?? theme.colorScheme.onSurfaceVariant,
        fontWeight: FontWeight.w400,
        fontSize: fontSize,
      );
}

/// 详情页分区标题：`专辑 (30)`、`详情 (3 组合 · 2 角色 · 12 成员)`。
///
/// 详情页原先有三套互不相干的「标题」：裸 12px 主色文本（专辑）、自造的折叠行
/// （详情）、同为 12px 主色但再缩进一档的嵌套标签（组合/角色/成员）——同一层级
/// 两种写法、不同层级同一种写法，只能靠缩进猜归属。现在统一成这一种：
///
/// - 分区标题：`titleMedium` + w700 + `onSurface`（本组件）；
/// - 组标题：[groupTitleStyle]（`titleSmall` + w600 + 主色）；
/// - 折叠语义只由行尾 chevron 表达，不再另造一种行。
///
/// 无底色：紧挨着 pin 住的表头再来一条色带会像表头的下半截，分级靠字号与间距。
/// 左缘取 [contentInsetLeft]，与计数头、列表行共用同一条基线。
class DetailSectionHeader extends StatelessWidget {
  const DetailSectionHeader(
    this.title, {
    super.key,
    this.count,
    this.summary,
    this.trailing,
    this.onTap,
    this.expanded = false,
  });

  final String title;

  /// 括号里的数量（如专辑数、关联项总数）；为空时不显示。
  final int? count;

  /// 标题右侧的次级摘要（如 `3 组合 · 2 角色 · 12 成员`）。
  final String? summary;

  /// 行尾附加控件。
  final Widget? trailing;

  /// 非空时整行可点，并在行尾显示展开/收起箭头。
  final VoidCallback? onTap;

  final bool expanded;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final side = contentInsetLeft(context);
    final row = Row(
      children: [
        Text(
          title,
          style: theme.textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.w700,
            color: cs.onSurface,
          ),
        ),
        if (count != null) ...[
          const SizedBox(width: kSpace4),
          Text(
            '($count)',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.primary,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
        if (summary != null) ...[
          const SizedBox(width: kSpace12),
          Expanded(
            child: Text(
              summary!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: secondaryTextStyle(context),
            ),
          ),
        ] else
          const Spacer(),
        if (trailing != null) ...[
          const SizedBox(width: kSpace8),
          trailing!,
        ],
        if (onTap != null)
          Icon(
            expanded ? Icons.expand_less : Icons.expand_more,
            size: kRowActionIconSize,
            color: cs.primary,
          ),
      ],
    );
    // 上下等距：分区标题自己就是一条可点的带子，内容必须落在带子的正中
    // （上 16 / 下 8 会让文字整体下移 4px，看着像没居中）。
    final padding =
        EdgeInsets.symmetric(horizontal: side, vertical: kSpace12);
    if (onTap == null) return Padding(padding: padding, child: row);
    return InkWell(onTap: onTap, child: Padding(padding: padding, child: row));
  }
}
