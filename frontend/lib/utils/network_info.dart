import 'dart:io';

/// 零依赖网络探测（best-effort），供「非 Wi-Fi 时开启」这类按网络计费的
/// 开关使用。不引入 connectivity_plus：只关心「当前是否有 Wi-Fi 网卡」。
class NetworkInfo {
  const NetworkInfo._();

  /// 当前是否在 Wi-Fi（存在 wlan/wifi/wl* 网卡即认为在 Wi-Fi）。
  ///
  /// 探测失败按「在 Wi-Fi」处理：宁可保守不启用按流量计费的链路，也不要
  /// 在探测异常时误开。
  static Future<bool> isOnWifi() async {
    try {
      final ifaces =
          await NetworkInterface.list(type: InternetAddressType.IPv4);
      return ifaces.any((i) => _looksLikeWifi(i.name));
    } catch (_) {
      return true;
    }
  }

  static bool _looksLikeWifi(String name) {
    final n = name.toLowerCase();
    // Android/鸿蒙 wlan0、Windows "Wi-Fi"/"WLAN"、Linux wlp3s0/wlx*、iOS en0。
    return n.startsWith('wl') ||
        n.contains('wlan') ||
        n.contains('wifi') ||
        n.contains('wi-fi') ||
        n == 'en0';
  }
}
