import 'package:flutter/material.dart';

import '../../providers/navigation_provider.dart';
import '../../services/haptics.dart';
import '../../theme/app_spacing.dart';
import '../../widgets/table_mode_toggle.dart';

/// 歌曲信息工具页的内部页签：总览 / 元数据 / 歌手 / 格式 / 播放。
///
/// 选中态沿用顶栏分组导航的口径（primary + w600 + 3px 下划线）；
/// 切换走 [NavigationProvider.openLibraryInfo]，明细之间为同层替换。
///
/// 右侧固定挂「表格/卡片」与「冻结首列」两个开关：本行为页签栏常驻，
/// 五个子页共用，切页签或切形态都不会让按钮换位置。
class LibraryInfoTabBar extends StatelessWidget {
  final LibraryInfoPage current;
  final ValueChanged<LibraryInfoPage> onSelect;

  /// 宽屏才显示右侧开关（窄屏一律卡片，开关无意义）。
  final bool showViewControls;

  const LibraryInfoTabBar({
    super.key,
    required this.current,
    required this.onSelect,
    this.showViewControls = false,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SizedBox(
      height: 44,
      child: Row(
        children: [
          Expanded(
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: kSpace8),
              itemCount: LibraryInfoPage.values.length,
              separatorBuilder: (_, __) => const SizedBox(width: kSpace4),
              itemBuilder: (context, i) =>
                  _tab(context, cs, LibraryInfoPage.values[i]),
            ),
          ),
          if (showViewControls) ...[
            const SizedBox(width: kSpace8),
            const LibraryInfoViewControls(),
            const SizedBox(width: kSpace8),
          ],
        ],
      ),
    );
  }

  Widget _tab(BuildContext context, ColorScheme cs, LibraryInfoPage page) {
    final selected = page == current;
    final color = selected ? cs.primary : cs.onSurface.withValues(alpha: 0.7);
    final tab = InkWell(
      key: ValueKey('library-info-tab-${page.name}'),
      borderRadius: BorderRadius.circular(kRadius8),
      onTap: () {
        Haptics.fire(HapticStrength.selection);
        onSelect(page);
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: kSpace16),
        child: Stack(
          alignment: Alignment.center,
          children: [
            Text(
              page.tabLabel,
              style: TextStyle(
                color: color,
                fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
              ),
            ),
            Positioned(
              left: 8,
              right: 8,
              bottom: 4,
              child: IgnorePointer(
                child: AnimatedOpacity(
                  opacity: selected ? 1 : 0,
                  duration: const Duration(milliseconds: 150),
                  child: Container(
                    height: 3,
                    decoration: BoxDecoration(
                      color: cs.primary,
                      borderRadius: BorderRadius.circular(kRadius4),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
    // 总览的短名已经等于工具页标题，不再挂重复 tooltip。
    return page == LibraryInfoPage.overview
        ? tab
        : Tooltip(message: page.label, child: tab);
  }
}
