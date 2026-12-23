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

  /// 备用源「WiFi 时」：Wi-Fi 与有线网卡都算满足；探测失败返回 false（跳过）。
  static Future<bool> isOnWifiOrWired() async {
    try {
      final ifaces = await NetworkInterface.list();
      return ifaces.any((i) => looksLikeWifiOrWired(i.name));
    } catch (_) {
      return false;
    }
  }

  /// 名称判定（公开供单测）：Wi-Fi 或常见有线局域网接口。
  static bool looksLikeWifiOrWired(String name) =>
      _looksLikeWifi(name) || _looksLikeWired(name);

  static bool _looksLikeWired(String name) {
    final n = name.toLowerCase();
    // Windows "Ethernet ..."/“以太网”、Linux eth*/eno*/ens*/enp*/em*、
    // macOS en*（en0 同时命中 WiFi）、常见 lan*。
    return n.startsWith('eth') ||
        n.startsWith('en') ||
        n.startsWith('em') ||
        n.contains('ethernet') ||
        n.contains('以太网') ||
        n.startsWith('lan');
  }
}
