import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../control/control_context.dart';
import '../control/control_models.dart';
import '../control/playback_control_provider.dart';
import '../control/playback_executor.dart';
import '../layout/screen_metrics.dart';
import '../models/song.dart';
import '../theme/app_metrics.dart';
import '../theme/app_spacing.dart';
import 'app_icons.dart';
import 'app_panel.dart';
import 'app_toast.dart';
import 'app_volume_control.dart';
import 'confirm_dialog.dart';
import 'draggable_sheet.dart';
import 'row_action_button.dart';

/// 协同播放面板的悬浮层标识（用于快捷键/返回键识别并关闭当前面板）。
const String kPlaybackControlSheetId = 'playback_control';

/// 打开当前上下文对应的协同播放面板（统一拖拽弹层）：
/// - 被控端：「播放控制」单按钮面板
/// - 齐播中：同一壳的「齐播」管理面板
/// - 待机源端：接续未完成 + 继续在本机播放
/// - 其余：设备卡片式协同播放面板（每台设备一张卡，卡片内提供该设备的
///   续播 / 遥控 / 齐播动作；准备齐播完成后自动进入齐播）
Future<void> showPlaybackControlPanel(BuildContext context) async {
  final control = readPlaybackControl(context);
  if (control == null || !control.showCapsule) return;
  unawaited(control.refreshDevices());
  Widget builder(BuildContext c, ScrollController scrollCtrl) =>
      _PlaybackControlSheet(scrollCtrl: scrollCtrl);
  final launcher = _readSheetLauncher(context);
  if (launcher != null) {
    if (launcher.isShowing) return;
    await launcher.openTap<void>(
      builder: builder,
      config: _controlSheetConfig(context),
      sheetId: kPlaybackControlSheetId,
      onClose: () => unawaited(_cleanupPreparedGroup(control)),
    );
    return;
  }
  await showAppDraggableSheet<void>(
    context,
    config: _controlSheetConfig(context),
    builder: builder,
  );
  await _cleanupPreparedGroup(control);
}

/// 协同播放快捷键双向切换：面板已打开则关闭，否则打开。
/// 其他弹层（如队列）打开时不抢占，保持原语义（由 `_shouldHandle` 门控）。
Future<void> togglePlaybackControlPanel(BuildContext context) async {
  final launcher = _readSheetLauncher(context);
  if (launcher?.isShowingId(kPlaybackControlSheetId) ?? false) {
    launcher!.close();
    return;
  }
  await showPlaybackControlPanel(context);
}

/// 兼容旧入口：准备/管理齐播统一在协同播放面板内完成，不再单独打开准备页。
Future<void> showGroupSetupPanel(BuildContext context) =>
    showPlaybackControlPanel(context);

AppSheetLauncher? _readSheetLauncher(BuildContext context) {
  try {
    return Provider.of<AppSheetLauncher?>(context, listen: false);
  } on ProviderNotFoundException {
    return null;
  } catch (_) {
    return null;
  }
}

/// 上划跟手打开协同播放弹层（悬浮层随手指逐帧升起）；返回是否已接管本次手势。
bool beginPlaybackControlSheetSwipe(BuildContext context) {
  final control = readPlaybackControl(context);
  if (control == null || !control.showCapsule) return false;
  final launcher = _readSheetLauncher(context);
  if (launcher == null || launcher.isShowing) return false;
  return launcher.beginSwipe<void>(
    builder: (c, scrollCtrl) => _PlaybackControlSheet(scrollCtrl: scrollCtrl),
    config: _controlSheetConfig(context),
    sheetId: kPlaybackControlSheetId,
    onClose: () => unawaited(_cleanupPreparedGroup(control)),
  );
}

/// 协同播放弹层松手打开阈值：已拉起弹层静息高度的 1/4 即吸附打开。
/// 参考迷你条上滑的短行程判定，比队列窗口的 40% 阈值更轻、更跟手。
const double kPlaybackSheetOpenRatio = 0.25;

/// 上划跟手进度：按弹层实际静息高度 1:1 映射（手指上移多少，弹层升起多少），
/// 即拉起一个弹层高度正好完全露出，不再用 0.7 屏固定行程稀释跟手距离。
void updatePlaybackControlSheetSwipe(
  BuildContext context, {
  required double startY,
  required double currentY,
}) {
  final launcher = _readSheetLauncher(context);
  if (launcher == null) return;
  final media = MediaQuery.of(context);
  final available = media.size.height - media.padding.top;
  final sheetHeight = _controlSheetConfig(context).initialChildSize * available;
  if (sheetHeight <= 0) return;
  launcher.swipeTo((startY - currentY) / sheetHeight);
}

