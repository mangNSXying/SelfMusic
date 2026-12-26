import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_overlay_window/flutter_overlay_window.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_overlay_entry.dart';

/// 悬浮层独立引擎的窗口控制回归测试。
///
/// 真实插件只把 `resizeOverlay` / `updateFlag` 接在悬浮层引擎的通道上，
/// 所以这里模拟「悬浮层引擎」收到的 style/frame，并断言窗口操作确实由
/// 悬浮层自己发出：高度随排版变化、重新显示会重新 resize、锁态切换会改 flag。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const methodChannel = MethodChannel('x-slayer/overlay');
  const messengerName = 'x-slayer/overlay_messenger';
  const codec = JSONMessageCodec();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  testWidgets('悬浮层自己 resize / updateFlag，并在重新显示时重新测量', (tester) async {
    final calls = <MethodCall>[];

    messenger.setMockMethodCallHandler(methodChannel, (call) async {
      calls.add(call);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(methodChannel, null));

    Future<void> pushToOverlay(Map<String, Object?> message) async {
      await messenger.handlePlatformMessage(
        messengerName,
        codec.encodeMessage(message),
        (_) {},
      );
      await tester.pump();
      await tester.pump();
    }

    runOverlayApp();
    await tester.pump();
    await tester.pump();
    calls.clear();

    Map<String, Object?> styleEvent({
      required int session,
      bool locked = false,
      bool pausedHidden = false,
    }) =>
        {
          'type': 'style',
          'session': session,
          'locked': locked,
          'pausedHidden': pausedHidden,
        };

    // 首次显示：一帧歌词到达后，悬浮层直接调用 resizeOverlay 把窗口撑高。
    await pushToOverlay(styleEvent(session: 1));
    await pushToOverlay({
      'type': 'frame',
      'current': '第一句歌词',
      'lineProgress': 0.2,
      'playing': true,
    });

    final firstResize = calls.lastWhere(
      (c) => c.method == 'resizeOverlay',
    );
    final firstHeight = (firstResize.arguments as Map)['height'] as int;
    expect(firstHeight, greaterThan(kOverlayBottomInset.round()));
    expect((firstResize.arguments as Map)['enableDrag'], true);
    expect(
      calls.any(
        (c) =>
            c.method == 'updateFlag' &&
            (c.arguments as Map)['flag'] == OverlayFlag.defaultFlag.name,
      ),
      true,
    );

    // 重新显示（会话号变化、同一帧内容）：必须再次 resize，不能沿用上次缓存。
    calls.clear();
    await pushToOverlay(styleEvent(session: 2));
    final reShownResize = calls.where((c) => c.method == 'resizeOverlay');
    expect(reShownResize, isNotEmpty);
    expect(
      (reShownResize.last.arguments as Map)['height'],
      firstHeight,
    );

    // 锁定：原生 flag 切到 clickThrough，同时 resize 把 enableDrag 关掉。
    calls.clear();
    await pushToOverlay(styleEvent(session: 2, locked: true));
    expect(
      calls.any(
        (c) =>
            c.method == 'updateFlag' &&
            (c.arguments as Map)['flag'] == OverlayFlag.clickThrough.name,
      ),
      true,
    );
    final lockedResize = calls.lastWhere((c) => c.method == 'resizeOverlay');
    expect((lockedResize.arguments as Map)['enableDrag'], false);

    // 解锁：原生 flag 回到 defaultFlag（不抢焦点），enableDrag 恢复。
    calls.clear();
    await pushToOverlay(styleEvent(session: 2, locked: false));
    expect(
      calls.any(
        (c) =>
            c.method == 'updateFlag' &&
            (c.arguments as Map)['flag'] == OverlayFlag.defaultFlag.name,
      ),
      true,
    );
    final unlockedResize = calls.lastWhere((c) => c.method == 'resizeOverlay');
    expect((unlockedResize.arguments as Map)['enableDrag'], true);

    // 超长句 + 播放中：启动本地滚动 Ticker，连续推进目标进度不应抛异常。
    await pushToOverlay({
      'type': 'frame',
      'current': '这是一句非常非常非常非常非常非常非常非常非常非常长的歌词用来触发本地滚动',
      'lineProgress': 0.30,
      'playing': true,
    });
    await tester.pump(const Duration(milliseconds: 50));
    await pushToOverlay({
      'type': 'frame',
      'current': '这是一句非常非常非常非常非常非常非常非常非常非常长的歌词用来触发本地滚动',
      'lineProgress': 0.33,
      'playing': true,
    });
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);

    // 测试结束前把根节点换掉，释放悬浮层 State。
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
