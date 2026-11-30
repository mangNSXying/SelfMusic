import '../../data/local/app_settings.dart';

/// 桌面悬浮歌词的一帧渲染数据。
///
/// 帧泵（`DesktopLyricsController`）从 `PlayerProvider.lyricLines` 与
/// `PlayerProvider.lyricPositionStream` 算出，只在「行号变化」或「行内进度
/// 跨过阈值」时下发。原生层/悬浮层只负责把这一帧画出来，不碰时间轴逻辑。
///
/// 两种高亮模式共用同一个帧：模式只影响渲染分叉，不影响数据计算，
/// 因此切换设置项时无需重算，只需重推一帧。
class LyricsFrame {
  /// 当前句原文（无歌词时为「曲名 - 歌手」占位）。
  final String current;

  /// 当前句译文（可空）。
  final String? translation;

  /// 下一句原文（预告行；末句之后为 null）。
  final String? next;

  /// 下一句译文（可空）。
  final String? nextTranslation;

  /// 当前句的行内进度（0..1）。
  ///
  /// 由「本行时间 → 下一行时间」线性插值，不是逐字时间轴
  /// （LRC 只有行级时间）。
  final double lineProgress;

  /// 是否正在播放。false 时原生层保持最后一帧不刷新。
  final bool playing;

  /// 当前生效的高亮模式。[DesktopLyricHighlight.line] 时渲染层忽略
  /// [lineProgress]（只用它判断本行是否已开始）。
  final DesktopLyricHighlight highlight;

  /// 本帧当前句应落在左右哪一侧（true=左）。
  ///
  /// 「自动交替」档由帧泵按句翻转后放进帧里——原生层只认这个值，
  /// 不自己算（它拿不到句子边界）。
  final bool currentOnLeft;

  const LyricsFrame({
    required this.current,
    this.translation,
    this.next,
    this.nextTranslation,
    this.lineProgress = 0,
    this.playing = false,
    this.highlight = DesktopLyricHighlight.line,
    this.currentOnLeft = true,
  });

  /// 空态帧（无当前曲目/无歌词时下发）。
  ///
  /// [title] 用于在无歌词时仍显示曲目信息，避免悬浮层留白。
  factory LyricsFrame.empty({String title = '', bool playing = false}) {
    return LyricsFrame(
      current: title,
      lineProgress: 0,
      playing: playing,
    );
  }

  /// 是否与 [other] 的可见内容一致（用于跳过无意义的重复下发）。
  ///
  /// 只比对本帧真正影响画面的字段：进度按 [progressEpsilon] 近似。
  ///
  /// [ignoreProgress] 为 true 时**完全不看进度**。整行高亮模式必须用它：
  /// 那时绘制器不按进度裁剪文字，进度改到画面上一像素都不会变。注意不能
  /// 靠 `progressEpsilon: 0` 表达这个意思——`abs(diff) < 0` 恒为假，反而
  /// 变成「任何进度差都算新帧」，正好和意图相反。
  bool sameAs(
    LyricsFrame other, {
    double progressEpsilon = 0,
    bool ignoreProgress = false,
    bool ignorePlaying = false,
  }) {
    return current == other.current &&
        translation == other.translation &&
        next == other.next &&
        nextTranslation == other.nextTranslation &&
        (ignorePlaying || playing == other.playing) &&
        highlight == other.highlight &&
        currentOnLeft == other.currentOnLeft &&
        (ignoreProgress ||
            (lineProgress - other.lineProgress).abs() < progressEpsilon);
  }

  LyricsFrame copyWith({
    String? current,
    String? translation,
    String? next,
    String? nextTranslation,
    double? lineProgress,
    bool? playing,
    DesktopLyricHighlight? highlight,
    bool? currentOnLeft,
  }) {
    return LyricsFrame(
      current: current ?? this.current,
      translation: translation ?? this.translation,
      next: next ?? this.next,
      nextTranslation: nextTranslation ?? this.nextTranslation,
      lineProgress: lineProgress ?? this.lineProgress,
      playing: playing ?? this.playing,
      highlight: highlight ?? this.highlight,
      currentOnLeft: currentOnLeft ?? this.currentOnLeft,
    );
  }

  /// 转成平台通道的 JSON（原生层/独立引擎共用）。
  Map<String, Object?> toMap() => {
        'current': current,
        'translation': translation,
        'next': next,
        'nextTranslation': nextTranslation,
        'lineProgress': lineProgress,
        'playing': playing,
        'highlight': highlight.name,
        'currentOnLeft': currentOnLeft,
      };

  @override
  String toString() => 'LyricsFrame(current: $current, next: $next, '
      'progress: ${lineProgress.toStringAsFixed(3)}, playing: $playing, '
      'highlight: ${highlight.name})';
}
