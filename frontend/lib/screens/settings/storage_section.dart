import 'package:flutter/material.dart';

import 'package:provider/provider.dart';

import '../../data/local/app_settings.dart';
import '../../providers/direct_source_manager.dart';
import '../../theme/app_theme.dart';
import '../../utils/cover_thumb.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/confirm_dialog.dart';
import '../../widgets/inline_spinner.dart';
import '../../widgets/settings_columns.dart';
import '../../widgets/settings_layout.dart';
import '../../widgets/settings_section_header.dart';
import '../../widgets/settings_tile.dart';
import 'backup_section.dart';
import 'settings_focus.dart';
import 'storage_sections.dart';

/// 存储：离线缓存 / 缓存容量 / 缓存位置 / 封面缓存 / 备份与迁移。
class StorageSection extends StatefulWidget {
  const StorageSection();

  @override
  State<StorageSection> createState() => _StorageSectionState();
}

class _StorageSectionState extends State<StorageSection> {
  late AppSettings _settings;
  bool _clearingThumbs = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _settings = context.read<DirectSourceManager>().settings;
  }

  Widget _anchor(String label, Widget child) => SettingsFocusAnchor(
        id: settingsAnchorId(SettingsItem.storage, label),
        child: child,
      );

  @override
  Widget build(BuildContext context) {
    return SettingsSectionBody(
      children: [
        const SettingsSectionHeader('离线缓存'),
        _anchor(
          '收藏自动缓存',
          SettingsTile.toggle(
            title: '收藏自动缓存',
            description: '收藏的歌曲自动离线保存',
            value: _settings.autoCacheFavorites,
            onChanged: (v) {
              setState(() => _settings.autoCacheFavorites = v);
            },
          ),
        ),
        const SettingsGroupDivider(),
        const CacheConfigSection(),
        const SettingsGroupDivider(),
        const SettingsSectionHeader('缓存位置'),
        _anchor(
          '缓存目录',
          const CacheDirTile(),
        ),
        const SettingsGroupDivider(),
        // 封面缓存：一行多列（窄屏仍是一行一列）。
        const SettingsSectionHeader('封面缓存'),
        SettingsColumns(
          children: [
            _anchor(
              '压缩画质',
              SettingsTile.toggle(
                title: '压缩画质',
                description:
                    _settings.compressCoverImage ? '省空间，可能发热' : '原图（推荐）',
                value: _settings.compressCoverImage,
                onChanged: (v) async {
                  setState(() => _settings.compressCoverImage = v);
                  await context
                      .read<DirectSourceManager>()
                      .applyCoverThumbSetting();
                  if (mounted) setState(() {});
                },
              ),
            ),
            _anchor(
              '清理缩略图',
              SettingsTile(
                title: '清理缩略图',
                description: '删除已生成的封面缩略图',
                trailing: _clearingThumbs
                    ? const InlineSpinner(size: 24)
                    : const SettingsActionText('清理'),
                onTap: _clearingThumbs
                    ? null
                    : () => _clearCoverThumbs(context),
              ),
            ),
          ],
        ),
        const SettingsGroupDivider(),
        _anchor('备份与迁移', const BackupMigrationTile()),
      ],
    );
  }

  /// 清理缩略图：二次确认后删 `*.thumb.jpg`（开关状态不变）。
  Future<void> _clearCoverThumbs(BuildContext context) async {
    final ok = await showConfirmDialog(
      context,
      title: '清理缩略图？',
      content: '将删除已生成的封面缩略图文件，列表即回原图显示。\n'
          '压缩开关保持不变：开时后续滚动会重新生成，关时不再生成。',
      confirmLabel: '清理',
    );
    if (!ok || !context.mounted) return;
    setState(() => _clearingThumbs = true);
    try {
      final mgr = context.read<DirectSourceManager>();
      final removed = await clearCoverThumbFiles(mgr.index.allCoverPaths());
      if (!context.mounted) return;
      setState(() => _clearingThumbs = false);
      mgr.refresh();
      AppToast.show(removed == 0 ? '没有可清理的缩略图' : '已清理 $removed 张缩略图',
          isError: false);
    } catch (e) {
      if (!context.mounted) return;
      setState(() => _clearingThumbs = false);
      AppToast.error(e, '清理缩略图失败');
    }
  }
}
