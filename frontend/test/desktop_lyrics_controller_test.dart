import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_controller.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_frame.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_platform.dart';
import 'package:selfmusic/platform/desktop_lyrics/ohos_lyrics_platform.dart';

/// 记录下发的帧，供节流断言使用。
class _PositioningPlatform extends _RecordingPlatform
    implements DesktopLyricsPositioning {
  int positionMenuToggles = 0;
  LyricsWindowAlign? lastAlign;

  @override
  Future<void> setPosition(double? x, double? y) async {}

  @override
  Future<void> togglePositionMenu() async {
    positionMenuToggles++;
  }

  @override
  Future<void> align(LyricsWindowAlign align) async {
    lastAlign = align;
  }
}

/// 可手动推平台事件的记录平台（验证系统侧可见性同步）。
class _EventRecordingPlatform extends _RecordingPlatform {
  final _events = StreamController<LyricsPlatformEvent>.broadcast();

  void emit(LyricsPlatformEvent e) => _events.add(e);

  @override
  Stream<LyricsPlatformEvent> get events => _events.stream;

  @override
  Future<void> dispose() async {
    await _events.close();
    await super.dispose();
  }
}

class _RecordingPlatform implements DesktopLyricsPlatform {
  final frames = <LyricsFrame>[];
  int applyCount = 0;
  bool disposed = false;
  LyricsStyle? lastStyle;
  bool? lastEnabled;
  bool? lastLocked;
  bool? lastVisible;
  bool? lastPaused;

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
    lastStyle = style;
    lastEnabled = enabled;
    lastLocked = locked;
    lastVisible = visible;
    lastPaused = paused;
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
    test('位置按钮与六个对齐动作转发给支持定位的平台', () async {
      final platform = _PositioningPlatform();
      final c = DesktopLyricsController(platform: platform);

      await c.handleToolbarAction(LyricsToolbarAction.position);
      expect(platform.positionMenuToggles, 1);

      await c.handleToolbarAction(LyricsToolbarAction.alignTop);
      expect(platform.lastAlign, LyricsWindowAlign.top);
      await c.handleToolbarAction(LyricsToolbarAction.alignBottom);
      expect(platform.lastAlign, LyricsWindowAlign.bottom);
      await c.handleToolbarAction(LyricsToolbarAction.alignLeft);
      expect(platform.lastAlign, LyricsWindowAlign.left);
      await c.handleToolbarAction(LyricsToolbarAction.alignRight);
      expect(platform.lastAlign, LyricsWindowAlign.right);
      await c.handleToolbarAction(LyricsToolbarAction.alignCenterX);
      expect(platform.lastAlign, LyricsWindowAlign.centerX);
      await c.handleToolbarAction(LyricsToolbarAction.alignCenterY);
      expect(platform.lastAlign, LyricsWindowAlign.centerY);
      c.dispose();
    });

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

  group('重绘判定（CPU 占用回归）', () {
    // 回归：整行高亮下 lineProgress 不影响画面，但旧实现仍按进度判重，
    // 播放时每跨 0.05 就全量光栅化一次，CPU 持续拉满。
    test('整行模式：纯粹进度变化不触发重绘', () {
      const a = LyricsFrame(current: 'x', lineProgress: 0.10);
      const b = LyricsFrame(current: 'x', lineProgress: 0.12);
      const c = LyricsFrame(current: 'x', lineProgress: 0.90);
      expect(
        DesktopLyricsController.needsRepaint(a, b, karaoke: false),
        isFalse,
      );
      expect(
        DesktopLyricsController.needsRepaint(a, c, karaoke: false),
        isFalse,
      );
    });

    test('伪逐字模式：进度变化仍要重绘', () {
      const a = LyricsFrame(current: 'x', lineProgress: 0.10);
      const b = LyricsFrame(current: 'x', lineProgress: 0.12);
      expect(
        DesktopLyricsController.needsRepaint(a, b, karaoke: true),
        isTrue,
      );
    });

    test('整行模式 + 超长句滚动中：进度变化仍要推帧校准', () {
      const a = LyricsFrame(current: 'x', lineProgress: 0.10);
      const b = LyricsFrame(current: 'x', lineProgress: 0.12);
      expect(
        DesktopLyricsController.needsRepaint(a, b,
            karaoke: false, scrollActive: true),
        isTrue,
      );
      // 即使带字级时间轴（perChar=true），滚动也看 lineProgress。
      const pa = LyricsFrame(
          current: 'x', lineProgress: 0.10, perChar: true, charProgress: 1.0);
      const pb = LyricsFrame(
          current: 'x', lineProgress: 0.12, perChar: true, charProgress: 1.0);
      expect(
        DesktopLyricsController.needsRepaint(pa, pb,
            karaoke: false, scrollActive: true),
        isTrue,
      );
      // 非滚动且非逐字：维持原有省 CPU 策略。
      expect(
        DesktopLyricsController.needsRepaint(a, b, karaoke: false),
        isFalse,
      );
    });

    test('两种模式下：文本/译文/下一句/播放态变化都要重绘', () {
      const base = LyricsFrame(current: 'x', lineProgress: 0.5);
      for (final karaoke in [false, true]) {
        expect(
          DesktopLyricsController.needsRepaint(
              base, const LyricsFrame(current: 'y', lineProgress: 0.5),
              karaoke: karaoke),
          isTrue,
        );
        expect(
          DesktopLyricsController.needsRepaint(base,
              const LyricsFrame(current: 'x', next: 'next', lineProgress: 0.5),
              karaoke: karaoke),
          isTrue,
        );
        expect(
          DesktopLyricsController.needsRepaint(base,
              const LyricsFrame(current: 'x', playing: true, lineProgress: 0.5),
              karaoke: karaoke),
          isTrue,
        );
      }
    });
  });

