import 'dart:io';

/// 当前网络类型（「Wi-Fi」在业务语义里统一指**非流量网络**：Wi-Fi 或有线）。
enum NetworkKind { wifi, ethernet, cellular, other, unknown }

/// 零依赖网络探测：唯一 WiFi/非流量判定入口。
///
/// 只关心「当前是否在非流量网络」：Wi-Fi 或有线都算，蜂窝流量不算。
/// 不引入 connectivity_plus；按接口快照统一分类，并带 2 秒缓存与单飞，
/// 避免播放装载/扫描/备用判断重复枚举网卡。
class NetworkInfo {
  const NetworkInfo._();

  static const Duration cacheTtl = Duration(seconds: 2);
  static DateTime? _cachedAt;
  static NetworkKind? _cached;
  static Future<NetworkKind>? _inflight;

  /// 测试用：清掉探测缓存。
  static void resetCache() {
    _cachedAt = null;
    _cached = null;
    _inflight = null;
  }

  /// 探测当前网络类型（单次接口快照，TTL 内复用）。
  static Future<NetworkKind> detect({bool bypassCache = false}) async {
    final now = DateTime.now();
    if (!bypassCache &&
        _cached != null &&
        _cachedAt != null &&
        now.difference(_cachedAt!) < cacheTtl) {
      return _cached!;
    }
    final inflight = _inflight;
    if (inflight != null) return inflight;
    final f = _detectFresh();
    _inflight = f;
    try {
      final kind = await f;
      _cached = kind;
      _cachedAt = DateTime.now();
      return kind;
    } finally {
      if (identical(_inflight, f)) _inflight = null;
    }
  }

  static Future<NetworkKind> _detectFresh() async {
    try {
      final ifaces = await NetworkInterface.list();
      return classifyInterfaces(ifaces.map((i) => i.name));
    } catch (_) {
      return NetworkKind.unknown;
    }
  }

  /// 当前是否在非流量网络（Wi-Fi 或有线）。
  ///
  /// [onUnknown] 决定探测失败/无法识别时的口径：
  /// - 扫描门控、转码「移动数据时开启」传 true（监控保守：不锁扫描、不误开转码）；
  /// - 备用源「非流量时」传 false（无法确认时跳过，避免流量）。
  static Future<bool> isUnmetered({bool onUnknown = false}) async {
    final kind = await detect();
    return isUnmeteredKind(kind, onUnknown: onUnknown);
  }

  /// 纯函数策略（供测试）：kind + unknown 口径 → 是否非流量。
  static bool isUnmeteredKind(NetworkKind kind, {bool onUnknown = false}) {
    if (kind == NetworkKind.wifi || kind == NetworkKind.ethernet) return true;
    if (kind == NetworkKind.cellular) return false;
    return onUnknown;
  }

  /// 名称判定（公开供单测）：Wi-Fi 或常见有线局域网接口。
  static bool looksLikeWifiOrWired(String name) {
    final k = classifyName(name);
    return k == NetworkKind.wifi || k == NetworkKind.ethernet;
  }

  /// 多接口归并：有 WiFi/有线即非流量；只有蜂窝才是流量；其余归 unknown/other。
  static NetworkKind classifyInterfaces(Iterable<String> names) {
    var hasWifi = false;
    var hasWired = false;
    var hasCell = false;
    var hasOther = false;
    for (final raw in names) {
      if (isIgnoredInterface(raw)) continue;
      final k = classifyName(raw);
      switch (k) {
        case NetworkKind.wifi:
          hasWifi = true;
        case NetworkKind.ethernet:
          hasWired = true;
        case NetworkKind.cellular:
          hasCell = true;
        case NetworkKind.other:
          hasOther = true;
        case NetworkKind.unknown:
          break;
      }
    }
    if (hasWifi) return NetworkKind.wifi;
    if (hasWired) return NetworkKind.ethernet;
    if (hasCell) return NetworkKind.cellular;
    if (hasOther) return NetworkKind.other;
    return NetworkKind.unknown;
  }

  /// 单个接口名分类（不处理忽略规则，调用方先判 [isIgnoredInterface]）。
  static NetworkKind classifyName(String name) {
    final n = name.toLowerCase().trim();
    if (n.isEmpty) return NetworkKind.unknown;
    if (_isCellular(n)) return NetworkKind.cellular;
    if (_isWifi(n)) return NetworkKind.wifi;
    if (_isWired(n)) return NetworkKind.ethernet;
    return NetworkKind.other;
  }

  /// 回环 / VPN / 容器虚拟网卡：不参与网络类型判定。
  static bool isIgnoredInterface(String name) {
    final n = name.toLowerCase().trim();
    if (n.isEmpty) return true;
    if (n == 'lo' ||
        n.startsWith('lo') && n.length <= 3 ||
        n.contains('loopback')) {
      return true;
    }
    for (final p in const [
      'tun',
      'tap',
      'utun',
      'wg',
      'ppp',
      'ipsec',
      'docker',
      'veth',
      'virbr',
      'vmnet',
      'bridge',
      'br-',
      'awdl',
      'llw',
      'anpi',
      'zt',
      'tailscale',
    ]) {
      if (n.startsWith(p)) return true;
    }
    return false;
  }

  static bool _isCellular(String n) =>
      n.contains('rmnet') ||
      n.contains('ccmni') ||
      n.contains('pdp_ip') ||
      n.contains('wwan') ||
      n.contains('modem') ||
      n.contains('cellular') ||
      n.contains('mobile broadband') ||
      n.contains('蜂窝') ||
      n.contains('移动网络');

  static bool _isWifi(String n) =>
      n.startsWith('wl') ||
      n.contains('wlan') ||
      n.contains('wifi') ||
      n.contains('wi-fi') ||
      n.contains('wireless') ||
      n.contains('无线');

  static bool _isWired(String n) =>
      n.startsWith('eth') ||
      n.startsWith('en') ||
      n.startsWith('em') ||
      n.startsWith('lan') ||
      n.startsWith('bond') ||
      n.contains('ethernet') ||
      n.contains('以太网') ||
      n.contains('本地连接') ||
      n.contains('wired');
}
