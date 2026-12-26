import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../providers/navigation_provider.dart';
import '../../providers/direct_source_manager.dart';
import '../../layout/screen_metrics.dart';
import '../../theme/app_theme.dart';
import '../../utils/perf_log.dart';
import '../../widgets/collapsible_scroll.dart';
import '../../widgets/content_stack.dart';
import '../about_screen.dart';
import '../library_info/library_info_content.dart';
import '../settings/settings_screen.dart';
import '../sources/source_browse_view.dart';
import '../playlists/playlist_detail_view.dart';
import 'detail_pages.dart';
import 'section_pager.dart';

/// 内容区：常驻六分组基座 + 一条内容栈（设置/歌单/源内/详情/歌曲统计）。
class AppContent extends StatelessWidget {
  const AppContent({super.key});

  /// 冷启动首帧定位：只记第一次 build（后续路由切换不再刷屏）。
  static bool _bootLogged = false;

  @override
  Widget build(BuildContext context) {
    if (!_bootLogged) {
      _bootLogged = true;
      perfLog('boot.firstBuild AppContent');
    }
    // 订阅收窄：只关注分组 + 内容栈版本；搜索/队列/播放页等通知不牵连重建。
    final nav = context.read<NavigationProvider>();
    context.select<NavigationProvider, (NavSection, int)>(
        (n) => (n.section, n.contentRevision));
    // 判屏口径（只在此建立依赖）：窗口宽、侧栏/队列槽变化时内容页跟着重建。
    ScreenMetrics.maybeOf(context);
    final transition =
        context.watch<DirectSourceManager>().settings.playerTransition;
    final split = splitDetailActive(context);
    final routes = nav.contentRoutes;
    // 从播放页打开的临时详情始终整页展示，保留底层分栏的选择和滚动位置。
    final visible = split
        ? [
            for (final (index, route) in routes.indexed)
              if (nav.isPlayerDetail(index) || !_isInlineRoute(route)) route,
          ]
        : routes;
    return ContentStack(
      // 基座与内联详情是顶栏收起的容器：短内容也要能被拖动，故套收起作用域。
      base: const CollapsibleScroll(child: SectionPager()),
      routes: visible,
      builder: contentPageOf,
      transition: transition,
      // 分组变化或分栏/整页切换时内容层直接消失，不残留到新形态上。
      baseKey: '${nav.section.name}/${split ? 'split' : 'full'}',
    );
  }
}

bool _isInlineRoute(ContentRoute route) =>
    route is PlaylistRoute ||
    route is SourceBrowseRoute ||
    route is AlbumDetailRoute ||
    route is ArtistDetailRoute;

Widget contentPageOf(BuildContext context, ContentRoute route) {
  return switch (route) {
    // 设置是**一张连续滚动的页面**：分区切换靠滚动定位，不再换页，
    // 所以这里不带 keyed 子页、也不套切换动画。
    SettingsRoute(:final item) => SettingsScreen(item: item),
    LibraryInfoRoute(:final page) =>
      CollapsibleScroll(child: LibraryInfoContent(page: page)),
    AboutRoute() => const AboutScreen(),
    // 以下整页层走可折叠顶栏，套收起作用域（设置/关于不套）。
    PlaylistRoute(:final id) =>
      CollapsibleScroll(child: PlaylistDetailView(playlistId: id)),
    SourceBrowseRoute(:final sourceKey, :final dir) => CollapsibleScroll(
        child: SourceBrowseView(sourceKey: sourceKey, dirOverride: dir)),
    AlbumDetailRoute() =>
      CollapsibleScroll(child: detailPageOf(context, route)),
    ArtistDetailRoute() =>
      CollapsibleScroll(child: detailPageOf(context, route)),
  };
}
