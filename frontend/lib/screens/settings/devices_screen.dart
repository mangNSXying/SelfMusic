import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../control/control_context.dart';
import '../../control/control_models.dart';
import '../../control/playback_control_provider.dart';
import '../../control/playback_executor.dart';
import '../../services/api_client.dart';
import '../../theme/app_metrics.dart';
import '../../widgets/app_icons.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/app_volume_control.dart';
import '../../widgets/app_panel.dart';
import '../../widgets/confirm_dialog.dart';
import '../../widgets/context_menu.dart';
import '../../widgets/row_action_button.dart';
import '../../widgets/text_input_dialog.dart';
import '../../widgets/playback_device_sheet.dart';
import '../../theme/app_spacing.dart';
import '../../widgets/row_list.dart' show rowListInsetOf;

/// 已配对设备管理（阶段5）：按状态分组（本机 / 正常设备 / 已吊销）的卡片列表。
///
/// 正常设备可改名、吊销；已吊销设备可永久删除（单条或整组清理）。
class DevicesScreen extends StatefulWidget {
  const DevicesScreen({super.key});

  @override
  State<DevicesScreen> createState() => _DevicesScreenState();
}

class _DevicesScreenState extends State<DevicesScreen> {
  List<Map<String, dynamic>> _devices = [];
  String? _selfClientId;
  bool _loading = true;
  bool _purging = false;
  bool _startingGroup = false;
  bool _handoffToLocalBusy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _load();
      final control = readPlaybackControl(context);
      control?.refreshDevices();
    });
  }

  Future<void> _load({bool showLoading = true}) async {
    final api = context.read<ApiClient>();
    if (showLoading) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final selfId = await api.getClientId();
      final list = await api.fetchDevices();
      if (!mounted) return;
      setState(() {
        _selfClientId = selfId;
        _devices = [
          for (final e in (list ?? const []))
            if (e is Map) e.cast<String, dynamic>()
        ];
        _loading = false;
        _error = null;
      });
    } catch (e) {
      logControlUiError('load devices', e);
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  bool _isSelf(Map<String, dynamic> d) =>
      (d['clientId'] as String?) == _selfClientId;

  /// 分组：本机 / 正常设备 / 已吊销；组内本机优先，其余按上次活跃降序。
  List<Map<String, dynamic>> _group({
    required bool revoked,
    bool self = false,
  }) {
    final list = _devices.where((d) {
      if ((d['revoked'] == true) != revoked) return false;
      return revoked || _isSelf(d) == self;
    }).toList();
    list.sort((a, b) {
      final aSelf = _isSelf(a);
      final bSelf = _isSelf(b);
      if (aSelf != bSelf) return aSelf ? -1 : 1;
      final aSeen = a['lastSeenAt'] as String?;
      final bSeen = b['lastSeenAt'] as String?;
      if (aSeen == null || aSeen.isEmpty) {
        return (bSeen == null || bSeen.isEmpty) ? 0 : 1;
      }
      if (bSeen == null || bSeen.isEmpty) return -1;
      return bSeen.compareTo(aSeen);
    });
    return list;
  }

  Future<void> _rename(Map<String, dynamic> d) async {
    final name = await showTextInputDialog(
      context: context,
      title: '设备改名',
      initial: (d['name'] as String?) ?? '',
      labelText: '设备名',
      confirmLabel: '保存',
    );
    if (name == null || name.isEmpty || !mounted) return;
    try {
      await context
          .read<ApiClient>()
          .renameDevice((d['id'] as num).toInt(), name);
      await _load(showLoading: false);
    } catch (e) {
      if (!mounted) return;
      AppToast.show('改名失败：$e');
    }
  }

  Future<void> _revoke(Map<String, dynamic> d) async {
    final isSelf = _isSelf(d);
    final ok = await showConfirmDialog(
      context,
      title: '吊销设备？',
      content: '「${_deviceName(d)}」的令牌将即刻失效。'
          '${isSelf ? '这是本机，吊销后需重新配对。' : ''}',
      confirmLabel: '吊销',
      destructive: true,
    );
    if (!ok || !mounted) return;
    try {
      await context.read<ApiClient>().revokeDevice((d['id'] as num).toInt());
      await _load(showLoading: false);
    } catch (e) {
      if (!mounted) return;
      AppToast.show('吊销失败：$e');
    }
  }

  Future<void> _purge(Map<String, dynamic> d) async {
    final ok = await showConfirmDialog(
      context,
      title: '永久删除设备？',
      content: '「${_deviceName(d)}」的记录将从服务端移除，不可恢复；'
          '该设备令牌已失效，不影响其它设备。',
      confirmLabel: '删除',
      destructive: true,
    );
    if (!ok || !mounted) return;
    try {
      await context.read<ApiClient>().purgeDevice((d['id'] as num).toInt());
      if (!mounted) return;
      AppToast.show('已删除设备', isError: false);
      await _load(showLoading: false);
    } catch (e) {
      if (!mounted) return;
      AppToast.show('删除失败：$e');
    }
  }

  Future<void> _purgeAllRevoked() async {
    final revoked = _group(revoked: true);
    if (revoked.isEmpty || _purging) return;
    final ok = await showConfirmDialog(
      context,
      title: '清空已吊销设备？',
      content: '将永久删除 ${revoked.length} 台已吊销设备的记录，不可恢复；'
          '其它设备不受影响。',
      confirmLabel: '全部删除',
      destructive: true,
    );
    if (!ok || !mounted) return;
    setState(() => _purging = true);
    final api = context.read<ApiClient>();
    var success = 0;
    var failed = 0;
    for (final d in revoked) {
      try {
        await api.purgeDevice((d['id'] as num).toInt());
        success++;
      } catch (_) {
        failed++;
      }
    }
    if (!mounted) return;
    setState(() => _purging = false);
    AppToast.show(
      failed == 0 ? '已删除 $success 台设备' : '已删除 $success 台，$failed 台失败',
      isError: failed > 0,
    );
    await _load(showLoading: false);
  }

  String _deviceName(Map<String, dynamic> d) {
    final name = (d['name'] as String?)?.trim() ?? '';
    return name.isEmpty ? '未知设备' : name;
  }

  static String _shortTime(String iso) {
    // 2026-09-20T12:34:56 → 2026-09-20 12:34
    final s = iso.replaceFirst('T', ' ');
    return s.length > 16 ? s.substring(0, 16) : s;
  }

  String _meta(Map<String, dynamic> d) {
    final lastSeen = d['lastSeenAt'] as String?;
    if (lastSeen != null && lastSeen.isNotEmpty) {
      return '上次活跃 ${_shortTime(lastSeen)}';
    }
    final pairedAt = d['pairedAt'] as String?;
    if (pairedAt != null && pairedAt.isNotEmpty) {
      return '配对于 ${_shortTime(pairedAt)}';
    }
    return '未活跃';
  }

  static String _platformLabel(String? platform) {
    final p = (platform ?? '').toLowerCase();
    if (p.isEmpty) return '未知平台';
    if (p.contains('android')) return 'Android';
    if (p.contains('ios') || p.contains('iphone') || p.contains('ipad')) {
      return 'iOS';
    }
    if (p.contains('mac')) return 'macOS';
    if (p.contains('windows')) return 'Windows';
    if (p.contains('linux')) return 'Linux';
    if (p.contains('ohos') || p.contains('harmony') || p.contains('hongmeng')) {
      return '鸿蒙';
    }
    return platform!;
  }

  static IconData _iconFor(String? platform) {
    final p = (platform ?? '').toLowerCase();
    if (p.contains('android')) return Icons.smartphone;
    if (p.contains('ios') || p.contains('iphone') || p.contains('ipad')) {
      return Icons.phone_iphone;
    }
    if (p.contains('mac')) return Icons.laptop_mac;
    if (p.contains('windows')) return Icons.desktop_windows;
    if (p.contains('linux')) return Icons.computer;
    if (p.contains('ohos') || p.contains('harmony') || p.contains('hongmeng')) {
      return Icons.phone_android;
    }
    return Icons.devices_other;
  }

  static List<PopupMenuEntry<String>> _menuItems({
    required bool revoked,
    bool canHandoff = false,
  }) {
    if (revoked) {
      return const [PopupMenuItem(value: 'purge', child: Text('删除'))];
    }
    return [
      if (canHandoff)
        const PopupMenuItem(value: 'handoff', child: Text('接续到这里')),
      const PopupMenuItem(value: 'rename', child: Text('改名')),
      const PopupMenuItem(value: 'revoke', child: Text('吊销')),
    ];
  }

  void _handleMenu(Map<String, dynamic> d, String value) {
    if (value == 'rename') {
      _rename(d);
    } else if (value == 'revoke') {
      _revoke(d);
    } else if (value == 'purge') {
      _purge(d);
    } else if (value == 'handoff') {
      _handoffTo(d);
    }
  }

  bool _canHandoffTo(PlaybackControlProvider? control, Map<String, dynamic> d) {
    if (control == null || control.isRemoteTarget || control.isGroup) {
      return false;
    }
    final dev = control.deviceById(d['clientId'] as String?);
    if (dev == null || !dev.online || !dev.allowRemote || !dev.supports('handoff')) {
      return false;
    }
    if (control.isRemoteController) {
      return control.session?.queuePlan.portable == true &&
          dev.clientId != control.activeTargetId;
    }
    if (!control.isLocal) return false;
    if (!control.player.hasCurrent || control.player.queue.isEmpty) return false;
    return control.buildPlanForCurrentLocal().portable;
  }

  Future<void> _handoffTo(Map<String, dynamic> d) async {
    final control = readPlaybackControl(context);
    final dev = control?.deviceById(d['clientId'] as String?);
    if (control == null || dev == null) return;
    try {
      await control.handoffToDevice(dev);
      if (!mounted) return;
      AppToast.show('已开始接续到「${dev.name}」', isError: false);
    } catch (e) {
      logControlUiError('handoff to ${dev.name}', e);
      if (!mounted) return;
      AppToast.show(e is ControlFailure ? e.message : '接续失败：$e',
          isError: true);
    }
  }

  Future<void> _pullHandoffToLocal() async {
    if (_handoffToLocalBusy) return;
    final control = readPlaybackControl(context);
    if (control == null) return;
    final source = control.localHandoffPullSource;
    if (source == null) return;
    setState(() => _handoffToLocalBusy = true);
    try {
      await control.requestHandoffFromDevice(source);
      if (!mounted) return;
      AppToast.show('已请求「${source.name}」接续到本机', isError: false);
    } catch (e) {
      logControlUiError('pull handoff to local', e);
      if (!mounted) return;
      AppToast.show(e is ControlFailure ? e.message : '接续失败：$e',
          isError: true);
    } finally {
      if (mounted) setState(() => _handoffToLocalBusy = false);
    }
  }

  Future<void> _handoffBackToLocal() async {
    if (_handoffToLocalBusy) return;
    final control = readPlaybackControl(context);
    if (control == null) return;
    setState(() => _handoffToLocalBusy = true);
    try {
      await control.handoffBackToLocal();
      if (!mounted) return;
      AppToast.show('已开始接续回本机', isError: false);
    } catch (e) {
      logControlUiError('handoff back to local', e);
      if (!mounted) return;
      AppToast.show(e is ControlFailure ? e.message : '接续失败：$e',
          isError: true);
    } finally {
      if (mounted) setState(() => _handoffToLocalBusy = false);
    }
  }

  Future<void> _prepareGroupFromSelection(
      PlaybackControlProvider control) async {
    if (_startingGroup || control.groupSelection.isEmpty) return;
    setState(() => _startingGroup = true);
    try {
      await control.prepareAndStartGroup(
          memberDeviceIds: control.groupSelection.toList());
    } catch (e) {
      if (!mounted) return;
      if (e is ControlFailure && e.code == 'cancelled') return;
      logControlUiError('prepareGroup', e);
      AppToast.show(e is ControlFailure ? e.message : '准备齐播失败：$e',
          isError: true);
    } finally {
      if (mounted) setState(() => _startingGroup = false);
    }
  }

  Future<void> _exitRemote(Map<String, dynamic> d) async {
    final control = readPlaybackControl(context);
    if (control == null) return;
    try {
      await control.exitRemote();
    } catch (e) {
      logControlUiError('exitRemote', e);
      if (!mounted) return;
      AppToast.show(e is ControlFailure ? e.message : '退出失败：$e',
          isError: true);
    }
  }

  Future<void> _remoteDevice(Map<String, dynamic> d) async {
    final control = readPlaybackControl(context);
    final dev = control?.deviceById(d['clientId'] as String?);
    if (control == null || dev == null) return;
    try {
      if (control.isRemoteController &&
          control.activeTargetId != dev.clientId) {
        final ok = await showConfirmDialog(
          context,
          title: '切换遥控设备？',
          content:
              '将停止遥控「${control.activeTargetName}」，改为遥控「${dev.name}」。原设备的本机播放不会停止。',
          confirmLabel: '切换',
        );
        if (!ok || !mounted) return;
      }
      await control.startRemote(dev);
      if (!mounted) return;
      AppToast.show('正在遥控「${dev.name}」', isError: false);
    } catch (e) {
      logControlUiError('startRemote ${dev.name}', e);
      if (!mounted) return;
      AppToast.show(e is ControlFailure ? e.message : '遥控失败：$e',
          isError: true);
    }
  }

  /// 右键：在指针位置弹出与三点按钮相同的菜单。
  Future<void> _openMenuAt(
      Map<String, dynamic> d, Offset globalPosition) async {
    final picked = await showContextMenuAt<String>(
      context,
      globalPosition,
      items: _menuItems(
        revoked: d['revoked'] == true,
        canHandoff: _canHandoffTo(readPlaybackControl(context), d),
      ),
    );
    if (picked != null && mounted) _handleMenu(d, picked);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('已配对设备'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: '刷新',
            onPressed: _loading || _purging ? null : _load,
          ),
        ],
      ),
      body: _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('加载失败：$_error',
                textAlign: TextAlign.center,
                style: Theme.of(context)
                    .textTheme
                    .bodyMedium
                    ?.copyWith(color: Theme.of(context).colorScheme.error)),
            const SizedBox(height: kSpace12),
            OutlinedButton(onPressed: _load, child: const Text('重试')),
          ],
        ),
      );
    }
    if (_devices.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.devices_other,
                size: 40,
                color: Theme.of(context)
                    .colorScheme
                    .onSurfaceVariant
                    .withValues(alpha: 0.5)),
            const SizedBox(height: kSpace8),
            const Text('暂无已配对设备'),
          ],
        ),
      );
    }

    final scheme = Theme.of(context).colorScheme;
    // 设备页只订阅可见摘要和本机控制状态；presence 心跳的 volatile 字段被过滤。
    selectPlaybackControl<
        ({
          String devices,
          bool allowRemote,
          bool remoteTarget,
          bool remoteController,
          bool group,
          int groupCount,
          String controllerName,
          String activeTargetName,
          String? activeTargetId,
          bool displayPlaying,
          bool portablePlan,
          bool localHandoff,
          bool controlBusy,
          bool reconnecting,
          String pullSourceName,
          String groupSelection,
          bool groupPreparing,
          bool canStartGroup,
        })>(
      context,
      (c) => (
        devices: c.devicesUiSignature,
        allowRemote: c.allowRemote,
        remoteTarget: c.isRemoteTarget,
        remoteController: c.isRemoteController,
        group: c.isGroup,
        groupCount: c.session?.outputs.length ?? 1,
        controllerName: c.controllerName,
        activeTargetName: c.activeTargetName,
        activeTargetId: c.activeTargetId,
        displayPlaying: c.displayPlaying,
        portablePlan: c.session?.queuePlan.portable == true,
        localHandoff: c.isLocal &&
            c.player.hasCurrent &&
            c.player.queue.isNotEmpty &&
            c.buildPlanForCurrentLocal().portable,
        controlBusy: c.isBusySwitching,
        reconnecting: c.reconnecting,
        pullSourceName: c.localHandoffPullSource?.name ?? '',
        groupSelection: c.groupSelectionSignature,
        groupPreparing: c.groupSetup != null,
        canStartGroup: c.canStartGroupFromCurrent,
      ),
      fallback: (
        devices: '',
        allowRemote: false,
        remoteTarget: false,
        remoteController: false,
        group: false,
        groupCount: 1,
        controllerName: '',
        activeTargetName: '',
        activeTargetId: null,
        displayPlaying: false,
        portablePlan: false,
        localHandoff: false,
        controlBusy: false,
        reconnecting: false,
        pullSourceName: '',
        groupSelection: '',
        groupPreparing: false,
        canStartGroup: false,
      ),
    );
    final selfDevices = _group(revoked: false, self: true);
    final activeDevices = _group(revoked: false);
    final revokedDevices = _group(revoked: true);

    return ListView(
      // 左右让开侧栏/队列的接缝阴影（宽屏 16）：卡片左缘落在内容基线。
      padding: EdgeInsets.fromLTRB(rowListInsetOf(context), 0,
          rowListInsetOf(context), kSpace24),
      children: [
        if (selfDevices.isNotEmpty)
          _Group(
            title: '本机',
            devices: selfDevices,
            color: scheme.primary,
            cardBuilder: _buildCard,
            gridBuilder: (devices, cardBuilder) => Padding(
              padding: const EdgeInsets.symmetric(horizontal: kSpace16),
              child: Column(
                children: [
                  for (final d in devices) _buildSelfPanel(d),
                ],
              ),
            ),
          ),
        if (activeDevices.isNotEmpty)
          _Group(
            title: '正常设备',
            devices: activeDevices,
            color: scheme.primary,
            cardBuilder: _buildCard,
            gridBuilder: _buildGrid,
          ),
        if (revokedDevices.isNotEmpty)
          _Group(
            title: '已吊销',
            devices: revokedDevices,
            color: scheme.error,
            trailing: RowActionTextButton(
              label: _purging ? '清理中…' : '清空',
              color: scheme.error,
              onPressed: _purging ? null : _purgeAllRevoked,
            ),
            cardBuilder: _buildCard,
            gridBuilder: _buildGrid,
          ),
      ],
    );
  }

  Widget _buildGrid(List<Map<String, dynamic>> devices,
      Widget Function(Map<String, dynamic>) cardBuilder) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final cols = constraints.maxWidth < 600
            ? 1
            : constraints.maxWidth < 900
                ? 2
                : constraints.maxWidth < 1300
                    ? 3
                    : 4;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: kSpace16),
          child: GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: devices.length,
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: cols,
              crossAxisSpacing: 12,
              mainAxisSpacing: 12,
              mainAxisExtent: 176,
            ),
            itemBuilder: (_, i) => cardBuilder(devices[i]),
          ),
        );
      },
    );
  }

  Widget _buildSelfPanel(Map<String, dynamic> d) {
    final scheme = Theme.of(context).colorScheme;
    final control = readPlaybackControl(context);
    final controllerName = control?.controllerName ?? '';
    final pullSource = control?.localHandoffPullSource;
    final selfHandoffCapable = control?.isRemoteController == true &&
        control?.session?.queuePlan.portable == true &&
        (control?.session?.queuePlan.items.isNotEmpty ?? false);
    final controlActionEnabled = control?.reconnecting != true &&
        control?.isBusySwitching != true &&
        !_handoffToLocalBusy;
    final selfHandoffEnabled = selfHandoffCapable && controlActionEnabled;
    final pullHandoffEnabled = pullSource != null &&
        control?.isLocal == true &&
        controlActionEnabled;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: GestureDetector(
        onSecondaryTapDown: (details) =>
            _openMenuAt(d, details.globalPosition),
        child: AppPanel(
          key: ValueKey('deviceCard-${d['id']}'),
          radius: kButtonRadius,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
                kSpace16, kSpace12, kSpace4, kSpace12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: scheme.primary.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(kRadius8),
                      ),
                      child: Icon(_iconFor(d['platform'] as String?),
                          size: 22, color: scheme.primary),
                    ),
                    const SizedBox(width: kSpace12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  _deviceName(d),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context)
                                      .textTheme
                                      .bodyLarge
                                      ?.copyWith(fontWeight: FontWeight.w600),
                                ),
                              ),
                              _Badge('本机', scheme.primary),
                            ],
                          ),
                          const SizedBox(height: kSpace4),
                          Text(
                            [
                              _platformLabel(d['platform'] as String?),
                              _meta(d),
                            ].join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context)
                                .textTheme
                                .bodySmall
                                ?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    PopupMenuButton<String>(
                      key: ValueKey('deviceMenu-${d['id']}'),
                      tooltip: '更多操作',
                      icon: AppIcon(
                          icon: AppIconData.moreVert,
                          size: 20,
                          color: scheme.onSurfaceVariant),
                      iconSize: 20,
                      padding: EdgeInsets.zero,
                      splashRadius: 18,
                      onSelected: (v) => _handleMenu(d, v),
                      itemBuilder: (_) => _menuItems(revoked: false),
                    ),
                  ],
                ),
                const SizedBox(height: kSpace12),
                Padding(
                  padding: const EdgeInsets.only(right: kSpace12),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '允许其他设备控制本机播放',
                              style: Theme.of(context)
                                  .textTheme
                                  .bodyLarge
                                  ?.copyWith(fontWeight: FontWeight.w600),
                            ),
                            const SizedBox(height: kSpace4),
                            Text(
                              '仅应用运行时有效；本机播放操作随时可拿回',
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                      Switch.adaptive(
                        key: const ValueKey('allowRemoteSwitch'),
                        value: control?.allowRemote ?? false,
                        onChanged: control == null
                            ? null
                            : (v) => control.setAllowRemote(v),
                      ),
                    ],
                  ),
                ),
                if (control?.isRemoteTarget == true) ...[
                  const SizedBox(height: kSpace8),
                  Padding(
                    padding: const EdgeInsets.only(right: kSpace12),
                    child: Container(
                      padding: const EdgeInsets.fromLTRB(
                          kSpace12, kSpace8, kSpace8, kSpace8),
                      decoration: BoxDecoration(
                        color: scheme.primary.withValues(alpha: 0.07),
                        borderRadius: BorderRadius.circular(kRadius12),
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.cast_connected_rounded,
                              size: kRowActionIconSize, color: scheme.primary),
                          const SizedBox(width: kSpace8),
                          Expanded(
                            child: Text(
                              '$controllerName 正在遥控本机 · ${control!.displayPlaying ? '播放中' : '已暂停'}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context)
                                  .textTheme
                                  .bodyMedium
                                  ?.copyWith(fontWeight: FontWeight.w600),
                            ),
                          ),
                          RowActionTextButton(
                            label: '停止播放并拿回控制',
                            color: scheme.primary,
                            onPressed: () async {
                              await control.targetStopAndTakeBack();
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                if (control?.isRemoteController == true) ...[
                  const SizedBox(height: kSpace8),
                  Padding(
                    padding: const EdgeInsets.only(right: kSpace12),
                    child: Container(
                      padding: const EdgeInsets.fromLTRB(
                          kSpace12, kSpace8, kSpace8, kSpace8),
                      decoration: BoxDecoration(
                        color: scheme.primary.withValues(alpha: 0.07),
                        borderRadius: BorderRadius.circular(kRadius12),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Icon(Icons.cast_connected_rounded,
                                  size: kRowActionIconSize,
                                  color: scheme.primary),
                              const SizedBox(width: kSpace8),
                              Expanded(
                                child: Text(
                                  '正在遥控「${control!.activeTargetName}」 · ${control.displayPlaying ? '播放中' : '已暂停'}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context)
                                      .textTheme
                                      .bodyMedium
                                      ?.copyWith(fontWeight: FontWeight.w600),
                                ),
                              ),
                              if (selfHandoffCapable)
                                RowActionTextButton(
                                  label: '接续到这里',
                                  color:
                                      selfHandoffEnabled ? scheme.primary : null,
                                  onPressed: selfHandoffEnabled
                                      ? _handoffBackToLocal
                                      : null,
                                ),
                              RowActionTextButton(
                                label: '脱离控制',
                                color: scheme.primary,
                                onPressed: () => control.exitRemote(),
                              ),
                            ],
                          ),
                          const Padding(
                            padding: EdgeInsets.only(top: kSpace4, right: kSpace4),
                            child: RemoteVolumeSlider(showPercent: true),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                if (pullSource != null && control?.isLocal == true) ...[
                  const SizedBox(height: kSpace8),
                  Padding(
                    padding: const EdgeInsets.only(right: kSpace12),
                    child: Container(
                      padding: const EdgeInsets.fromLTRB(
                          kSpace12, kSpace8, kSpace8, kSpace8),
                      decoration: BoxDecoration(
                        color: scheme.primary.withValues(alpha: 0.07),
                        borderRadius: BorderRadius.circular(kRadius12),
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.cast_connected_rounded,
                              size: kRowActionIconSize, color: scheme.primary),
                          const SizedBox(width: kSpace8),
                          Expanded(
                            child: Text(
                              '「${pullSource.name}」正在播放',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context)
                                  .textTheme
                                  .bodyMedium
                                  ?.copyWith(fontWeight: FontWeight.w600),
                            ),
                          ),
                          RowActionTextButton(
                            label: '接续到这里',
                            color: pullHandoffEnabled
                                ? scheme.primary
                                : scheme.onSurface.withValues(alpha: 0.38),
                            onPressed:
                                pullHandoffEnabled ? _pullHandoffToLocal : null,
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                if (control?.isGroup == true) ...[
                  const SizedBox(height: kSpace8),
                  Padding(
                    padding: const EdgeInsets.only(right: kSpace12),
                    child: Row(
                      children: [
                        Icon(Icons.groups_rounded,
                            size: kRowActionIconSize, color: scheme.primary),
                        const SizedBox(width: kSpace8),
                        Expanded(
                          child: Text('正在齐播中 · ${control!.session?.outputs.length ?? 1} 台设备',
                              style: Theme.of(context)
                                  .textTheme
                                  .bodyMedium
                                  ?.copyWith(fontWeight: FontWeight.w600)),
                        ),
                        RowActionTextButton(
                          label: '管理齐播',
                          color: scheme.primary,
                          onPressed: () => showPlaybackControlPanel(context),
                        ),
                      ],
                    ),
                  ),
                ],
                if (control != null &&
                    !control.isGroup &&
                    (control.groupSelection.isNotEmpty ||
                        control.groupSetup != null ||
                        _startingGroup)) ...[
                  const SizedBox(height: kSpace8),
                  Padding(
                    padding: const EdgeInsets.only(right: kSpace12),
                    child: Container(
                      padding: const EdgeInsets.fromLTRB(
                          kSpace12, kSpace8, kSpace8, kSpace8),
                      decoration: BoxDecoration(
                        color: scheme.primary.withValues(alpha: 0.07),
                        borderRadius: BorderRadius.circular(kRadius12),
                      ),
                      child: _buildGroupSelectionRow(context, control),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildGroupSelectionRow(
      BuildContext context, PlaybackControlProvider control) {
    final scheme = Theme.of(context).colorScheme;
    if (_startingGroup || control.groupSetup != null) {
      return Row(
        children: [
          const SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: kSpace8),
          Expanded(
            child: Text(
              '正在准备齐播…',
              style: Theme.of(context)
                  .textTheme
                  .bodyMedium
                  ?.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
        ],
      );
    }
    final ids = control.groupSelection;
    final names = [
      for (final id in ids)
        control.deviceById(id)?.name ?? control.nameOf(id)
    ];
    final summary = names.isEmpty ? '本机' : '本机、${names.join('、')}';
    final canStart = control.canStartGroupFromCurrent;
    final reason = control.groupNotAllowedReason;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Icon(Icons.groups_rounded,
                size: kRowActionIconSize, color: scheme.primary),
            const SizedBox(width: kSpace8),
            Expanded(
              child: Text(
                '齐播 · 已选 ${ids.length + 1} 台',
                style: Theme.of(context)
                    .textTheme
                    .bodyMedium
                    ?.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.only(left: 28, top: kSpace4),
          child: Text(
            summary,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
        if (!canStart && reason.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(left: 28, top: kSpace4),
            child: Text(
              reason,
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: scheme.error),
            ),
          ),
        const SizedBox(height: kSpace4),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            RowActionTextButton(
              label: '取消选择',
              color: scheme.onSurfaceVariant,
              onPressed: control.clearGroupSelection,
            ),
            const SizedBox(width: kSpace4),
            FilledButton(
              style: FilledButton.styleFrom(
                minimumSize: const Size(0, 36),
                padding: const EdgeInsets.symmetric(horizontal: kSpace16),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: canStart
                  ? () => unawaited(_prepareGroupFromSelection(control))
                  : null,
              child: Text('准备齐播（${ids.length + 1} 台）'),
            ),
          ],
        ),
      ],
    );
  }

  String _onlineMeta(Map<String, dynamic> d, ControlDevice? dev) {
    if (dev == null) return '离线 · ${_meta(d)}';
    if (!dev.online) return '离线 · ${_meta(d)}';
    if (!dev.allowRemote) return '在线 · 未允许遥控';
    if (dev.playing) {
      final title = dev.playingTitle;
      return title.isEmpty ? '在线 · 正在播放' : '在线 · 正在播放 $title';
    }
    return '在线 · 空闲';
  }

  Widget _buildCard(Map<String, dynamic> d) {
    final scheme = Theme.of(context).colorScheme;
    final revoked = d['revoked'] == true;
    final isSelf = _isSelf(d);
    final control = readPlaybackControl(context);
    final dev = control?.deviceById(d['clientId'] as String?);
    final foreground =
        revoked ? scheme.onSurface.withValues(alpha: 0.55) : scheme.onSurface;
    final accent = revoked ? scheme.onSurfaceVariant : scheme.primary;
    final meta = revoked
        ? '${_platformLabel(d['platform'] as String?)} · ${_meta(d)}'
        : '${_platformLabel(d['platform'] as String?)} · ${_onlineMeta(d, dev)}';
    final canHandoff = _canHandoffTo(control, d);

    Widget? bottom;
    if (!revoked) {
      if (dev == null || !dev.online) {
        bottom = Text('离线不保存遥控命令',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant));
      } else if (!dev.allowRemote) {
        bottom = Text('需在该设备上开启允许遥控',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant));
      } else {
        final actions = <Widget>[];
        final isCurrent = control?.isRemoteController == true &&
            control?.activeTargetId == dev.clientId;
        if (isCurrent) {
          actions.add(RowActionTextButton(
            label: '退出',
            color: control?.reconnecting == true ? null : scheme.error,
            onPressed: control?.reconnecting == true
                ? null
                : () => _exitRemote(d),
          ));
        } else if (dev.supports('remoteControl')) {
          actions.add(RowActionTextButton(
            label: '遥控',
            color: scheme.primary,
            onPressed: () => _remoteDevice(d),
          ));
        }
        final handoffCapable = control != null &&
            !control.isRemoteTarget &&
            !control.isGroup &&
            dev.supports('handoff') &&
            dev.clientId != control.activeTargetId;
        if (handoffCapable) {
          final enabled = _canHandoffTo(control, d);
          actions.add(RowActionTextButton(
            label: '接续到这里',
            color: enabled ? scheme.primary : null,
            onPressed: enabled ? () => _handoffTo(d) : null,
          ));
        }
        if (control != null && dev.supports('groupPlayback')) {
          final selected = control.isGroupSelected(dev.clientId);
          final enabled = !_startingGroup &&
              control.groupSetup == null &&
              !control.reconnecting &&
              control.canStartGroupFromCurrent;
          actions.add(RowActionTextButton(
            label: selected ? '已选齐播' : '加入齐播',
            color: enabled || selected ? scheme.primary : null,
            onPressed: enabled
                ? () => control.toggleGroupSelection(dev.clientId)
                : null,
          ));
        }
        if (actions.isNotEmpty) {
          bottom = Wrap(
            spacing: kSpace4,
            runSpacing: 0,
            children: actions,
          );
        } else {
          bottom = Text('从歌单或歌曲菜单播放到这',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant));
        }
      }
    }

    return GestureDetector(
      onSecondaryTapDown: (details) => _openMenuAt(d, details.globalPosition),
      child: AppPanel(
        key: ValueKey('deviceCard-${d['id']}'),
        radius: kButtonRadius,
        child: Padding(
          padding:
              const EdgeInsets.fromLTRB(kSpace16, kSpace12, kSpace4, kSpace8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: accent.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(kRadius8),
                    ),
                    child: Icon(_iconFor(d['platform'] as String?),
                        size: 22, color: accent),
                  ),
                  const SizedBox(width: kSpace12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                _deviceName(d),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context)
                                    .textTheme
                                    .bodyLarge
                                    ?.copyWith(
                                      color: foreground,
                                      fontWeight: FontWeight.w600,
                                    ),
                              ),
                            ),
                            if (isSelf) _Badge('本机', scheme.primary),
                            if (revoked) _Badge('已吊销', scheme.error),
                          ],
                        ),
                        const SizedBox(height: kSpace4),
                        Text(
                          meta,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context)
                              .textTheme
                              .bodySmall
                              ?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  PopupMenuButton<String>(
                    key: ValueKey('deviceMenu-${d['id']}'),
                    tooltip: '更多操作',
                    icon: AppIcon(
                        icon: AppIconData.moreVert,
                        size: 20,
                        color: scheme.onSurfaceVariant),
                    iconSize: 20,
                    padding: EdgeInsets.zero,
                    splashRadius: 18,
                    onSelected: (v) => _handleMenu(d, v),
                    itemBuilder: (_) => _menuItems(
                      revoked: revoked,
                      canHandoff: canHandoff,
                    ),
                  ),
                ],
              ),
              if (bottom != null)
                Padding(
                  padding: const EdgeInsets.only(top: kSpace8, right: kSpace8),
                  child: Align(alignment: Alignment.centerLeft, child: bottom),
                ),
            ],
          ),
        ),
      ),
    );
  }
}


/// 单个状态分组：组头（标题 + 数量 + 可选动作）+ 自适应卡片网格。
class _Group extends StatelessWidget {
  const _Group({
    required this.title,
    required this.devices,
    required this.color,
    required this.cardBuilder,
    required this.gridBuilder,
    this.trailing,
  });

  final String title;
  final List<Map<String, dynamic>> devices;
  final Color color;
  final Widget? trailing;
  final Widget Function(Map<String, dynamic>) cardBuilder;
  final Widget Function(
    List<Map<String, dynamic>>,
    Widget Function(Map<String, dynamic>),
  ) gridBuilder;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding:
              const EdgeInsets.fromLTRB(kSpace16, kSpace16, kSpace16, kSpace8),
          child: Row(
            children: [
              Text(
                title,
                style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      color: color,
                      fontWeight: FontWeight.w600,
                    ),
              ),
              const SizedBox(width: kSpace8),
              Container(
                padding: kChipInset,
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(kRadius8),
                ),
                child: Text(
                  '${devices.length}',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: color,
                        fontWeight: FontWeight.w600,
                      ),
                ),
              ),
              const Spacer(),
              if (trailing != null) trailing!,
            ],
          ),
        ),
        gridBuilder(devices, cardBuilder),
      ],
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge(this.text, this.color);

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(left: kSpace8),
      padding: kChipInset,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(kRadius8),
      ),
      child: Text(
        text,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: color,
              fontWeight: FontWeight.w600,
            ),
      ),
    );
  }
}
