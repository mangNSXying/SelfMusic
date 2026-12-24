import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../data/local/app_settings.dart';
import '../../layout/screen_metrics.dart';
import '../../providers/direct_source_manager.dart';
import '../../providers/navigation_provider.dart';
import '../../utils/motion.dart';
import '../../widgets/page_transition.dart';
import 'artist_detail_screen.dart';
import 'format_detail_screen.dart';
import 'library_info_overview.dart';
import 'library_info_tabs.dart';
import 'meta_detail_screen.dart';
import 'play_detail_screen.dart';
import 'traffic_detail_screen.dart';

/// 歌曲信息工具页（L2 内容栈）：页签 + 总览 / 4 个明细页。
///
/// 「表格/卡片」「冻结首列」两个开关固定挂在页签栏右侧：本组件是五个子页的
/// 共同父级，开关放这里才能做到切页签、切形态都不换位置。
///
/// 切页签照内容页的做法：**页签栏不动，只有内容区按方向进出**（进/退方向由
/// 页签序号差决定，滑出方向与滑入方向相反），档位取全局「切换动画」。
class LibraryInfoContent extends StatefulWidget {
  const LibraryInfoContent({super.key, required this.page});

  final LibraryInfoPage page;

  @override
  State<LibraryInfoContent> createState() => _LibraryInfoContentState();
}

class _LibraryInfoContentState extends State<LibraryInfoContent> {
  /// 切页方向：+1 = 往后翻（新页从右侧进），-1 = 往回翻（从左侧进）。
  int _dir = 1;

  @override
  void didUpdateWidget(LibraryInfoContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.page != oldWidget.page) {
      _dir = widget.page.index > oldWidget.page.index ? 1 : -1;
    }
  }

  Widget _bodyOf(LibraryInfoPage page) => switch (page) {
        LibraryInfoPage.overview => const LibraryInfoScreen(),
        LibraryInfoPage.meta => const MetaDetailScreen(),
        LibraryInfoPage.artists => const ArtistDetailScreen(),
        LibraryInfoPage.formats => const FormatDetailScreen(),
        LibraryInfoPage.play => const PlayDetailScreen(),
        LibraryInfoPage.traffic => const TrafficDetailScreen(),
      };

  @override
  Widget build(BuildContext context) {
    // 窄屏一律卡片，开关无意义，直接不显示。
    final wide = ScreenMetrics.of(context).isWide;
    final transition =
        context.watch<DirectSourceManager>().settings.playerTransition;
    final page = KeyedSubtree(
      key: ValueKey<LibraryInfoPage>(widget.page),
      child: _bodyOf(widget.page),
    );
    return Column(
      children: [
        LibraryInfoTabBar(
          current: widget.page,
          showViewControls: wide,
          onSelect: (p) =>
              context.read<NavigationProvider>().openLibraryInfo(p),
        ),
        const Divider(height: 1),
        Expanded(
          child: transition == PlayerTransition.none
              ? page
              : AnimatedSwitcher(
                  duration: kPageMotion,
                  switchInCurve: kPageMotionCurve,
                  switchOutCurve: Curves.easeInCubic,
                  // 两页都要拿满内容区（新页常驻的 Expanded/ListView 在松约束下
                  // 会报 unbounded flex），所以自己给一层紧约束的 Stack。
                  layoutBuilder: (current, previous) => Stack(
                    fit: StackFit.expand,
                    children: [
                      // 退场页只是残影：不接输入，避免 300ms 内误点到正在离开的页。
                      for (final old in previous) IgnorePointer(child: old),
                      if (current != null) current,
                    ],
                  ),
                  transitionBuilder: _transitionOf(transition),
                  child: page,
                ),
        ),
      ],
    );
  }

  Widget Function(Widget, Animation<double>) _transitionOf(
      PlayerTransition transition) {
    final backdrop = Theme.of(context).scaffoldBackgroundColor;
    return (child, anim) {
      // 进场页从 `_dir` 侧滑入，退场页往反向滑出：AnimatedSwitcher 给退场页的
      // 动画是反向的（1→0），所以两支都按 anim 求值即可。
      final incoming = (child.key as ValueKey<LibraryInfoPage>?)?.value ==
          widget.page;
      final dir = _dir.toDouble();
      return pageTransition(
        transition,
        child,
        anim,
        slideOffset: Offset(incoming ? dir : -dir, 0),
        backdrop: backdrop,
      );
    };
  }
}
