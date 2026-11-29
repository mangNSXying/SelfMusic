import 'package:flutter/material.dart';

import '../theme/app_spacing.dart';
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
