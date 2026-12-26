import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';

import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';

import '../../data/local/app_settings.dart';
import '../../platform/desktop_lyrics/lyrics_controller.dart';
import '../../platform/desktop_tray.dart';
import '../../providers/direct_source_manager.dart';
import '../../theme/app_theme.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/settings_columns.dart';
import '../../widgets/settings_layout.dart';
import '../../widgets/settings_section_header.dart';
import '../../widgets/settings_tile.dart';
import '../../widgets/shortcut_settings_panel.dart';
import '../../widgets/single_choice_dialog.dart';
import '../../widgets/wheel_picker_dialog.dart';
import 'settings_focus.dart';

Widget _systemAnchor(String label, Widget child) => SettingsFocusAnchor(
      id: settingsAnchorId(SettingsItem.system, label),
      child: child,
    );

/// 系统：快捷键 / 桌面和后台 / 诊断 / 更新。
class SystemSection extends StatelessWidget {
  const SystemSection();

  @override
  Widget build(BuildContext context) => const ShortcutSettingsPanel(
        footer: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            DesktopAndBackgroundSection(),
            SettingsGroupDivider(),
            LogSection(),
            SettingsGroupDivider(),
            UpdateSection(),
          ],
        ),
      );
}

/// 桌面和后台：关闭驻留托盘 + 通知栏控制。
class DesktopAndBackgroundSection extends StatefulWidget {
  const DesktopAndBackgroundSection();

  @override
  State<DesktopAndBackgroundSection> createState() =>
      _DesktopAndBackgroundSectionState();
}

class _DesktopAndBackgroundSectionState
    extends State<DesktopAndBackgroundSection> {
  /// 通知权限状态：null=未知/不适用，false=被拒（需要可恢复入口）。
  ///
  /// 启动时随播放能力申请一次（见 main.dart），用户当时拒了就此沉默，
  /// 通知栏播控永远出不来。这里补一个「去系统设置开启」的入口。
  bool? _notificationDenied;

  @override
  void initState() {
    super.initState();
    if (!kIsWeb && Platform.isAndroid) _refreshNotificationPermission();
  }

  Future<void> _refreshNotificationPermission() async {
    try {
      final granted = await Permission.notification.isGranted;
      if (!mounted) return;
      setState(() => _notificationDenied = !granted);
    } catch (_) {
      // 权限通道异常：不显示该行，不影响其他设置。
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.read<DirectSourceManager>().settings;
    final tray = DesktopTray.isSupported ? DesktopTray.instance : null;
    // 托盘创建失败（如 Linux 桌面没有 StatusNotifier 宿主）时关闭仍会退出，
    // 开关置灰避免用户误以为窗口藏起来还能从托盘找回。
    final trayAvailable = tray?.trayReady ?? false;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SettingsSectionHeader('桌面和后台'),
        // 组说明紧跟组标题：放到组末尾会被读成"上一行"的注脚。
        const SettingsGroupNote('仅安卓；关闭不影响后台播放'),
        // 两个开关同质；没有托盘行的平台上只剩一项，容器自动退回整行宽。
        SettingsColumns(
          children: [
            if (tray != null)
              _systemAnchor(
                '驻留托盘',
                SettingsTile.toggle(
                  title: '驻留托盘',
                  description: !trayAvailable
                      ? '当前桌面不支持托盘，关闭窗口会退出'
                      : settings.closeToTray
                          ? '关闭窗口后继续播放，可从托盘恢复'
                          : '关闭窗口即退出',
                  value: settings.closeToTray,
                  onChanged: trayAvailable
                      ? (v) {
                          setState(() => settings.closeToTray = v);
                          tray.setCloseToTray(v);
                        }
                      : null,
                ),
              ),
            _systemAnchor(
              '通知栏控制',
              SettingsTile.toggle(
                title: '通知栏控制',
                description: '通知栏提供播放控制，重启后生效',
                value: settings.notificationControls,
                onChanged: (v) {
                  setState(() => settings.notificationControls = v);
                  AppToast.show('通知栏控制将在重启应用后生效', isError: false);
                },
              ),
            ),
          ],
        ),
        if (_notificationDenied == true)
          _systemAnchor(
            '通知权限',
            SettingsTile.action(
              title: '通知权限',
              description: '未授权，通知栏播控与锁屏播控无法显示',
              label: '去开启',
              onTap: () async {
                // 系统设置页返回后刷新状态，用户授权后本行自动消失。
                await openAppSettings();
                await _refreshNotificationPermission();
              },
            ),
          ),
        const SettingsGroupDivider(),
        const _DesktopLyricsGroup(),
      ],
    );
  }
}

/// 桌面悬浮歌词：总开关 + 锁定（仅具备能力的平台显示）。
///
/// 安卓首次开启需申请 SYSTEM_ALERT_WINDOW：与通知权限同策略，只在用户
/// 主动打开开关时请求，不在启动时集中申请。
class _DesktopLyricsGroup extends StatefulWidget {
  const _DesktopLyricsGroup();

  @override
  State<_DesktopLyricsGroup> createState() => _DesktopLyricsGroupState();
}

