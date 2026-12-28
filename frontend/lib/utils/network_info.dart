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
/// 指纹变化覆盖：
/// - WiFi ↔ 蜂窝/有线 切换（接口名与类型变化）；
/// - 同一接口下 IP 变化（地址变化）；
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
    final kind =
        NetworkInfo.classifyInterfaces(entries.map((e) => e.name));
    final fingerprint = entries.isEmpty
        ? 'none'
        : entries
            .map((e) => '${e.name}|${e.kind.name}|${e.addresses.join(',')}')
            .join('|');
    return NetworkSnapshot(
      kind: kind,
      interfaces: List.unmodifiable(entries),
      probeFailed: false,
      fingerprint: fingerprint,
    );
  }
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
      final raw = loader != null
          ? await loader()
          : await _loadSystemInterfaces();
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
