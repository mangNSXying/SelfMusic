import 'dart:async';

import 'package:flutter/material.dart';

import '../control/control_context.dart';
import '../control/control_models.dart';
import '../control/playback_control_provider.dart';
import '../control/playback_executor.dart';
import '../layout/screen_metrics.dart';
import '../models/song.dart';
import '../theme/app_metrics.dart';
import '../theme/app_spacing.dart';
import '../utils/duration_format.dart';
import 'app_icons.dart';
import 'app_panel.dart';
import 'app_toast.dart';
import 'confirm_dialog.dart';
import 'row_action_button.dart';

/// 打开当前上下文对应的精简控制面板：
/// - 被控端：「播放控制」单按钮面板
/// - 齐播中：同一壳的「齐播」管理面板
/// - 齐播准备中：齐播准备面板
/// - 待机源端：接续未完成 + 继续在本机播放
/// - 其余：播放设备面板（续播 / 播控 / 齐播）
Future<void> showPlaybackControlPanel(BuildContext context) async {
  final control = readPlaybackControl(context);
  if (control == null) return;
  unawaited(control.refreshDevices());
  final WidgetBuilder builder;
  if (control.isStandby) {
    builder = (_) => const _StandbyPanel();
  } else if (control.isGroup) {
    builder = (_) => const _GroupManagePanel();
  } else if (control.isRemoteTarget) {
    builder = (_) => const _TargetControlPanel();
  } else if (control.groupSetup != null) {
    builder = (_) => const _GroupSetupSheet();
  } else {
    builder = (_) => const _PlaybackDevicePanel();
  }
  return _showControlSurface(context, builder);
}

Future<void> showGroupSetupPanel(BuildContext context) async {
  final control = readPlaybackControl(context);
  await _showControlSurface(context, (_) => const _GroupSetupSheet());
  // 关闭准备面板时若齐播仍在准备且本机是发起端，撤销服务端准备会话，
  // 避免其他设备停留在旧准备态。开始/取消后 groupSetup 已清空，不会触发。
  if (control != null &&
      control.groupSetup != null &&
      control.groupSetup!.controllerDeviceId == control.selfId &&
      control.isGroupPreparingView) {
    await control.cancelGroupSetup();
  }
}

/// 内容菜单「播放到设备…」：待开播内容模式下的设备选择。
Future<void> showPlayToDeviceSheet(
  BuildContext context, {
  required List<Song> songs,
  int index = 0,
  int positionMs = 0,
}) async {
  if (songs.isEmpty) return;
  final control = readPlaybackControl(context);
  if (control == null) return;
  if (!control.isSongPortable(songs[index.clamp(0, songs.length - 1)])) {
    AppToast.show('音频文件仅在本机，其他设备无法访问', isError: true);
    return;
  }
  final chosen = await _showControlSurface<ControlDevice>(
    context,
    (c) => _PlayToDevicePanel(songs: songs, index: index, positionMs: positionMs),
  );
  if (chosen != null && context.mounted) {
    try {
      await control.playSongsToDevice(chosen,
          songs: songs, index: index, positionMs: positionMs);
      if (context.mounted) {
        AppToast.show('正在「${chosen.name}」播放', isError: false);
      }
    } catch (e) {
      logControlUiError('play-to-device', e);
      if (context.mounted) {
        AppToast.show(
            e is ControlFailure ? e.message : '播放到设备失败：$e',
            isError: true);
      }
    }
  }
}

Future<T?> _showControlSurface<T>(
    BuildContext context, WidgetBuilder builder) {
  final size = MediaQuery.sizeOf(context);
  final wide = isWideWindow(size);
  if (wide) {
    return showDialog<T>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.26),
      builder: (c) => Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        insetPadding: const EdgeInsets.all(kSpace24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: _PanelFrame(child: builder(c)),
        ),
      ),
    );
  }
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    barrierColor: Colors.black.withValues(alpha: 0.30),
    builder: (c) => SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.only(
            left: kSpace8,
            right: kSpace8,
            bottom: kSpace8,
            top: MediaQuery.sizeOf(c).height * 0.08),
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: 520,
              maxHeight: MediaQuery.sizeOf(c).height * 0.84,
            ),
            child: _PanelFrame(child: builder(c), showHandle: true),
          ),
        ),
      ),
    ),
  );
}

class _PlayToDevicePanel extends StatelessWidget {
  final List<Song> songs;
  final int index;
  final int positionMs;
  const _PlayToDevicePanel(
      {required this.songs, required this.index, required this.positionMs});

