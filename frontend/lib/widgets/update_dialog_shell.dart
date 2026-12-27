import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/app_spacing.dart';
import 'app_dialog_actions.dart';
import 'app_icons.dart';
import 'app_toast.dart';
import 'row_action_button.dart';

/// 更新弹窗统一外壳：标题 + 可滚动内容 + Wrap 动作区。
///
/// 客户端更新与服务端更新共用外框、宽度、滚动与按钮折返规则；
/// 业务内容和动作由调用方传入。
class UpdateDialogShell extends StatelessWidget {
  const UpdateDialogShell({
    super.key,
    required this.title,
    required this.content,
    required this.actions,
    this.maxWidth = 520,
  });

  final String title;
  final List<Widget> content;
  final List<Widget> actions;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(title),
      content: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: content,
          ),
        ),
      ),
      actions: appDialogActionGroup(actions),
    );
  }
}

/// 一级分组标题：对齐「歌曲信息」窗口的分组标签。
class UpdateSectionLabel extends StatelessWidget {
  const UpdateSectionLabel(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: kSpace8),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.5,
          color: cs.onSurface.withValues(alpha: 0.45),
        ),
      ),
    );
  }
}

/// 二级分组标题：更新方法下的具体方式。
class UpdateSubsectionLabel extends StatelessWidget {
  const UpdateSubsectionLabel(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Text(
      text,
      style: TextStyle(
        fontSize: 12,
        height: 1.4,
        fontWeight: FontWeight.w600,
        color: cs.onSurface.withValues(alpha: 0.8),
      ),
    );
  }
}

/// 更新弹窗里的信息分组：小标题 + [Wrap] 字段（对齐「歌曲信息」窗口）。
class UpdateInfoSection extends StatelessWidget {
  const UpdateInfoSection({
    super.key,
    required this.label,
    required this.children,
    this.first = false,
  });

  final String label;
  final List<Widget> children;
  final bool first;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(
        top: first ? kSpace4 : kSpace16,
        bottom: kSpace4,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          UpdateSectionLabel(label),
          Wrap(
            spacing: kSpace8,
            runSpacing: kSpace8,
            crossAxisAlignment: WrapCrossAlignment.start,
            children: children,
          ),
        ],
      ),
    );
  }
}

/// 信息字段：小标签在上、值在下，按内容宽度排布（对齐「歌曲信息」）。
class UpdateInfoField extends StatelessWidget {
  const UpdateInfoField({
    super.key,
    required this.label,
    required this.value,
  });

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: kSpace8,
        vertical: kSpace4,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            // 与「歌曲信息」字段一致：标签与值之间只留 1px 视觉缝。
            // 这是行内字号间隙，不是控件间距，故不套 kSpace4。
            padding: const EdgeInsets.only(bottom: 1),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 10.5,
                height: 1.4,
                letterSpacing: 0.3,
                color: cs.onSurface.withValues(alpha: 0.45),
              ),
            ),
          ),
          ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: MediaQuery.sizeOf(context).width - 92,
            ),
            child: Text(
              value,
              style: TextStyle(
                fontSize: 13,
                height: 1.5,
                color: cs.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 更新说明块：可选标题 + 限定高度的独立滚动正文。
class UpdateReleaseNotes extends StatelessWidget {
  const UpdateReleaseNotes({
    super.key,
    required this.body,
    this.title,
    this.emptyText = '该版本未提供更新说明。',
    this.maxHeight = 240,
  });

  final String body;
  final String? title;
  final String emptyText;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = body.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (title != null) UpdateSectionLabel(title!),
        ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: SingleChildScrollView(
            child: SelectableText(
              text.isEmpty ? emptyText : text,
              style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
            ),
          ),
        ),
      ],
    );
  }
}

/// 更新命令块：标题 + 复制按钮 + 可选中代码框 + 可选说明/外链。
class UpdateCommandBlock extends StatelessWidget {
  const UpdateCommandBlock({
    super.key,
    required this.title,
    required this.commands,
    this.note,
    this.linkLabel,
    this.onLink,
  });

  final String title;
  final List<String> commands;
  final String? note;
  final String? linkLabel;
  final VoidCallback? onLink;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: UpdateSubsectionLabel(title)),
            if (linkLabel != null && onLink != null)
              RowActionTextButton(label: linkLabel!, onPressed: onLink),
            RowActionIconButton(
              appIcon: AppIconData.copy,
              tooltip: '复制命令',
              onPressed: () {
                Clipboard.setData(ClipboardData(text: commands.join('\n')));
                AppToast.show('已复制更新命令', isError: false);
              },
            ),
          ],
        ),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(kSpace12),
          decoration: BoxDecoration(
            color: cs.onSurface.withValues(alpha: 0.06),
            borderRadius: BorderRadius.circular(kRadius8),
          ),
          child: SelectableText(
            commands.join('\n'),
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 12.5,
              height: 1.5,
            ),
          ),
        ),
        if (note != null) ...[
          const SizedBox(height: kSpace4),
          Text(
            note!,
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurface.withValues(alpha: 0.6),
            ),
          ),
        ],
      ],
    );
  }
}

/// 更新提示块：信息 / 警告 / 错误三档，可带一个紧凑动作（如「重试」）。
enum UpdateNoticeTone { info, warning, error }

class UpdateDialogNotice extends StatelessWidget {
  const UpdateDialogNotice({
    super.key,
    required this.message,
    this.tone = UpdateNoticeTone.warning,
    this.actionLabel,
    this.onAction,
  });

  final String message;
  final UpdateNoticeTone tone;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final (background, foreground, appIcon, icon) = switch (tone) {
      UpdateNoticeTone.info => (
          cs.onSurface.withValues(alpha: 0.06),
          cs.onSurfaceVariant,
          AppIconData.info,
          null,
        ),
      UpdateNoticeTone.warning => (
          cs.onSurface.withValues(alpha: 0.06),
          cs.onSurface,
          null,
          Icons.warning_amber_rounded,
        ),
      UpdateNoticeTone.error => (
          cs.errorContainer,
          cs.onErrorContainer,
          null,
          Icons.error_outline,
        ),
    };

    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: kSpace12,
        vertical: kSpace8,
      ),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(kRadius8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (appIcon != null)
            AppIcon(icon: appIcon, size: 18, color: foreground)
          else
            Icon(icon, size: 18, color: foreground),
          const SizedBox(width: kSpace8),
          Expanded(
            child: Text(
              message,
              style: theme.textTheme.bodySmall?.copyWith(color: foreground),
            ),
          ),
          if (actionLabel != null && onAction != null) ...[
            const SizedBox(width: kSpace8),
            RowActionTextButton(
              label: actionLabel!,
              onPressed: onAction,
              color: foreground,
            ),
          ],
        ],
      ),
    );
  }
}
