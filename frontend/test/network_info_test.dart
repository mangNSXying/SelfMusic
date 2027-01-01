import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/utils/network_info.dart';

void main() {
  tearDown(() {
    NetworkInfo.debugInterfaceLoader = null;
    NetworkInfo.resetCache();
  });

  test('接口名分类：Wi-Fi / 有线 / 蜂窝 / 其他', () {
    for (final n in ['wlan0', 'wlp3s0', 'wlx00', 'Wi-Fi', 'WLAN', '无线网络连接']) {
      expect(NetworkInfo.classifyName(n), NetworkKind.wifi, reason: n);
    }
    for (final n in ['eth0', 'enp3s0', 'eno1', 'Ethernet 2', '以太网', 'bond0']) {
      expect(NetworkInfo.classifyName(n), NetworkKind.ethernet, reason: n);
    }
    for (final n in ['rmnet_data0', 'ccmni0', 'pdp_ip0', 'wwan0', '蜂窝网络']) {
      expect(NetworkInfo.classifyName(n), NetworkKind.cellular, reason: n);
    }
    expect(NetworkInfo.classifyName('foo0'), NetworkKind.other);
  });

  test('忽略回环 / VPN / 容器虚拟网卡', () {
    for (final n in [
      'lo',
      'lo0',
      'Loopback Pseudo-Interface 1',
      'tun0',
      'utun3',
      'wg0',
      'ppp0',
      'docker0',
      'veth123',
      'br-abc',
      'awdl0',
    ]) {
      expect(NetworkInfo.isIgnoredInterface(n), isTrue, reason: n);
    }
    expect(NetworkInfo.isIgnoredInterface('wlan0'), isFalse);
  });

  test('多接口归并：Wi-Fi/有线优先，只有蜂窝才算流量', () {
    expect(NetworkInfo.classifyInterfaces(['rmnet_data0', 'wlan0']),
        NetworkKind.wifi);
    expect(NetworkInfo.classifyInterfaces(['rmnet_data0', 'eth0']),
        NetworkKind.ethernet);
    expect(
        NetworkInfo.classifyInterfaces(['rmnet_data0']), NetworkKind.cellular);
    expect(NetworkInfo.classifyInterfaces(['tun0', 'lo']), NetworkKind.unknown);
    expect(NetworkInfo.classifyInterfaces(['foo0']), NetworkKind.other);
  });

  test('非流量判定：Wi-Fi/有线 true，蜂窝 false，unknown 按调用口径', () {
    expect(NetworkInfo.isUnmeteredKind(NetworkKind.wifi), isTrue);
    expect(NetworkInfo.isUnmeteredKind(NetworkKind.ethernet), isTrue);
    expect(NetworkInfo.isUnmeteredKind(NetworkKind.cellular), isFalse);
    expect(NetworkInfo.isUnmeteredKind(NetworkKind.unknown), isFalse);
    expect(NetworkInfo.isUnmeteredKind(NetworkKind.unknown, onUnknown: true),
        isTrue);
    expect(NetworkInfo.isUnmeteredKind(NetworkKind.other), isFalse);
    expect(NetworkInfo.isUnmeteredKind(NetworkKind.other, onUnknown: true),
        isTrue);
  });

  test('快照：过滤忽略接口、接口名与地址排序稳定，指纹与枚举顺序无关', () {
    final raw = [
      const NetworkInterfaceData(
          'wlan0', ['192.168.1.2', '10.0.0.1', '192.168.1.2']),
      const NetworkInterfaceData('lo', ['127.0.0.1']),
      const NetworkInterfaceData('rmnet_data0', ['10.20.0.5']),
      const NetworkInterfaceData('eth0', ['192.168.1.3']),
      const NetworkInterfaceData('tun0', ['10.8.0.1']),
    ];
    final snap = NetworkSnapshot.fromRaw(raw);

    expect(snap.probeFailed, isFalse);
    expect(snap.kind, NetworkKind.wifi);
    expect(
        snap.interfaces.map((e) => e.name), ['eth0', 'rmnet_data0', 'wlan0']);
    expect(snap.interfaces.map((e) => e.kind), [
      NetworkKind.ethernet,
      NetworkKind.cellular,
      NetworkKind.wifi,
    ]);
    expect(snap.interfaces.last.addresses, ['10.0.0.1', '192.168.1.2']);
    expect(
      snap.fingerprint,
      'wifi|v4:10.0.0.1,v4:192.168.1.2',
    );

    final reversed = NetworkSnapshot.fromRaw(raw.reversed.toList());
    expect(reversed.fingerprint, snap.fingerprint);
    expect(reversed.kind, snap.kind);
    expect(reversed.interfaces.map((e) => e.name),
        snap.interfaces.map((e) => e.name));
  });

  test('指纹区分 WiFi↔蜂窝、IP 变化、无接口 none 与探测失败 probe-failed', () {
    final wifi = NetworkSnapshot.fromRaw([
      const NetworkInterfaceData('wlan0', ['192.168.1.10']),
    ]);
    final cellular = NetworkSnapshot.fromRaw([
      const NetworkInterfaceData('rmnet_data0', ['10.20.30.40']),
    ]);
    final sameWifiNewIp = NetworkSnapshot.fromRaw([
      const NetworkInterfaceData('wlan0', ['192.168.1.99']),
    ]);
    expect(wifi.fingerprint, isNot(cellular.fingerprint));
    expect(wifi.fingerprint, isNot(sameWifiNewIp.fingerprint));
    expect(wifi.fingerprint, contains('wifi|v4:192.168.1.10'));
    expect(cellular.fingerprint, contains('cellular|v4:10.20.30.40'));

    final none = NetworkSnapshot.fromRaw(const []);
    expect(none.kind, NetworkKind.unknown);
    expect(none.fingerprint, 'none');
    expect(none.probeFailed, isFalse);
    expect(none.interfaces, isEmpty);

    final onlyIgnored = NetworkSnapshot.fromRaw([
      const NetworkInterfaceData('lo', ['127.0.0.1']),
    ]);
    expect(onlyIgnored.fingerprint, 'none');

    final failed = NetworkSnapshot.fromRaw(
      [
        const NetworkInterfaceData('wlan0', ['192.168.1.10'])
      ],
      probeFailed: true,
    );
    expect(failed.kind, NetworkKind.unknown);
    expect(failed.fingerprint, 'probe-failed');
    expect(failed.probeFailed, isTrue);
    expect(failed.interfaces, isEmpty);
  });

  test('IPv6 临时地址/次级接口闪断不改变稳定指纹，真实切网仍变化', () {
    const base = [
      NetworkInterfaceData('ancowlan0', [
        '172.17.1.1',
        '2409:8a55:2630:44be::ac11:101',
      ]),
      NetworkInterfaceData('wlan0', [
        '192.168.3.7',
        '2409:8a55:2630:4441:c789:696f:5bed:44a0',
        '2409:8a55:2630:4441:e05d:c3ff:fefb:73d0',
      ]),
      NetworkInterfaceData('wlan1', [
        '192.168.3.99',
        '2409:8a55:2630:4441:291f:962c:74:3608',
        '2409:8a55:2630:4441:e05d:c3ff:fe7b:73d0',
      ]),
    ];
    final a = NetworkSnapshot.fromRaw(base);
    expect(a.fingerprint,
        'wifi|v4:172.17.1.1,v4:192.168.3.7,v6:24098a5526304441/64,v6:24098a55263044be/64');

    // 日志中的典型噪声：wlan1 消失 + IPv6 临时地址后缀轮换 + link-local 出现。
    final b = NetworkSnapshot.fromRaw(const [
      NetworkInterfaceData('ancowlan0', [
        '172.17.1.1',
        '2409:8a55:2630:44be::ac11:101',
      ]),
      NetworkInterfaceData('wlan0', [
        '192.168.3.7',
        '2409:8a55:2630:4441:1111:2222:3333:4444',
        'fe80::1',
      ]),
    ]);
    expect(b.fingerprint, a.fingerprint);

    // 主接口（wlan0）IPv4 变化、跨网段或传输类型变化必须触发。
    final sameSubnetNewIp = NetworkSnapshot.fromRaw([
      const NetworkInterfaceData('wlan0', ['192.168.3.42']),
    ]);
    final otherSubnet = NetworkSnapshot.fromRaw([
      const NetworkInterfaceData('wlan0', ['192.168.4.42']),
    ]);
    expect(sameSubnetNewIp.fingerprint, contains('v4:192.168.3.42'));
    expect(sameSubnetNewIp.fingerprint, isNot(a.fingerprint));
    expect(otherSubnet.fingerprint, isNot(sameSubnetNewIp.fingerprint));
    final cellular = NetworkSnapshot.fromRaw([
      const NetworkInterfaceData('rmnet_data0', ['10.20.30.40']),
    ]);
    expect(cellular.fingerprint, isNot(a.fingerprint));
    expect(cellular.kind, NetworkKind.cellular);
  });

  test('snapshot()：TTL 缓存、bypassCache 强制探测、generation 与 changes 事件', () async {
    var raw = [
      const NetworkInterfaceData('wlan0', ['192.168.1.10'])
    ];
    var loaderCalls = 0;
    NetworkInfo.debugInterfaceLoader = () async {
      loaderCalls++;
      return raw;
    };
    NetworkInfo.resetCache();
    final events = <NetworkSnapshot>[];
    final sub = NetworkInfo.changes.listen(events.add);
    addTearDown(sub.cancel);

    final s1 = await NetworkInfo.snapshot();
    await Future<void>.delayed(Duration.zero);
    expect(s1.kind, NetworkKind.wifi);
    expect(loaderCalls, 1);
    expect(NetworkInfo.generation, 1);
    expect(NetworkInfo.lastFingerprint, s1.fingerprint);
    expect(events.map((e) => e.fingerprint), [s1.fingerprint]);

    // TTL 内复用缓存，不再枚举接口。
    final s2 = await NetworkInfo.snapshot();
    expect(s2.fingerprint, s1.fingerprint);
    expect(loaderCalls, 1);
    expect(NetworkInfo.generation, 1);

    // 网络切到蜂窝：不绕缓存仍拿旧快照，bypassCache 才更新并广播。
    raw = [
      const NetworkInterfaceData('rmnet_data0', ['10.20.30.40'])
    ];
    final cached = await NetworkInfo.snapshot();
    expect(cached.fingerprint, s1.fingerprint);
    expect(loaderCalls, 1);

    final s3 = await NetworkInfo.snapshot(bypassCache: true);
    await Future<void>.delayed(Duration.zero);
    expect(s3.kind, NetworkKind.cellular);
    expect(loaderCalls, 2);
    expect(NetworkInfo.generation, 2);
    expect(NetworkInfo.lastFingerprint, s3.fingerprint);
    expect(events.map((e) => e.fingerprint), [s1.fingerprint, s3.fingerprint]);

    // 新快照写回缓存。
    final s4 = await NetworkInfo.snapshot();
    expect(s4.fingerprint, s3.fingerprint);
    expect(loaderCalls, 2);
    expect(NetworkInfo.generation, 2);
  });

  test('snapshot()：探测抛错落为 probe-failed，并只让较新并发探测结果落地', () async {
    NetworkInfo.debugInterfaceLoader =
        () async => throw const SocketException('enumeration failed');
    NetworkInfo.resetCache();
    final failed = await NetworkInfo.snapshot();
    expect(failed.probeFailed, isTrue);
    expect(failed.fingerprint, 'probe-failed');
    expect(failed.kind, NetworkKind.unknown);
    expect(NetworkInfo.lastFingerprint, 'probe-failed');

    // 先发起的慢探测晚于后发起的新探测返回：旧结果不得覆盖新快照。
    NetworkInfo.resetCache();
    final c1 = Completer<List<NetworkInterfaceData>>();
    final c2 = Completer<List<NetworkInterfaceData>>();
    var n = 0;
    NetworkInfo.debugInterfaceLoader = () {
      n++;
      return n == 1 ? c1.future : c2.future;
    };
    final f1 = NetworkInfo.snapshot(bypassCache: true);
    final f2 = NetworkInfo.snapshot(bypassCache: true);
    c2.complete([
      const NetworkInterfaceData('rmnet_data0', ['10.0.0.2'])
    ]);
    final s2 = await f2;
    final gen = NetworkInfo.generation;
    c1.complete([
      const NetworkInterfaceData('wlan0', ['192.168.1.2'])
    ]);
    final s1 = await f1;

    expect(s1.kind, NetworkKind.wifi);
    expect(s2.kind, NetworkKind.cellular);
    expect(NetworkInfo.lastFingerprint, s2.fingerprint);
    expect(NetworkInfo.generation, gen);
    expect((await NetworkInfo.snapshot()).fingerprint, s2.fingerprint);
  });
}
