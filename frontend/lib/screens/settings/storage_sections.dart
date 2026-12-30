import 'package:file_selector/file_selector.dart';

import 'package:flutter/material.dart';

import 'package:flutter/services.dart';

import 'package:provider/provider.dart';

import '../../data/local/app_settings.dart';
import '../../platform/harmonyos/ohos_bootstrap.dart';
import '../../platform/harmonyos/ohos_platform_bridge.dart';
import '../../providers/direct_source_manager.dart';
import '../../providers/player_provider.dart';
import '../../services/api_client.dart';
import '../../services/server_settings.dart';
import '../../theme/app_metrics.dart';
import '../../theme/app_theme.dart';
import '../../utils/format_bytes.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/app_icons.dart';
import '../../widgets/inline_spinner.dart';
import '../../widgets/row_action_button.dart';
import '../../widgets/settings_layout.dart';
import '../../widgets/settings_section_header.dart';
import '../../widgets/settings_tile.dart';
import '../../widgets/single_choice_group.dart';
import '../../widgets/wheel_picker_dialog.dart';
import 'settings_focus.dart';
import '../../theme/app_spacing.dart';

/// 服务端 → 缓存目录：展示真实路径与当前占用；复制路径 / 更改目录（含迁移）。
class CacheDirTile extends StatefulWidget {
  const CacheDirTile();

  @override
  State<CacheDirTile> createState() => _CacheDirTileState();

  static String _fmtBytes(int bytes) =>
      formatBytes(bytes, mbDecimals: 1, useGb: false);
}

class _CacheDirTileState extends State<CacheDirTile> {
  var _moving = false;

  Future<void> _changeDir() async {
    if (isOhos) {
      if (!await OhosPlatformBridge.supportsFolderSelection()) {
        AppToast.show('当前系统SDK无法选择文件夹，建议更新鸿蒙7', ms: 4000);
        return;
      }
      final picked = await OhosPlatformBridge.pickDirectory(write: true);
      if (!mounted || picked == null) return;
      if (!picked.persisted) {
        AppToast.show('目录写授权持久化失败：应用重启后需重新选择');
        return;
      }
      final path = picked.path;
      if (path == null || path.isEmpty) {
        AppToast.show('无法解析所选目录路径');
        return;
      }
      await _migrateTo(path, uri: picked.uri);
      return;
    }
    final dir = await getDirectoryPath(confirmButtonText: '选择');
    if (dir == null || !mounted) return;
    await _migrateTo(dir);
  }

  Future<void> _migrateTo(String dir, {String? uri}) async {
    setState(() => _moving = true);
    try {
      final index = context.read<DirectSourceManager>().index;
      final moved = await index.migrateCacheDir(dir, uri: uri);
      if (!mounted) return;
      setState(() => _moving = false);
      AppToast.show(moved == 0 ? '缓存目录已是该位置' : '缓存目录已更改，迁移 $moved 首',
          isError: false);
    } catch (e) {
      if (!mounted) return;
      setState(() => _moving = false);
      AppToast.error(e, '更改缓存目录失败');
    }
  }

  @override
  Widget build(BuildContext context) {
    final index = context.read<DirectSourceManager>().index;
    final count = index.countUserCachedSongs();
    return SettingsTile(
      title: '缓存目录',
      description:
          '${index.cacheDir}${index.usingDefaultCacheDir ? '（默认）' : '（自定义）'}\n'
          '已缓存 $count 首 · 占用 ${CacheDirTile._fmtBytes(index.cacheTotalBytes())}',
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          RowActionIconButton(
            appIcon: AppIconData.copy,
            tooltip: '复制路径',
            onPressed: () {
              Clipboard.setData(ClipboardData(text: index.cacheDir));
              AppToast.show('已复制缓存目录路径', isError: false);
            },
          ),
          _moving
              ? const SizedBox(
                  width: kRowActionButtonSize,
                  height: kRowActionButtonSize,
                  child: Center(
                    child: InlineSpinner(size: 20),
                  ),
                )
              : RowActionIconButton(
                  appIcon: AppIconData.edit,
                  tooltip: '更改目录（迁移已有缓存）',
                  onPressed: _changeDir,
                ),
        ],
      ),
    );
  }
}

/// 服务端 → 代理（阶段6，无状态代理，不建库）：
/// 总开关 + 码率三档 + 响度均衡 + 服务端 ffmpeg 可用性（GET /meta/server）。
/// 未配对/旧服务端/无 ffmpeg 时开关灰显；播放失败自动回落直连原文件。
class TranscodeSection extends StatefulWidget {
  const TranscodeSection();

  @override
  State<TranscodeSection> createState() => _TranscodeSectionState();
}

class _TranscodeSectionState extends State<TranscodeSection> {
  bool? _ffmpegAvailable;

