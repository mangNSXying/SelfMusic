import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../data/local/app_settings.dart';
import '../providers/direct_source_manager.dart';
import '../services/haptics.dart';
import '../theme/app_spacing.dart';
import 'app_toast.dart';

/// 歌词页右下的「展示内容」悬浮按钮：单击在三档之间循环切换。
///
/// 三档与两个设置开关的映射：
/// - 仅原文：译文关、罗马音关
/// - +译文：译文开、罗马音关
/// - +译文+罗马音：两者都开
///
/// 开关组合出的非标准态（如「译文关 + 罗马音开」）不在循环里，按钮显示为
/// 中间档图标，点一下即归入标准循环——罗马音单独显示没有意义（它与译文
/// 同为次级行，脱离译文时只是多一行噪声）。
///
/// 状态存 [AppSettings]（参与多设备同步），本组件无内部状态：改完调
/// `DirectSourceManager.refresh()` 让歌词页重建即可。
class LyricsContentFab extends StatelessWidget {
  /// 与歌词视图一致的缩放口径（4K/大屏按视口放大）。
  final double scale;

  const LyricsContentFab({super.key, this.scale = 1.0});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final direct = context.watch<DirectSourceManager>();
    final settings = direct.settings;
    final step = _LyricsContentStep.of(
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
        tooltip: '歌词显示：${step.label}（点击切换）',
        iconSize: 22 * scale,
        color: step == _LyricsContentStep.plain
            ? cs.onSurface.withValues(alpha: 0.55)
            : cs.primary,
        padding: EdgeInsets.zero,
        constraints: BoxConstraints.tightFor(width: size, height: size),
        icon: Icon(step.icon),
        onPressed: () {
          Haptics.fire(HapticStrength.light);
          final next = step.next;
          settings.lyricShowTranslation = next.showTranslation;
          settings.lyricShowRomaji = next.showRomaji;
          direct.refresh();
          AppToast.show('歌词显示：${next.label}', isError: false);
        },
      ),
    );
  }
}

/// 歌词展示内容的三个标准档位。
enum _LyricsContentStep {
  plain('仅原文', Icons.subtitles_off_outlined, false, false),
  withTranslation('原文 + 译文', Icons.subtitles_outlined, true, false),
  withRomaji('原文 + 译文 + 罗马音', Icons.translate, true, true);

  const _LyricsContentStep(
      this.label, this.icon, this.showTranslation, this.showRomaji);

  final String label;
  final IconData icon;
  final bool showTranslation;
  final bool showRomaji;

  /// 当前开关组合对应的档位。非标准组合（译文关 + 罗马音开）按中间档处理，
  /// 使单击一次即可回到「原文 + 译文」的标准态。
  static _LyricsContentStep of({
    required bool showTranslation,
    required bool showRomaji,
  }) {
    if (!showTranslation) return _LyricsContentStep.plain;
    return showRomaji
        ? _LyricsContentStep.withRomaji
        : _LyricsContentStep.withTranslation;
  }

  _LyricsContentStep get next =>
      _LyricsContentStep.values[(index + 1) % _LyricsContentStep.values.length];
}

/// 悬浮按钮的位置口径（歌词页 Stack 里用它定位，保持两处偏移一致）。
Offset lyricsContentFabOffset(double scale) =>
    Offset(kSpace16 * scale, kSpace16 * scale);
