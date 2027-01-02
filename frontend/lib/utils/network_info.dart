import 'dart:async';
import 'dart:io';

/// 当前网络类型（「Wi-Fi」在业务语义里统一指**非流量网络**：Wi-Fi 或有线）。
enum NetworkKind { wifi, ethernet, cellular, other, unknown }

/// 一次接口枚举的原始数据（name + 地址列表）。
///
/// 用轻量数据类而不是直接暴露 `dart:io` 的 `NetworkInterface`，测试可以注入
/// 假快照，无需真的改动机器网卡。
class NetworkInterfaceData {
  final String name;
  final List<String> addresses;

  const NetworkInterfaceData(this.name, this.addresses);
}

/// 参与指纹计算的单个接口快照（已过滤忽略接口、地址已排序去重）。
class NetworkInterfaceInfo {
  final String name;
  final List<String> addresses;
  final NetworkKind kind;

  const NetworkInterfaceInfo({
    required this.name,
    required this.addresses,
    required this.kind,
  });
}

/// 一次性网络接口快照：接口名 + 地址 + 分类，以及稳定排序后的指纹。
///
/// 指纹表达「当前实际使用的网络身份」，而不是接口明细列表：
/// - 传输类型变化（WiFi ↔ 蜂窝/有线）一定变化；
/// - 同一 IPv4 子网只取排序最靠前接口（主接口）的地址，次级接口（如 wlan1）
///   短暂出现/消失、同网段多接口不改变指纹；主接口 IPv4 变化仍会变化；
/// - IPv6 按 /64 前缀参与计算并去重，忽略临时地址后缀与 link-local；
/// - 无可用接口 / 枚举失败（分别落为 `none` / `probe-failed`）。
class NetworkSnapshot {
  final NetworkKind kind;
  final List<NetworkInterfaceInfo> interfaces;
  final bool probeFailed;

  /// 稳定指纹：接口按名字排序、地址按字符串排序，结果与枚举顺序无关。
  final String fingerprint;

  const NetworkSnapshot({
    required this.kind,
    required this.interfaces,
    required this.probeFailed,
    required this.fingerprint,
  });

  factory NetworkSnapshot.fromRaw(List<NetworkInterfaceData> raw,
      {bool probeFailed = false}) {
    if (probeFailed) {
      return const NetworkSnapshot(
        kind: NetworkKind.unknown,
        interfaces: [],
        probeFailed: true,
        fingerprint: 'probe-failed',
      );
    }
    final entries = <NetworkInterfaceInfo>[];
    for (final d in raw) {
      final name = d.name.trim();
      if (NetworkInfo.isIgnoredInterface(name)) continue;
      final addrs = <String>{
        for (final a in d.addresses)
          if (a.trim().isNotEmpty) a.trim(),
      }.toList()
        ..sort();
      entries.add(NetworkInterfaceInfo(
        name: name,
        addresses: List.unmodifiable(addrs),
        kind: NetworkInfo.classifyName(name),
      ));
    }
    entries.sort((a, b) {
      final c = a.name.toLowerCase().compareTo(b.name.toLowerCase());
      if (c != 0) return c;
      return a.name.compareTo(b.name);
    });
    final kind = NetworkInfo.classifyInterfaces(entries.map((e) => e.name));
    final tokens = <String>{};
    if (entries.isNotEmpty) {
      // 只取占主导地位的传输类型：WiFi 在线时蜂窝/次级接口的地址变化与
      // 当前媒体连接无关，不能触发切网重载。
      // IPv4 按 /24 子网分组，每个子网只取主接口（接口名排序最靠前）的地址，
      // 避免同网段次级接口闪断；IPv6 仅保留 /64 前缀（去重）以忽略临时后缀。
      final v4BySubnet = <String, Map<String, Set<String>>>{};
      final v6Prefixes = <String>{};
      final rawTokens = <String>{};
      for (final e in entries) {
        if (e.kind != kind) continue;
        for (final a in e.addresses) {
          final info = _networkAddressInfo(a);
          if (info == null) continue;
          switch (info.family) {
            case _AddressFamily.v4:
              v4BySubnet
                  .putIfAbsent(info.subnet, () => {})
                  .putIfAbsent(e.name, () => {})
                  .add(info.token);
            case _AddressFamily.v6:
              v6Prefixes.add(info.token);
            case _AddressFamily.raw:
              rawTokens.add(info.token);
          }
        }
      }
      for (final subnet in v4BySubnet.keys.toList()..sort()) {
        final byInterface = v4BySubnet[subnet]!;
        final names = byInterface.keys.toList()
          ..sort((a, b) {
            final c = a.toLowerCase().compareTo(b.toLowerCase());
            return c != 0 ? c : a.compareTo(b);
          });
        final chosen = byInterface[names.first]!.toList()..sort();
        for (final addr in chosen) {
          tokens.add('v4:$addr');
        }
      }
      for (final prefix in v6Prefixes) {
        tokens.add('v6:$prefix/64');
      }
      tokens.addAll(rawTokens);
    }
    final sortedTokens = tokens.toList()..sort();
    final fingerprint =
        entries.isEmpty ? 'none' : '${kind.name}|${sortedTokens.join(',')}';
    return NetworkSnapshot(
      kind: kind,
      interfaces: List.unmodifiable(entries),
      probeFailed: false,
      fingerprint: fingerprint,
    );
  }
}

