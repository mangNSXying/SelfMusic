import 'package:flutter/material.dart';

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
