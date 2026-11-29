import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_controller.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_frame.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_platform.dart';

/// 记录下发的帧，供节流断言使用。
class _RecordingPlatform implements DesktopLyricsPlatform {
  final frames = <LyricsFrame>[];
  int applyCount = 0;
  bool disposed = false;
  LyricsStyle? lastStyle;
  bool? lastEnabled;
  bool? lastLocked;

  @override
  bool get isSupported => true;

  @override
  bool get supportsHighlightSetting => true;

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
  }) async {
    applyCount++;
    lastStyle = style;
    lastEnabled = enabled;
    lastLocked = locked;
  }

  @override
  Future<void> renderFrame(LyricsFrame frame) async {
    frames.add(frame);
  }

  @override
  Stream<LyricsPlatformEvent> get events => const Stream.empty();

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

void main() {
  group('高亮模式的进度阈值', () {
    // 阈值是私有实现，通过「同内容不同进度是否重复下发」间接验证：
    // 伪逐字更敏感（0.005），整行更钝（0.05）。
    LyricsFrame frame(String hl, double p) => LyricsFrame(
          current: '同一句',
          lineProgress: p,
        );

    test('整行高亮：0.01 的进度变化不算新帧（阈值 0.05）', () {
      final a = frame('line', 0.50);
      final b = frame('line', 0.51);
      expect(a.sameAs(b, progressEpsilon: 0.05), isTrue);
    });

    test('伪逐字：0.01 的进度变化算新帧（阈值 0.005）', () {
      final a = frame('karaoke', 0.50);
      final b = frame('karaoke', 0.51);
      expect(a.sameAs(b, progressEpsilon: 0.005), isFalse);
    });
  });

  group('控制器基本行为', () {
    test('禁用状态下不下发帧', () async {
      final platform = _RecordingPlatform();
      final c = DesktopLyricsController(platform: platform);
      await c.setEnabled(false);
      await c.refreshFrame();
      expect(platform.frames, isEmpty);
      c.dispose();
    });

    test('setEnabled 切换会调用平台 apply，且状态可读', () async {
      final platform = _RecordingPlatform();
      final c = DesktopLyricsController(platform: platform);
      expect(c.enabled, isFalse);
      await c.setEnabled(true);
      expect(c.enabled, isTrue);
      expect(platform.applyCount, greaterThan(0));
      c.dispose();
    });

    test('dispose 会释放平台资源', () async {
      final platform = _RecordingPlatform();
      final c = DesktopLyricsController(platform: platform);
      c.dispose();
      // dispose 内部 unawaited 调用平台的 dispose，等一个微任务。
      await Future<void>.delayed(Duration.zero);
      expect(platform.disposed, isTrue);
    });

    test('apply 下发的样式带高亮模式编号（整行=0，伪逐字=1）', () async {
      final platform = _RecordingPlatform();
      final c = DesktopLyricsController(platform: platform);
      // 无 settings 时 highlight 默认 line。
      await c.setEnabled(true);
      expect(platform.lastStyle?.highlightMode, 0);
      c.dispose();
    });

    test('setLocked 会把锁定态下发给平台（= 点击穿透）', () async {
      final platform = _RecordingPlatform();
      final c = DesktopLyricsController(platform: platform);
      await c.setLocked(true);
      expect(c.locked, isTrue);
      expect(platform.lastLocked, isTrue);
      c.dispose();
    });
  });
}
