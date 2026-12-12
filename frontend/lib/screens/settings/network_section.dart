import 'package:flutter/material.dart';

import 'package:provider/provider.dart';

import '../../data/local/app_settings.dart' show ServerImageSource;
import '../../providers/auth_provider.dart';
import '../../providers/direct_source_manager.dart';
import '../../services/api_client.dart';
import '../../services/server_settings.dart';
import '../../theme/app_theme.dart';
import '../../utils/pairing_key_format.dart';
import '../../widgets/settings_columns.dart';
import '../../widgets/settings_layout.dart';
import '../../widgets/settings_section_header.dart';
import '../../widgets/settings_tile.dart';
import '../../widgets/single_choice_dialog.dart';
import 'pairing_screen.dart';
import 'server_version_tile.dart';
import 'settings_focus.dart';
import 'storage_sections.dart';
import 'sync_section.dart';

/// 网络设置：服务端配对 / 多设备同步 / 网络安全 / 转码代理。
class NetworkSection extends StatefulWidget {
  const NetworkSection();

  @override
  State<NetworkSection> createState() => _NetworkSectionState();
}

class _NetworkSectionState extends State<NetworkSection> {
  String _pairingToken = '';

  @override
  void initState() {
    super.initState();
    // 先展示本地保存的密钥（离线也能看到），再尝试向服务端刷新。
    _pairingToken = context.read<ServerSettings>().pairingKey;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _fetchPairingKey();
    });
  }

  /// 拉取配对密钥并落盘；失败保留本地缓存（副标题仍可见）。
  Future<void> _fetchPairingKey() async {
    final api = context.read<ApiClient>();
    final settings = context.read<ServerSettings>();
    if (settings.baseUrl.isEmpty) return;
    final t = await api.fetchPairingToken();
    if (!mounted || t == null || t.isEmpty) return;
    await settings.setPairingKey(t);
    if (mounted) setState(() => _pairingToken = t);
  }

  /// 配对服务端副标题：配对态 + 同一份配对密钥（与配对页一致）。
  String _pairingSubtitle(bool paired) {
    final state = paired ? '已配对' : '未配对';
    if (_pairingToken.isEmpty) return state;
    return '$state · 密钥 ${maskPairingKey(_pairingToken)}';
  }

  Widget _anchor(String label, Widget child) => SettingsFocusAnchor(
        id: settingsAnchorId(SettingsItem.network, label),
        child: child,
      );

  Future<void> _pickServerImageSource() async {
    final settings = context.read<DirectSourceManager>().settings;
    final current = settings.serverImageSource;
    final picked = await showSingleChoiceDialog<ServerImageSource>(
      context: context,
      title: '镜像源',
      values: ServerImageSource.values,
      current: current,
      labelOf: (s) => s.label,
      hintOf: (s) => s.hint,
    );
    if (picked == null || picked == current || !mounted) return;
    setState(() => settings.serverImageSource = picked);
  }

  @override
  Widget build(BuildContext context) {
    final auth = context.watch<AuthProvider>();
    final directSettings = context.read<DirectSourceManager>().settings;
    return SettingsSectionBody(
      children: [
        // 服务端：一行多列（窄屏仍是一行一列）。
        const SettingsSectionHeader('服务端'),
        SettingsColumns(
          children: [
            _anchor(
              '配对服务端',
              SettingsTile.value(
                title: '配对服务端',
                description: '配对后可多设备同步与转码',
                value: _pairingSubtitle(auth.isPaired),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const PairingScreen()),
                ),
              ),
            ),
            _anchor(
              '服务端版本',
              const ServerVersionTile(),
            ),
            _anchor(
              '镜像源',
              SettingsTile.value(
                title: '镜像源',
                description: '检查服务端版本时使用的容器镜像仓库',
                value: directSettings.serverImageSource.label,
                onTap: _pickServerImageSource,
              ),
            ),
          ],
        ),
        const SettingsGroupDivider(),
        const SettingsSectionHeader('多设备同步'),
        const SyncSection(),
        const SettingsGroupDivider(),
        const SettingsSectionHeader('网络安全'),
        // 两个开关同质，宽屏并成一行两列。
        SettingsColumns(
          children: [
            _anchor(
              '允许 HTTP',
              SettingsTile.toggle(
                title: '允许 HTTP',
                description: '默认关闭；开启后才能连接 http://',
                value: directSettings.allowInsecureHttp,
                onChanged: (v) {
                  directSettings.allowInsecureHttp = v;
                  setState(() {});
                },
              ),
            ),
            _anchor(
              '信任自签名',
              SettingsTile.toggle(
                title: '信任自签名',
                description: '默认关闭；仅自签名证书需要',
                value: directSettings.allowSelfSigned,
                onChanged: (v) {
                  directSettings.allowSelfSigned = v;
                  context.read<DirectSourceManager>().applySecuritySettings();
                  context.read<ApiClient>().setSelfSignedPolicy(v);
                  setState(() {});
                },
              ),
            ),
          ],
        ),
        const SettingsGroupDivider(),
        const TranscodeSection(),
      ],
    );
  }
}
