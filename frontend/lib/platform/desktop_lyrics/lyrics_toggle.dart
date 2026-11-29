import '../../widgets/app_toast.dart';
import 'lyrics_controller.dart';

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

  // 仅在「打开」时需要权限：Android 的 SYSTEM_ALERT_WINDOW 首次要走系统
  // 设置页；关闭不需要任何权限。
  if (!lyrics.enabled) {
    final granted = await lyrics.ensurePermission();
    if (!granted) {
      if (notify) {
        AppToast.show('未获得悬浮窗权限，无法显示桌面歌词', isError: true);
      }
      return null;
    }
  }

  await lyrics.setEnabled(!lyrics.enabled);
  final enabled = lyrics.enabled;
  if (notify) {
    AppToast.show(enabled ? '桌面歌词已开启' : '桌面歌词已关闭', isError: false);
  }
  return enabled;
}
