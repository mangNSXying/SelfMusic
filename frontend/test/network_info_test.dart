import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/utils/network_info.dart';

void main() {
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
    expect(
        NetworkInfo.classifyInterfaces(['rmnet_data0', 'wlan0']),
        NetworkKind.wifi);
    expect(
        NetworkInfo.classifyInterfaces(['rmnet_data0', 'eth0']),
        NetworkKind.ethernet);
    expect(NetworkInfo.classifyInterfaces(['rmnet_data0']),
        NetworkKind.cellular);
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
}
