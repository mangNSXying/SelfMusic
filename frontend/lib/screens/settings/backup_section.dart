import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';

import '../../data/local/backup_service.dart';
import '../../platform/android_file_bridge.dart';
import '../../platform/harmonyos/ohos_bootstrap.dart' show isOhos;
import '../../platform/harmonyos/ohos_platform_bridge.dart';
import '../../providers/direct_source_manager.dart';
import '../../providers/player_provider.dart';
import '../../providers/playlists_provider.dart';
import '../../services/server_settings.dart';
import '../../services/sync_engine.dart';
import '../../shortcuts/shortcut_settings.dart';
import '../../theme/theme_provider.dart';
import '../../utils/format_bytes.dart';
import '../../widgets/app_dialog_actions.dart';
import '../../widgets/app_icons.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/confirm_dialog.dart';
import '../../widgets/row_action_button.dart';
import '../../widgets/settings_tile.dart';
import '../../theme/app_spacing.dart';

/// 「备份与迁移」入口：设置/歌单/收藏与统计的导出导入，以及默认目录备份列表。
class BackupMigrationTile extends StatelessWidget {
  const BackupMigrationTile({super.key});

  @override
  Widget build(BuildContext context) {
    return SettingsTile.action(
      title: '备份与迁移',
      description: '导出或导入设置、歌单、收藏与播放统计',
      label: '打开',
      onTap: () => showDialog<void>(
        context: context,
        builder: (_) => const BackupMigrationDialog(),
      ),
    );
  }
}

class _BackupEntry {
  final File file;
  final BackupPreview? preview;
  final String? error;

  const _BackupEntry({required this.file, this.preview, this.error});
}

/// 备份与迁移弹窗（settings.md §3.5）：
/// - 默认导出到应用支持目录 `selfmusic/backups/`，也可导出到任意指定位置；
/// - 导入从任意位置选文件或点选本机备份，导入前可选择合并/替换；
/// - 不含令牌与源凭据。
class BackupMigrationDialog extends StatefulWidget {
  const BackupMigrationDialog({super.key});
  @override
  State<BackupMigrationDialog> createState() => _BackupMigrationDialogState();
}

class _BackupMigrationDialogState extends State<BackupMigrationDialog> {
  List<_BackupEntry> _backups = [];
  bool _busy = false;

  BackupService _service() {
    final direct = context.read<DirectSourceManager>();
    return BackupService(
      index: direct.index,
      server: context.read<ServerSettings>(),
      theme: context.read<ThemeProvider>(),
    );
  }

  @override
  void initState() {
    super.initState();
    _backups = _readBackups();
  }

  List<_BackupEntry> _readBackups() {
    final service = _service();
    final entries = <_BackupEntry>[];
    for (final f in service.listBackups()) {
      try {
        entries.add(_BackupEntry(file: f, preview: service.inspect(f)));
      } catch (e) {
        entries.add(_BackupEntry(file: f, error: '$e'));
      }
    }
    return entries;
  }

