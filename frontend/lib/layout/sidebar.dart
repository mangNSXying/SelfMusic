import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/navigation_provider.dart';
import '../screens/settings/settings_focus.dart';
import '../screens/settings/settings_search_index.dart';
import '../services/haptics.dart';
import '../theme/app_theme.dart';
import '../theme/app_surfaces.dart';
import '../theme/theme_provider.dart';
import '../utils/app_exit.dart';
import 'screen_metrics.dart';
import '../widgets/app_icons.dart';
import '../widgets/search_input.dart';
import '../theme/app_spacing.dart';

/// 侧边导航栏：主要承载设置分区 + 底部明暗切换/退出。
class Sidebar extends StatelessWidget {
  const Sidebar({super.key});

  @override
  Widget build(BuildContext context) {
    // 订阅收窄（T007）：侧栏只关注当前设置分区（高亮）；区段/搜索/播放页变更
    // 不再重建侧栏。
    final nav = context.read<NavigationProvider>();
    final settings =
        context.select<NavigationProvider, SettingsItem?>((n) => n.settings);
    final theme = context.watch<ThemeProvider>();

    // 用 Material 承载底色：ListTile 的选中底色/墨迹画在最近的 Material 上，
    // 若外层是 ColoredBox 会被盖住（选中分区看不出高亮）。
    //
    // 侧栏是**贴边面板**：无圆角、无描边。与内容区的分界由 `AppShell` 在内容
    // 列一侧铺的渐变遮罩表达（见 `AppSurfaces.edgeScrim`）—— 遮罩必须画在
    // 内容之上，画在面板内会被面板自己的实色填充盖住。
    //
    // 宽度**必须在这里钉死**：宽屏外层 `AppShell` 虽已给了 `kSidebarWidth`，
    // 但窄屏走的是 `Scaffold.drawer`，那里没有宽度约束，而 Material 的 Drawer
    // 默认约束是 `BoxConstraints.expand(width: 304)`——`expand` 会在窗口更窄时
    // 把侧栏拉到满屏。固定宽度让两种形态一致。
    return SizedBox(
      width: kSidebarWidth,
      child: Material(
        color: surfacesOf(context).raised,
        child: SafeArea(
          child: LayoutBuilder(
            builder: (context, constraints) {
              // 矮窗口（手机横屏/小窗抽屉）下底栏改为可滚动，与列表各占
              // 剩余高度的一半；正常高度仍保持列表自适应 + 底栏常驻。
              if (constraints.maxHeight < 520) {
                return Column(
                  children: [
                    const _Header(),
                    Expanded(
                        child: _SettingsList(nav: nav, selected: settings)),
                    const Divider(height: 1),
                    Flexible(
                      fit: FlexFit.loose,
                      child: SingleChildScrollView(
                          child: _BottomBar(theme: theme)),
                    ),
                  ],
                );
              }
              return Column(
                children: [
                  const _Header(),
                  Expanded(child: _SettingsList(nav: nav, selected: settings)),
                  const Divider(height: 1),
                  _BottomBar(theme: theme),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

/// 侧栏若位于 `Scaffold.drawer` 中则收起抽屉。
///
/// 用 `Scaffold.hasDrawer` 而不是窗口宽窄判断：播放页/横屏里的侧栏也是
/// 「非常驻抽屉」，宽屏下同样要在选中后收起；宽屏 AppShell 的常驻侧栏没有
/// drawer 属性，不受影响。
void _closeDrawerIfAny(BuildContext context) {
  final scaffold = Scaffold.maybeOf(context);
  if (scaffold != null && scaffold.hasDrawer) scaffold.closeDrawer();
}

class _Header extends StatelessWidget {
  const _Header();

  /// 点标题行回内容页：切回当前分组（清空内容栈、退出播放页）。
  /// 与顶栏点当前分组同一路径，抽屉形态同时收起抽屉。
  void _backToContent(BuildContext context) {
    final nav = context.read<NavigationProvider>();
    nav.select(nav.section);
    _closeDrawerIfAny(context);
  }

  @override
  Widget build(BuildContext context) {
    final title = Text(
      'SelfMusic',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: Theme.of(context)
          .textTheme
          .titleLarge
          ?.copyWith(fontWeight: FontWeight.bold),
    );
    // 浅色背景用 selfmusic.png，深色背景用 selfmusic-black.png。
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final logo = Image.asset(
      isDark ? 'assets/selfmusic-black.png' : 'assets/selfmusic.png',
      width: 34,
      height: 34,
      fit: BoxFit.cover,
    );
    return InkWell(
      onTap: () => _backToContent(context),
      child: Padding(
        padding: const EdgeInsets.symmetric(
            horizontal: kSpace16, vertical: kSpace16),
        child: Row(
          children: [
            ClipRRect(
                borderRadius: BorderRadius.circular(kRadius8), child: logo),
            const SizedBox(width: kSpace12),
            // 大字号下标题不撑破 260 宽的侧栏
            Expanded(child: title),
          ],
        ),
      ),
    );
  }
}

class _SettingsList extends StatefulWidget {
  final NavigationProvider nav;
  final SettingsItem? selected;
  const _SettingsList({required this.nav, required this.selected});

  @override
  State<_SettingsList> createState() => _SettingsListState();
}

class _SettingsListState extends State<_SettingsList> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  void _onQueryChanged(String value) {
    setState(() => _query = value.trim());
  }

  void _clearSearch() {
    _searchCtrl.clear();
    setState(() => _query = '');
  }

  void _openSection(SettingsItem item) {
    widget.nav.openSettings(item);
    // 抽屉形态选中后收起。
    _closeDrawerIfAny(context);
  }

  void _openResult(SettingsSearchEntry entry) {
    // 先挂行级定位请求，再切分区：目标行首帧即可消费并滚动/高亮。
    // 分区定位要关掉——否则「先滚分区、再滚到行」是两次动画在抢。
    SettingsFocusScope.read(context)?.request(entry.id);
    widget.nav.openSettings(entry.section, scrollToSection: false);
    _clearSearch();
    _closeDrawerIfAny(context);
  }

  @override
  Widget build(BuildContext context) {
    final results =
        _query.isEmpty ? const <SettingsSearchEntry>[] : searchSettings(_query);
    return Column(
      children: [
        Padding(
          padding:
              const EdgeInsets.fromLTRB(kSpace12, kSpace8, kSpace12, kSpace4),
          child: SearchInput(
            controller: _searchCtrl,
            hintText: '搜索设置',
            onChanged: _onQueryChanged,
            onClear: _clearSearch,
          ),
        ),
        const SizedBox(height: kSpace4),
        Expanded(
          child: _query.isEmpty
              ? ValueListenableBuilder<SettingsItem?>(
                  valueListenable: widget.nav.settingsInView,
                  builder: (context, inView, _) {
                    // 高亮跟随「当前看到的分区」；首次同步前用路由里请求的那个。
                    final selected = inView ?? widget.selected;
                    return ListView(
                      padding: kSidebarRowInset
                          .add(const EdgeInsets.symmetric(vertical: kSpace4)),
                      children: [
                        for (final item in SettingsItem.values)
                          ListTile(
                            dense: true,
                            leading: item.appIcon != null
                                ? AppIcon(icon: item.appIcon!)
                                : Icon(item.icon),
                            title: Text(item.label),
                            // 选中底色与 hover 形状都来自 `listTileTheme`，几何同源。
                            selected: selected == item,
                            onTap: () {
                              Haptics.fire(HapticStrength.selection);
                              _openSection(item);
                            },
                          ),
                      ],
                    );
                  },
                )
              : _buildResults(context, results),
        ),
      ],
    );
  }

  Widget _buildResults(
      BuildContext context, List<SettingsSearchEntry> results) {
    if (results.isEmpty) {
      // 与行签同一条左缘：行签内缩 8 + 行内边距 16 = 24。
      return Padding(
        padding: const EdgeInsets.fromLTRB(kSpace24, kSpace16, kSpace24, 0),
        child: Text(
          '没有匹配设置',
          style: TextStyle(
            fontSize: 12,
            color:
                Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
          ),
        ),
      );
    }
    return ListView(
      padding:
          kSidebarRowInset.add(const EdgeInsets.symmetric(vertical: kSpace4)),
      children: [
        for (final entry in results)
          ListTile(
            dense: true,
            leading: entry.section.appIcon != null
                ? AppIcon(icon: entry.section.appIcon!, size: 20)
                : Icon(entry.section.icon, size: 20),
            title: Text(
              entry.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(
              [
                entry.section.label,
                entry.group,
                if (entry.hint != null) entry.hint!,
              ].join(' · '),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11),
            ),
            onTap: () {
              Haptics.fire(HapticStrength.selection);
              _openResult(entry);
            },
          ),
      ],
    );
  }
}

/// 侧栏行的左右内缩。
///
/// 与内容页列表同一思路：行的高亮/选中是圆角块，贴到面板边缘会被裁掉、也读
/// 不出"这是一块"。侧栏固定 [kSidebarWidth] 宽（宽窄窗口都是 260），所以不像
/// 内容页那样按窗口宽窄切换，用固定值。
///
/// 取 8 是为了让行签和上方搜索框的图标对齐：搜索框外边距 12 + 图标内边距 12
/// = 24；行签 8 + `ListTile` 的 16 = 24。
const EdgeInsets kSidebarRowInset = EdgeInsets.symmetric(horizontal: kSpace8);

class _BottomBar extends StatelessWidget {
  final ThemeProvider theme;
  const _BottomBar({required this.theme});

  @override
  Widget build(BuildContext context) {
    final isDark = theme.isDark;
    return Padding(
      // 与上方设置列表同一条内缩：同一面板里不能有两种左缘。
      padding: kSidebarRowInset,
      child: Column(
        children: [
          ListTile(
            dense: true,
            leading: const Icon(Icons.bar_chart_outlined),
            title: const Text('歌曲统计'),
            subtitle: const Text('歌曲统计与分布', style: TextStyle(fontSize: 11)),
            onTap: () {
              Haptics.fire(HapticStrength.selection);
              // 抽屉形态先收起抽屉，再打开内容区工具页。
              _closeDrawerIfAny(context);
              context
                  .read<NavigationProvider>()
                  .openLibraryInfo(LibraryInfoPage.overview);
            },
          ),
          ListTile(
            dense: true,
            leading: const AppIcon(icon: AppIconData.info),
            title: const Text('关于软件'),
            subtitle: const Text('版本与反馈', style: TextStyle(fontSize: 11)),
            onTap: () {
              Haptics.fire(HapticStrength.selection);
              // 抽屉形态先收起抽屉，再打开内容区工具页。
              _closeDrawerIfAny(context);
              context.read<NavigationProvider>().openAbout();
            },
          ),
          ListTile(
            dense: true,
            leading: Icon(_iconFor(theme.mode)),
            title: Text(_labelFor(theme.mode, isDark)),
            onTap: theme.cycleMode,
          ),
          ListTile(
            dense: true,
            leading: const Icon(Icons.logout),
            title: const Text('退出'),
            onTap: () => confirmExitApp(context),
          ),
        ],
      ),
    );
  }
}

IconData _iconFor(ThemeMode m) => switch (m) {
      ThemeMode.system => Icons.brightness_auto,
      ThemeMode.light => Icons.light_mode_outlined,
      ThemeMode.dark => Icons.dark_mode_outlined,
    };

String _labelFor(ThemeMode m, bool effectiveDark) {
  return switch (m) {
    ThemeMode.system => '跟随系统（当前${effectiveDark ? '深色' : '浅色'}）',
    ThemeMode.light => '切换深色',
    ThemeMode.dark => '切换浅色',
  };
}