class _DesktopLyricsGroupState extends State<_DesktopLyricsGroup> {
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    final lyrics = DesktopLyricsController.instance;
    // 能力探测（鸿蒙异步）与系统侧可见性变化都要驱动这个分组重建。
    return ListenableBuilder(
      listenable: lyrics,
      builder: (context, _) {
        if (!lyrics.isSupported) return const SizedBox.shrink();
        // 锁定开关只对自绘端有意义：鸿蒙的锁定 UI 归系统组件所有，我们
        // 再放一个开关只会与系统重复（`locked` 本身是能下发的）。
        final showLock = lyrics.isSelfDrawn;
        final active = lyrics.enabled && lyrics.visible;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SettingsSectionHeader('桌面歌词'),
            // 组说明紧跟组标题（放到组末尾会被读成"上一行"的注脚）。
            SettingsGroupNote(
              Platform.isAndroid
                  ? '首次开启需在系统设置中允许显示在其他应用上层'
                  : '可在托盘菜单或快捷键快速开关',
            ),
            // 两个开关同质；没有锁定项的平台（系统接管）只剩一项，容器自动退整行宽。
            SettingsColumns(
              children: [
                _systemAnchor(
                  '桌面歌词',
                  SettingsTile.toggle(
                    title: '桌面歌词',
                    description: active
                        ? '在桌面上显示当前歌词，切到其它应用时仍可见'
                        : '关闭后不显示桌面歌词',
                    value: active,
                    onChanged: _busy ? null : _toggle,
                  ),
                ),
                if (showLock)
                  _systemAnchor(
                    '锁定桌面歌词',
                    SettingsTile.toggle(
                      title: '锁定桌面歌词',
                      description: lyrics.locked
                          ? '已锁定：不可拖动，点击穿透'
                          : '可拖动调整位置',
                      value: lyrics.locked,
                      onChanged: (v) => lyrics.setLocked(v),
                    ),
                  ),
              ],
            ),
          ],
        );
      },
    );
  }

  Future<void> _toggle(bool value) async {
    final lyrics = DesktopLyricsController.instance;
    if (value) {
      setState(() => _busy = true);
      final ok = await lyrics.ensurePermission();
      if (!mounted) return;
      setState(() => _busy = false);
      if (!ok) {
        AppToast.show('未获得悬浮窗权限，无法显示桌面歌词', isError: true);
        return;
      }
    }
    await lyrics.setEnabled(value);
    if (mounted) setState(() {});
  }
}

/// 诊断：收集日志 / 反馈附件的导出时长。
class LogSection extends StatefulWidget {
  const LogSection();

  @override
  State<LogSection> createState() => _LogSectionState();
}

class _LogSectionState extends State<LogSection> {
  Future<void> _pickDuration() async {
    final settings = context.read<DirectSourceManager>().settings;
    final picked = await showNumberWheelDialog(
      context: context,
      title: '日志时长',
      value: settings.logExportMinutes,
      values: wheelRange(
        AppSettings.logExportMinutesMin,
        AppSettings.logExportMinutesMax,
        1,
      ),
      labelOf: (min) => '$min 分钟',
      hint: '导出最近该时长内的日志',
    );
    if (picked == null || !mounted) return;
    setState(() => settings.logExportMinutes = picked);
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.read<DirectSourceManager>().settings;
    final minutes = settings.logExportMinutes;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SettingsSectionHeader('诊断'),
        _systemAnchor(
          '日志时长',
          SettingsTile.value(
            title: '日志时长',
            description: '反馈时附带最近该时长的日志',
            value: '$minutes 分钟',
            onTap: _pickDuration,
          ),
        ),
      ],
    );
  }
}

/// 更新：发布源 / 启动自动检查。
class UpdateSection extends StatefulWidget {
  const UpdateSection();

  @override
  State<UpdateSection> createState() => _UpdateSectionState();
}

class _UpdateSectionState extends State<UpdateSection> {
  Future<void> _pickSource() async {
    final settings = context.read<DirectSourceManager>().settings;
    final current = settings.updateSource;
    final picked = await showSingleChoiceDialog<UpdateSource>(
      context: context,
      title: '更新源',
      values: UpdateSource.values,
      current: current,
      labelOf: (s) => s.label,
      hintOf: (s) => s.homepage,
    );
    if (picked == null || picked == current || !mounted) return;
    setState(() => settings.updateSource = picked);
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.read<DirectSourceManager>().settings;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SettingsSectionHeader('更新'),
        // 两行同质，宽屏并成一行两列。
        SettingsColumns(
          children: [
            _systemAnchor(
              '更新源',
              SettingsTile.value(
                title: '更新源',
                description: '检查新版本时使用的发布站点',
                value: settings.updateSource.label,
                onTap: _pickSource,
              ),
            ),
            _systemAnchor(
              '自动检查',
              SettingsTile.toggle(
                title: '自动检查',
                description: '开启软件时自动检查更新并弹窗提醒',
                value: settings.updateAutoCheck,
                onChanged: (v) => setState(() => settings.updateAutoCheck = v),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