  Widget _anchor(String label, Widget child) => SettingsFocusAnchor(
        id: settingsAnchorId(SettingsItem.network, label),
        child: child,
      );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _refreshMeta();
    });
  }

  Future<void> _refreshMeta() async {
    final api = context.read<ApiClient>();
    final server = context.read<ServerSettings>();
    if (server.baseUrl.isEmpty) {
      if (mounted) setState(() => _ffmpegAvailable = null);
      return;
    }
    try {
      final meta = await api.fetchServerMeta();
      if (!mounted) return;
      setState(() {
        _ffmpegAvailable = (meta?['ffmpegAvailable'] as bool?) ?? false;
      });
    } catch (_) {
      if (mounted) setState(() => _ffmpegAvailable = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.read<DirectSourceManager>().settings;
    final canUse = _ffmpegAvailable == true;
    final unknown = _ffmpegAvailable == null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SettingsSectionHeader('转码代理'),
        SettingsGroupNote(
          unknown || canUse ? '在播放源中选择代理后生效' : '服务端暂不可用，将直接播放原文件',
        ),
        const SettingsSubgroupHeader('转码省流'),
        const SettingsGroupNote('省流量；失败时自动播放原文件'),
        _anchor(
          '转码省流',
          SettingsControlBlock(
            child: SingleChoiceGroup<TranscodeMode>(
              options: const [
                SingleChoiceOption(value: TranscodeMode.off, label: '关'),
                SingleChoiceOption(value: TranscodeMode.always, label: '开'),
                SingleChoiceOption(
                    value: TranscodeMode.mobileOnly, label: '移动数据时开启'),
              ],
              value: settings.transcodeMode,
              onChanged: !canUse
                  ? null
                  : (v) {
                      setState(() => settings.transcodeMode = v);
                      // 转码总开关即时生效：重载当前曲（保位置/保播放态），无需重启；
                      // 已缓存歌曲仍播本地原文件，内部自动跳过。
                      _applyTranscodeNow();
                    },
            ),
          ),
        ),
        const SettingsSubgroupHeader('音质'),
        const SettingsGroupNote('384k 起为 AAC（m4a）/ 无损 FLAC'),
        _anchor(
          '音质',
          SettingsControlBlock(
            child: SingleChoiceGroup<TranscodeQuality>(
              options: [
                for (final q in TranscodeQuality.values)
                  SingleChoiceOption(value: q, label: q.label),
              ],
              value: settings.transcodeQuality,
              onChanged: !canUse
                  ? null
                  : (v) {
                      setState(() => settings.transcodeQuality = v);
                      _applyTranscodeNow();
                    },
            ),
          ),
        ),
        const SettingsSubgroupHeader('响度均衡'),
        const SettingsGroupNote('统一不同歌曲的音量（需开启转码）'),
        _anchor(
          '响度均衡',
          SettingsControlBlock(
            child: SingleChoiceGroup<String>(
              options: const [
                SingleChoiceOption(value: 'off', label: '关'),
                SingleChoiceOption(value: '14', label: '-14'),
                SingleChoiceOption(value: '16', label: '-16'),
                SingleChoiceOption(value: '18', label: '-18'),
                SingleChoiceOption(value: '20', label: '-20'),
                SingleChoiceOption(value: '23', label: '-23'),
              ],
              value: settings.transcodeLoudnorm,
              onChanged: !(canUse && settings.transcodeEnabled)
                  ? null
                  : (v) {
                      setState(() => settings.transcodeLoudnorm = v);
                      _applyTranscodeNow();
                    },
            ),
          ),
        ),
      ],
    );
  }

  /// 转码/响度变更后即时重载当前曲（fire-and-forget，失败静默）。
  void _applyTranscodeNow() {
    if (!mounted) return;
    final player = context.read<PlayerProvider>();
    // 不 await：重载走网络装载（15s 看门狗），不能卡住开关动画。
    player.reloadCurrentForPlaybackRoute().then((reloaded) {
      if (!mounted || !reloaded) return;
      AppToast.show('已切换到新转码设置', isError: false);
    }).catchError((Object _) {});
  }
}

/// 服务端 → 缓存上限（settings.md §3.3）：跟随服务端 / 自定义双来源（阶段6）。
class CacheConfigSection extends StatefulWidget {
  const CacheConfigSection();
  @override
  State<CacheConfigSection> createState() => _CacheConfigSectionState();
}

class _CacheConfigSectionState extends State<CacheConfigSection> {
  late AppSettings _settings;
  bool _syncing = false;
  bool _serverReachable = false;

