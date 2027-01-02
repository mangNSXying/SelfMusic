import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../platform/android_file_bridge.dart';
import '../platform/email_share.dart';
import '../platform/windows_native.dart' show ensureWindowsSta;
import '../layout/screen_metrics.dart' show contentBottomInsetOf;
import '../platform/harmonyos/ohos_bootstrap.dart' show isOhos;
import '../platform/harmonyos/ohos_platform_bridge.dart';
import '../providers/direct_source_manager.dart';
import '../services/log_buffer.dart';
import '../services/update_checker.dart';
import '../utils/app_version.dart';
import '../utils/build_stamp.dart';
import '../utils/platform_info.dart';
import '../widgets/app_dialog_actions.dart';
import '../widgets/app_icons.dart';
import '../widgets/app_toast.dart';
import '../widgets/row_action_button.dart';
import '../theme/app_spacing.dart';
import '../widgets/row_list.dart' show rowListInsetOf;

/// 反馈收信人。
const String kFeedbackEmail = 'kon@shamiko.site';

/// 侧边栏「关于软件」页：展示软件图标与名字 + 反馈入口。
class AboutScreen extends StatelessWidget {
  const AboutScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final logMinutes = context.select<DirectSourceManager, int>(
        (direct) => direct.settings.logExportMinutes);
    // 更新源标签：进页时读取一次即可（本页非响应式，切换源后重进即更新）。
    final source = context.read<DirectSourceManager>().settings.updateSource;
    return ListView(
      // 左右在 16 之外再让开接缝阴影（宽屏 16）：文字左缘落在 32 的内容基线。
      // 底部让出悬浮迷你条的占高，最后一项才能滚到条上方。
      padding: EdgeInsets.fromLTRB(
        kSpace16 + rowListInsetOf(context),
        kSpace24,
        kSpace16 + rowListInsetOf(context),
        kSpace24 + contentBottomInsetOf(context),
      ),
      children: [
        Center(
          child: Column(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(kRadius16),
                child: Image.asset(
                  isDark
                      ? 'assets/selfmusic-black.png'
                      : 'assets/selfmusic.png',
                  width: 72,
                  height: 72,
                  fit: BoxFit.cover,
                ),
              ),
              const SizedBox(height: kSpace12),
              Text(
                'SelfMusic',
                style: Theme.of(context)
                    .textTheme
                    .titleLarge
                    ?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: kSpace4),
              FutureBuilder<String>(
                future: AppVersion.load(),
                builder: (context, snapshot) {
                  final version = snapshot.data ?? '…';
                  // final versionlabel = '版本 $version';
                  final versionLabel = kBuildStamp.isNotEmpty
                      ? '版本 $version（$kBuildStamp）'
                      : '版本 $version';
                  return Text(
                    versionLabel,
                    style: Theme.of(context)
                        .textTheme
                        .bodySmall
                        ?.copyWith(color: cs.onSurface.withValues(alpha: 0.6)),
                  );
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: kSpace24),
        const Divider(height: 1),
        ListTile(
          dense: true,
          leading: const Icon(Icons.system_update_outlined),
          title: const Text('检查更新'),
          subtitle: Text('更新源：${source.label} · 手动检查新版本',
              style: const TextStyle(fontSize: 11)),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _checkUpdate(context),
        ),
        const Divider(height: 1),
        ListTile(
          dense: true,
          leading: const Icon(Icons.description_outlined),
          title: const Text('查看日志'),
          subtitle: Text('查看最近 $logMinutes 分钟内的应用日志',
              style: const TextStyle(fontSize: 11)),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _viewLogs(context),
        ),
        const Divider(height: 1),
        ListTile(
          dense: true,
          leading: const Icon(Icons.mail_outline),
          title: const Text('反馈'),
          subtitle: const Text('$kFeedbackEmail · 调用系统邮件应用',
              style: TextStyle(fontSize: 11)),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              RowActionIconButton(
                appIcon: AppIconData.copy,
                tooltip: '复制反馈邮箱',
                onPressed: () => _copyEmail(context),
              ),
              const Icon(Icons.chevron_right),
            ],
          ),
          onTap: () => _sendFeedback(context),
        ),
        const Divider(height: 1),
      ],
    );
  }

  void _copyEmail(BuildContext context) {
    Clipboard.setData(const ClipboardData(text: kFeedbackEmail));
    AppToast.show('已复制反馈邮箱', isError: false);
  }

  /// 手动检查更新：不受延后/忽略状态限制，无更新或失败均给出提示。
  Future<void> _checkUpdate(BuildContext context) async {
    final settings = context.read<DirectSourceManager>().settings;
    await checkForUpdate(context, settings: settings, manual: true);
  }

  /// 跳转系统默认邮件软件；无可用客户端时复制邮箱并弹窗明示地址。
  Future<void> _sendFeedback(BuildContext context) async {
    if (!context.mounted) return;
    final logMinutes =
        context.read<DirectSourceManager>().settings.logExportMinutes;
    final includeLogs = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('反馈'),
        content: Text('是否携带最近 $logMinutes 分钟的应用日志？（有助于定位 Bug）'),
        actions: appDialogActions(
          c,
          cancelLabel: '不携带',
          confirmLabel: '携带并发送',
          onCancel: () => Navigator.of(c).pop(false),
          onConfirm: () => Navigator.of(c).pop(true),
        ),
      ),
    );
    if (!context.mounted) return;

    final appVersion = await AppVersion.load();
    final osVersion = PlatformInfo.operatingSystemVersion;
    final meta =
        'SelfMusic $appVersion${kBuildStamp.isNotEmpty ? '（$kBuildStamp）' : ''} · ${Platform.operatingSystem} $osVersion';

    String extraBody = '';
    if (includeLogs == true) {
      final logPath = await _exportLogsToTemp(logMinutes);
      if (logPath == null) {
        debugPrint('[logs] 反馈附件临时日志导出失败，回退为纯文本邮件');
      }
      if (logPath != null) {
        // 优先走「自动带附件」的原生发送（Android 直达邮件应用 /
        // 鸿蒙分享面板 / Linux xdg-email / Windows Thunderbird·Outlook）。
        final attached = await sendEmailWithAttachment(
          to: kFeedbackEmail,
          subject: 'SelfMusic 反馈',
          body: '\n\n---\n$meta',
          attachmentPath: logPath,
        );
        debugPrint('[logs] 反馈附件发送结果 attached=$attached path=$logPath');
        if (attached) return;
        // 附件通道不可用：回退 mailto（正文注明路径，手动附加）。
        extraBody = '\n\n[日志文件：$logPath]\n请在邮件中附上该日志文件。';
      }
    }

    final body = '\n\n---\n$meta$extraBody';
    final uri = Uri(
      scheme: 'mailto',
      path: kFeedbackEmail,
      queryParameters: {'subject': 'SelfMusic 反馈', 'body': body},
    );
    try {
      if (await canLaunchUrl(uri)) {
        final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
        if (ok) return;
      }
    } catch (e) {
      debugPrint('打开邮件应用失败：$e');
    }
    if (!context.mounted) return;
    _showNoMailClient(context);
  }

  void _showNoMailClient(BuildContext context) {
    Clipboard.setData(const ClipboardData(text: kFeedbackEmail));
    AppToast.show('未找到邮件应用，已复制反馈邮箱', isError: false);
    showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('反馈'),
        content: const SelectableText(
          '未检测到可用的邮件应用，请手动发送邮件至：\n$kFeedbackEmail',
        ),
        actions: [appDialogCloseAction(c, label: '确定')],
      ),
    );
  }

  Future<void> _viewLogs(BuildContext context) async {
    if (!context.mounted) return;
    final logMinutes =
        context.read<DirectSourceManager>().settings.logExportMinutes;
    final logs = LogBuffer.instance.recentLogs(
      since: Duration(minutes: logMinutes),
    );
    final export = await showDialog<bool>(
      context: context,
      builder: (c) {
        final cs = Theme.of(c).colorScheme;
        return AlertDialog(
          title: const Text('查看日志'),
          content: SizedBox(
            width: double.maxFinite,
            height: MediaQuery.sizeOf(c).height * 0.55,
            child: Container(
              clipBehavior: Clip.antiAlias,
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(kRadius12),
                border: Border.all(color: cs.outlineVariant),
              ),
              child: Scrollbar(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(kSpace12),
                  child: SelectableText(
                    logs.isEmpty ? '最近 $logMinutes 分钟内暂无日志' : logs,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11,
                      height: 1.4,
                      color: logs.isEmpty ? cs.onSurfaceVariant : cs.onSurface,
                    ),
                  ),
                ),
              ),
            ),
          ),
          actions: appDialogActions(
            c,
            cancelLabel: '返回',
            confirmLabel: '导出',
            onCancel: () => Navigator.of(c).pop(false),
            onConfirm: () => Navigator.of(c).pop(true),
          ),
        );
      },
    );
    if (export != true || !context.mounted) return;
    await _exportLogs(context);
  }

  Future<void> _exportLogs(BuildContext context) async {
    if (!context.mounted) return;
    final logMinutes =
        context.read<DirectSourceManager>().settings.logExportMinutes;

    final now = DateTime.now();
    final fileName =
        'selfmusic_logs_${now.year}${_pad2(now.month)}${_pad2(now.day)}_${_pad2(now.hour)}${_pad2(now.minute)}${_pad2(now.second)}.txt';
    // file_selector 在 Android/iOS/OHOS 上未实现 getSaveLocation（抛
    // UnimplementedError），仅桌面端可用；移动端改用系统原生保存：
    // - 鸿蒙：file_selector_ohos 连 getDirectoryPath 都没实现，走平台桥的
    //   DocumentViewPicker 保存模式；
    // - Android：file_selector 的 getDirectoryPath 只返回分区存储下不可写的
    //   外部存储路径，改走 ACTION_CREATE_DOCUMENT + ContentResolver 写出。
    debugPrint(
        '[logs] 开始导出日志 minutes=$logMinutes platform=${Platform.operatingSystem}');
    try {
      if (isOhos || Platform.isAndroid) {
        final tempPath = await _exportLogsToTemp(logMinutes);
        if (tempPath == null) {
          throw StateError('临时日志写入失败');
        }
        debugPrint('[logs] 临时日志已写入：$tempPath');
        final savedUri = isOhos
            ? await OhosPlatformBridge.saveFile(
                suggestedName: fileName,
                sourcePath: tempPath,
              )
            : await AndroidFileBridge.saveFile(
                suggestedName: fileName,
                sourcePath: tempPath,
                mimeType: 'text/plain',
              );
        if (savedUri == null) {
          debugPrint('[logs] 用户取消保存日志');
          return; // 用户取消。
        }
        debugPrint('[logs] 日志已保存：$savedUri');
        if (!context.mounted) return;
        AppToast.show('日志已导出：$savedUri', isError: false);
        return;
      }
      String targetPath;
      if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
        // 防御：若主线程 STA 已被其它路径拆掉，先恢复，避免 IFileDialog 死锁。
        ensureWindowsSta();
        final saveLocation = await getSaveLocation(
          suggestedName: fileName,
          confirmButtonText: '保存',
        );
        if (saveLocation == null) {
          debugPrint('[logs] 用户取消保存日志');
          return;
        }
        targetPath = saveLocation.path;
      } else {
        final dir = await getDirectoryPath(confirmButtonText: '选择');
        if (dir == null) {
          debugPrint('[logs] 用户取消选择目录');
          return;
        }
        targetPath = '$dir/$fileName';
      }
      await LogBuffer.instance
          .exportToPath(targetPath, since: Duration(minutes: logMinutes));
      debugPrint('[logs] 日志已导出：$targetPath');
      if (!context.mounted) return;
      AppToast.show('日志已导出：$targetPath', isError: false);
    } catch (e, st) {
      debugPrint('[logs] 日志导出失败：$e\n$st');
      if (!context.mounted) return;
      AppToast.error(e, '日志导出失败');
    }
  }

  /// 导出日志到缓存子目录 `selfmusic_logs/`（Android FileProvider 按此目录
  /// 授权给邮件应用读取；顺带清理 7 天前的旧日志防堆积）。
  Future<String?> _exportLogsToTemp(int minutes) async {
    try {
      final base = await getTemporaryDirectory();
      final dir = Directory('${base.path}/selfmusic_logs');
      await dir.create(recursive: true);
      final now = DateTime.now();
      final fileName =
          'selfmusic_logs_${now.year}${_pad2(now.month)}${_pad2(now.day)}_${_pad2(now.hour)}${_pad2(now.minute)}${_pad2(now.second)}.txt';
      final path = '${dir.path}/$fileName';
      await LogBuffer.instance
          .exportToPath(path, since: Duration(minutes: minutes));
      await _pruneOldLogs(dir);
      return path;
    } catch (e, st) {
      debugPrint('[logs] 导出临时日志失败：$e\n$st');
      return null;
    }
  }

  /// 删除 7 天前导出的临时日志（失败忽略，不影响本次导出）。
  Future<void> _pruneOldLogs(Directory dir) async {
    try {
      final cutoff = DateTime.now().subtract(const Duration(days: 7));
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final stat = await entity.stat();
        if (stat.modified.isBefore(cutoff)) await entity.delete();
      }
    } catch (e, st) {
      debugPrint('[logs] 清理旧日志失败（忽略）：$e\n$st');
    }
  }

  String _pad2(int v) => v.toString().padLeft(2, '0');
}
