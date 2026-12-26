import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_controller.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_frame.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_platform.dart';

/// 可手动推事件的平台，用于验证 action 分发。
class _EventPlatform implements DesktopLyricsPlatform {
  final _events = StreamController<LyricsPlatformEvent>.broadcast();
  int applyCount = 0;

  void emit(LyricsPlatformEvent e) => _events.add(e);

  @override
  bool get isSupported => true;

  @override
  bool get supportsHighlightSetting => true;

  @override
  bool get isSelfDrawn => true;

  @override
  bool get supportsMultiColumn => true;

  @override
  bool get supportsTextScroll => true;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<bool> requestPermission() async => true;

  @override
  Future<void> apply({
    required bool enabled,
    required bool visible,
    required bool locked,
    required LyricsStyle style,
    bool paused = false,
  }) async {
    applyCount++;
  }

  @override
  Future<void> renderFrame(LyricsFrame frame) async {}

  @override
  Stream<LyricsPlatformEvent> get events => _events.stream;

  @override
  Future<void> dispose() async {
    await _events.close();
  }
}

void main() {
  group('工具栏动作分发', () {
    test('close 动作会关闭悬浮歌词', () async {
      final platform = _EventPlatform();
      final c = DesktopLyricsController(platform: platform);
      c.listenPlatformEvents();
      await c.setEnabled(true);
      expect(c.enabled, isTrue);

      platform.emit(const LyricsPlatformEvent(
          action: LyricsToolbarAction.close));
      // 分发是异步的（listen 回调里 unawaited），让微任务跑完。
      await Future<void>.delayed(Duration.zero);

      expect(c.enabled, isFalse);
      c.dispose();
    });

    test('lock 动作是切换：点一次锁定，再点一次解锁', () async {
      final platform = _EventPlatform();
      final c = DesktopLyricsController(platform: platform);
      c.listenPlatformEvents();
      expect(c.locked, isFalse);

      platform.emit(
          const LyricsPlatformEvent(action: LyricsToolbarAction.lock));
      await Future<void>.delayed(Duration.zero);
      expect(c.locked, isTrue);

      // 锁按钮在锁定态仍可点（桌面端穿透只收窄到工具栏以外），
      // 所以第二次点击必须能解开，而不是再次 setLocked(true) 空转。
      platform.emit(
          const LyricsPlatformEvent(action: LyricsToolbarAction.lock));
      await Future<void>.delayed(Duration.zero);
      expect(c.locked, isFalse);

      c.dispose();
    });

    test('快退/快进按设置步长回调注入的平移器（方向与按钮一致）', () async {
      final platform = _EventPlatform();
      final c = DesktopLyricsController(platform: platform);
      c.listenPlatformEvents();
      final deltas = <Duration>[];
      c.lyricsShifter = (delta) async {
        deltas.add(delta);
        return true;
      };

      platform.emit(const LyricsPlatformEvent(
          action: LyricsToolbarAction.lyricAdvance));
      await Future<void>.delayed(Duration.zero);
      platform.emit(
          const LyricsPlatformEvent(action: LyricsToolbarAction.lyricDelay));
      await Future<void>.delayed(Duration.zero);

      // lyricAdvance 是 <<（快退）→ 歌词延后（+）；
      // lyricDelay 是 >>（快进）→ 歌词提前（-）。未注入设置时步长 500ms。
      expect(deltas, const [
        Duration(milliseconds: 500),
        Duration(milliseconds: -500),
      ]);
      c.dispose();
    });

    test('连续点击按顺序逐次执行（不并发读旧文本）', () async {
      final platform = _EventPlatform();
      final c = DesktopLyricsController(platform: platform);
      c.listenPlatformEvents();
      final order = <int>[];
      c.lyricsShifter = (delta) async {
        order.add(delta.inMilliseconds);
        if (order.length == 1) await Future<void>.delayed(Duration.zero);
        order.add(0);
        return true;
      };

      platform.emit(const LyricsPlatformEvent(
          action: LyricsToolbarAction.lyricDelay));
      platform.emit(const LyricsPlatformEvent(
          action: LyricsToolbarAction.lyricDelay));
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // 只验证「串行 + 两次同向点击产生同一增量」，不绑定具体方向。
      expect(order.length, 4);
      expect(order[1], 0);
      expect(order[3], 0);
      expect(order[0], order[2]);
      expect(order[0], isNot(0));
      c.dispose();
    });

    test('settings 动作调用注入的 opener', () async {
      final platform = _EventPlatform();
      final c = DesktopLyricsController(platform: platform);
      c.listenPlatformEvents();
      var opened = 0;
      c.settingsOpener = () async => opened++;

      platform.emit(
          const LyricsPlatformEvent(action: LyricsToolbarAction.settings));
      await Future<void>.delayed(Duration.zero);

      expect(opened, 1);
      c.dispose();
    });

    test('favorite 动作调用注入的收藏回调，收到当前曲', () async {
      final platform = _EventPlatform();
      final c = DesktopLyricsController(platform: platform);
      c.listenPlatformEvents();
      Song? got;
      c.favoriteToggler = (s) async => got = s;

      // 无当前曲时不应调用。
      platform.emit(
          const LyricsPlatformEvent(action: LyricsToolbarAction.favorite));
      await Future<void>.delayed(Duration.zero);
      expect(got, isNull);

      // 注入一个假当前曲需要真实 PlayerProvider，这里只验证「无曲不崩」。
      c.dispose();
    });

    test('未知/空 action 不影响状态', () async {
      final platform = _EventPlatform();
      final c = DesktopLyricsController(platform: platform);
      c.listenPlatformEvents();
      await c.setEnabled(true);

      platform.emit(const LyricsPlatformEvent());
      await Future<void>.delayed(Duration.zero);

      expect(c.enabled, isTrue);
      expect(c.locked, isFalse);
      c.dispose();
    });

    test('action 为空但带可见性变化时，未启用/无播放器的 false 被忽略', () async {
      final platform = _EventPlatform();
      final c = DesktopLyricsController(platform: platform);
      c.listenPlatformEvents();

      platform.emit(const LyricsPlatformEvent(visible: false));
      await Future<void>.delayed(Duration.zero);
      expect(c.visible, isTrue);

      await c.setEnabled(true);
      // 无播放器 → 视作暂停隐藏，系统侧 false 不能污染用户可见意图。
      platform.emit(const LyricsPlatformEvent(visible: false));
      await Future<void>.delayed(Duration.zero);
      expect(c.visible, isTrue);

      // 系统侧真实开启仍同步（同帧带 action 也照常分发）。
      await c.setVisible(false);
      platform.emit(const LyricsPlatformEvent(
          visible: true, action: LyricsToolbarAction.lock));
      await Future<void>.delayed(Duration.zero);
      expect(c.visible, isTrue);
      expect(c.locked, isTrue);
      c.dispose();
    });
  });
}
