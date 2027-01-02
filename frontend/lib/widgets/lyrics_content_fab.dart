import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/direct_source_manager.dart';
import '../providers/player_provider.dart';
import '../services/haptics.dart';
import '../theme/app_spacing.dart';
import 'app_icons.dart';
import 'app_toast.dart';

/// 歌词页右下的「展示内容」悬浮按钮：单击在当前曲**实际支持**的档位间循环。
///
/// 档位按数据动态裁剪，不做无用循环：
/// - 只有译文 → 仅原文 / 原文+译文
/// - 只有罗马音 → 仅原文 / 原文+罗马音
/// - 两者都有 → 仅原文 / 原文+译文 / 原文+译文+罗马音
/// - 都没有 → 由调用方不显示本按钮（这里再兜一道，返回空尺寸）
///
/// 「原文+罗马音」这一档是必要的：网易 `romalrc` 与 `tlyric` 完全独立，
/// 存在有罗马音但无译文的曲子。但「都有」时不再单列「仅罗马音」一档——
/// 罗马音脱离译文只是多一行噪声，四档循环也更难记。
///
/// 状态存 `AppSettings`（参与多设备同步），本组件无内部状态：改完调
/// `DirectSourceManager.refresh()` 让歌词页重建即可。
class LyricsContentFab extends StatelessWidget {
  /// 与歌词视图一致的缩放口径（4K/大屏按视口放大）。
  final double scale;

  /// 遥控/齐播控制端展示会话歌曲歌词时，由歌词数据源覆盖次级内容标记；
  /// 为空时读取本机播放器的当前歌词。
  final bool? hasTranslation;
  final bool? hasRomaji;

  const LyricsContentFab({
    super.key,
    this.scale = 1.0,
    this.hasTranslation,
    this.hasRomaji,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final direct = context.watch<DirectSourceManager>();
    final player = context.watch<PlayerProvider>();
    final settings = direct.settings;

    // 设置项关掉 → 不显示（用户显式要求隐藏）。
    if (!settings.lyricShowSwitchButton) return const SizedBox.shrink();
    // 当前曲没有可切的次级内容 → 不显示（纯单语下切换无任何视觉差异）。
    final hasTranslation = this.hasTranslation ?? player.lyricHasTranslation;
    final hasRomaji = this.hasRomaji ?? player.lyricHasRomaji;
    if (!hasTranslation && !hasRomaji) return const SizedBox.shrink();

    final steps = _LyricsContentStep.availableFor(
      hasTranslation: hasTranslation,
      hasRomaji: hasRomaji,
    );
    final current = _LyricsContentStep.currentOf(
      steps: steps,
      showTranslation: settings.lyricShowTranslation,
      showRomaji: settings.lyricShowRomaji,
    );

    final size = 44 * scale;
    return Material(
      color: cs.surface.withValues(alpha: 0.82),
      elevation: 2,
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: IconButton(
        tooltip: '歌词显示：${current.label}（点击切换）',
        iconSize: 22 * scale,
        color: current == _LyricsContentStep.plain
            ? cs.onSurface.withValues(alpha: 0.55)
            : cs.primary,
        padding: EdgeInsets.zero,
        constraints: BoxConstraints.tightFor(width: size, height: size),
        icon: AppIcon(icon: current.icon),
        onPressed: () {
          Haptics.fire(HapticStrength.light);
          final next = steps[(steps.indexOf(current) + 1) % steps.length];
          settings.lyricShowTranslation = next.showTranslation;
          settings.lyricShowRomaji = next.showRomaji;
          direct.refresh();
          AppToast.show('歌词显示：${next.label}', isError: false);
        },
      ),
    );
  }
}

/// 歌词展示内容的档位。`plain` 恒为第一档。
enum _LyricsContentStep {
  plain('仅原文', AppIconData.subtitlesOff, false, false),
  withTranslation('原文 + 译文', AppIconData.subtitles, true, false),
  withRomaji('原文 + 罗马音', AppIconData.translate, false, true),
  withTranslationRomaji('原文 + 译文 + 罗马音', AppIconData.translate, true, true);

  const _LyricsContentStep(
      this.label, this.icon, this.showTranslation, this.showRomaji);

  final String label;
  final AppIconData icon;
  final bool showTranslation;
  final bool showRomaji;

  /// 按当前曲实际数据裁剪出可循环的档位（恒含 `plain`）。
  static List<_LyricsContentStep> availableFor({
    required bool hasTranslation,
    required bool hasRomaji,
  }) {
    if (hasTranslation && hasRomaji) {
      return const [
        _LyricsContentStep.plain,
        _LyricsContentStep.withTranslation,
        _LyricsContentStep.withTranslationRomaji,
      ];
    }
    if (hasTranslation) {
      return const [
        _LyricsContentStep.plain,
        _LyricsContentStep.withTranslation,
      ];
    }
    if (hasRomaji) {
      return const [_LyricsContentStep.plain, _LyricsContentStep.withRomaji];
    }
    return const [_LyricsContentStep.plain];
  }

  /// 把持久化的两个开关映射回档位。
  ///
  /// 精确命中优先；否则回落到最接近的合法档位——设置是跨设备同步的，
  /// 可能出现「开关为罗马音开，但当前曲没有罗马音」。回落只影响本次显示，
  /// **不静默改写设置**（否则会把别的设备写入的值冲掉），点一下即归一化。
  static _LyricsContentStep currentOf({
    required List<_LyricsContentStep> steps,
    required bool showTranslation,
    required bool showRomaji,
  }) {
    for (final s in steps) {
      if (s.showTranslation == showTranslation &&
          s.showRomaji == showRomaji) {
        return s;
      }
    }
    // 最接近：能保留的次级行优先（译文 > 罗马音），都保留不了就回原文。
    if (showTranslation && steps.contains(_LyricsContentStep.withTranslation)) {
      return _LyricsContentStep.withTranslation;
    }
    if (showRomaji && steps.contains(_LyricsContentStep.withRomaji)) {
      return _LyricsContentStep.withRomaji;
    }
    return _LyricsContentStep.plain;
  }
}

/// 悬浮按钮的位置口径（歌词页 Stack 里用它定位，保持两处偏移一致）。
Offset lyricsContentFabOffset(double scale) =>
    Offset(kSpace16 * scale, kSpace16 * scale);