  @override
  Widget build(BuildContext context) {
    final control = watchPlaybackControl(context);
    if (control == null) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final current = songs[index.clamp(0, songs.length - 1)];
    final targets = [
      for (final d in control.otherDevices)
        if (d.online && d.allowRemote && d.supports('remoteControl')) d
    ];
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _sheetHeader(context, '播放到设备'),
        Padding(
          padding: const EdgeInsets.fromLTRB(kSpace16, 0, kSpace16, kSpace4),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              '${current.title}${songs.length > 1 ? ' 等 ${songs.length} 首' : ''}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: _rowSubStyle(context),
            ),
          ),
        ),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: kSpace12),
            child: Column(
              children: [
                if (targets.isEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                        kSpace16, kSpace8, kSpace16, kSpace8),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text('没有在线且允许遥控的设备',
                          style: _rowSubStyle(context)),
                    ),
                  ),
                for (final d in targets)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: kSpace16, vertical: kSpace4),
                    child: Row(
                      children: [
                        _deviceIcon(d.platform),
                        const SizedBox(width: kSpace12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(d.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: _rowTitleStyle(context)),
                              if (d.playing)
                                Text('正在播放 ${d.playingTitle}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: _rowSubStyle(context)),
                            ],
                          ),
                        ),
                        RowActionTextButton(
                          label: '播放到这',
                          color: cs.primary,
                          onPressed: () => Navigator.of(context).pop(d),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _PanelFrame extends StatelessWidget {
  final Widget child;
  final bool showHandle;
  const _PanelFrame({required this.child, this.showHandle = false});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: AppPanel(
        radius: kRadius16,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (showHandle)
              Padding(
                padding: const EdgeInsets.only(top: kSpace8),
                child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Theme.of(context)
                        .colorScheme
                        .onSurface
                        .withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(kRadiusPill),
                  ),
                ),
              ),
            Flexible(child: child),
          ],
        ),
      ),
    );
  }
}

Widget _sheetHeader(BuildContext context, String title) {
  final cs = Theme.of(context).colorScheme;
  return Padding(
    padding: const EdgeInsets.fromLTRB(kSpace16, kSpace12, kSpace8, kSpace4),
    child: Row(
      children: [
        Expanded(
          child: Text(
            title,
            style: Theme.of(context)
                .textTheme
                .titleMedium
                ?.copyWith(fontWeight: FontWeight.w700),
          ),
        ),
        RowActionIconButton(
          tooltip: '关闭',
          icon: Icons.close_rounded,
          color: cs.onSurfaceVariant,
          onPressed: () => Navigator.of(context).maybePop(),
        ),
      ],
    ),
  );
}

Widget _sectionTitle(BuildContext context, String text) {
  final cs = Theme.of(context).colorScheme;
  return Padding(
    padding: const EdgeInsets.fromLTRB(kSpace16, kSpace12, kSpace16, kSpace4),
    child: Text(
      text,
      style: Theme.of(context).textTheme.labelMedium?.copyWith(
            color: cs.onSurfaceVariant,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.4,
          ),
    ),
  );
}

Widget _deviceIcon(String platform, {double size = kRowActionButtonSize}) {
  IconData icon;
  final p = platform.toLowerCase();
  if (p.contains('android') || p.contains('harmony') || p.contains('ohos')) {
    icon = Icons.smartphone;
  } else if (p.contains('windows')) {
    icon = Icons.desktop_windows;
  } else if (p.contains('linux')) {
    icon = Icons.computer;
  } else if (p.contains('mac')) {
    icon = Icons.laptop_mac;
  } else {
    icon = Icons.devices_other;
  }
  return Builder(builder: (context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: cs.primary.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(kRadius8),
      ),
      child: Icon(icon, size: size * 0.55, color: cs.primary),
    );
  });
}

TextStyle? _rowTitleStyle(BuildContext context,
        {FontWeight weight = FontWeight.w600}) =>
    Theme.of(context).textTheme.bodyLarge?.copyWith(fontWeight: weight);

TextStyle? _rowSubStyle(BuildContext context, {Color? color}) =>
    Theme.of(context).textTheme.bodySmall?.copyWith(
        color: color ?? Theme.of(context).colorScheme.onSurfaceVariant);

TextStyle? _badgeTextStyle(BuildContext context, Color color) =>
    Theme.of(context).textTheme.labelSmall?.copyWith(
        color: color, fontWeight: FontWeight.w700);

String _rowReason(BuildContext context, String text) => text;

// ============================================================================
// 播放设备面板（本地 / 控制端）
// ============================================================================

