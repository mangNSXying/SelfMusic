import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../providers/navigation_provider.dart';
import '../../services/haptics.dart';
import '../../widgets/table_mode_toggle.dart';
import '../../widgets/top_tab_bar.dart';

/// 歌曲统计工具页的内部页签：总览 / 元数据 / 歌手 / 格式 / 播放 / 流量。
///
/// 视觉与交互样式统一走 [TopTabBar]（与内容页分组导航同一套）；
/// 切换走 [NavigationProvider.openLibraryInfo]，明细之间为同层替换。
///
/// 右侧固定挂「表格/卡片」与「冻结首列」两个开关：本行为页签栏常驻，
/// 各子页共用，切页签或切形态都不会让按钮换位置。
class LibraryInfoTabBar extends StatelessWidget {
  final LibraryInfoPage current;
  final ValueChanged<LibraryInfoPage> onSelect;

  /// 宽屏才显示右侧开关（窄屏一律卡片，开关无意义）。
  final bool showViewControls;

  /// 滑动档跟手页码（含拖拽小数）；null = 静止选中 [current]。
  final ValueListenable<double>? pageOffset;

  const LibraryInfoTabBar({
    super.key,
    required this.current,
    required this.onSelect,
    this.showViewControls = false,
    this.pageOffset,
  });

  @override
  Widget build(BuildContext context) {
    final offset = pageOffset;
    if (offset == null) return _buildBar(current.index.toDouble());
    return ValueListenableBuilder<double>(
      valueListenable: offset,
      builder: (context, page, _) => _buildBar(page),
    );
  }

  Widget _buildBar(double activePage) {
    return TopTabBar(
      activePage: activePage,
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
