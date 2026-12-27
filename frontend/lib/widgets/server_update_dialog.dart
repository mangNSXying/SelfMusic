import 'package:flutter/material.dart';

import '../data/local/app_settings.dart' show ServerImageSource, UpdateSource;
import '../services/haptics.dart';
import '../services/server_update_service.dart';
import '../services/update_checker.dart' show openExternalUrl;
import '../services/update_service.dart';
import '../theme/app_spacing.dart';
import '../utils/app_version.dart';
import '../widgets/app_icons.dart';
import '../widgets/inline_spinner.dart';
import '../widgets/update_dialog_shell.dart';

/// 服务端版本 / 更新检查弹窗。
///
/// 版本号来自 Docker Hub tags；更新说明按版本号复用客户端同一份 releases
/// 正文（客户端与服务端共用版本号与更新说明）。
Future<void> showServerUpdateDialog(
  BuildContext context, {
  required String? serverVersion,
  String? commit,
  String? builtAt,
  required UpdateSource source,
  required ServerImageSource imageSource,
  ServerImageRelease? initialLatest,
  ServerUpdateService? service,
  UpdateService? releaseService,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => _ServerUpdateDialog(
      serverVersion: serverVersion,
      commit: commit,
      builtAt: builtAt,
      source: source,
      imageSource: imageSource,
      initialLatest: initialLatest,
      service: service ?? ServerUpdateService.instance,
      releaseService: releaseService ?? UpdateService.instance,
    ),
  );
}

class _ServerUpdateDialog extends StatefulWidget {
  const _ServerUpdateDialog({
    required this.serverVersion,
    required this.source,
    required this.imageSource,
    required this.service,
    required this.releaseService,
    this.commit,
    this.builtAt,
    this.initialLatest,
  });

  final String? serverVersion;
  final String? commit;
  final String? builtAt;
  final UpdateSource source;
  final ServerImageSource imageSource;
  final ServerImageRelease? initialLatest;
  final ServerUpdateService service;
  final UpdateService releaseService;

  @override
  State<_ServerUpdateDialog> createState() => _ServerUpdateDialogState();
}

