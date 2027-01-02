import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:hotkey_manager/hotkey_manager.dart';
import 'package:provider/provider.dart';

import '../control/control_context.dart';
import '../control/playback_control_provider.dart';
import '../control/playback_executor.dart';
import '../layout/queue_panel.dart';
import '../layout/screen_metrics.dart';
import '../platform/desktop_lyrics/lyrics_toggle.dart';
import '../platform/desktop_tray.dart';
import '../platform/harmonyos/ohos_global_hotkeys.dart';
import '../providers/direct_source_manager.dart';
import '../providers/navigation_provider.dart';
import '../providers/player_provider.dart';
import '../providers/playlists_provider.dart';
import '../shortcuts/global_hotkey_repeat_guard.dart';
import '../shortcuts/shortcut_models.dart';
import '../shortcuts/shortcut_settings.dart';
import '../theme/app_theme.dart';
import '../theme/theme_provider.dart';
import '../utils/app_exit.dart';
import '../utils/focus_utils.dart';
import 'app_dialog_actions.dart';
import 'app_toast.dart';
import 'draggable_sheet.dart';
import 'playback_device_sheet.dart';
import 'root_focus_keeper.dart';
import 'shortcut_help_dialog.dart';
import 'sleep_timer_dialog.dart';

class AppShortcuts extends StatefulWidget {
  const AppShortcuts({
    super.key,
    required this.child,
    this.enableGlobalHotkeys = true,
  });

  final Widget child;
  final bool enableGlobalHotkeys;

  @override
  State<AppShortcuts> createState() => _AppShortcutsState();
}

class _AppShortcutsState extends State<AppShortcuts> {
  final FocusNode _rootFocus = FocusNode(debugLabel: 'appShortcuts');
  final OhosGlobalHotkeys _ohosHotkeys = OhosGlobalHotkeys();
  ShortcutSettings? _settings;
  Future<void> _registrationQueue = Future<void>.value();
  int _registrationGeneration = 0;
  bool _disposed = false;

  /// 全局热键去抖（见 [GlobalHotkeyRepeatGuard]）：不可重复动作在窗口内只认第一次。
  final GlobalHotkeyRepeatGuard _globalRepeatGuard = GlobalHotkeyRepeatGuard();

  bool get _isDesktop =>
      !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

  bool get _isOhos => !kIsWeb && Platform.operatingSystem == 'ohos';

  bool get _supportsGlobalHotkeys => !kIsWeb && (_isDesktop || _isOhos);