  Widget _anchor(String label, Widget child) => SettingsFocusAnchor(
        id: settingsAnchorId(SettingsItem.storage, label),
        child: child,
      );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _settings = context.read<DirectSourceManager>().settings;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _refreshServerConfig(silent: true);
    });
  }

  /// 拉取服务端建议值并落本地镜像；成功才解锁 follow_server。
  Future<void> _refreshServerConfig({bool silent = false}) async {
    final api = context.read<ApiClient>();
    final server = context.read<ServerSettings>();
    if (server.baseUrl.isEmpty) {
      if (mounted) setState(() => _serverReachable = false);
      return;
    }
    if (!silent && mounted) setState(() => _syncing = true);
    try {
      final data = await api.fetchAdminConfig();
      final bytes = (data['cache_max_bytes'] as num?)?.toInt();
      final limit = (data['cache_song_limit'] as num?)?.toInt();
      if (bytes != null) _settings.serverCacheMaxBytes = bytes;
      if (limit != null) _settings.serverCacheSongLimit = limit;
      if (mounted) setState(() => _serverReachable = true);
      if (!silent && mounted) AppToast.show('已同步服务端缓存建议', isError: false);
    } catch (e) {
      if (mounted) {
        setState(
            () => _serverReachable = _settings.serverCacheMaxBytes != null);
      }
      if (!silent) AppToast.error(e, '同步服务端缓存建议失败');
    } finally {
      if (!silent && mounted) setState(() => _syncing = false);
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final follow = _settings.followServer;
    // 未拉取成功过且无镜像时，follow_server 不可选（灰显）。
    final canFollow = _serverReachable || _settings.serverCacheMaxBytes != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _anchor(
          '缓存容量',
          SettingsSectionHeader(
            '缓存容量',
            trailing: _syncing
                ? const InlineSpinner(size: 20)
                : RowActionIconButton(
                    tooltip: '同步服务端建议值',
                    icon: Icons.sync,
                    onPressed: () => _refreshServerConfig(),
                  ),
          ),
        ),
        const SettingsSubgroupHeader('上限来源'),
        _anchor(
          '上限来源',
          SettingsControlBlock(
            child: SingleChoiceGroup<String>(
              options: const [
                SingleChoiceOption(value: 'custom', label: '自定义'),
                SingleChoiceOption(value: 'follow_server', label: '跟随服务端'),
              ],
              value: follow ? 'follow_server' : 'custom',
              onChanged: (v) async {
                if (v == 'follow_server' && !canFollow) {
                  // 先拉一次，成功才允许切换。
                  await _refreshServerConfig();
                  if (!mounted) return;
                  if (!(_serverReachable ||
                      _settings.serverCacheMaxBytes != null)) {
                    AppToast.show('服务端不可达，请检查后端连接', isError: true);
                    return;
                  }
                }
                setState(() => _settings.cacheConfigMode = v);
              },
            ),
          ),
        ),
        if (follow)
          SettingsControlBlock(
            padding:
                const EdgeInsets.fromLTRB(kSpace16, kSpace4, kSpace16, kSpace4),
            child: Text(
              _settings.serverCacheMaxBytes == null
                  ? '尚未获取'
                  : '服务端建议：${_labelBytes(_settings.serverCacheMaxBytes!)} · ${_settings.serverCacheSongLimit ?? _settings.cacheSongLimit} 首',
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: cs.onSurface.withValues(alpha: 0.6)),
            ),
          ),
        SettingsControlBlock(
          padding:
              const EdgeInsets.fromLTRB(kSpace16, kSpace4, kSpace16, kSpace4),
          child: Text(
              '当前：${_labelBytes(_settings.effectiveCacheMaxBytes)} · ${_settings.effectiveCacheSongLimit} 首',
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: cs.primary, fontWeight: FontWeight.w600)),
        ),
        _anchor(
          '体积上限',
          SettingsTile.value(
            title: '体积上限',
            description: '缓存占用的总大小上限',
            value: _labelBytes(_settings.cacheMaxBytes),
            enabled: !follow,
            onTap: follow ? null : () => _editMaxBytes(context),
          ),
        ),
        _anchor(
          '首数上限',
          SettingsTile.value(
            title: '首数上限',
            description: '最多保留的缓存歌曲数',
            value: '${_settings.cacheSongLimit} 首',
            enabled: !follow,
            onTap: follow ? null : () => _editSongLimit(context),
          ),
        ),
      ],
    );
  }

  Future<void> _editMaxBytes(BuildContext context) async {
    final current = _settings.cacheMaxBytes ~/ (1024 * 1024);
    final picked = await showNumberWheelDialog(
      context: context,
      title: '体积上限',
      value: current,
      values: wheelRange(64, 8192, 64),
      labelOf: (mb) => _labelBytes(mb * 1024 * 1024),
      hint: '缓存占用的总大小上限',
    );
    if (picked == null || !mounted) return;
    if (picked > 0) {
      setState(() => _settings.cacheMaxBytes = picked * 1024 * 1024);
    }
  }

  Future<void> _editSongLimit(BuildContext context) async {
    final picked = await showNumberWheelDialog(
      context: context,
      title: '首数上限',
      value: _settings.cacheSongLimit,
      values: wheelRange(10, 5000, 10),
      labelOf: (n) => '$n 首',
    );
    if (picked == null || !mounted) return;
    if (picked > 0) setState(() => _settings.cacheSongLimit = picked);
  }

  static String _labelBytes(int bytes) =>
      formatBytes(bytes, zero: '0 MB', minUnit: ByteUnit.mb);
}