/// 上划松手定稿：速度足够（与其他上滑一致 -700）或已拉开四分之一即打开，
/// 否则倒播收起。
void endPlaybackControlSheetSwipe(
  BuildContext context, {
  required double velocity,
}) {
  final launcher = _readSheetLauncher(context);
  if (launcher == null) return;
  launcher.endSwipe(
      open: velocity < -700 || launcher.swipeValue > kPlaybackSheetOpenRatio);
}

Future<void> _cleanupPreparedGroup(PlaybackControlProvider control) async {
  // 关闭面板时若齐播仍在准备且本机是发起端，撤销服务端准备会话，
  // 避免其他设备停留在旧准备态。自动开始/取消后 groupSetup 已清空，不会触发。
  if (control.groupSetup != null &&
      control.groupSetup!.controllerDeviceId == control.selfId &&
      control.isGroupPreparingView) {
    await control.cancelGroupSetup();
  }
}

/// 统一拖拽弹层配置：窄屏全宽，宽屏居中限宽（沿用原面板宽度档位）。
AppSheetConfig _controlSheetConfig(BuildContext context) => AppSheetConfig(
      initialChildSize: 0.62,
      minChildSize: 0.25,
      maxChildSize: 1.0,
      maxWidth: isWideWindow(MediaQuery.sizeOf(context)) ? 520 : null,
    );

/// 内容菜单「播放到设备…」：待开播内容模式下的设备选择。
Future<void> showPlayToDeviceSheet(
  BuildContext context, {
  required List<Song> songs,
  int index = 0,
  int positionMs = 0,
  String? playlistUuid,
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
    (c) =>
        _PlayToDevicePanel(songs: songs, index: index, positionMs: positionMs),
  );
  if (chosen != null && context.mounted) {
    try {
      await control.playSongsToDevice(chosen,
          songs: songs,
          index: index,
          positionMs: positionMs,
          playlistUuid: playlistUuid);
      if (context.mounted) {
        AppToast.show('正在「${chosen.name}」播放', isError: false);
      }
    } catch (e) {
      logControlUiError('play-to-device', e);
      if (context.mounted) {
        AppToast.show(e is ControlFailure ? e.message : '播放到设备失败：$e',
            isError: true);
      }
    }
  }
}

