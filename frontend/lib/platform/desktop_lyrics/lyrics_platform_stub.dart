import 'lyrics_frame.dart';
import 'lyrics_platform.dart';

/// 无桌面歌词能力平台（或未接入端）的空实现。
///
/// 保证 iOS/Web 等未来平台编译通过，也让 [DesktopLyricsController] 无需
/// 判空。
class LyricsPlatformStub implements DesktopLyricsPlatform {
  const LyricsPlatformStub();

  @override
  bool get isSupported => false;

  @override
  bool get supportsHighlightSetting => false;

  @override
  bool get isSelfDrawn => false;

  @override
  bool get supportsMultiColumn => false;

  @override
  bool get supportsTextScroll => false;

  @override
  Future<bool> hasPermission() async => false;

  @override
  Future<bool> requestPermission() async => false;

  @override
  Future<void> apply({
    required bool enabled,
    required bool visible,
    required bool locked,
    required LyricsStyle style,
    bool paused = false,
  }) async {}

  @override
  Future<void> renderFrame(LyricsFrame frame) async {}

  @override
  Stream<LyricsPlatformEvent> get events => const Stream.empty();

  @override
  Future<void> dispose() async {}
}