enum _AddressFamily { v4, v6, raw }

class _NetworkAddressInfo {
  const _NetworkAddressInfo(this.family, this.subnet, this.token);

  final _AddressFamily family;

  /// IPv4 /24 子网标识；IPv6/raw 不使用。
  final String subnet;

  /// 归一化后的地址/前缀标识。
  final String token;
}

/// 把单个地址归一为稳定网络身份：
/// - IPv4 保留精确地址（主接口换 IP 必须触发切网），子网用于挑选主接口；
/// - IPv6 取 /64 前缀，忽略 link-local、回环、未指定与组播地址；
/// - 非法地址降级为原始字符串（保持大小写归一），避免悄悄丢失信息。
_NetworkAddressInfo? _networkAddressInfo(String raw) {
  var addr = raw.trim();
  if (addr.isEmpty) return null;
  final zone = addr.indexOf('%');
  if (zone >= 0) addr = addr.substring(0, zone);
  final parsed = InternetAddress.tryParse(addr);
  if (parsed == null) {
    return _NetworkAddressInfo(
        _AddressFamily.raw, '', 'raw:${addr.toLowerCase()}');
  }
  final bytes = parsed.rawAddress;
  if (parsed.type == InternetAddressType.IPv4 && bytes.length == 4) {
    // 回环/未指定地址没有网络切换语义。
    if (bytes[0] == 127 ||
        (bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 0 && bytes[3] == 0)) {
      return null;
    }
    final ip = '${bytes[0]}.${bytes[1]}.${bytes[2]}.${bytes[3]}';
    return _NetworkAddressInfo(
        _AddressFamily.v4, '${bytes[0]}.${bytes[1]}.${bytes[2]}', ip);
  }
  if (parsed.type == InternetAddressType.IPv6 && bytes.length == 16) {
    final allZeroPrefix = bytes.sublist(0, 15).every((b) => b == 0);
    // ::（未指定）与 ::1（回环）。
    if (allZeroPrefix && (bytes[15] == 0 || bytes[15] == 1)) return null;
    // fe80::/10 link-local。
    if (bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80) return null;
    // ff00::/8 multicast。
    if (bytes[0] == 0xff) return null;
    final prefix = bytes
        .sublist(0, 8)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    return _NetworkAddressInfo(_AddressFamily.v6, '', prefix);
  }
  return _NetworkAddressInfo(
      _AddressFamily.raw, '', 'raw:${addr.toLowerCase()}');
}

