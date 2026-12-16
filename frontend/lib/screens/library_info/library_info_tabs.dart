import 'package:flutter/material.dart';

import '../../providers/navigation_provider.dart';
import '../../services/haptics.dart';
import '../../widgets/table_mode_toggle.dart';
import '../../widgets/top_tab_bar.dart';

/// 歌曲信息工具页的内部页签：总览 / 元数据 / 歌手 / 格式 / 播放。
///
/// 视觉与交互样式统一走 [TopTabBar]（与内容页分组导航同一套）；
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
    return TopTabBar(
      activePage: current.index.toDouble(),
      indicatorDuration: const Duration(milliseconds: 150),
      trailing: showViewControls ? const LibraryInfoViewControls() : null,
      tabs: [
        for (final page in LibraryInfoPage.values)
          TopTab(
            key: ValueKey('library-info-tab-${page.name}'),
            label: page.tabLabel,
            // 总览的短名已经等于工具页标题，不再挂重复 tooltip。
            tooltip: page == LibraryInfoPage.overview ? null : page.label,
            onTap: () {
              Haptics.fire(HapticStrength.selection);
              onSelect(page);
            },
          ),
      ],
    );
  }
}
