import '../../widgets/app_toast.dart';
import 'lyrics_controller.dart';

/// 播放页桌面歌词按钮的三态：隐藏 → 显示 → 锁定 → 隐藏。
enum DesktopLyricsButtonState { hidden, visible, locked }

DesktopLyricsButtonState desktopLyricsButtonState(
  DesktopLyricsController lyrics,
) {
  // 可见意图为 false（如鸿蒙系统侧把歌词隐藏/旧版回声残留）也算隐藏态，
  // 否则按钮仍显示已开启、点击只会进锁定态，用户无法一键重新开启。
  if (!lyrics.enabled || !lyrics.visible) {
    return DesktopLyricsButtonState.hidden;
  }
  return lyrics.locked
      ? DesktopLyricsButtonState.locked
      : DesktopLyricsButtonState.visible;
}

/// 三态循环：隐藏 → 显示（未锁定）→ 锁定（点击穿透）→ 隐藏。
///
/// 「隐藏」= 关闭桌面歌词；「锁定」= 保持显示但整窗点击穿透、不可拖动。
/// 权限只在「隐藏 → 显示」这一步需要，失败时保持隐藏并提示。
Future<DesktopLyricsButtonState?> cycleDesktopLyrics(
    {bool notify = true}) async {
  final lyrics = DesktopLyricsController.instance;
  if (!lyrics.isSupported) return null;

  final state = desktopLyricsButtonState(lyrics);
  switch (state) {
    case DesktopLyricsButtonState.hidden:
      final granted = await lyrics.ensurePermission();
      if (!granted) {
        if (notify) {
          AppToast.show('未获得悬浮窗权限，无法显示桌面歌词', isError: true);
        }
        return null;
      }
      // 上次锁定状态可能残留，进入「显示」态时先解锁，保证可拖动/可点。
      if (lyrics.locked) await lyrics.setLocked(false);
      await lyrics.setEnabled(true);
      if (notify) AppToast.show('桌面歌词已显示', isError: false);

    case DesktopLyricsButtonState.visible:
      await lyrics.setLocked(true);
      if (notify) {
        // 点击穿透是自绘端的锁定语义；系统组件（鸿蒙）由系统呈现锁定态。
        final hint = lyrics.isSelfDrawn ? '点击穿透，可在设置中解锁' : '可在设置中解锁';
        AppToast.show('桌面歌词已锁定（$hint）', isError: false);
      }

    case DesktopLyricsButtonState.locked:
      await lyrics.setEnabled(false);
      // 隐藏时顺手清掉锁定，下一次「显示」直接回到可交互态。
      if (lyrics.locked) await lyrics.setLocked(false);
      if (notify) AppToast.show('桌面歌词已隐藏', isError: false);
  }
  return desktopLyricsButtonState(lyrics);
}

/// 桌面歌词开关的统一入口（播放页按钮 / 托盘菜单 / 全局快捷键共用）。
///
/// 三处曾各写一遍「确保权限 → setEnabled」，逻辑容易漂移：任意一处忘记
/// 处理权限，Android 上就会出现「点了没反应但没提示」。这里收口一份。
///
/// 调用方若需要自己提示（如托盘不弹 toast），传 [notify] = false。
///
/// 返回切换后的启用态；平台不支持或权限被拒时返回 null。
Future<bool?> toggleDesktopLyrics({bool notify = true}) async {
  final lyrics = DesktopLyricsController.instance;
  if (!lyrics.isSupported) return null;

  // 以「启用且可见」判定当前是否已打开：被系统侧隐藏时也视为未打开，
  // 再次切换走开启分支并恢复可见意图。
  final active = lyrics.enabled && lyrics.visible;
  // 仅在「打开」时需要权限：Android 的 SYSTEM_ALERT_WINDOW 首次要走系统
  // 设置页；关闭不需要任何权限。
  if (!active) {
    final granted = await lyrics.ensurePermission();
    if (!granted) {
      if (notify) {
        AppToast.show('未获得悬浮窗权限，无法显示桌面歌词', isError: true);
      }
      return null;
    }
  }

  await lyrics.setEnabled(!active);
  final enabled = lyrics.enabled && lyrics.visible;
  if (notify) {
    AppToast.show(enabled ? '桌面歌词已开启' : '桌面歌词已关闭', isError: false);
  }
  return enabled;
}