/// 零依赖网络探测：唯一 WiFi/非流量判定入口。
///
/// 只关心「当前是否在非流量网络」：Wi-Fi 或有线都算，蜂窝流量不算。
/// 不引入 connectivity_plus；按接口快照统一分类，并带 2 秒缓存与单飞，
/// 避免播放装载/扫描/备用判断重复枚举网卡。
///
/// 除类型判断外，还提供 [snapshot]（接口名+地址+类型 + 稳定指纹）与
/// [generation]/[changes] 变化信号，供播放器在切网（WiFi→蜂窝、IP 变化）
/// 时识别旧连接已失效。
class NetworkInfo {
  const NetworkInfo._();

  static const Duration cacheTtl = Duration(seconds: 2);
  static DateTime? _cachedAt;
  static NetworkSnapshot? _cachedSnapshot;
  static Future<NetworkSnapshot>? _inflight;
  static int _probeSeq = 0;
  static int _appliedSeq = 0;
  static int _resetEpoch = 0;

  static int _generation = 0;
  static String? _lastFingerprint;
  static final StreamController<NetworkSnapshot> _changes =
      StreamController<NetworkSnapshot>.broadcast();

  /// 测试用：替换底层接口枚举（返回空列表模拟无接口，抛错模拟枚举失败）。
  static Future<List<NetworkInterfaceData>> Function()? debugInterfaceLoader;

  /// 当前快照代次：每次观测到新指纹（含首次成功探测）递增。
  static int get generation => _generation;

  /// 最近一次观测到的指纹；尚未探测过时为 null。
  static String? get lastFingerprint => _lastFingerprint;

  /// 指纹发生变化时广播新快照（首次探测也会广播一次）。
  static Stream<NetworkSnapshot> get changes => _changes.stream;

  /// 测试用：清掉探测缓存与代次/指纹状态。
  static void resetCache() {
    _resetEpoch++;
    _cachedAt = null;
    _cachedSnapshot = null;
    _inflight = null;
    _probeSeq = 0;
    _appliedSeq = 0;
    _generation = 0;
    _lastFingerprint = null;
  }

  /// 探测当前网络类型（单次接口快照，TTL 内复用）。
  static Future<NetworkKind> detect({bool bypassCache = false}) async {
    final snap = await snapshot(bypassCache: bypassCache);
    return snap.kind;
  }

  /// 取接口快照（TTL 内复用；[bypassCache] 强制新探测，用于断网恢复边沿）。
  static Future<NetworkSnapshot> snapshot({bool bypassCache = false}) {
    final now = DateTime.now();
    if (!bypassCache &&
        _cachedSnapshot != null &&
        _cachedAt != null &&
        now.difference(_cachedAt!) < cacheTtl) {
      return Future<NetworkSnapshot>.value(_cachedSnapshot!);
    }
    final inflight = _inflight;
    if (inflight != null && !bypassCache) return inflight;
    final seq = ++_probeSeq;
    final epoch = _resetEpoch;
    late final Future<NetworkSnapshot> f;
    f = _snapshotFresh().then((snap) {
      // 并发探测时只让更新的结果落地，避免旧探测覆盖新网络状态；
      // resetCache 之后旧探测直接丢弃。
      if (epoch == _resetEpoch && seq >= _appliedSeq) {
        _appliedSeq = seq;
        _cachedSnapshot = snap;
        _cachedAt = DateTime.now();
        if (_lastFingerprint != snap.fingerprint) {
          _lastFingerprint = snap.fingerprint;
          _generation++;
          _changes.add(snap);
        }
      }
      return snap;
    }).whenComplete(() {
      if (identical(_inflight, f)) _inflight = null;
    });
    _inflight = f;
    return f;
  }

  static Future<NetworkSnapshot> _snapshotFresh() async {
    final loader = debugInterfaceLoader;
    try {
      final raw =
          loader != null ? await loader() : await _loadSystemInterfaces();
      return NetworkSnapshot.fromRaw(raw);
    } catch (_) {
      return NetworkSnapshot.fromRaw(const [], probeFailed: true);
    }
  }

  static Future<List<NetworkInterfaceData>> _loadSystemInterfaces() async {
    final list = await NetworkInterface.list();
    return [
      for (final i in list)
        NetworkInterfaceData(
          i.name,
          [for (final a in i.addresses) a.address],
        ),
    ];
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