Future<T?> _showControlSurface<T>(BuildContext context, WidgetBuilder builder) {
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
            child: _PanelFrame(showHandle: true, child: builder(c)),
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
    selectPlaybackControl<String>(
      context,
      (c) => c.devicesUiSignature,
      fallback: '',
    );
    final control = readPlaybackControl(context);
    if (control == null) return const SizedBox.shrink();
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
            padding: const EdgeInsets.only(top: kSpace4, bottom: kSpace8),
            child: Column(
              children: [
                if (targets.isEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                        kSpace16, kSpace8, kSpace16, kSpace8),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text('没有在线且允许遥控的设备', style: _rowSubStyle(context)),
                    ),
                  ),
                for (final d in targets)
                  _DeviceCard(
                    platform: d.platform,
                    name: d.name,
                    subtitle: d.playing
                        ? (d.playingTitle.isEmpty
                            ? '正在播放'
                            : '正在播放 ${d.playingTitle}')
                        : '空闲',
                    actions: [
                      _DeviceActionButton(
                        label: '播放到这',
                        onPressed: () => Navigator.of(context).pop(d),
                      ),
                    ],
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

/// 统一拖拽弹层内容壳：钉住标题栏（拖拽把手 + 标题 + 关闭），与内容列表共用
/// 同一 scroll controller，任意位置按下可拖拽/滚动窗口（与专辑/歌手/队列同构）。
class _ControlSheetFrame extends StatelessWidget {
  const _ControlSheetFrame({
    required this.title,
    required this.scrollCtrl,
    required this.slivers,
    this.footer,
  });

  final String title;
  final ScrollController scrollCtrl;
  final List<Widget> slivers;
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    return Column(
      children: [
        Expanded(
          child: CustomScrollView(
            controller: scrollCtrl,
            slivers: [
              AppSheetHeader(
                height: AppSheetTitleBar.heightOf(context, showCount: false),
                child: AppSheetTitleBar(
                  title: title,
                  scrollCtrl: scrollCtrl,
                ),
              ),
              ...slivers,
              SliverToBoxAdapter(
                child: SizedBox(
                    height: (footer == null ? bottomInset : 0) + kSpace8),
              ),
            ],
          ),
        ),
        if (footer != null) SafeArea(top: false, child: footer!),
      ],
    );
  }
}

/// 协同播放弹层内容宿主：按当前播控状态选择面板。准备齐播在设备面板内自动完成，
/// 不再单独进入「准备页 / 开始按钮」。
class _PlaybackControlSheet extends StatelessWidget {
  const _PlaybackControlSheet({required this.scrollCtrl});

  final ScrollController scrollCtrl;

  @override
  Widget build(BuildContext context) {
    final mode = selectPlaybackControl<(bool, bool, bool)>(
      context,
      (c) => (c.isStandby, c.isGroup, c.isRemoteTarget),
      fallback: (false, false, false),
    );
    final control = readPlaybackControl(context);
    if (control == null) return const SizedBox.shrink();
    if (mode.$1) return _StandbyPanel(scrollCtrl: scrollCtrl);
    if (mode.$2) return _GroupManagePanel(scrollCtrl: scrollCtrl);
    if (mode.$3) return _TargetControlPanel(scrollCtrl: scrollCtrl);
    return _PlaybackDevicePanel(scrollCtrl: scrollCtrl);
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
    Theme.of(context)
        .textTheme
        .labelSmall
        ?.copyWith(color: color, fontWeight: FontWeight.w700);

String _platformLabel(String platform) {
  final p = platform.toLowerCase();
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
  return platform;
}

class _InlineBadge extends StatelessWidget {
  const _InlineBadge(this.text, this.color);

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
      child: Text(text, style: _badgeTextStyle(context, color)),
    );
  }
}

/// 设备卡片：一台设备一张卡，设备信息只展示一次，可用功能作为卡片底部动作。
class _DeviceCard extends StatelessWidget {
  const _DeviceCard({
    super.key,
    required this.platform,
    required this.name,
    required this.subtitle,
    this.badge,
    this.subtitleColor,
    this.note,
    this.noteColor,
    this.highlighted = false,
    this.trailing,
    this.extra,
    this.actions = const <Widget>[],
  });

  final String platform;
  final String name;
  final String subtitle;
  final String? badge;
  final Color? subtitleColor;
  final String? note;
  final Color? noteColor;
  final bool highlighted;
  final Widget? trailing;
  final Widget? extra;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding:
          const EdgeInsets.symmetric(horizontal: kSpace16, vertical: kSpace4),
      child: AppPanel(
        tone: AppPanelTone.flat,
        radius: kRadius12,
        color: highlighted ? cs.primary.withValues(alpha: 0.08) : null,
        child: Padding(
          padding: EdgeInsets.fromLTRB(kSpace12, kSpace12, kSpace8,
              actions.isEmpty ? kSpace12 : kSpace8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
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
                            if (badge != null && badge!.isNotEmpty)
                              _InlineBadge(badge!, cs.primary),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: _rowSubStyle(context, color: subtitleColor),
                        ),
                        if (note != null && note!.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Text(
                              note!,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: _rowSubStyle(context,
                                  color: noteColor ?? cs.onSurfaceVariant),
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (trailing != null)
                    Padding(
                      padding: const EdgeInsets.only(left: kSpace8),
                      child: trailing!,
                    ),
                ],
              ),
              if (actions.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: kSpace4, right: kSpace4),
                  child: Wrap(
                    alignment: WrapAlignment.end,
                    spacing: kSpace4,
                    runSpacing: 0,
                    children: actions,
                  ),
                ),
              if (extra != null)
                Padding(
                  padding: const EdgeInsets.only(top: kSpace4, right: kSpace4),
                  child: extra!,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DeviceActionButton extends StatelessWidget {
  const _DeviceActionButton({
    required this.label,
    required this.onPressed,
    this.color,
    this.selected = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final Color? color;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textStyle = Theme.of(context)
        .textTheme
        .labelLarge
        ?.copyWith(fontWeight: FontWeight.w500);
    return TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        minimumSize: const Size(0, kRowActionTextButtonHeight),
        padding: const EdgeInsets.symmetric(horizontal: kSpace8),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        foregroundColor: color ?? cs.primary,
        textStyle: textStyle,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (selected) ...[
            const Icon(Icons.check_rounded, size: 16),
            const SizedBox(width: kSpace4),
          ],
          Text(label),
        ],
      ),
    );
  }
}

// ============================================================================
// 协同播放面板（本地 / 控制端）
// ============================================================================

typedef _DevicePanelState = ({
  String? selfId,
  String selfPlatform,
  String devices,
  bool remote,
  String activeTargetName,
  String? currentTarget,
  bool localPlaying,
  String? transient,
  bool reconnecting,
  bool busy,
  bool portable,
  bool planItems,
  bool canStartGroup,
  String groupReason,
  bool remoteTarget,
  bool localHandoff,
  String pullSourceName,
  String setupSignature,
  String groupSelection,
});

class _PlaybackDevicePanel extends StatefulWidget {
  const _PlaybackDevicePanel({required this.scrollCtrl});
  final ScrollController scrollCtrl;

  @override
  State<_PlaybackDevicePanel> createState() => _PlaybackDevicePanelState();
}

class _PlaybackDevicePanelState extends State<_PlaybackDevicePanel> {
  bool _starting = false;
  bool _pullRequesting = false;
  String? _error;
  bool _initialized = false;
  String? _waitingSetupSid;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialized) return;
    _initialized = true;
    final control = readPlaybackControl(context);
    final setup = control?.groupSetup;
    if (control != null &&
        setup != null &&
        !_starting &&
        setup.controllerDeviceId == control.selfId &&
        _waitingSetupSid != setup.sessionId) {
      _waitingSetupSid = setup.sessionId;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final c = readPlaybackControl(context);
        if (c == null || c.groupSetup?.sessionId != setup.sessionId) return;
        unawaited(_resumePreparing(c));
      });
    }
  }

  @override
  void dispose() {
    _waitingSetupSid = null;
    super.dispose();
  }

  Future<void> _resumePreparing(PlaybackControlProvider control) async {
    if (!mounted) return;
    setState(() {
      _starting = true;
      _error = null;
    });
    try {
      await control.resumeGroupPreparationStart();
    } catch (e) {
      if (!mounted) return;
      if (e is ControlFailure && e.code == 'cancelled') return;
      logControlUiError('prepareGroup.resume', e);
      setState(() {
        _error = e is ControlFailure ? e.message : '准备齐播失败：$e';
      });
    } finally {
      _waitingSetupSid = null;
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _prepareAndStart(PlaybackControlProvider control) async {
    if (_starting) return;
    setState(() {
      _starting = true;
      _error = null;
    });
    try {
      await control.prepareAndStartGroup(
          memberDeviceIds: control.groupSelection.toList());
    } catch (e) {
      if (!mounted) return;
      if (e is ControlFailure && e.code == 'cancelled') return;
      logControlUiError('prepareGroup', e);
      setState(() {
        _error = e is ControlFailure ? e.message : '准备齐播失败：$e';
      });
      if (control.groupSetup != null) {
        unawaited(control.cancelGroupSetup());
      }
    } finally {
      _waitingSetupSid = null;
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _pullHandoffToLocal(
      BuildContext context, PlaybackControlProvider control) async {
    if (_pullRequesting) return;
    final source = control.localHandoffPullSource;
    if (source == null) return;
    setState(() => _pullRequesting = true);
    try {
      await _runPanelAction(context, () async {
        await control.requestHandoffFromDevice(source);
        if (context.mounted) {
          AppToast.show('已请求「${source.name}」接续到本机', isError: false);
        }
      });
    } finally {
      if (mounted) setState(() => _pullRequesting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final panel = selectPlaybackControl<_DevicePanelState>(
      context,
      (c) {
        final setup = c.groupSetup;
        final setupSig = setup == null
            ? ''
            : '${setup.sessionId}:${setup.state}:${setup.groupPrepared}:'
                '${setup.groupCommonCount}:${setup.groupExcludedCount}:'
                '${setup.outputs.map((o) => '${o.deviceId}/${o.role}/${o.error ?? ''}/${o.online ? 1 : 0}').join(',')}';
        return (
          selfId: c.selfId,
          selfPlatform: c.deviceById(c.selfId)?.platform ?? '',
          devices: c.devicesUiSignature,
          remote: c.isRemoteController,
          activeTargetName: c.activeTargetName,
          currentTarget: c.activeTargetId,
          localPlaying: c.player.playing,
          transient: c.transientStatusLine,
          reconnecting: c.reconnecting,
          busy: c.isBusySwitching,
          portable: c.session?.queuePlan.portable == true,
          planItems: c.session?.queuePlan.items.isNotEmpty ?? false,
          canStartGroup: c.canStartGroupFromCurrent,
          groupReason: c.groupNotAllowedReason,
          remoteTarget: c.isRemoteTarget,
          localHandoff: _localHandoffReady(c),
          pullSourceName: c.localHandoffPullSource?.name ?? '',
          setupSignature: setupSig,
          groupSelection: c.groupSelectionSignature,
        );
      },
      fallback: (
        selfId: null,
        selfPlatform: '',
        devices: '',
        remote: false,
        activeTargetName: '',
        currentTarget: null,
        localPlaying: false,
        transient: null,
        reconnecting: false,
        busy: false,
        portable: false,
        planItems: false,
        canStartGroup: false,
        groupReason: '',
        remoteTarget: false,
        localHandoff: false,
        pullSourceName: '',
        setupSignature: '',
        groupSelection: '',
      ),
    );
    final control = readPlaybackControl(context);
    if (control == null) return const SizedBox.shrink();
    final setup = control.groupSetup;
    if (setup != null) {
      return _buildPreparing(context, control, setup, panel);
    }
    return _buildDeviceList(context, control, panel);
  }

  Widget _buildPreparing(
    BuildContext context,
    PlaybackControlProvider control,
    ControlSession setup,
    _DevicePanelState panel,
  ) {
    final cs = Theme.of(context).colorScheme;
    final selfId = panel.selfId;
    final outputs = setup.outputs;
    final children = <Widget>[];
    final ordered = <String>[
      if (selfId != null) selfId,
      for (final o in outputs)
        if (o.deviceId != selfId) o.deviceId,
    ];
    for (final id in ordered) {
      final o = setup.outputOf(id);
      if (o == null) continue;
      final isSelf = id == selfId;
      final d = control.deviceById(id);
      final platform = d?.platform ?? (isSelf ? panel.selfPlatform : '');
      final name = isSelf ? (d?.name ?? '本机') : (d?.name ?? control.nameOf(id));
      final status = _prepStatus(o, cs);
      final trailing = o.role == 'preparing'
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2))
          : o.isReady
              ? Icon(Icons.check_rounded,
                  size: kRowActionIconSize, color: cs.primary)
              : Icon(Icons.error_outline_rounded,
                  size: kRowActionIconSize, color: cs.error);
      children.add(_DeviceCard(
        key: ValueKey('controlDeviceCard-$id'),
        platform: platform,
        name: name,
        badge: isSelf ? '本机' : null,
        subtitle: _joinPlatform(platform, status.$1),
        subtitleColor: status.$2,
        note: o.isFailed ? (o.error ?? '准备失败') : null,
        noteColor: cs.error,
        trailing: trailing,
      ));
    }
    return _ControlSheetFrame(
      title: '协同播放',
      scrollCtrl: widget.scrollCtrl,
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (panel.transient != null)
                Padding(
                  padding:
                      const EdgeInsets.fromLTRB(kSpace16, 0, kSpace16, kSpace4),
                  child: Text(
                    panel.transient!,
                    key: const ValueKey('control-transient-line'),
                    style: _rowSubStyle(context),
                  ),
                ),
              ...children,
            ],
          ),
        ),
      ],
      footer: Padding(
        padding:
            const EdgeInsets.fromLTRB(kSpace16, kSpace4, kSpace16, kSpace12),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: kSpace8),
            Text('正在准备齐播…', style: _rowSubStyle(context)),
          ],
        ),
      ),
    );
  }

  Widget _buildDeviceList(
    BuildContext context,
    PlaybackControlProvider control,
    _DevicePanelState panel,
  ) {
    final cs = Theme.of(context).colorScheme;
    final selfId = panel.selfId;
    final others = control.otherDevices;
    final remote = panel.remote;
    final currentTarget = panel.currentTarget;
    final prepBusy = _starting;

    final actionable = <ControlDevice>[];
    final uncontrollable = <ControlDevice>[];
    for (final d in others) {
      final isCurrent = remote && d.clientId == currentTarget;
      if (isCurrent || (d.online && d.allowRemote)) {
        actionable.add(d);
      } else {
        uncontrollable.add(d);
      }
    }
    final order = {
      for (var i = 0; i < actionable.length; i++) actionable[i].clientId: i
    };
    actionable.sort((a, b) {
      int rank(ControlDevice d) {
        if (remote && d.clientId == currentTarget) return 0;
        if (d.playing) return 1;
        return 2;
      }

      final r = rank(a).compareTo(rank(b));
      if (r != 0) return r;
      return order[a.clientId]!.compareTo(order[b.clientId]!);
    });

    final canHandoffSource =
        remote ? (panel.portable && panel.planItems) : panel.localHandoff;
    final actionsEnabled =
        !panel.reconnecting && !panel.busy && !prepBusy && !_pullRequesting;
    final sourceNotice = _sourceNotice(panel);
    final selfStatus = remote
        ? '正在遥控「${panel.activeTargetName}」'
        : (panel.localPlaying ? '播放中' : '已暂停');
    final selfActions = <Widget>[];
    if (!prepBusy) {
      if (remote) {
        selfActions.add(_DeviceActionButton(
          label: '接续到这里',
          onPressed: actionsEnabled && panel.portable && panel.planItems
              ? () => _runPanelAction(context, () => control.handoffBackToLocal())
              : null,
        ));
      } else if (panel.pullSourceName.isNotEmpty) {
        selfActions.add(_DeviceActionButton(
          label: '接续到这里',
          onPressed: actionsEnabled
              ? () => _pullHandoffToLocal(context, control)
              : null,
        ));
      }
    }

    final cards = <Widget>[
      _DeviceCard(
        key: ValueKey('controlDeviceCard-${selfId ?? 'self'}'),
        platform: panel.selfPlatform,
        name: control.deviceById(selfId)?.name ?? '本机',
        badge: '本机',
        subtitle: _joinPlatform(panel.selfPlatform, selfStatus),
        actions: selfActions,
      ),
    ];

    for (final d in actionable) {
      final isCurrentTarget = remote && d.clientId == currentTarget;
      final selected = control.isGroupSelected(d.clientId);
      final actions = <Widget>[];
      if (!prepBusy) {
        if (isCurrentTarget) {
          actions.add(_DeviceActionButton(
            label: '退出',
            color: cs.error,
            onPressed: panel.reconnecting
                ? null
                : () => _runPanelAction(context, () => control.exitRemote()),
          ));
        } else if (d.supports('remoteControl')) {
          actions.add(_DeviceActionButton(
            label: '遥控',
            onPressed: actionsEnabled
                ? () => _switchRemoteTarget(context, control, d)
                : null,
          ));
        }
        if (!isCurrentTarget &&
            d.supports('handoff') &&
            !(remote && d.clientId == currentTarget)) {
          actions.add(_DeviceActionButton(
            label: '接续到这里',
            onPressed: actionsEnabled && canHandoffSource
                ? () =>
                    _runPanelAction(context, () => control.handoffToDevice(d))
                : null,
          ));
        }
        if (d.supports('groupPlayback')) {
          actions.add(_DeviceActionButton(
            label: selected ? '已选齐播' : '加入齐播',
            selected: selected,
            onPressed: actionsEnabled && panel.canStartGroup
                ? () => control.toggleGroupSelection(d.clientId)
                : null,
          ));
        }
      }
      final status = d.playing
          ? (d.playingTitle.isEmpty ? '正在播放' : '正在播放 ${d.playingTitle}')
          : '空闲';
      cards.add(_DeviceCard(
        key: ValueKey('controlDeviceCard-${d.clientId}'),
        platform: d.platform,
        name: d.name,
        badge: isCurrentTarget ? '遥控中' : null,
        subtitle: _joinPlatform(d.platform, status),
        highlighted: isCurrentTarget || selected,
        actions: actions,
        extra: isCurrentTarget
            ? const RemoteVolumeSlider(showPercent: true)
            : null,
      ));
    }

    final footerChildren = <Widget>[];
    if (uncontrollable.isNotEmpty) {
      footerChildren.add(TextButton(
        style: TextButton.styleFrom(foregroundColor: cs.onSurfaceVariant),
        onPressed: () => _showUncontrollableDialog(context, uncontrollable),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('${uncontrollable.length} 台不可控'),
            const SizedBox(width: kSpace4),
            const Icon(Icons.chevron_right_rounded, size: 16),
          ],
        ),
      ));
    }
    if (control.groupSelection.isNotEmpty && !prepBusy) {
      footerChildren.add(const Spacer());
      footerChildren.add(_DeviceActionButton(
        label: '取消选择',
        color: cs.onSurfaceVariant,
        onPressed: control.clearGroupSelection,
      ));
      footerChildren.add(const SizedBox(width: kSpace4));
      footerChildren.add(FilledButton(
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, 36),
          padding: const EdgeInsets.symmetric(horizontal: kSpace16),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        onPressed: () => unawaited(_prepareAndStart(control)),
        child: Text('准备齐播（${control.groupSelection.length + 1} 台）'),
      ));
    } else if (prepBusy) {
      footerChildren.add(const Spacer());
      footerChildren.add(const SizedBox(
        width: 16,
        height: 16,
        child: CircularProgressIndicator(strokeWidth: 2),
      ));
      footerChildren.add(const SizedBox(width: kSpace8));
      footerChildren.add(Text('正在准备齐播…', style: _rowSubStyle(context)));
    }

    final footer = footerChildren.isEmpty
        ? null
        : Padding(
            padding: const EdgeInsets.fromLTRB(
                kSpace16, kSpace4, kSpace12, kSpace12),
            child: Row(children: footerChildren),
          );

    return _ControlSheetFrame(
      title: '协同播放',
      scrollCtrl: widget.scrollCtrl,
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (panel.transient != null)
                Padding(
                  padding:
                      const EdgeInsets.fromLTRB(kSpace16, 0, kSpace16, kSpace4),
                  child: Text(
                    panel.transient!,
                    key: const ValueKey('control-transient-line'),
                    style: _rowSubStyle(context),
                  ),
                ),
              if (sourceNotice != null)
                Padding(
                  padding:
                      const EdgeInsets.fromLTRB(kSpace16, kSpace4, kSpace16, 0),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.info_outline_rounded,
                          size: 16, color: cs.onSurfaceVariant),
                      const SizedBox(width: kSpace8),
                      Expanded(
                        child: Text(sourceNotice, style: _rowSubStyle(context)),
                      ),
                    ],
                  ),
                ),
              if (_error != null)
                Padding(
                  padding:
                      const EdgeInsets.fromLTRB(kSpace16, kSpace8, kSpace16, 0),
                  child: Text(_error!,
                      style: _rowSubStyle(context, color: cs.error)),
                ),
              ...cards,
            ],
          ),
        ),
      ],
      footer: footer,
    );
  }

  String _joinPlatform(String platform, String status) {
    final label = _platformLabel(platform);
    if (platform.isEmpty) return status;
    return '$label · $status';
  }

  (String, Color?) _prepStatus(ControlOutput o, ColorScheme cs) {
    switch (o.role) {
      case 'preparing':
        return ('正在准备…', null);
      case 'ready':
        return ('已准备好', null);
      case 'failed':
        return ('准备失败', cs.error);
      case 'active':
        return ('齐播中', cs.primary);
      default:
        return ('等待准备', null);
    }
  }

  String? _sourceNotice(_DevicePanelState panel) {
    if (panel.remote) {
      if (panel.groupReason.isEmpty) return null;
      if (panel.groupReason == '队列仅本机可播') {
        return '当前队列仅本机可播，无法接续或齐播';
      }
      return panel.groupReason;
    }
    if (panel.localHandoff || panel.canStartGroup) return null;
    if (panel.groupReason == '没有正在播放的内容') {
      return '没有正在播放的内容';
    }
    if (panel.groupReason == '队列仅本机可播') {
      return '当前队列仅本机可播，无法接续或齐播';
    }
    return panel.groupReason.isEmpty ? null : panel.groupReason;
  }

  static bool _localHandoffReady(PlaybackControlProvider c) {
    if (!c.isLocal || !c.player.hasCurrent || c.player.queue.isEmpty) {
      return false;
    }
    final plan = c.buildPlanForCurrentLocal();
    return plan.portable && plan.items.isNotEmpty;
  }

  Future<void> _switchRemoteTarget(BuildContext context,
      PlaybackControlProvider control, ControlDevice d) async {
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
    if (context.mounted) AppSheetScope.closeOf(context);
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
  const _TargetControlPanel({required this.scrollCtrl});
  final ScrollController scrollCtrl;

  @override
  Widget build(BuildContext context) {
    final state = selectPlaybackControl<(String?, String, String)>(
      context,
      (c) {
        final id = c.session?.controllerDeviceId;
        return (id, c.controllerName, c.deviceById(id)?.platform ?? '');
      },
      fallback: (null, '', ''),
    );
    final control = readPlaybackControl(context);
    if (control == null) return const SizedBox.shrink();
    final name = state.$2;
    final platform = state.$3;
    return _ControlSheetFrame(
      title: '播放控制',
      scrollCtrl: scrollCtrl,
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                    kSpace16, kSpace8, kSpace16, kSpace8),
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
                            style: _rowTitleStyle(context,
                                weight: FontWeight.w700),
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
                padding: const EdgeInsets.fromLTRB(
                    kSpace16, kSpace8, kSpace16, kSpace16),
                child: SizedBox(
                  width: double.infinity,
                  height: kButtonHeight,
                  child: FilledButton.icon(
                    onPressed: () {
                      AppSheetScope.closeOf(context);
                      unawaited(control.targetStopAndTakeBack());
                    },
                    icon: const Icon(Icons.stop_rounded,
                        size: kRowActionIconSize),
                    label: const Text('停止播放并拿回控制'),
                  ),
                ),
              ),
            ],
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
  const _StandbyPanel({required this.scrollCtrl});
  final ScrollController scrollCtrl;

  @override
  Widget build(BuildContext context) {
    final state = selectPlaybackControl<(String?, String, String?, String)>(
      context,
      (c) {
        final id = c.standbyTargetDeviceId;
        return (
          id,
          c.standbyStatusText,
          c.standbyError,
          c.deviceById(id)?.platform ?? '',
        );
      },
      fallback: (null, '', null, ''),
    );
    final control = readPlaybackControl(context);
    if (control == null) return const SizedBox.shrink();
    final status = state.$2;
    final reason = state.$3;
    final targetPlatform = state.$4;
    return _ControlSheetFrame(
      title: '续播',
      scrollCtrl: scrollCtrl,
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                    kSpace16, kSpace4, kSpace16, kSpace8),
                child: Row(
                  children: [
                    _deviceIcon(targetPlatform),
                    const SizedBox(width: kSpace12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(status, style: _rowTitleStyle(context)),
                          if (reason != null && reason.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: kSpace4),
                              child: Text(
                                reason,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall
                                    ?.copyWith(
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onSurface
                                          .withValues(alpha: 0.6),
                                    ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(
                    kSpace16, kSpace4, kSpace16, kSpace16),
                child: SizedBox(
                  width: double.infinity,
                  height: kButtonHeight,
                  child: OutlinedButton(
                    onPressed: () {
                      AppSheetScope.closeOf(context);
                      unawaited(control.resumeStandbyLocally());
                    },
                    child: const Text('继续在本机播放'),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

// ============================================================================
// 齐播管理面板
// ============================================================================

class _GroupManagePanel extends StatelessWidget {
  const _GroupManagePanel({required this.scrollCtrl});
  final ScrollController scrollCtrl;

  @override
  Widget build(BuildContext context) {
    final groupState = selectPlaybackControl<
        ({
          String? selfId,
          String? sessionId,
          String devices,
          Object? songKey,
          bool controller,
          String outputsStructure,
          int memberCount,
        })>(
      context,
      (c) {
        final s = c.session;
        return (
          selfId: c.selfId,
          sessionId: s?.sessionId,
          devices: c.devicesUiSignature,
          songKey: c.displaySongKey,
          controller: c.isGroupController,
          outputsStructure: s == null
              ? ''
              : s.outputs.map((o) => o.structureSignature).join('\u001e'),
          memberCount: s?.outputs.length ?? 0,
        );
      },
      fallback: (
        selfId: null,
        sessionId: null,
        devices: '',
        songKey: null,
        controller: false,
        outputsStructure: '',
        memberCount: 0,
      ),
    );
    final control = readPlaybackControl(context);
    if (control == null) return const SizedBox.shrink();
    final s = control.session;
    if (s == null) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final selfId = groupState.selfId;
    final song = control.displaySong;
    final isController = groupState.controller;
    final memberCount = groupState.memberCount;
    return _ControlSheetFrame(
      title: '齐播',
      scrollCtrl: scrollCtrl,
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                    kSpace16, kSpace4, kSpace16, kSpace4),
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
                          Text('$memberCount 台设备',
                              style: _rowSubStyle(context)),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              ValueListenableBuilder<int>(
                valueListenable: control.groupMemberRevision,
                builder: (context, _, __) {
                  final members =
                      readPlaybackControl(context)?.session?.outputs ??
                          const <ControlOutput>[];
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final o in members)
                        _memberStatusRow(
                          context,
                          control,
                          o,
                          isSelf: o.deviceId == selfId,
                          canRemove: isController && o.deviceId != selfId,
                        ),
                    ],
                  );
                },
              ),
            ],
          ),
        ),
      ],
      footer: Padding(
        padding:
            const EdgeInsets.fromLTRB(kSpace16, kSpace4, kSpace16, kSpace16),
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
                    AppSheetScope.closeOf(context);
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
                  AppSheetScope.closeOf(context);
                  unawaited(control.leaveGroup());
                },
                child: const Text('退出齐播'),
              ),
            ),
          ],
        ),
      ),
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
    final name =
        isSelf ? (d?.name ?? '本机') : (d?.name ?? control.nameOf(o.deviceId));
    final platform = d?.platform ?? '';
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
    final subtitle =
        platform.isEmpty ? status : '${_platformLabel(platform)} · $status';
    return _DeviceCard(
      key: ValueKey('groupMemberCard-${o.deviceId}'),
      platform: platform,
      name: name,
      badge: isSelf ? '本机' : null,
      subtitle: subtitle,
      subtitleColor: color,
      highlighted: isSelf,
      actions: [
        if (canRemove)
          _DeviceActionButton(
            label: '移出',
            onPressed: () {
              AppSheetScope.closeOf(context);
              unawaited(control.removeGroupMember(o.deviceId).catchError((e) {
                logControlUiError('removeGroupMember', e);
                AppToast.show('移出失败：$e', isError: true);
              }));
            },
          ),
      ],
      trailing: isSelf && !canRemove
          ? Icon(Icons.check_rounded,
              size: kRowActionIconSize, color: cs.primary)
          : null,
    );
  }
}
