import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_controller.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_frame.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_platform_stub.dart';
import 'package:selfmusic/utils/lrc_parser.dart';

/// 帧计算是纯函数（[DesktopLyricsController.buildFrameFor]），不依赖播放器，
/// 这里直接构造控制器验证。
DesktopLyricsController _controller() =>
    DesktopLyricsController(platform: const LyricsPlatformStub());

List<LyricLine> _lines() => [
      const LyricLine(Duration(seconds: 10), '第一句'),
      const LyricLine(Duration(seconds: 20), '第二句', 'translation two'),
      const LyricLine(Duration(seconds: 30), '第三句'),
    ];

void main() {
  group('LyricsFrame 计算', () {
    test('首句之前（早于第一句）：显示第一句、进度 0、下一句为第二句', () {
      final f = _controller().buildFrameFor(
        lines: _lines(),
        plain: null,
        pos: const Duration(seconds: 5),
        playing: true,
        fallbackTitle: '标题',
      );
      expect(f.current, '第一句');
      expect(f.lineProgress, 0);
      expect(f.next, '第二句');
      expect(f.nextTranslation, 'translation two');
      expect(f.playing, isTrue);
    });

    test('行内进度：本行起点 → 下一行起点线性插值', () {
      final f = _controller().buildFrameFor(
        lines: _lines(),
        plain: null,
        pos: const Duration(seconds: 15),
        playing: true,
        fallbackTitle: '',
      );
      expect(f.current, '第一句');
      // 10s → 20s 之间走了一半。
      expect(f.lineProgress, closeTo(0.5, 1e-9));
      expect(f.next, '第二句');
    });

    test('最后一句：next 为 null，进度视为 1.0', () {
      final f = _controller().buildFrameFor(
        lines: _lines(),
        plain: null,
        pos: const Duration(seconds: 35),
        playing: true,
        fallbackTitle: '',
      );
      expect(f.current, '第三句');
      expect(f.next, isNull);
      expect(f.lineProgress, 1.0);
    });

    test('纯文本歌词（无时间轴）：整段作为当前文本、无下一句、进度 0', () {
      final f = _controller().buildFrameFor(
        lines: const [],
        plain: '这是一段没有时间轴的歌词',
        pos: const Duration(seconds: 12),
        playing: false,
        fallbackTitle: '标题',
      );
      expect(f.current, '这是一段没有时间轴的歌词');
      expect(f.next, isNull);
      expect(f.lineProgress, 0);
      expect(f.playing, isFalse);
    });

    test('空歌词：回退到曲名-歌手占位，不留白', () {
      final f = _controller().buildFrameFor(
        lines: const [],
        plain: null,
        pos: Duration.zero,
        playing: true,
        fallbackTitle: '某歌 - 某歌手',
      );
      expect(f.current, '某歌 - 某歌手');
      expect(f.lineProgress, 0);
    });

    test('帧带高亮模式，切换模式只改字段不改数据', () {
      final f = _controller().buildFrameFor(
        lines: _lines(),
        plain: null,
        pos: const Duration(seconds: 15),
        playing: true,
        fallbackTitle: '',
      );
      expect(f.highlight, DesktopLyricHighlight.line);
      final k = f.copyWith(highlight: DesktopLyricHighlight.karaoke);
      expect(k.current, f.current);
      expect(k.lineProgress, f.lineProgress);
      expect(k.highlight, DesktopLyricHighlight.karaoke);
    });
  });

  group('sameAs 去重', () {
    test('进度差小于 epsilon 视为同帧', () {
      const a = LyricsFrame(current: 'x', lineProgress: 0.500);
      const b = LyricsFrame(current: 'x', lineProgress: 0.504);
      expect(a.sameAs(b, progressEpsilon: 0.005), isTrue);
      expect(a.sameAs(b, progressEpsilon: 0.001), isFalse);
    });

    test('文本或高亮模式不同 → 不是同帧', () {
      const a = LyricsFrame(current: 'x', lineProgress: 0.5);
      expect(a.sameAs(const LyricsFrame(current: 'y', lineProgress: 0.5)), isFalse);
      expect(
        a.sameAs(const LyricsFrame(
          current: 'x',
          lineProgress: 0.5,
          highlight: DesktopLyricHighlight.karaoke,
        )),
        isFalse,
      );
    });
  });
}
