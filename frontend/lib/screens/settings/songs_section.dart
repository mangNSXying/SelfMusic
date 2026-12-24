import 'dart:async';

import 'package:file_selector/file_selector.dart';

import 'package:flutter/material.dart';

import 'package:provider/provider.dart';

import '../../data/local/app_settings.dart';
import '../../platform/harmonyos/ohos_bootstrap.dart';
import '../../providers/direct_source_manager.dart';
import '../../services/api_client.dart';
import '../../services/artist_resolver.dart';
import '../../theme/app_theme.dart';
import '../../utils/format_bytes.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/confirm_dialog.dart';
import '../../widgets/row_action_button.dart';
import '../../widgets/settings_columns.dart';
import '../../widgets/settings_layout.dart';
import '../../widgets/settings_section_header.dart';
import '../../widgets/settings_tile.dart';
import '../../widgets/single_choice_dialog.dart';
import '../../widgets/single_choice_group.dart';
import '../../widgets/wheel_picker_dialog.dart';
import 'settings_focus.dart';

/// 歌曲设置：扫描过滤 / 元数据 / 播放源。
class SongsSection extends StatefulWidget {
  const SongsSection();
  @override
  State<SongsSection> createState() => _SongsSettingsState();
}

class _SongsSettingsState extends State<SongsSection> {
  late AppSettings _settings;
  bool _serverEmbedChecked = false;
  bool? _serverEmbedSupported;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _settings = context.read<DirectSourceManager>().settings;
    if (!_serverEmbedChecked) {
      _serverEmbedChecked = true;
      unawaited(_checkServerEmbed());
    }
  }

  Future<void> _checkServerEmbed() async {
    var supported = false;
    try {
      final meta = await context.read<ApiClient>().fetchServerMeta();
      final cap = meta?['serverEmbed'];
      supported = cap is Map && cap['available'] == true;
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _serverEmbedSupported = supported;
    });
  }

  Widget _anchor(String label, Widget child) => SettingsFocusAnchor(
        id: settingsAnchorId(SettingsItem.songs, label),
        child: child,
      );

  String get _lyricShiftStepLabel =>
      '${(_settings.lyricShiftStepMs / 1000).toStringAsFixed(1)} 秒';

  @override
  Widget build(BuildContext context) {
    return SettingsSectionBody(
      children: [
        // 扫描过滤：一行多列（窄屏仍是一行一列）。
        const SettingsSectionHeader('扫描过滤'),
        SettingsColumns(
          children: [
            _anchor(
              '时长过滤',
              SettingsTile.value(
                title: '时长过滤',
                description: '短于该时长的文件不参与扫描',
                value: _settings.scanIgnoreMinDurationSec > 0
                    ? '${_settings.scanIgnoreMinDurationSec} 秒'
                    : '关闭',
                onTap: () => _editIgnoreDuration(context),
              ),
            ),
            _anchor(
              '大小过滤',
              SettingsTile.value(
                title: '大小过滤',
                description: '小于该大小的文件不参与扫描',
                value: _settings.scanIgnoreMinSizeBytes > 0
                    ? _labelBytes(_settings.scanIgnoreMinSizeBytes)
                    : '关闭',
                onTap: () => _editIgnoreBytes(context),
              ),
            ),
            _anchor(
              '仅 Wi-Fi',
              SettingsTile.toggle(
                title: '仅 Wi-Fi',
                description: '手机只在 Wi-Fi 或有线网络下扫描',
                value: _settings.scanWifiOnly,
                onChanged: (v) {
                  setState(() => _settings.scanWifiOnly = v);
                },
              ),
            ),
            _anchor(
              '扫描间隔',
              SettingsTile.value(
                title: '扫描间隔',
                description: '按固定周期增量扫描全部直连源',
                value: _settings.scanAutoIntervalMin > 0
                    ? '每 ${_settings.scanAutoIntervalMin} 分钟'
                    : '关闭',
                onTap: () => _editScanInterval(context),
              ),
            ),
          ],
        ),
        const SettingsGroupDivider(),
        const SettingsSectionHeader('元数据'),
        const SettingsSubgroupHeader('在线来源'),
        // 两个来源同质，宽屏并成一行两列。
        SettingsColumns(
          children: [
            _anchor(
              '歌词来源',
              SettingsTile.value(
                title: '歌词来源',
                description: '在线歌词的检索接口',
                value: _settings.onlineMetaLyricSource.label,
                onTap: () => _pickLyricSource(context),
              ),
            ),
            _anchor(
              '封面来源',
              SettingsTile.value(
                title: '封面来源',
                description: '在线封面的检索接口',
                value: _settings.onlineMetaCoverSource.label,
                onTap: () => _pickCoverSource(context),
              ),
            ),
          ],
        ),
        const SettingsSubgroupHeader('保存方式'),
        _anchor(
          '保存方式',
          SettingsControlBlock(
            child: SingleChoiceGroup<OnlineMetaSaveMode>(
              options: const [
                SingleChoiceOption(
                    value: OnlineMetaSaveMode.appCache, label: '仅应用缓存'),
                SingleChoiceOption(
                    value: OnlineMetaSaveMode.sidecar, label: '同时写回源目录'),
                SingleChoiceOption(
                    value: OnlineMetaSaveMode.embed, label: '内嵌到歌曲'),
              ],
              value: _settings.onlineMetaSaveMode,
              onChanged: (v) {
                setState(() => _settings.onlineMetaSaveMode = v);
                context.read<DirectSourceManager>().refresh();
              },
            ),
          ),
        ),
        _anchor(
          '歌词目录',
          SettingsTile(
            title: '歌词目录',
            description: '写回源目录时的自定义位置',
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SettingsValueText(
                  _settings.onlineMetaLyricDir.isEmpty
                      ? '默认'
                      : _settings.onlineMetaLyricDir,
                  enabled: _settings.onlineMetaSaveMode ==
                      OnlineMetaSaveMode.sidecar,
                  maxWidth: 140,
                ),
                if (_settings.onlineMetaLyricDir.isNotEmpty)
                  RowActionIconButton(
                    icon: Icons.clear,
                    tooltip: '清除（恢复歌曲同目录）',
                    onPressed: _settings.onlineMetaSaveMode !=
                            OnlineMetaSaveMode.sidecar
                        ? null
                        : () {
                            setState(() => _settings.onlineMetaLyricDir = '');
                            context.read<DirectSourceManager>().refresh();
                          },
                  ),
              ],
            ),
            enabled: _settings.onlineMetaSaveMode == OnlineMetaSaveMode.sidecar,
            onTap: _settings.onlineMetaSaveMode != OnlineMetaSaveMode.sidecar
                ? null
                : () => _pickLyricDir(context),
          ),
        ),
        _anchor(
          '服务端内嵌',
          SettingsTile.toggle(
            title: '服务端内嵌',
            description: _serverEmbedSupported != true
                ? '服务端不支持或未配对，仍由本机内嵌'
                : _settings.serverEmbedEnabled
                    ? '开：歌词和封面由服务端改写并上传，本机不下载整首'
                    : '关：歌词和封面由本机下载改写后上传',
            value: _serverEmbedSupported == true &&
                _settings.onlineMetaSaveMode == OnlineMetaSaveMode.embed &&
                _settings.serverEmbedEnabled,
            onChanged: _serverEmbedSupported == true &&
                    _settings.onlineMetaSaveMode == OnlineMetaSaveMode.embed
                ? (v) {
                    setState(() => _settings.serverEmbedEnabled = v);
                  }
                : null,
          ),
        ),
        const SettingsSubgroupHeader('歌词编辑'),
        _anchor(
          '歌词时间调整步长',
          SettingsTile.value(
            title: '歌词时间调整步长',
            description: '整体快退/快进歌词时间轴的单次调整量',
            value: _lyricShiftStepLabel,
            onTap: () => _editLyricShiftStep(context),
          ),
        ),
        const SettingsSubgroupHeader('歌手解析'),
        // 三行同质（一开关 + 两个动作），宽屏并成一行多列。
        SettingsColumns(
          children: [
            _anchor(
              '自动解析',
              SettingsTile.toggle(
                title: '自动解析',
                description: '自动补全歌手信息',
                value: _settings.artistResolveAuto,
                onChanged: (v) {
                  setState(() => _settings.artistResolveAuto = v);
                  if (v) {
                    context.read<ArtistResolver>().wake();
                  }
                },
              ),
            ),
            _anchor(
              '重试解析',
              SettingsTile.action(
                title: '重试解析',
                description: '重新尝试此前解析失败的歌手',
                label: '开始',
                onTap: () async {
                  await context.read<ArtistResolver>().retryAll();
                  if (context.mounted) {
                    AppToast.show('已开始重试解析歌手', isError: false);
                  }
                },
              ),
            ),
            _anchor(
              '强制解析',
              SettingsTile.action(
                title: '强制解析',
                description: '忽略已有结果，全部重新拉取',
                label: '开始',
                onTap: () async {
                  final ok = await showConfirmDialog(
                    context,
                    title: '确认强制解析全部歌手？',
                    content:
                        '会把所有歌手（含已解析成功的）重新拉取一遍，并重新展开组合成员。请求受 MusicBrainz 限流，需要一定时间。',
                    confirmLabel: '开始',
                  );
                  if (!ok || !context.mounted) return;
                  await context.read<ArtistResolver>().forceRetryAll();
                  if (context.mounted) {
                    AppToast.show('已开始强制解析歌手', isError: false);
                  }
                },
              ),
            ),
          ],
        ),
        const SettingsGroupDivider(),
        const SettingsSectionHeader('播放源'),
        const SettingsSubgroupHeader('备用源同步'),
        SettingsGroupNote(
            _fallbackModeDescription(_settings.fallbackBackupMode)),
        _anchor(
          '备用源同步',
          SettingsControlBlock(
            child: SingleChoiceGroup<FallbackBackupMode>(
              options: const [
                SingleChoiceOption(value: FallbackBackupMode.off, label: '关闭'),
                SingleChoiceOption(
                    value: FallbackBackupMode.server, label: '由服务端'),
                SingleChoiceOption(
                    value: FallbackBackupMode.wifi, label: 'WiFi时'),
                SingleChoiceOption(
                    value: FallbackBackupMode.always, label: '随时'),
              ],
              value: _settings.fallbackBackupMode,
              onChanged: (v) {
                setState(() => _settings.fallbackBackupMode = v);
              },
            ),
          ),
        ),
      ],
    );
  }

  String _fallbackModeDescription(FallbackBackupMode mode) => switch (mode) {
        FallbackBackupMode.off => '备用源缺歌时不自动补歌',
        FallbackBackupMode.server => '由服务端下载并写入备用源；服务端不可达则跳过',
        FallbackBackupMode.wifi => '仅在 Wi-Fi / 有线网络下自动补歌；探测失败则跳过',
        FallbackBackupMode.always => '任意网络下自动补歌',
      };

  Future<void> _pickLyricDir(BuildContext context) async {
    if (isOhos) {
      AppToast.show('鸿蒙端暂不支持自定义歌词目录', isError: false);
      return;
    }
    final dir = await getDirectoryPath(confirmButtonText: '选择');
    if (dir == null || !context.mounted) return;
    setState(() => _settings.onlineMetaLyricDir = dir);
    context.read<DirectSourceManager>().refresh();
    AppToast.show('已设置自定义歌词目录', isError: false);
  }

  /// 歌词来源选择（手动设定，无自动串源）。
  Future<void> _pickLyricSource(BuildContext context) async {
    const notes = {
      OnlineMetaLyricSource.lrclib: '免费无Key；中文小众覆盖弱',
      OnlineMetaLyricSource.qq: '中文覆盖好；需联网直调 QQ 公开接口',
      OnlineMetaLyricSource.netease: '中文覆盖好；反爬严格，失败请换源',
    };
    final chosen = await showSingleChoiceDialog<OnlineMetaLyricSource>(
      context: context,
      title: '歌词来源',
      values: OnlineMetaLyricSource.values,
      current: _settings.onlineMetaLyricSource,
      labelOf: (s) => s.label,
      subtitleOf: (s) => notes[s]!,
    );
    if (chosen == null || !context.mounted) return;
    setState(() => _settings.onlineMetaLyricSource = chosen);
    context.read<DirectSourceManager>().refresh();
  }

  /// 封面来源选择（手动设定，无自动串源）。
  Future<void> _pickCoverSource(BuildContext context) async {
    const notes = {
      OnlineMetaCoverSource.mbCaa: '录音搜索→CAA；无图常见',
      OnlineMetaCoverSource.qq: '中文覆盖好；800 方图',
      OnlineMetaCoverSource.netease: '中文覆盖好；反爬严格，失败请换源',
    };
    final chosen = await showSingleChoiceDialog<OnlineMetaCoverSource>(
      context: context,
      title: '封面来源',
      values: OnlineMetaCoverSource.values,
      current: _settings.onlineMetaCoverSource,
      labelOf: (s) => s.label,
      subtitleOf: (s) => notes[s]!,
    );
    if (chosen == null || !context.mounted) return;
    setState(() => _settings.onlineMetaCoverSource = chosen);
    context.read<DirectSourceManager>().refresh();
  }

  Future<void> _editLyricShiftStep(BuildContext context) async {
    final current = _settings.lyricShiftStepMs;
    final picked = await showNumberWheelDialog(
      context: context,
      title: '歌词时间调整步长',
      value: current,
      values: wheelRange(AppSettings.lyricShiftStepMinMs,
          AppSettings.lyricShiftStepMaxMs, 100),
      labelOf: (ms) => '${(ms / 1000).toStringAsFixed(1)} 秒',
      hint: '整体快退/快进歌词时间轴时的单次调整量',
    );
    if (picked == null || picked == current || !context.mounted) return;
    setState(() => _settings.lyricShiftStepMs = picked);
  }

  Future<void> _editIgnoreDuration(BuildContext context) async {
    final current = _settings.scanIgnoreMinDurationSec;
    final picked = await showNumberWheelDialog(
      context: context,
      title: '时长过滤',
      value: current,
      values: [0, ...wheelRange(5, 600, 5)],
      labelOf: (sec) => sec == 0 ? '关闭' : '$sec 秒',
      hint: '短于该时长的文件不参与扫描',
    );
    if (picked == null || !context.mounted) return;
    setState(() => _settings.scanIgnoreMinDurationSec = picked);
    // 忽略规则变更：让已入库歌曲按新规则过滤（喜欢/歌曲/专辑/歌手/源浏览即时生效）。
    context.read<DirectSourceManager>().settingsChanged();
  }

  Future<void> _editIgnoreBytes(BuildContext context) async {
    final currentMb = _settings.scanIgnoreMinSizeBytes ~/ (1024 * 1024);
    final picked = await showNumberWheelDialog(
      context: context,
      title: '大小过滤',
      value: currentMb,
      values: [0, ...wheelRange(1, 200, 1)],
      labelOf: (mb) => mb == 0 ? '关闭' : '$mb MB',
      hint: '小于该大小的文件不参与扫描',
    );
    if (picked == null || !context.mounted) return;
    setState(() => _settings.scanIgnoreMinSizeBytes = picked * 1024 * 1024);
    // 忽略规则变更：让已入库歌曲按新规则过滤（喜欢/歌曲/专辑/歌手/源浏览即时生效）。
    context.read<DirectSourceManager>().settingsChanged();
  }

  static String _labelBytes(int bytes) =>
      formatBytes(bytes, zero: '0 MB', minUnit: ByteUnit.mb);

  Future<void> _editScanInterval(BuildContext context) async {
    final current = _settings.scanAutoIntervalMin;
    final picked = await showNumberWheelDialog(
      context: context,
      title: '扫描间隔',
      value: current,
      values: [0, ...wheelRange(5, 1440, 5)],
      labelOf: (min) => min == 0 ? '关闭' : '每 $min 分钟',
      hint: '0 为关闭；开启后按固定周期增量扫描',
    );
    if (picked == null || !context.mounted) return;
    setState(() => _settings.scanAutoIntervalMin = picked);
    context.read<DirectSourceManager>().restartAutoScan();
  }
}