class _PlaybackDevicePanel extends StatelessWidget {
  const _PlaybackDevicePanel();

  @override
  Widget build(BuildContext context) {
    final control = watchPlaybackControl(context);
    if (control == null) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final selfId = control.selfId;
    final others = control.otherDevices;
    final remote = control.isRemoteController;
    final currentTarget = control.activeTargetId;

    final handoffTargets = <ControlDevice>[
      for (final d in others)
        if (d.online && d.allowRemote && d.supports('handoff') && d.clientId != currentTarget)
          d,
    ];
    final playableControl = <ControlDevice>[
      for (final d in others)
        if (d.online && d.allowRemote && d.supports('remoteControl') && d.playing)
          d,
    ];
    // 当前遥控目标即使状态摘要稍晚也保留在播控组，避免列表跳动。
    if (remote) {
      final t = control.deviceById(currentTarget);
      if (t != null && !playableControl.any((d) => d.clientId == t.clientId)) {
        playableControl.insert(0, t);
      }
    }
    final uncontrollable = <ControlDevice>[
      for (final d in others)
        if (d.clientId != currentTarget && (!d.online || !d.allowRemote))
          d,
    ];

    final localCanHandoff = !remote &&
        control.isLocal &&
        _localHandoffReady(control);

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _sheetHeader(context, '播放设备'),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: kSpace4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (control.transientStatusLine != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                        kSpace16, 0, kSpace16, kSpace4),
                    child: Text(
                      control.transientStatusLine!,
                      key: const ValueKey('control-transient-line'),
                      style: _rowSubStyle(context),
                    ),
                  ),
                _sectionTitle(context, '续播'),
                if (remote)
                  _deviceRow(
                    context,
                    iconPlatform: control.deviceById(selfId)?.platform ?? '',
                    name: '本机',
                    detail: null,
                    actionLabel: '在这里继续',
                    enabled: !control.reconnecting &&
                        !control.isBusySwitching &&
                        control.session?.queuePlan.portable == true &&
                        (control.session?.queuePlan.items.isNotEmpty ?? false),
                    reason: control.session?.queuePlan.portable == true
                        ? null
                        : '队列仅本机可播',
                    onAction: () => _runPanelAction(
                        context, () => control.handoffBackToLocal()),
                  ),
                for (final d in handoffTargets.take(4))
                  _deviceRow(
                    context,
                    iconPlatform: d.platform,
                    name: d.name,
                    detail: null,
                    actionLabel: remote ? '接续到这里' : '接续到这里',
                    enabled: !control.reconnecting &&
                        !control.isBusySwitching &&
                        (remote || localCanHandoff),
                    reason: !remote && !localCanHandoff
                        ? (control.isRemoteTarget ? '当前不能续播' : _localReason(control))
                        : null,
                    onAction: () => _runPanelAction(
                        context, () => control.handoffToDevice(d)),
                  ),
                if (!remote && !localCanHandoff)
                  _deviceRow(
                    context,
                    iconPlatform: control.deviceById(selfId)?.platform ?? '',
                    name: '本机',
                    detail: null,
                    actionLabel: '在这里继续',
                    enabled: false,
                    reason: _localReason(control),
                    onAction: null,
                  ),
                if (!remote && handoffTargets.isEmpty && localCanHandoff)
                  _mutedRow(context, '没有其他在线且允许遥控的设备'),

                _sectionTitle(context, '播控'),
                if (playableControl.isEmpty)
                  _mutedRow(context, '没有正在播放的可控设备')
                else
                  for (final d in playableControl.take(6))
                    _controlRow(
                      context,
                      control,
                      d,
                      isCurrent: remote && d.clientId == currentTarget,
                    ),