class _ServerUpdateDialogState extends State<_ServerUpdateDialog> {
  ServerImageRelease? _latest;
  ReleaseInfo? _notes;
  String _clientVersion = '';
  bool _checking = true;
  bool _notesLoading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialLatest;
    if (initial != null) {
      _latest = initial;
      _checking = false;
      _loadNotes(initial);
    } else {
      _check();
    }
    AppVersion.load().then((v) {
      if (mounted) setState(() => _clientVersion = v);
    });
  }

  Future<void> _loadNotes(ServerImageRelease latest) async {
    setState(() => _notesLoading = true);
    ReleaseInfo? notes;
    try {
      notes = await widget.releaseService
          .fetchByVersion(widget.source, latest.version);
    } catch (_) {
      notes = null;
    }
    if (!mounted) return;
    setState(() {
      _notes = notes;
      _notesLoading = false;
    });
  }

  Future<void> _check() async {
    setState(() {
      _checking = true;
      _error = null;
    });
    try {
      final latest = await widget.service.fetchLatest(widget.imageSource);
      if (!mounted) return;
      if (latest != null) {
        await _loadNotes(latest);
        if (!mounted) return;
      }
      setState(() {
        _latest = latest;
        _notesLoading = false;
        _checking = false;
      });
    } on ServerUpdateRateLimitedException catch (e) {
      if (!mounted) return;
      setState(() {
        _latest = null;
        _notes = null;
        _notesLoading = false;
        _checking = false;
        _error = '${e.registry} 请求受限，请稍后重试或直接访问镜像页';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _latest = null;
        _notes = null;
        _notesLoading = false;
        _checking = false;
        _error = '检查失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final latest = _latest;
    final releaseUrl = _notes?.pageUrl.trim() ?? '';
    final mismatch = _versionMismatch();
    final latestSource = latest?.source ?? widget.imageSource;
    final otherSource = latestSource == ServerImageSource.gitea
        ? ServerImageSource.dockerHub
        : ServerImageSource.gitea;

    return UpdateDialogShell(
      title: '服务端版本',
      content: [
        if (_checking)
          _checkingRow(theme)
        else if (_error != null)
          UpdateDialogNotice(
            message: _error!,
            tone: UpdateNoticeTone.error,
            actionLabel: '重试',
            onAction: _check,
          )
        else if (latest == null)
          UpdateDialogNotice(
            message: '${widget.imageSource.label} 暂未提供稳定版本 tag。',
            tone: UpdateNoticeTone.info,
          )
        else
          _statusLine(latest),
        UpdateInfoSection(
          label: '版本信息',
          children: [
            UpdateInfoField(
              label: '客户端',
              value: _clientVersion.isEmpty ? '…' : _clientVersion,
            ),
            UpdateInfoField(label: '服务端', value: _serverLabel()),
            if (latest != null)
              UpdateInfoField(
                label: '${latest.source.label} 最新',
                value: _latestLabel(latest),
              ),
          ],
        ),
        if (mismatch) ...[
          const SizedBox(height: kSpace8),
          const UpdateDialogNotice(
            message: '客户端与服务端版本不一致，建议一并升级。',
          ),
        ],
        if (latest != null && latest.latestAligned == true) ...[
          const SizedBox(height: kSpace4),
          Text(
            'latest 已指向 ${latest.version}',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurface.withValues(alpha: 0.6),
            ),
          ),
        ] else if (latest != null && latest.latestAligned == false) ...[
          const SizedBox(height: kSpace8),
          UpdateDialogNotice(
            message: 'latest tag 尚未指向最高版本 ${latest.version}'
                '${latest.latestVersion.isNotEmpty ? '（当前指向 ${latest.latestVersion}）' : ''}，'
                '建议 compose 固定到该版本或重新打 latest。',
          ),
        ],
        if (!_checking && _error == null && latest != null) ...[
          const SizedBox(height: kSpace16),
          if (_notesLoading)
            _notesLoadingRow(theme)
          else
            UpdateReleaseNotes(
              body: _notes?.body ?? '',
              title: '更新说明',
              maxHeight: 240,
              emptyText: '该版本未提供更新说明，请查看发布页。',
            ),
          const SizedBox(height: kSpace16),
          const UpdateSectionLabel('更新方法'),
          UpdateCommandBlock(
            title: '镜像（${latestSource.label} 线路）',
            commands: const [
              'docker compose --env-file .env pull backend',
              'docker compose --env-file .env up -d backend',
            ],
            note: '镜像：${latest.imageWithVersion} / ${latest.imageWithLatest}。'
                '另一线路：${otherSource.imageRepo}:${latest.version}。'
                '需 compose 的 backend 使用 '
                'image: ${latestSource.imageRepo}:<tag>；'
                '本仓库的本地 build compose 用下一种。',
            linkLabel: latestSource == ServerImageSource.gitea
                ? 'Gitea 包'
                : 'Docker Hub',
            onLink: () => openExternalUrl(
              ServerUpdateService.packageUrl(latestSource),
            ),
          ),
          const SizedBox(height: kSpace12),
          const UpdateCommandBlock(
            title: '源码构建（本仓库 compose）',
            commands: [
              'git pull',
              'docker compose --env-file .env up -d --build backend',
            ],
          ),
          const SizedBox(height: kSpace12),
          Text(
            '升级前请备份数据库；Flyway 只会前进，不会回滚。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurface.withValues(alpha: 0.6),
            ),
          ),
        ],
      ],
      actions: [
        TextButton(
          onPressed: () {
            Haptics.fire(HapticStrength.light);
            Navigator.of(context).pop();
          },
          child: const Text('关闭'),
        ),
        FilledButton(
          onPressed: () {
            Haptics.fire(HapticStrength.light);
            openExternalUrl(releaseUrl.isNotEmpty
                ? releaseUrl
                : '${widget.source.homepage}/releases');
          },
          child: const Text('打开发布页'),
        ),
      ],
    );
  }

  Widget _checkingRow(ThemeData theme) {
    final cs = theme.colorScheme;
    return Row(
      children: [
        const InlineSpinner(size: 18),
        const SizedBox(width: kSpace8),
        Expanded(
          child: Text(
            '正在检查更新…',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: cs.onSurface.withValues(alpha: 0.7),
            ),
          ),
        ),
      ],
    );
  }

  Widget _notesLoadingRow(ThemeData theme) {
    return Row(
      children: [
        const InlineSpinner(size: 16),
        const SizedBox(width: kSpace8),
        Text(
          '正在获取更新说明…',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
          ),
        ),
      ],
    );
  }

  bool _versionMismatch() {
    final client = _clientVersion;
    final server = widget.serverVersion;
    if (client.isEmpty || client == '未知' || server == null || server.isEmpty) {
      return false;
    }
    if (server == 'dev') return false;
    return compareVersions(client, server) != 0;
  }

  String _serverLabel() {
    final version = widget.serverVersion;
    if (version == null || version.isEmpty) return '未知（旧版或不可达）';
    if (version == 'dev') return 'dev（开发构建）';
    final parts = <String>[];
    final commit = (widget.commit ?? '').trim();
    if (commit.isNotEmpty) {
      parts.add(commit.length > 8 ? commit.substring(0, 8) : commit);
    }
    final builtAt = _formatBuiltAt(widget.builtAt);
    if (builtAt != null) parts.add(builtAt);
    return parts.isEmpty ? version : '$version（${parts.join(' · ')}）';
  }

  String _latestLabel(ServerImageRelease latest) {
    final time = latest.releasedAt?.toLocal();
    if (time == null) return latest.version;
    String two(int v) => v.toString().padLeft(2, '0');
    return '${latest.version}（${time.year}-${two(time.month)}-${two(time.day)}）';
  }

  Widget _statusLine(ServerImageRelease latest) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final server = widget.serverVersion;
    String text;
    Widget icon;
    if (server == null || server.isEmpty) {
      text = '无法获取当前服务端版本；Docker Hub 最新为 ${latest.version}。';
      icon = AppIcon(icon: AppIconData.info, size: 20, color: cs.primary);
    } else if (server == 'dev') {
      text = '当前为开发构建，不参与版本比较；Docker Hub 最新为 ${latest.version}。';
      icon = AppIcon(icon: AppIconData.info, size: 20, color: cs.primary);
    } else {
      final cmp = compareVersions(latest.version, server);
      if (cmp > 0) {
        text = '发现新版本 ${latest.version}';
        icon = Icon(Icons.system_update_alt, size: 20, color: cs.primary);
      } else if (cmp < 0) {
        text = '当前服务端版本高于 Docker Hub 最新版本';
        icon = Icon(Icons.arrow_upward, size: 20, color: cs.primary);
      } else {
        text = '已是最新版本';
        icon = Icon(Icons.check_circle_outline, size: 20, color: cs.primary);
      }
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        icon,
        const SizedBox(width: kSpace8),
        Expanded(
          child: Text(
            text,
            style: theme.textTheme.titleMedium?.copyWith(
              color: cs.primary,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    );
  }

  static String? _formatBuiltAt(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final time = DateTime.tryParse(raw)?.toLocal();
    if (time == null) return raw;
    String two(int v) => v.toString().padLeft(2, '0');
    return '${time.year}-${two(time.month)}-${two(time.day)} '
        '${two(time.hour)}:${two(time.minute)}';
  }
}