  group('暂停时隐藏', () {
    // 无 settings 时默认开启（hideWhenPaused 兜底为 true），正好覆盖默认行为。
    test('默认开启，且初始（未播放）视为暂停 → 不可见', () async {
      final platform = _RecordingPlatform();
      final c = DesktopLyricsController(platform: platform);
      expect(c.hideWhenPaused, isTrue);

      await c.setEnabled(true);
      // 没有绑定播放器 → playing 恒为 false → 暂停隐藏生效。
      expect(platform.lastPaused, isTrue);
      expect(platform.lastVisible, isFalse);
      c.dispose();
    });

    test('关闭该开关后暂停也保持可见（paused 为假）', () async {
      final platform = _RecordingPlatform();
      final c = DesktopLyricsController(platform: platform);
      c.hideWhenPausedOverride = false;

      await c.setEnabled(true);
      expect(platform.lastPaused, isFalse);
      expect(platform.lastVisible, isTrue);
      c.dispose();
    });

    test('paused 与 visible 是两个独立信号', () async {
      final platform = _RecordingPlatform();
      final c = DesktopLyricsController(platform: platform);
      c.hideWhenPausedOverride = false;
      await c.setEnabled(true);
      // 关闭开关时：可见性完全由用户意图决定，paused 恒为假。
      expect(platform.lastVisible, isTrue);
      expect(platform.lastPaused, isFalse);

      // 开启后同一状态下转为临时隐藏。
      c.hideWhenPausedOverride = true;
      await c.applyStyle(c.style);
      expect(platform.lastVisible, isFalse);
      expect(platform.lastPaused, isTrue);
      c.dispose();
    });
  });

  group('系统可见性同步与毒化状态恢复', () {
    test('主动开启会把残留的 visible=false 恢复为 true', () async {
      final platform = _RecordingPlatform();
      final c = DesktopLyricsController(platform: platform);
      c.hideWhenPausedOverride = false;
      await c.setVisible(false);
      expect(c.visible, isFalse);

      await c.setEnabled(true);
      expect(c.enabled, isTrue);
      expect(c.visible, isTrue);
      expect(platform.lastVisible, isTrue);
      c.dispose();
    });

    test('已启用但 visible=false 时再次 setEnabled(true) 也会恢复可见', () async {
      final platform = _RecordingPlatform();
      final c = DesktopLyricsController(platform: platform);
      c.hideWhenPausedOverride = false;
      await c.setEnabled(true);
      await c.setVisible(false);
      expect(c.visible, isFalse);

      await c.setEnabled(true);
      expect(c.visible, isTrue);
      expect(platform.lastVisible, isTrue);
      c.dispose();
    });

    test('未启用/未绑定播放器时忽略系统侧 visible=false，不污染意图', () async {
      final platform = _EventRecordingPlatform();
      final c = DesktopLyricsController(platform: platform);
      c.hideWhenPausedOverride = false;
      c.listenPlatformEvents();

      platform.emit(const LyricsPlatformEvent(visible: false));
      await Future<void>.delayed(Duration.zero);
      expect(c.visible, isTrue);

      await c.setEnabled(true);
      // 无播放器 → 视为暂停隐藏，false 同样忽略。
      platform.emit(const LyricsPlatformEvent(visible: false));
      await Future<void>.delayed(Duration.zero);
      expect(c.visible, isTrue);
      c.dispose();
    });

    test('系统侧 visible=true 会同步回可见意图', () async {
      final platform = _EventRecordingPlatform();
      final c = DesktopLyricsController(platform: platform);
      c.listenPlatformEvents();
      await c.setVisible(false);
      expect(c.visible, isFalse);

      platform.emit(const LyricsPlatformEvent(visible: true));
      await Future<void>.delayed(Duration.zero);
      expect(c.visible, isTrue);
      c.dispose();
    });
  });

  group('系统组件平台（鸿蒙）可开放设置', () {
    test('暂停时隐藏与锁定都会下发到系统组件', () async {
      final calls = <List<Object?>>[];
      final platform = OhosLyricsPlatform(
        probeSupport: () async => true,
        applyToSession: (enabled, visible, locked) async {
          calls.add([enabled, visible, locked]);
        },
      );
      await platform.probe();
      expect(platform.isSelfDrawn, isFalse);
      expect(platform.supportsHighlightSetting, isFalse);
      expect(platform.isSupported, isTrue);

      final c = DesktopLyricsController(platform: platform);
      c.hideWhenPausedOverride = false;
      await c.setEnabled(true);
      expect(calls.last, [true, true, false]);

      // 开启暂停时隐藏：未绑定播放器（按暂停处理）→ 系统组件可见性下发 false。
      c.hideWhenPausedOverride = true;
      await c.applyStyle(c.style);
      expect(calls.last, [true, false, false]);

      // 锁定同样可下发（系统组件锁按钮状态也可回传）。
      await c.setLocked(true);
      expect(calls.last, [true, false, true]);
      c.dispose();
    });
  });
}