                _sectionTitle(context, '齐播'),
                _deviceRow(
                  context,
                  iconPlatform: control.deviceById(selfId)?.platform ?? '',
                  name: '新建齐播',
                  detail: null,
                  actionLabel: '选择设备',
                  enabled: !control.reconnecting &&
                      !control.isBusySwitching &&
                      control.canStartGroupFromCurrent,
                  reason: control.canStartGroupFromCurrent
                      ? null
                      : control.groupNotAllowedReason,
                  onAction: () {
                    Navigator.of(context).pop();
                    showGroupSetupPanel(context);
                  },
                ),
              ],
            ),
          ),
        ),
        if (remote)
          Padding(
            padding: const EdgeInsets.fromLTRB(kSpace16, kSpace4, kSpace8, 0),
            child: Row(
              children: [
                TextButton(
                  onPressed: control.reconnecting
                      ? null
                      : () {
                          Navigator.of(context).pop();
                          unawaited(control.exitRemote());
                        },
                  child: const Text('退出遥控'),
                ),
                const SizedBox(width: kSpace4),
                TextButton(
                  onPressed: control.reconnecting || control.isBusySwitching
                      ? null
                      : () => _runPanelAction(
                          context, () => control.stopRemotePlayback()),
                  child: const Text('停止播放'),
                ),
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(kSpace16, kSpace4, kSpace12, kSpace12),
          child: Row(
            children: [
              const Spacer(),
              if (uncontrollable.isNotEmpty)
                TextButton(
                  style: TextButton.styleFrom(
                      foregroundColor: cs.onSurfaceVariant),
                  onPressed: () =>
                      _showUncontrollableDialog(context, uncontrollable),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('${uncontrollable.length} 台不可控'),
                      const SizedBox(width: kSpace4),
                      const Icon(Icons.chevron_right_rounded, size: 16),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  static bool _localHandoffReady(PlaybackControlProvider c) {
    if (!c.player.hasCurrent || c.player.queue.isEmpty) return false;
    final plan = c.buildPlanForCurrentLocal();
    return plan.portable && plan.items.isNotEmpty;
  }

  static String _localReason(PlaybackControlProvider c) {
    if (!c.player.hasCurrent || c.player.queue.isEmpty) return '没有正在播放的内容';
    return '队列仅本机可播';
  }

  Widget _mutedRow(BuildContext context, String text) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(kSpace16, kSpace4, kSpace16, kSpace4),
      child: Text(text, style: _rowSubStyle(context)),
    );
  }

  Widget _deviceRow(
    BuildContext context, {
    required String iconPlatform,
    required String name,
    required String? detail,
    required String actionLabel,
    required bool enabled,
    required String? reason,
    required VoidCallback? onAction,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: kSpace16, vertical: kSpace4),
      child: Row(
        children: [
          _deviceIcon(iconPlatform),
          const SizedBox(width: kSpace12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _rowTitleStyle(context),
                ),
                if (reason != null && !enabled && onAction != null)
                  Text(
                    _rowReason(context, reason),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _rowSubStyle(context),
                  )
                else if (detail != null)
                  Text(
                    detail,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _rowSubStyle(context),
                  ),
              ],
            ),
          ),
          const SizedBox(width: kSpace8),
          RowActionTextButton(
            label: actionLabel,
            color: enabled && onAction != null ? cs.primary : null,
            onPressed: enabled && onAction != null ? onAction : null,
          ),
        ],
      ),
    );
  }

  Widget _controlRow(
    BuildContext context,
    PlaybackControlProvider control,
    ControlDevice d, {
    required bool isCurrent,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: kSpace16, vertical: kSpace4),
      child: Container(
        decoration: isCurrent
            ? BoxDecoration(
                color: cs.primary.withValues(alpha: 0.075),
                borderRadius: BorderRadius.circular(kRadius12),
              )
            : null,
        child: Row(
          children: [
            _deviceIcon(d.platform),
            const SizedBox(width: kSpace12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    d.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _rowTitleStyle(context),
                  ),
                  Text(
                    d.playingTitle.isEmpty ? '正在播放' : d.playingTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _rowSubStyle(context),
                  ),
                ],
              ),
            ),
            const SizedBox(width: kSpace8),
            if (isCurrent)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: kSpace12),
                child: Icon(Icons.check_rounded,
                    size: kRowActionIconSize, color: cs.primary),
              )
            else
              RowActionTextButton(
                label: '遥控',
                color: control.reconnecting ? null : cs.primary,
                onPressed: control.reconnecting
                    ? null
                    : () => _switchRemoteTarget(context, control, d),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _switchRemoteTarget(
      BuildContext context, PlaybackControlProvider control, ControlDevice d) async {
    if (control.isRemoteController) {
      final ok = await showConfirmDialog(
        context,
        title: '切换遥控设备？',
        content:
            '将停止遥控「${control.activeTargetName}」，改为遥控「${d.name}」。原设备的本机播放不会停止。',
        confirmLabel: '切换',
      );
      if (!ok || !context.mounted) return;
    }
    await _runPanelAction(context, () => control.startRemote(d));
  }

  Future<void> _showUncontrollableDialog(
      BuildContext context, List<ControlDevice> list) async {
    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('不可控设备'),
        content: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final d in list)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: kSpace4),
                  child: Row(
                    children: [
                      _deviceIcon(d.platform),
                      const SizedBox(width: kSpace12),
                      Expanded(
                        child: Text(d.name,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                      ),
                      Text(
                        !d.online ? '离线' : '未允许遥控',
                        style: _rowSubStyle(c),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(c).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }
}

Future<void> _runPanelAction(
    BuildContext context, Future<void> Function() action) async {
  try {
    await action();
    if (context.mounted) Navigator.of(context).maybePop();
  } catch (e) {
    logControlUiError('panel action', e);
    if (context.mounted) {
      AppToast.show(e is ControlFailure ? e.message : '操作失败：$e', isError: true);
    }
  }
}

// ============================================================================
// 被控端：播放控制面板
// ============================================================================

class _TargetControlPanel extends StatelessWidget {
  const _TargetControlPanel();

  @override
  Widget build(BuildContext context) {
    final control = watchPlaybackControl(context);
    if (control == null) return const SizedBox.shrink();
    final controllerId = control.session?.controllerDeviceId;
    final name = control.controllerName;
    final platform = control.deviceById(controllerId)?.platform ?? '';
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _sheetHeader(context, '播放控制'),
        Padding(
          padding: const EdgeInsets.fromLTRB(kSpace16, kSpace8, kSpace16, kSpace8),
          child: Row(
            children: [
              _deviceIcon(platform, size: kButtonHeight),
              const SizedBox(width: kSpace12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _rowTitleStyle(context, weight: FontWeight.w700),
                    ),
                    const SizedBox(height: kSpace4),
                    Text('正在遥控本机', style: _rowSubStyle(context)),
                  ],
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(kSpace16, kSpace8, kSpace16, kSpace16),
          child: SizedBox(
            width: double.infinity,
            height: kButtonHeight,
            child: FilledButton.icon(
              onPressed: () {
                Navigator.of(context).pop();
                unawaited(control.targetStopAndTakeBack());
              },
              icon: const Icon(Icons.stop_rounded, size: kRowActionIconSize),
              label: const Text('停止播放并拿回控制'),
            ),
          ),
        ),
      ],
    );
  }
}

// ============================================================================
// 待机源端：接续未完成
// ============================================================================

class _StandbyPanel extends StatelessWidget {
  const _StandbyPanel();

  @override
  Widget build(BuildContext context) {
    final control = watchPlaybackControl(context);
    if (control == null) return const SizedBox.shrink();
    final targetId = control.transfer?.targetDeviceId;
    final status = control.transfer?.phase == 'uncertain'
        ? '接续未完成'
        : (control.transfer?.error != null
            ? '接续未完成'
            : '正在接续…');
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _sheetHeader(context, '续播'),
        Padding(
          padding: const EdgeInsets.fromLTRB(kSpace16, kSpace4, kSpace16, kSpace8),
          child: Row(
            children: [
              _deviceIcon(control.deviceById(targetId)?.platform ?? ''),
              const SizedBox(width: kSpace12),
              Expanded(
                child: Text(status, style: _rowTitleStyle(context)),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(kSpace16, kSpace4, kSpace16, kSpace16),
          child: SizedBox(
            width: double.infinity,
            height: kButtonHeight,
            child: OutlinedButton(
              onPressed: () {
                Navigator.of(context).pop();
                unawaited(control.resumeStandbyLocally());
              },
              child: const Text('继续在本机播放'),
            ),
          ),
        ),
      ],
    );
  }
}

// ============================================================================
// 齐播准备 / 管理面板
// ============================================================================

class _GroupSetupSheet extends StatefulWidget {
  const _GroupSetupSheet();

  @override
  State<_GroupSetupSheet> createState() => _GroupSetupSheetState();
}

class _GroupSetupSheetState extends State<_GroupSetupSheet> {
  final Set<String> _selected = {};
  bool _busy = false;
  String? _error;
  bool _initialized = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final control = watchPlaybackControl(context);
    if (control == null) return;
    if (!_initialized) {
      _initialized = true;
      final setup = control.groupSetup;
      if (setup != null) {
        for (final o in setup.outputs) {
          if (o.deviceId != control.selfId) _selected.add(o.deviceId);
        }
      } else {
        for (final d in control.otherDevices) {
          if (d.online && d.allowRemote && d.supports('groupPlayback')) {
            _selected.add(d.clientId);
          }
        }
      }
    }
  }

  Future<void> _prepare(PlaybackControlProvider control) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await control.prepareGroup(memberDeviceIds: _selected.toList());
      if (!mounted) return;
      final setup = control.groupSetup;
      if (setup != null) {
        _selected
          ..clear()
          ..addAll([
            for (final o in setup.outputs)
              if (o.deviceId != control.selfId) o.deviceId
          ]);
      }
    } catch (e) {
      logControlUiError('prepareGroup', e);
      if (mounted) {
        setState(() =>
            _error = e is ControlFailure ? e.message : '准备齐播失败：$e');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _start(PlaybackControlProvider control) async {
    final setup = control.groupSetup;
    if (setup == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final ready = [
        for (final o in setup.outputs)
          if (o.isReady && (o.deviceId == control.selfId || _selected.contains(o.deviceId)))
            o.deviceId
      ];
      await control.startGroup(memberDeviceIds: ready);
      if (mounted) Navigator.of(context).maybePop();
    } catch (e) {
      logControlUiError('startGroup', e);
      if (mounted) {
        setState(() =>
            _error = e is ControlFailure ? e.message : '开始齐播失败：$e');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final control = watchPlaybackControl(context);
    if (control == null) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final setup = control.groupSetup;
    final selfId = control.selfId;
    final song = control.displaySong;
    final startPos = control.displayPosition;
    final devices = control.otherDevices
        .where((d) =>
            d.clientId == selfId ||
            (d.online && d.allowRemote && d.supports('groupPlayback')))
        .toList();

    final rows = <Widget>[];
    // 本机行永远排第一（发起设备）。
    rows.add(_memberRow(
      context,
      platform: control.deviceById(selfId)?.platform ?? '',
      name: '这台设备',
      isSelf: true,
      selected: true,
      onToggle: null,
      output: setup?.outputOf(selfId ?? ''),
      canEditSelection: setup == null && !_busy,
    ));
    for (final d in devices) {
      if (d.clientId == selfId) continue;
      final output = setup?.outputOf(d.clientId);
      final selected = _selected.contains(d.clientId);
      rows.add(_memberRow(
        context,
        platform: d.platform,
        name: d.name,
        isSelf: false,
        selected: selected,
        onToggle: setup == null && !_busy
            ? () => setState(() {
                  if (_selected.contains(d.clientId)) {
                    _selected.remove(d.clientId);
                  } else {
                    _selected.add(d.clientId);
                  }
                })
            : null,
        output: output,
        canEditSelection: false,
        onRetry: output != null && output.isFailed && setup != null
            ? () => _retry(control, d.clientId)
            : null,
      ));
    }
    // 若 setup 中存在但 presence 暂未列出的成员也显示出来。
    if (setup != null) {
      for (final o in setup.outputs) {
        if (o.deviceId == selfId) continue;
        if (devices.any((d) => d.clientId == o.deviceId)) continue;
        rows.add(_memberRow(
          context,
          platform: control.deviceById(o.deviceId)?.platform ?? '',
          name: control.deviceById(o.deviceId)?.name ?? o.deviceId,
          isSelf: false,
          selected: _selected.contains(o.deviceId),
          onToggle: null,
          output: o,
          canEditSelection: false,
          onRetry: o.isFailed ? () => _retry(control, o.deviceId) : null,
        ));
      }
    }

    final readyOutputs = setup == null
        ? const <ControlOutput>[]
        : [
            for (final o in setup.outputs)
              if (o.isReady &&
                  (o.deviceId == selfId || _selected.contains(o.deviceId)))
                o
          ];
    final readyCount = setup == null ? (_selected.length + 1) : readyOutputs.length;
    final allResponded = setup != null && setup.groupPrepared;
    final preparing = setup != null && !allResponded;
    final commonCount = setup?.groupCommonCount ?? 0;
    final excludedCount = setup?.groupExcludedCount ?? 0;
    final primaryLabel = setup == null
        ? '准备齐播（${_selected.length + 1} 台）'
        : preparing
            ? '正在准备 ${setup.outputs.length} 台…'
            : readyCount == 0
                ? '没有准备好的设备'
                : '开始齐播（$readyCount 台 · $commonCount 首）';
    final canPrimary = !_busy &&
        (setup == null
            ? true
            : (!preparing && allResponded && readyCount > 0 && commonCount > 0));

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _sheetHeader(context, '齐播'),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: kSpace8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(kSpace16, kSpace4, kSpace16, kSpace4),
                  child: Row(
                    children: [
                      Container(
                        width: kButtonHeight,
                        height: kButtonHeight,
                        decoration: BoxDecoration(
                          color: cs.primary.withValues(alpha: 0.10),
                          borderRadius: BorderRadius.circular(kRadius8),
                        ),
                        child: AppIcon(
                          icon: AppIconData.musicNoteFilled,
                          size: kRowActionIconSize,
                          color: cs.primary,
                        ),
                      ),
                      const SizedBox(width: kSpace12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              song == null
                                  ? '暂无歌曲'
                                  : '${song.title}${song.artist == null ? '' : ' · ${song.artist}'}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: _rowTitleStyle(context),
                            ),
                            const SizedBox(height: kSpace4),
                            Text('从 ${formatClock(startPos)} 开始',
                                style: _rowSubStyle(context)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                ...rows,
                if (excludedCount > 0)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(kSpace16, kSpace8, kSpace16, 0),
                    child: Row(
                      children: [
                        Icon(Icons.info_outline_rounded,
                            size: 16, color: cs.onSurfaceVariant),
                        const SizedBox(width: kSpace8),
                        Expanded(
                          child: Text('$excludedCount 首仅本机可播，不加入齐播',
                              style: _rowSubStyle(context)),
                        ),
                      ],
                    ),
                  ),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(kSpace16, kSpace8, kSpace16, 0),
                    child: Text(_error!,
                        style: _rowSubStyle(context, color: cs.error)),
                  ),
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(kSpace16, kSpace4, kSpace16, kSpace16),
          child: SizedBox(
            width: double.infinity,
            height: kButtonHeight,
            child: FilledButton(
              onPressed: !canPrimary || _busy
                  ? null
                  : () {
                      if (setup == null) {
                        unawaited(_prepare(control));
                      } else {
                        unawaited(_start(control));
                      }
                    },
              child: _busy
                  ? const SizedBox(
                      width: kRowActionIconSize,
                      height: kRowActionIconSize,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : Text(primaryLabel),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _retry(PlaybackControlProvider control, String deviceId) async {
    setState(() => _error = null);
    try {
      await control.retryGroupDevice(deviceId);
    } catch (e) {
      logControlUiError('retryGroupDevice', e);
      if (mounted) {
        setState(() =>
            _error = e is ControlFailure ? e.message : '重试失败：$e');
      }
    }
  }

  Widget _memberRow(
    BuildContext context, {
    required String platform,
    required String name,
    required bool isSelf,
    required bool selected,
    required VoidCallback? onToggle,
    required ControlOutput? output,
    required bool canEditSelection,
    VoidCallback? onRetry,
  }) {
    final cs = Theme.of(context).colorScheme;
    String? status;
    Color? statusColor;
    if (output != null) {
      switch (output.role) {
        case 'ready':
          status = '已准备好';
          break;
        case 'failed':
          status = output.error ?? '准备失败';
          statusColor = cs.error;
          break;
        case 'preparing':
          status = '正在准备…';
          break;
        case 'active':
          status = '齐播中';
          break;
        default:
          status = '等待准备';
      }
    } else if (!isSelf) {
      status = selected ? null : '未选择';
    }

    final trailing = onRetry != null
        ? RowActionTextButton(
            label: '重试',
            color: cs.primary,
            onPressed: onRetry,
          )
        : output?.isReady == true
            ? Icon(Icons.check_rounded, size: kRowActionIconSize, color: cs.primary)
            : output?.role == 'preparing' || output?.role == 'active'
                ? const SizedBox(
                    width: kSpace16,
                    height: kSpace16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : output?.isFailed == true
                    ? Icon(Icons.error_outline_rounded,
                        size: kRowActionIconSize, color: cs.error)
                    : Icon(Icons.radio_button_unchecked,
                        size: kRowActionIconSize,
                        color: cs.onSurfaceVariant.withValues(alpha: 0.5));

    return InkWell(
      onTap: onToggle,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: kSpace16, vertical: kSpace8),
        child: Row(
          children: [
            if (onToggle != null)
              Padding(
                padding: const EdgeInsets.only(right: kSpace8),
                child: Icon(
                  selected
                      ? Icons.check_box_rounded
                      : Icons.check_box_outline_blank_rounded,
                  size: kRowActionIconSize,
                  color: selected ? cs.primary : cs.onSurfaceVariant,
                ),
              )
            else
              const SizedBox(width: kSpace4),
            _deviceIcon(platform),
            const SizedBox(width: kSpace12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: _rowTitleStyle(context),
                        ),
                      ),
                      if (isSelf) ...[
                        const SizedBox(width: kSpace8),
                        Container(
                          padding: kChipInset,
                          decoration: BoxDecoration(
                            color: cs.primary.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(kRadius8),
                          ),
                          child: Text('发起',
                              style: _badgeTextStyle(context, cs.primary)),
                        ),
                      ],
                    ],
                  ),
                  if (status != null)
                    Text(
                      status,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _rowSubStyle(context, color: statusColor),
                    ),
                ],
              ),
            ),
            const SizedBox(width: kSpace8),
            trailing,
          ],
        ),
      ),
    );
  }
}

class _GroupManagePanel extends StatelessWidget {
  const _GroupManagePanel();

  @override
  Widget build(BuildContext context) {
    final control = watchPlaybackControl(context);
    if (control == null) return const SizedBox.shrink();
    final s = control.session;
    if (s == null) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final selfId = control.selfId;
    final song = control.displaySong;
    final isController = control.isGroupController;
    final members = s.outputs;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _sheetHeader(context, '齐播'),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: kSpace8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(kSpace16, kSpace4, kSpace16, kSpace4),
                  child: Row(
                    children: [
                      Container(
                        width: kButtonHeight,
                        height: kButtonHeight,
                        decoration: BoxDecoration(
                          color: cs.primary.withValues(alpha: 0.10),
                          borderRadius: BorderRadius.circular(kRadius8),
                        ),
                        child: AppIcon(
                          icon: AppIconData.musicNoteFilled,
                          size: kRowActionIconSize,
                          color: cs.primary,
                        ),
                      ),
                      const SizedBox(width: kSpace12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              song == null
                                  ? '齐播中'
                                  : '${song.title}${song.artist == null ? '' : ' · ${song.artist}'}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: _rowTitleStyle(context),
                            ),
                            const SizedBox(height: kSpace4),
                            Text('${members.length} 台设备',
                                style: _rowSubStyle(context)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                for (final o in members)
                  _memberStatusRow(
                    context,
                    control,
                    o,
                    isSelf: o.deviceId == selfId,
                    canRemove: isController && o.deviceId != selfId,
                  ),
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(kSpace16, kSpace4, kSpace16, kSpace16),
          child: Row(
            children: [
              if (isController)
                Expanded(
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: cs.error,
                      side: BorderSide(color: cs.error.withValues(alpha: 0.35)),
                    ),
                    onPressed: () async {
                      final ok = await showConfirmDialog(
                        context,
                        title: '结束齐播？',
                        content: '所有设备将退出齐播并停止同步播放。',
                        confirmLabel: '结束齐播',
                        destructive: true,
                      );
                      if (!ok || !context.mounted) return;
                      Navigator.of(context).maybePop();
                      try {
                        await control.endGroup();
                      } catch (e) {
                        logControlUiError('endGroup', e);
                        AppToast.show('结束齐播失败：$e', isError: true);
                      }
                    },
                    child: const Text('结束齐播'),
                  ),
                )
              else
                const Spacer(),
              if (isController) const SizedBox(width: kSpace8),
              Expanded(
                child: FilledButton(
                  onPressed: () {
                    Navigator.of(context).maybePop();
                    unawaited(control.leaveGroup());
                  },
                  child: const Text('退出齐播'),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _memberStatusRow(
    BuildContext context,
    PlaybackControlProvider control,
    ControlOutput o, {
    required bool isSelf,
    required bool canRemove,
  }) {
    final cs = Theme.of(context).colorScheme;
    final d = control.deviceById(o.deviceId);
    final name = isSelf ? '本机' : (d?.name ?? control.nameOf(o.deviceId));
    final bool offline = !o.online;
    String status;
    Color? color;
    if (offline) {
      status = '已离线';
      color = cs.error;
    } else if (o.health == 'resync') {
      status = '重新对齐中';
      color = cs.tertiary;
    } else if (o.isStandby) {
      status = '待机';
    } else if (o.role == 'active') {
      status = o.health == 'ok' || o.health == 'pending' ? '同步中' : '已连接';
    } else {
      status = o.error ?? o.role;
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: kSpace16, vertical: kSpace8),
      child: Row(
        children: [
          _deviceIcon(d?.platform ?? ''),
          const SizedBox(width: kSpace12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _rowTitleStyle(context)),
                Text(status, style: _rowSubStyle(context, color: color)),
              ],
            ),
          ),
          if (canRemove)
            RowActionTextButton(
              label: '移出',
              color: cs.primary,
              onPressed: () {
                Navigator.of(context).maybePop();
                unawaited(control.removeGroupMember(o.deviceId).catchError((e) {
                  logControlUiError('removeGroupMember', e);
                  AppToast.show('移出失败：$e', isError: true);
                }));
              },
            )
          else if (isSelf)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: kSpace8),
              child: Icon(Icons.check_rounded,
                  size: kRowActionIconSize, color: cs.primary),
            ),
        ],
      ),
    );
  }
}
