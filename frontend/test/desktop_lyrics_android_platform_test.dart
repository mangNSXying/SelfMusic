import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/services.dart';
import 'package:flutter_overlay_window/flutter_overlay_window.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/platform/desktop_lyrics/android_lyrics_platform.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_frame.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_style.dart';

/// Android 悬浮歌词与插件通道之间的接线契约。
///
/// 这些断言锁住三个曾导致「歌词不显示 / 再次打开消失 / 暂停仍挡触摸」的
/// 回归点：首帧要在 show 之后补发、每次显示递增会话号、暂停要收起原生窗口。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('x-slayer/overlay_channel');
  const messenger = BasicMessageChannel<Object?>(
    'x-slayer/overlay_messenger',
    JSONMessageCodec(),
  );
  final messengerBinding =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<MethodCall> methodCalls;
  late List<Map<String, Object?>> shared;

  setUp(() {
    methodCalls = [];
    shared = [];
    messengerBinding.setMockMethodCallHandler(channel, (call) async {
      methodCalls.add(call);
      switch (call.method) {
        case 'setOverlayVisible':
          return true;
        default:
          return null;
      }
    });
    messengerBinding.setMockDecodedMessageHandler<Object?>(
      messenger,
      (message) async {
        if (message is Map) {
          shared.add(Map<String, Object?>.from(message));
        }
        return message;
      },
    );
  });

  tearDown(() {
    messengerBinding.setMockMethodCallHandler(channel, null);
    messengerBinding.setMockDecodedMessageHandler<Object?>(messenger, null);
  });

  AndroidLyricsPlatform makePlatform() => AndroidLyricsPlatform();
  const style = LyricsStyle();
  const frameA = LyricsFrame(current: '第一句');
  const frameB = LyricsFrame(current: '第二句');

  test('记住的拖动位置作为下次 showOverlay 的 startPosition', () async {
    final platform = makePlatform();
    await platform.setInitialPosition(120, 240);
    await platform.apply(
      enabled: true,
      visible: true,
      locked: false,
      style: style,
    );
    final show = methodCalls.firstWhere((c) => c.method == 'showOverlay');
    expect(
      (show.arguments as Map)['startPosition'],
      {'x': 120, 'y': 240},
    );
  });

  test('拖动位置事件立即用于本进程下一次 showOverlay（切换开关不跳位）', () async {
    final platform = makePlatform();
    final sub = platform.events.listen((_) {});
    addTearDown(sub.cancel);

    await platform.apply(
      enabled: true,
      visible: true,
      locked: false,
      style: style,
    );
    // 模拟原生拖动结束事件（悬浮层 → 主引擎）。
    await messengerBinding.handlePlatformMessage(
      'x-slayer/overlay_messenger',
      const JSONMessageCodec().encodeMessage({
        'type': 'position',
        'x': 111.0,
        'y': 222.0,
        'width': 300.0,
      }),
      (_) {},
    );
    await Future<void>.delayed(Duration.zero);
    methodCalls.clear();

    // 关闭再开启：不能还拿启动时/默认的旧坐标。
    await platform.apply(
      enabled: false,
      visible: false,
      locked: false,
      style: style,
    );
    await platform.apply(
      enabled: true,
      visible: true,
      locked: false,
      style: style,
    );
    final show = methodCalls.lastWhere((c) => c.method == 'showOverlay');
    expect((show.arguments as Map)['startPosition'], {'x': 111, 'y': 222});
  });

  test('首次开启：show 之前到达的首帧在 style 之后补发', () async {
    final platform = makePlatform();

    // 控制器 setEnabled(true) 的顺序：先推帧，再 apply。
    await platform.renderFrame(frameA);
    expect(shared, isEmpty);

    await platform.apply(
      enabled: true,
      visible: true,
      locked: false,
      style: style,
    );

    final show = methodCalls.firstWhere((c) => c.method == 'showOverlay');
    final dpr = PlatformDispatcher.instance.views.first.devicePixelRatio;
    expect(
      (show.arguments as Map)['height'],
      (190 * dpr).round(),
      reason: 'showOverlay 的 height 被插件当物理像素用',
    );
    expect(
      (show.arguments as Map)['flag'],
      OverlayFlag.defaultFlag.name,
      reason: '交互态必须用不抢焦点的 defaultFlag',
    );
    expect(
      (show.arguments as Map)['startPosition'],
      {'x': 0, 'y': 96},
      reason: '离屏底偏移交给原生窗口 y，窗口高度只包内容',
    );

    expect(shared.map((m) => m['type']).toList(), ['style', 'frame']);
    expect(shared.first['session'], 1);
    expect(shared.last['current'], '第一句');

    // 显示后新帧直接下发，不再排队。
    await platform.renderFrame(frameB);
    expect(shared.map((m) => m['current']).toList(), [null, '第一句', '第二句']);
  });

  test('关闭后再次开启：会话号递增，新首帧照常补发', () async {
    final platform = makePlatform();
    await platform.apply(
      enabled: true,
      visible: true,
      locked: false,
      style: style,
    );
    await platform.apply(
      enabled: false,
      visible: false,
      locked: false,
      style: style,
    );
    shared.clear();

    await platform.renderFrame(frameB);
    await platform.apply(
      enabled: true,
      visible: true,
      locked: false,
      style: style,
    );

    expect(shared.map((m) => m['type']).toList(), ['style', 'frame']);
    expect(shared.first['session'], 2);
    expect(shared.last['current'], '第二句');
  });

  test('锁定态开启：show 使用 clickThrough', () async {
    final platform = makePlatform();
    await platform.apply(
      enabled: true,
      visible: true,
      locked: true,
      style: style,
    );

    final show = methodCalls.firstWhere((c) => c.method == 'showOverlay');
    expect(
      (show.arguments as Map)['flag'],
      OverlayFlag.clickThrough.name,
    );
    expect((show.arguments as Map)['enableDrag'], false);
  });

  test('暂停隐藏：窗口未显示时不创建；显示中则收起原生窗口而不销毁 Service', () async {
    final platform = makePlatform();

    // 尚未显示 + 暂停：不应 showOverlay。
    await platform.apply(
      enabled: true,
      visible: false,
      locked: false,
      style: style,
      paused: true,
    );
    expect(methodCalls, isEmpty);

    // 恢复播放：创建窗口并下发 style。
    await platform.apply(
      enabled: true,
      visible: true,
      locked: false,
      style: style,
    );
    expect(methodCalls.where((c) => c.method == 'showOverlay'), hasLength(1));

    // 再次暂停：不 closeOverlay，只 setOverlayVisible(false)。
    methodCalls.clear();
    await platform.apply(
      enabled: true,
      visible: false,
      locked: false,
      style: style,
      paused: true,
    );
    await Future<void>.delayed(Duration.zero);
    expect(methodCalls.where((c) => c.method == 'closeOverlay'), isEmpty);
    final hide = methodCalls.firstWhere(
      (c) => c.method == 'setOverlayVisible',
    );
    expect((hide.arguments as Map)['visible'], false);
  });

  test('暂停时关闭（用户隐藏）会清掉待发首帧', () async {
    final platform = makePlatform();
    await platform.renderFrame(frameA);
    await platform.apply(
      enabled: false,
      visible: false,
      locked: false,
      style: style,
    );
    await platform.apply(
      enabled: true,
      visible: true,
      locked: false,
      style: style,
    );

    expect(shared.map((m) => m['type']).toList(), ['style']);
  });
}
