import 'package:flutter/material.dart';

import '../services/haptics.dart';
import '../theme/app_spacing.dart';

/// 设置页统一行：左侧上为名称、下为解释，右侧为当前设置。
///
/// 右侧只有三种语义：
/// - 当前值：弱色文本，可点开修改；
/// - 动作：主色文本 + 小箭头，表示执行/进入；
/// - 开关：Material Switch。
class SettingsTile extends StatelessWidget {
  const SettingsTile({
    super.key,
    required this.title,
    this.description,
    this.descriptionColor,
    this.leading,
    this.trailing,
    this.onTap,
    this.enabled = true,
    this.fireTapHaptic = true,
  });

  /// 开关行：整行点击与开关本身都可切换。
  factory SettingsTile.toggle({
    Key? key,
    required String title,
    String? description,
    required bool value,
    required ValueChanged<bool>? onChanged,
  }) {
    return SettingsTile(
      key: key,
      title: title,
      description: description,
      trailing: Switch(
        value: value,
        onChanged: onChanged == null
            ? null
            : (v) {
                // 开启给较实的 press，关闭回到 light。
                Haptics.fire(
                    v ? HapticStrength.press : HapticStrength.light);
                onChanged(v);
              },
      ),
      onTap: onChanged == null
          ? null
          : () {
              // 整行点击与开关同一触感：开启 press、关闭 light。
              Haptics.fire(
                  value ? HapticStrength.light : HapticStrength.press);
              onChanged(!value);
            },
      enabled: onChanged != null,
      fireTapHaptic: false,
    );
  }

  /// 取值行：右侧显示当前设置，点击整行打开选择器。
  factory SettingsTile.value({
    Key? key,
    required String title,
    String? description,
    required String value,
    VoidCallback? onTap,
    bool enabled = true,
  }) {
    return SettingsTile(
      key: key,
      title: title,
      description: description,
      trailing: SettingsValueText(value, enabled: enabled),
      onTap: enabled ? onTap : null,
      enabled: enabled,
    );
  }

  /// 动作行：右侧为主色文字 + 小箭头，点击整行执行动作。
  factory SettingsTile.action({
    Key? key,
    required String title,
    String? description,
    required String label,
    VoidCallback? onTap,
    bool enabled = true,
  }) {
    final active = enabled && onTap != null;
    return SettingsTile(
      key: key,
      title: title,
      description: description,
      trailing: SettingsActionText(label, enabled: active),
      onTap: active ? onTap : null,
      enabled: active,
    );
  }

  final String title;
  final String? description;

  /// 解释文本的强调色（例如失败态）；为空时使用默认弱色。
  final Color? descriptionColor;

  /// 标题列左侧的图标/状态指示；为空时行布局与原先一致。
  final Widget? leading;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool enabled;

  /// 整行点击是否由本组件发 light 触感；开关行自行按开/关发 press/light。
  final bool fireTapHaptic;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final titleColor =
        enabled ? cs.onSurface : cs.onSurface.withValues(alpha: 0.38);
    final descColor = enabled
        ? (descriptionColor ?? cs.onSurfaceVariant)
        : cs.onSurface.withValues(alpha: 0.38);

    final row = Padding(
      padding: kSettingsTileInset,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 40),
        child: Row(
          children: [
            if (leading != null) ...[
              leading!,
              const SizedBox(width: kSpace12),
            ],
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: textTheme.bodyLarge?.copyWith(color: titleColor),
                  ),
                  if (description != null) ...[
                    const SizedBox(height: kSpace4),
                    Text(
                      description!,
                      style: textTheme.bodySmall?.copyWith(color: descColor),
                    ),
                  ],
                ],
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: kSpace12),
              trailing!,
            ],
          ],
        ),
      ),
    );

    if (onTap == null || !enabled) return row;
    return InkWell(
      onTap: () {
        if (fireTapHaptic) Haptics.fire(HapticStrength.light);
        onTap!();
      },
      child: row,
    );
  }
}

/// 设置行右侧的动作文本：主色 + 小箭头，和当前值明确区分。
class SettingsActionText extends StatelessWidget {
  const SettingsActionText(
    this.label, {
    super.key,
    this.enabled = true,
  });

  final String label;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = enabled ? cs.primary : cs.onSurface.withValues(alpha: 0.38);
    return Padding(
      padding: const EdgeInsets.only(right: kSpace4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: color,
                  fontWeight: FontWeight.w600,
                ),
          ),
          const SizedBox(width: kSpace4),
          Icon(Icons.chevron_right, size: 16, color: color),
        ],
      ),
    );
  }
}

/// 设置行右侧的当前值文本（单行、超长省略）。
class SettingsValueText extends StatelessWidget {
  const SettingsValueText(
    this.value, {
    super.key,
    this.enabled = true,
    this.maxWidth = 180,
  });

  final String value;
  final bool enabled;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 开关控件宽 60、轨道宽 52，左右各留 4；文字右缘对齐轨道而非控件外框。
    return Padding(
      padding: const EdgeInsets.only(right: kSpace4),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.right,
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: enabled
                    ? cs.onSurfaceVariant
                    : cs.onSurface.withValues(alpha: 0.38),
              ),
        ),
      ),
    );
  }
}