  void _refresh() {
    final entries = _readBackups();
    if (!mounted) return;
    setState(() => _backups = entries);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wide = MediaQuery.sizeOf(context).width >= 900;
    final actions = _buildActionPane(cs);
    final backupHeader = _buildBackupHeader(context, cs);
    final backupList = _buildBackupList();

    return AlertDialog(
      title: const Text('备份与迁移'),
      content: ConstrainedBox(
        key: const ValueKey('backupDialogContent'),
        constraints: BoxConstraints(maxWidth: wide ? 820 : 480),
        child: SizedBox(
          width: double.maxFinite,
          child: wide
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: actions),
                    const SizedBox(width: kSpace16),
                    SizedBox(
                      width: 1,
                      height: 360,
                      child: ColoredBox(
                        color: cs.outlineVariant.withValues(alpha: 0.5),
                      ),
                    ),
                    const SizedBox(width: kSpace16),
                    SizedBox(
                      width: 300,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          ...backupHeader,
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxHeight: 400),
                            child: backupList,
                          ),
                        ],
                      ),
                    ),
                  ],
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    actions,
                    const Divider(height: 24),
                    ...backupHeader,
                    Flexible(child: backupList),
                  ],
                ),
        ),
      ),
      actions: [appDialogCloseAction(context, label: '关闭')],
    );
  }

  Widget _buildActionPane(ColorScheme cs) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('导出',
            style: TextStyle(color: cs.primary, fontWeight: FontWeight.w600)),
        const SizedBox(height: kSpace4),
        _exportRow(
          icon: Icons.settings_outlined,
          title: '设置',
          description: '应用设置、服务端地址与主题',
          onDefault: () => _exportDefault(BackupKind.settings),
          onChooseDir: () => _exportTo(BackupKind.settings),
        ),
        _exportRow(
          icon: Icons.queue_music,
          title: '歌单',
          description: '全部歌单及歌曲快照',
          onDefault: () => _exportDefault(BackupKind.playlists),
          onChooseDir: () => _exportTo(BackupKind.playlists),
        ),
        _exportRow(
          icon: Icons.favorite_border,
          title: '收藏与播放统计',
          description: '收藏、播放时长与播放统计',
          onDefault: () => _exportDefault(BackupKind.userdata),
          onChooseDir: () => _exportTo(BackupKind.userdata),
        ),
        const Divider(height: 24),
        Text('导入',
            style: TextStyle(color: cs.primary, fontWeight: FontWeight.w600)),
        const SizedBox(height: kSpace4),
        OutlinedButton.icon(
          icon: const AppIcon(icon: AppIconData.upload, size: 18),
          label: const Text('导入文件…'),
          onPressed: _busy ? null : _pickAndImport,
        ),
        const SizedBox(height: kSpace4),
        Text('可从任意位置选择备份文件，导入时可选择合并或替换',
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: cs.onSurface.withValues(alpha: 0.6))),
      ],
    );
  }

  List<Widget> _buildBackupHeader(BuildContext context, ColorScheme cs) {
    return [
      Text('本机备份',
          style: TextStyle(color: cs.primary, fontWeight: FontWeight.w600)),
      const SizedBox(height: kSpace4),
      Text('默认目录 · 点选备份导入（可选合并或替换）',
          style: Theme.of(context)
              .textTheme
              .bodySmall
              ?.copyWith(color: cs.onSurface.withValues(alpha: 0.6))),
      const SizedBox(height: kSpace4),
    ];
  }

  Widget _buildBackupList() {
    return _backups.isEmpty
        ? const Padding(
            padding: EdgeInsets.symmetric(vertical: kSpace16),
            child: Text('暂无备份。点击「导出」创建。'),
          )
        : SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [for (final e in _backups) _backupTile(e)],
            ),
          );
  }

  Widget _exportRow({
    required IconData icon,
    required String title,
    required String description,
    required VoidCallback onDefault,
    required VoidCallback onChooseDir,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: kSpace4),
      child: Row(
        children: [
          Icon(icon, size: 20, color: cs.onSurface.withValues(alpha: 0.75)),
          const SizedBox(width: kSpace8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title),
                Text(description,
                    style: Theme.of(context)
                        .textTheme
                        .bodySmall
                        ?.copyWith(color: cs.onSurface.withValues(alpha: 0.6))),
              ],
            ),
          ),
          const SizedBox(width: kSpace4),
          TextButton(
            onPressed: _busy ? null : onDefault,
            child: const Text('导出'),
          ),
          RowActionIconButton(
            icon: Icons.save_alt,
            tooltip: '导出到指定位置…',
            onPressed: _busy ? null : onChooseDir,
          ),
        ],
      ),
    );
  }

  Widget _backupTile(_BackupEntry entry) {
    final f = entry.file;
    final name = p.basename(f.path);
    final preview = entry.preview;
    final error = entry.error;
    final cs = Theme.of(context).colorScheme;
    final kindLabel = preview?.kindLabel ?? '无法读取';
    return ListTile(
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: kSpace4),
      leading: const Icon(Icons.description_outlined),
      title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        error == null
            ? '$kindLabel · ${_sizeLabel(f.lengthSync())}'
            : '$kindLabel · ${_shortError(error)}',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: error == null ? null : TextStyle(color: cs.error),
      ),
      onTap: _busy
          ? null
          : () {
              if (preview == null) {
                _toast('无法导入：${_shortError(error ?? '未知错误')}', isError: true);
                return;
              }
              _openImportDialog(preview);
            },
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          RowActionIconButton(
            icon: Icons.restore,
            tooltip: '导入此备份',
            onPressed: _busy || preview == null
                ? null
                : () => _openImportDialog(preview),
          ),
          RowActionIconButton(
            appIcon: AppIconData.delete,
            tooltip: '删除备份',
            onPressed: _busy ? null : () => _doDelete(f),
          ),
        ],
      ),
    );
  }

  static String _shortError(String error) {
    final s = error.replaceFirst('FormatException: ', '');
    return s.length > 60 ? '${s.substring(0, 60)}…' : s;
  }

  Future<void> _exportDefault(BackupKind kind) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final service = _service();
      final file = switch (kind) {
        BackupKind.settings => await service.exportSettings(),
        BackupKind.playlists => await service.exportPlaylists(),
        BackupKind.userdata => await service.exportUserdata(),
        _ => throw StateError('不支持的导出类型'),
      };
      if (!mounted) return;
      _refresh();
      _toast('已导出：${p.basename(file.path)}（不含令牌与源凭据）');
    } catch (e) {
      if (!mounted) return;
      _toast('导出失败：$e', isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _exportTo(BackupKind kind) async {
    if (_busy) return;
    final service = _service();
    final suggestedName = service.suggestedFileName(kind);
    setState(() => _busy = true);
    try {
      final savedPath = await _saveToChosenLocation(
        suggestedName: suggestedName,
        writeTo: (path) async {
          switch (kind) {
            case BackupKind.settings:
              await service.exportSettingsTo(path);
            case BackupKind.playlists:
              await service.exportPlaylistsTo(path);
            case BackupKind.userdata:
              await service.exportUserdataTo(path);
            default:
              throw StateError('不支持的导出类型');
          }
        },
      );
      if (savedPath == null || !mounted) return;
      _toast('已导出：$savedPath（不含令牌与源凭据）');
    } catch (e, st) {
      debugPrint('[backup] 导出失败：$e\n$st');
      if (!mounted) return;
      _toast('导出失败：$e', isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 与日志导出相同的平台保存分支：桌面另存为、Android 写临时文件后走
  /// SAF 另存为、鸿蒙写临时文件后走平台保存选择器。返回实际保存位置，
  /// 取消返回 null。
  Future<String?> _saveToChosenLocation({
    required String suggestedName,
    required Future<void> Function(String path) writeTo,
  }) async {
    if (isOhos || Platform.isAndroid) {
      final tmpDir = Directory(
          p.join((await getTemporaryDirectory()).path, 'selfmusic_backups'));
      await tmpDir.create(recursive: true);
      final tmpPath = p.join(tmpDir.path, suggestedName);
      try {
        await writeTo(tmpPath);
        debugPrint('[backup] 临时备份已写入：$tmpPath');
        final saved = isOhos
            ? await OhosPlatformBridge.saveFile(
                suggestedName: suggestedName,
                sourcePath: tmpPath,
              )
            : await AndroidFileBridge.saveFile(
                suggestedName: suggestedName,
                sourcePath: tmpPath,
                mimeType: 'application/json',
              );
        debugPrint(
            saved == null ? '[backup] 用户取消保存备份' : '[backup] 备份已保存：$saved');
        return saved;
      } finally {
        try {
          final tmp = File(tmpPath);
          if (await tmp.exists()) await tmp.delete();
        } catch (_) {}
      }
    }
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      final saveLocation = await getSaveLocation(
        suggestedName: suggestedName,
        confirmButtonText: '保存',
      );
      if (saveLocation == null) {
        debugPrint('[backup] 用户取消保存备份');
        return null;
      }
      await writeTo(saveLocation.path);
      debugPrint('[backup] 备份已导出：${saveLocation.path}');
      return saveLocation.path;
    }
    final dir = await getDirectoryPath(confirmButtonText: '选择');
    if (dir == null) {
      debugPrint('[backup] 用户取消选择目录');
      return null;
    }
    final target = p.join(dir, suggestedName);
    await writeTo(target);
    debugPrint('[backup] 备份已导出：$target');
    return target;
  }

  /// 系统文件选择器选任意位置的备份文件。
  Future<void> _pickAndImport() async {
    const groups = [
      XTypeGroup(
          label: 'JSON 备份',
          extensions: ['json'],
          mimeTypes: ['application/json']),
      XTypeGroup(label: '所有文件', mimeTypes: ['*/*']),
    ];
    final XFile? picked;
    try {
      picked = await openFile(acceptedTypeGroups: groups);
    } catch (e) {
      if (mounted) _toast('打开文件失败：$e', isError: true);
      return;
    }
    if (picked == null || !mounted) return;
    final f = File(picked.path);
    if (!f.existsSync()) {
      _toast('所选文件不存在：${picked.path}', isError: true);
      return;
    }
    final service = _service();
    final BackupPreview preview;
    try {
      preview = service.inspect(f);
    } catch (e) {
      if (!mounted) return;
      _toast('无法导入：$e', isError: true);
      return;
    }
    if (!mounted) return;
    await _openImportDialog(preview);
  }

  Future<void> _openImportDialog(BackupPreview preview) async {
    if (_busy) return;
    final mode = await showDialog<BackupImportMode>(
      context: context,
      builder: (_) => _ImportBackupDialog(preview: preview),
    );
    if (mode == null || !mounted) return;
    await _applyImport(preview, mode);
  }

  Future<void> _applyImport(
      BackupPreview preview, BackupImportMode mode) async {
    if (_busy) return;
    final direct = context.read<DirectSourceManager>();
    final service = _service();
    setState(() => _busy = true);
    try {
      final sync = context.read<SyncEngine>();
      final result = await sync.runExclusive(
          () => service.importBackup(preview, mode));
      if (!mounted) return;
      context.read<ShortcutSettings>().reload();
      context.read<PlayerProvider>().reloadEqualizerSettings();
      await direct.applyZhVariantSetting();
      if (!mounted) return;
      context.read<PlayerProvider>().refreshSystemMedia();
      // 收藏/播放统计与歌单都可能在本次导入中变化，统一刷新相关视图。
      direct.notifyPlayMetaChanged();
      context.read<PlaylistsProvider>().refresh();
      direct.refresh();
      unawaited(sync.syncNow(force: true));
      _toast(result.message);
    } catch (e) {
      if (!mounted) return;
      AppToast.error(e, '导入失败');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _toast(String msg, {bool isError = false}) {
    AppToast.show(msg, isError: isError);
  }

  Future<void> _doDelete(File f) async {
    final ok = await showConfirmDialog(
      context,
      title: '删除备份',
      content: '确定删除 ${p.basename(f.path)}？',
      confirmLabel: '删除',
      destructive: true,
    );
    if (!ok || !mounted) return;
    try {
      await f.delete();
    } catch (_) {}
    _refresh();
  }

  static String _sizeLabel(int bytes) =>
      formatBytes(bytes, mbDecimals: 1, useGb: false);
}

/// 导入前确认：展示备份类型与内容摘要，并选择合并/替换。
class _ImportBackupDialog extends StatefulWidget {
  final BackupPreview preview;
  const _ImportBackupDialog({required this.preview});

  @override
  State<_ImportBackupDialog> createState() => _ImportBackupDialogState();
}

class _ImportBackupDialogState extends State<_ImportBackupDialog> {
  BackupImportMode _mode = BackupImportMode.merge;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final pv = widget.preview;
    final lines = pv.summaryLines;
    final exported = pv.exportedAt?.toLocal();
    final replace = _mode == BackupImportMode.replace;
    final replaceHint = switch (pv.kind) {
      BackupKind.settings => '将把本机已知设置重置为默认值后应用备份（主题与服务端地址按备份恢复）',
      BackupKind.playlists => '将清空本机全部歌单后按备份重建',
      BackupKind.userdata => '将清空本机收藏与播放统计后按备份恢复',
      BackupKind.full => '将重置本机设置并清空本机全部歌单后按备份恢复',
      BackupKind.unknown => '将清空对应范围的本机数据后按备份恢复',
    };

    return AlertDialog(
      title: const Text('导入备份'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(pv.fileName,
                  style: const TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: kSpace4),
              Text(
                [
                  pv.kindLabel,
                  if (exported != null)
                    '导出于 ${exported.year}-${_two(exported.month)}-${_two(exported.day)} '
                        '${_two(exported.hour)}:${_two(exported.minute)}',
                ].join(' · '),
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: cs.onSurface.withValues(alpha: 0.65)),
              ),
              const SizedBox(height: kSpace12),
              if (lines.isEmpty)
                const Text('未识别到可导入的内容')
              else
                for (final line in lines)
                  Padding(
                    padding: const EdgeInsets.only(bottom: kSpace4),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('• '),
                        Expanded(child: Text(line)),
                      ],
                    ),
                  ),
              const SizedBox(height: kSpace8),
              const Text('导入方式', style: TextStyle(fontWeight: FontWeight.w600)),
              RadioGroup<BackupImportMode>(
                groupValue: _mode,
                onChanged: (v) {
                  if (v != null) setState(() => _mode = v);
                },
                child: const Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    RadioListTile<BackupImportMode>(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      value: BackupImportMode.merge,
                      title: Text('合并'),
                      subtitle: Text('保留本机现有数据，仅补充或覆盖备份中的内容'),
                    ),
                    RadioListTile<BackupImportMode>(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      value: BackupImportMode.replace,
                      title: Text('替换'),
                      subtitle: Text('清空对应范围的现有数据后按备份恢复'),
                    ),
                  ],
                ),
              ),
              if (replace) ...[
                const SizedBox(height: kSpace4),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(kSpace8),
                  decoration: BoxDecoration(
                    color: cs.errorContainer.withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    replaceHint,
                    style: TextStyle(color: cs.onErrorContainer, fontSize: 13),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: appDialogActions(
        context,
        cancelLabel: '取消',
        confirmLabel: '导入',
        destructive: replace,
        onCancel: () => Navigator.of(context).pop(),
        onConfirm: () => Navigator.of(context).pop(_mode),
      ),
    );
  }

  static String _two(int v) => v.toString().padLeft(2, '0');
}
