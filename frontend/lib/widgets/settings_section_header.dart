import 'package:flutter/material.dart';

import '../theme/app_metrics.dart';
import '../theme/app_spacing.dart';
import '../theme/app_theme.dart';
import 'app_icons.dart';
import 'section_title.dart';

/// 设置页组标题：统一 16/8 内边距、主色、titleSmall w600。
class SettingsSectionHeader extends StatelessWidget {
  final String title;
  final Widget? trailing;

  const SettingsSectionHeader(this.title, {super.key, this.trailing});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: kGroupHeaderInset,
      child: Row(
        children: [
          Expanded(child: Text(title, style: groupTitleStyle(context))),
          if (trailing != null) ...[
            const SizedBox(width: kSpace8),
            trailing!,
          ],
        ],
      ),
    );
  }
}

/// 分区页头：连续滚动的设置页里用来区分「界面 / 播放 / …」。
///
/// 跨段差异感靠三件事叠出来——单靠字号不够，因为紧跟着的组标题也是加粗主色：
/// 1. **满宽底色带**（主色 6%）：滚动时最先看到的是这一条带子换掉了；
/// 2. **字号升到 `titleLarge` + w700**（组标题是 `titleSmall` + w600）；
/// 3. **分区图标**，与侧栏入口、顶栏标题用同一个。
///
/// 带子是满宽的（左右不留 16），与组标题/行的 16 基线形成"页 vs 段"的层次。
class SettingsSectionTitle extends StatelessWidget {
  const SettingsSectionTitle(this.item, {super.key});

  final SettingsItem item;

  /// 底色带的主色占比：比选中底（10%）再淡一档，只作分区提示。
  static const double bandAlpha = 0.06;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SizedBox(
      width: double.infinity,
      child: ColoredBox(
        color: theme.colorScheme.primary.withValues(alpha: bandAlpha),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            kSpace16,
            kSpace12,
            kSpace16,
            kSpace12,
          ),
          child: Row(
            children: [
              if (item.appIcon != null)
                AppIcon(
                  icon: item.appIcon!,
                  size: kRowActionIconSize,
                  color: theme.colorScheme.primary,
                )
              else
                Icon(
                  item.icon,
                  size: kRowActionIconSize,
                  color: theme.colorScheme.primary,
                ),
              const SizedBox(width: kSpace8),
              Expanded(
                child: Text(
                  item.label,
                  style: theme.textTheme.titleLarge?.copyWith(
                    color: theme.colorScheme.onSurface,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