  @override
  void initState() {
    super.initState();
    if (widget.enableGlobalHotkeys && _isOhos) {
      _ohosHotkeys.attach(_runGlobal);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final settings = context.read<ShortcutSettings>();
    if (identical(_settings, settings)) return;
    _settings?.removeListener(_onSettingsChanged);
    _settings = settings;
    settings.addListener(_onSettingsChanged);
    _scheduleGlobalRegistration();
  }

  @override
  void dispose() {
    _disposed = true;
    _rootFocus.dispose();
    _settings?.removeListener(_onSettingsChanged);
    if (widget.enableGlobalHotkeys && _supportsGlobalHotkeys) {
      unawaited(
        _registrationQueue.catchError((Object e) {
          debugPrint('global hotkeys queue failed: $e');
        }).then((_) async {
          try {
            if (_isOhos) {
              await _ohosHotkeys.unregisterAll();
            } else {
              await hotKeyManager.unregisterAll();
            }
          } catch (e) {
            debugPrint('global hotkeys unregister failed: $e');
          } finally {
            _ohosHotkeys.dispose();
          }
        }),
      );
    } else {
      _ohosHotkeys.dispose();
    }
    super.dispose();
  }

  void _onSettingsChanged() {
    _scheduleGlobalRegistration();
  }

  void _scheduleGlobalRegistration() {
    if (_disposed || !widget.enableGlobalHotkeys || !_supportsGlobalHotkeys) {
      return;
    }
    _registrationQueue = _registrationQueue.catchError((Object e) {
      debugPrint('global hotkeys queue failed: $e');
    }).then((_) => _applyGlobalHotkeys());
  }

  Future<void> _applyGlobalHotkeys() async {
    if (_disposed || !_supportsGlobalHotkeys) return;
    final generation = ++_registrationGeneration;
    // 绑定变更/录制开始：旧时间窗不能跨绑定继续压新按键。
    _globalRepeatGuard.reset();
    if (_isOhos) {
      await _applyOhosGlobalHotkeys(generation);
      return;
    }
    try {
      await hotKeyManager.unregisterAll();
    } catch (e) {
      debugPrint('global hotkeys unregister failed: $e');
    }
    if (_disposed || generation != _registrationGeneration) return;
    final settings = _settings;
    if (settings == null) return;
    // 录制中先保持全部系统热键注销：否则按到已绑定的组合会触发旧动作，
    // 部分平台还会由系统吞掉按键，导致录制不到该组合。
    if (settings.isRecording) return;
    for (final entry in settings.globalBindings.entries) {
      final binding = entry.value;
      if (binding == null) continue;
      if (_disposed ||
          generation != _registrationGeneration ||
          settings.isRecording) {
        return;
      }
      final hotKey = HotKey(
        identifier: 'selfmusic.global.${entry.key.name}',
        key: LogicalKeyboardKey(binding.keyId),
        modifiers: _modifiersOf(binding),
        scope: HotKeyScope.system,
      );
      try {
        await hotKeyManager.register(
          hotKey,
          keyDownHandler: (_) => _runGlobal(entry.key),
        );
      } catch (e) {
        debugPrint('global hotkey register failed ${entry.key.name}: $e');
      }
    }
  }

  Future<void> _applyOhosGlobalHotkeys(int generation) async {
    try {
      await _ohosHotkeys.unregisterAll();
    } catch (e) {
      debugPrint('ohos global hotkeys unregister failed: $e');
    }
    if (_disposed || generation != _registrationGeneration) return;
    final settings = _settings;
    if (settings == null) return;
    if (settings.isRecording) return;
    for (final entry in settings.globalBindings.entries) {
      final binding = entry.value;
      if (binding == null) continue;
      if (_disposed ||
          generation != _registrationGeneration ||
          settings.isRecording) {
        return;
      }
      final spec = ohosHotkeySpecFor(binding);
      if (spec == null) {
        debugPrint('ohos global hotkey unsupported ${entry.key.name}: '
            '${binding.describe()}');
        continue;
      }
      try {
        await _ohosHotkeys.register(entry.key, spec);
      } catch (e) {
        debugPrint('ohos global hotkey register failed ${entry.key.name}: $e');
      }
    }
  }

  List<HotKeyModifier> _modifiersOf(ShortcutBinding binding) => [
        if (binding.control) HotKeyModifier.control,
        if (binding.alt) HotKeyModifier.alt,
        if (binding.shift) HotKeyModifier.shift,
        if (binding.meta) HotKeyModifier.meta,
      ];

  void _runGlobal(ShortcutAction action) {
    // 注销是异步的：录制开始的瞬间仍可能收到旧系统热键回调，直接忽略，
    // 保证录制期间不会误触播放/切歌等动作。
    if (!mounted || (_settings?.isRecording ?? false)) return;
    // 系统级热键拿不到 KeyRepeatEvent：桌面 RegisterHotKey 没带 MOD_NOREPEAT
    // （hotkey_manager_windows 的 WM_HOTKEY 每次都按 onKeyDown 投递），按住
    // 组合键就会以系统重复频率连续触发。窗口内路径已按事件类型过滤，这里只能
    // 按时间窗给不可重复动作去抖——否则切歌会在共享播放器上叠发并发装载。
    if (!_globalRepeatGuard.allow(action, repeatable: _allowsRepeat(action))) {
      return;
    }
    unawaited(
      _runGlobalAction(action).catchError((Object e, StackTrace stack) {
        debugPrint('global shortcut ${action.name} failed: $e\n$stack');
      }),
    );
  }

  Future<void> _runGlobalAction(ShortcutAction action) async {
    // 后台触发导航/弹窗类动作时先把窗口带回前台，否则用户看不到结果。
    if (_needsWindow(action)) {
      await DesktopTray.instance.showWindow();
      if (!mounted) return;
    }
    await _runAction(action);
  }

  static bool _needsWindow(ShortcutAction action) => switch (action) {
        ShortcutAction.playPause ||
        ShortcutAction.previous ||
        ShortcutAction.next ||
        ShortcutAction.seekBackward5 ||
        ShortcutAction.seekForward5 ||
        ShortcutAction.seekBackward30 ||
        ShortcutAction.seekForward30 ||
        ShortcutAction.volumeUp ||
        ShortcutAction.volumeDown ||
        ShortcutAction.toggleFavorite ||
        ShortcutAction.cyclePlayMode =>
          false,
        _ => true,
      };

  void _runSafely(ShortcutAction action) {
    unawaited(
      _runAction(action).catchError((Object e, StackTrace stack) {
        debugPrint('shortcut ${action.name} failed: $e\n$stack');
      }),
    );
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final settings = _settings;
    if (settings == null || settings.isRecording) {
      return KeyEventResult.ignored;
    }
    for (final entry in settings.windowBindings.entries) {
      final binding = entry.value;
      if (binding == null) continue;
      if (!binding.activator.accepts(event, HardwareKeyboard.instance)) {
        continue;
      }
      if (!_shouldHandle(entry.key)) return KeyEventResult.ignored;
      if (event is KeyRepeatEvent && !_allowsRepeat(entry.key)) {
        return KeyEventResult.handled;
      }
      _runSafely(entry.key);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  bool _allowsRepeat(ShortcutAction action) => switch (action) {
        ShortcutAction.seekBackward5 ||
        ShortcutAction.seekForward5 ||
        ShortcutAction.seekBackward30 ||
        ShortcutAction.seekForward30 ||
        ShortcutAction.volumeUp ||
        ShortcutAction.volumeDown =>
          true,
        _ => false,
      };

  bool _shouldHandle(ShortcutAction action) {
    final nav = context.read<NavigationProvider>();
    if (primaryFocusIsTextInput()) {
      return action == ShortcutAction.back;
    }
    if (Navigator.of(context).canPop()) return false;
    final launcher = context.read<AppSheetLauncher?>();
    if (launcher?.isShowing ?? false) {
      return action == ShortcutAction.back ||
          (action == ShortcutAction.removeFromQueue && nav.queueOpen) ||
          (action == ShortcutAction.collaboration &&
              launcher!.isShowingId(kPlaybackControlSheetId));
    }
    return switch (action) {
      ShortcutAction.back =>
        !nav.playerView || nav.hasSelectionLevel,
      // 歌曲信息/关于软件等工具页没有搜索框：不消费搜索快捷键。
      ShortcutAction.search => nav.toolPageTitle == null,
      ShortcutAction.seekBackward5 ||
      ShortcutAction.seekForward5 ||
      ShortcutAction.seekBackward30 ||
      ShortcutAction.seekForward30 =>
        nav.playerView,
      ShortcutAction.removeFromQueue => nav.queueOpen,
      _ => true,
    };
  }

  Future<void> _runAction(ShortcutAction action) async {
    if (!mounted) return;
    debugPrint('[shortcut] ${action.name}');
    final nav = context.read<NavigationProvider>();
    final player = context.read<PlayerProvider>();
    final control = readPlaybackControl(context);
    switch (action) {
      case ShortcutAction.playPause:
        unawaited(player.toggle());
      case ShortcutAction.previous:
        unawaited(player.prev());
      case ShortcutAction.next:
        unawaited(player.next());
      case ShortcutAction.seekBackward5:
        unawaited(_seekBy(player, const Duration(seconds: -5), control));
      case ShortcutAction.seekForward5:
        unawaited(_seekBy(player, const Duration(seconds: 5), control));
      case ShortcutAction.seekBackward30:
        unawaited(_seekBy(player, const Duration(seconds: -30), control));
      case ShortcutAction.seekForward30:
        unawaited(_seekBy(player, const Duration(seconds: 30), control));
      case ShortcutAction.volumeUp:
        player.nudgeAppVolume(5);
      case ShortcutAction.volumeDown:
        player.nudgeAppVolume(-5);
      case ShortcutAction.back:
        _handleBack(nav);
      case ShortcutAction.search:
        if (nav.inSettings) nav.closeSettings();
        if (nav.playerView) nav.closePlayer();
        // 关闭设置后若露出的是工具页（无搜索框），不要再挂焦点请求。
        if (nav.toolPageTitle != null) return;
        nav.requestSearchFocus();
      case ShortcutAction.sectionPlaylists:
        nav.select(NavSection.playlists);
      case ShortcutAction.sectionLiked:
        nav.select(NavSection.liked);
      case ShortcutAction.sectionSources:
        nav.select(NavSection.sources);
      case ShortcutAction.sectionSongs:
        nav.select(NavSection.songs);
      case ShortcutAction.sectionAlbums:
        nav.select(NavSection.albums);
      case ShortcutAction.sectionArtists:
        nav.select(NavSection.artists);
      case ShortcutAction.queue:
        if (nav.playerView) nav.closePlayer();
        toggleQueuePanel(context);
      case ShortcutAction.player:
        if (nav.playerView) {
          nav.closePlayer();
        } else {
          nav.openPlayer();
        }
      case ShortcutAction.collaboration:
        await togglePlaybackControlPanel(context);
      case ShortcutAction.cyclePlayMode:
        if (control != null) {
          final cur = control.isControllerView
              ? playModeFromName(control.displayPlayModeName)
              : player.mode;
          final next = PlayMode.values[(cur.index + 1) % PlayMode.values.length];
          unawaited(control.requestPlayMode(next.name).catchError((Object e) {
            logControlUiError('cycle-play-mode', e);
          }));
          AppToast.show('播放模式：${_playModeLabel(next)}', isError: false);
        } else {
          player.cycleMode();
          AppToast.show('播放模式：${_playModeLabel(player.mode)}', isError: false);
        }
      case ShortcutAction.toggleFavorite:
        _toggleFavorite(player, control);
      case ShortcutAction.toggleSidebar:
        nav.requestSidebarToggle();
      case ShortcutAction.openSettingsAppearance:
        nav.openSettings(SettingsItem.appearance);
      case ShortcutAction.openSettingsPlayback:
        nav.openSettings(SettingsItem.playback);
      case ShortcutAction.openSettingsSongs:
        nav.openSettings(SettingsItem.songs);
      case ShortcutAction.openSettingsStorage:
        nav.openSettings(SettingsItem.storage);
      case ShortcutAction.openSettingsNetwork:
        nav.openSettings(SettingsItem.network);
      case ShortcutAction.openSettingsSystem:
        nav.openSettings(SettingsItem.system);
      case ShortcutAction.sleepTimer:
        // 窗口可能已隐藏到托盘：先恢复窗口，否则弹窗开在看不见的地方。
        await DesktopTray.instance.showWindow();
        if (!mounted) return;
        await showSleepTimerDialog(context);
      case ShortcutAction.cycleTheme:
        final theme = context.read<ThemeProvider>();
        await theme.cycleMode();
        if (mounted) {
          AppToast.show('主题：${_themeModeLabel(theme.themeMode)}',
              isError: false);
        }
      case ShortcutAction.quit:
        await DesktopTray.instance.showWindow();
        if (!mounted) return;
        await confirmExitApp(context);
      case ShortcutAction.help:
        await DesktopTray.instance.showWindow();
        if (!mounted) return;
        await showShortcutHelpDialog(context);
      case ShortcutAction.removeFromQueue:
        await _removeFromQueue(player);
      case ShortcutAction.toggleDesktopLyrics:
        // 统一入口：内部处理「未启用时先要权限」，并给出 toast 反馈。
        await toggleDesktopLyrics();
    }
  }

  void _handleBack(NavigationProvider nav) {
    if (primaryFocusIsTextInput()) {
      FocusManager.instance.primaryFocus?.unfocus();
      _rootFocus.requestFocus();
      return;
    }
    final launcher = context.read<AppSheetLauncher?>();
    if (launcher?.isShowing ?? false) {
      launcher!.close();
      return;
    }
    if (nav.playerView && !nav.hasSelectionLevel) return;
    nav.backToPrevious(keepSearch: splitDetailActive(context));
  }

  Future<void> _seekBy(PlayerProvider player, Duration delta,
      PlaybackControlProvider? control) async {
    final controllerView = control?.isControllerView == true;
    var target =
        (controllerView ? control!.displayPosition : player.position) + delta;
    if (target < Duration.zero) target = Duration.zero;
    final duration =
        controllerView ? control!.displayDuration : player.duration;
    if (duration != null && target > duration) target = duration;
    await player.seek(target);
  }

  void _toggleFavorite(PlayerProvider player, PlaybackControlProvider? control) {
    final controllerView = control?.isControllerView == true;
    final song = controllerView ? control!.displaySong : player.current;
    if (song == null) {
      AppToast.show('没有正在播放的歌曲', isError: false);
      return;
    }
    final direct = context.read<DirectSourceManager>();
    if (controllerView &&
        direct.index.songByRef(song.sourceKey, song.sourceRef) == null) {
      AppToast.show('当前曲目不在本机曲库中', isError: false);
      return;
    }
    final favorite = direct.weight.isFavorite(song);
    unawaited(direct.setFavorite(song, !favorite));
    if (favorite) {
      unawaited(
          player.onAnchorSongRemoved(PlayerProvider.anchorForLiked(), song));
    }
    AppToast.show(!favorite ? '已加入喜欢' : '已取消喜欢', isError: false);
  }

  Future<void> _removeFromQueue(PlayerProvider player) async {
    final queue = player.queue;
    final index = player.currentIndex;
    if (queue.isEmpty || index < 0 || index >= queue.length) return;
    final target = queue[index];
    final boundUuid = player.syncPlaylistUuid;
    final playlists = context.read<PlaylistsProvider>();
    final boundPid = boundUuid == null
        ? null
        : playlists.store.index.playlistIdOfUuid(boundUuid);
    if (boundPid != null) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('从歌单移除'),
          content: const Text('确定从当前歌单中移除这首歌？'),
          actions: appDialogActions(
            c,
            confirmLabel: '移除',
            destructive: true,
            onCancel: () => Navigator.of(c).pop(false),
            onConfirm: () => Navigator.of(c).pop(true),
          ),
        ),
      );
      if (ok != true || !mounted) return;
      await playlists.removeSong(boundPid, target);
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('移除歌曲'),
        content: const Text('确定从队列中移除当前歌曲？'),
        actions: appDialogActions(
          c,
          confirmLabel: '移除',
          destructive: true,
          onCancel: () => Navigator.of(c).pop(false),
          onConfirm: () => Navigator.of(c).pop(true),
        ),
      ),
    );
    if (ok != true || !mounted) return;
    var current = -1;
    for (var i = 0; i < player.queue.length; i++) {
      if (identical(player.queue[i], target)) {
        current = i;
        break;
      }
    }
    if (current >= 0) player.removeAt(current);
  }

  static String _playModeLabel(PlayMode mode) => switch (mode) {
        PlayMode.sequence => '顺序播放',
        PlayMode.loopList => '列表循环',
        PlayMode.loopOne => '单曲循环',
        PlayMode.weighted => '随机播放',
      };

  static String _themeModeLabel(ThemeMode mode) => switch (mode) {
        ThemeMode.system => '跟随系统',
        ThemeMode.light => '浅色',
        ThemeMode.dark => '深色',
      };

  @override
  Widget build(BuildContext context) {
    return RootFocusKeeper(
      focusNode: _rootFocus,
      child: Focus(
        focusNode: _rootFocus,
        autofocus: true,
        canRequestFocus: true,
        skipTraversal: true,
        onKeyEvent: _handleKeyEvent,
        child: widget.child,
      ),
    );
  }
}
