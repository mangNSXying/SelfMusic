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
