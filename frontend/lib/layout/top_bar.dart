import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/navigation_provider.dart';
import '../services/haptics.dart';
import '../theme/app_theme.dart';
import '../utils/motion.dart';
import '../theme/app_spacing.dart';
import '../theme/app_surfaces.dart';
import '../widgets/section_title.dart' show secondaryTextStyle;

/// 顶栏搜索框的最大宽度。
///
/// 不封顶时它是 `Expanded`，窗口越宽拉得越长：超宽窗口上输入框横跨半屏，
/// 提示语和光标离得老远，读起来别扭。封顶后保持一个可读的行长并居中。
const double kTopSearchMaxWidth = 560;

/// 顶栏搜索框右侧的镜像占位宽（左侧汉堡按钮为 IconButton 默认 48 命中区）。
///
/// 居中靠「两侧等宽」实现：只封顶不补占位时，输入框会在按钮右侧的剩余
/// 空间里居中，视觉上整体偏右半个按钮宽。
const double kTopSearchSideSlot = 48;

/// 顶栏：上层 = 汉堡 + 搜索框（提示语随当前区域变化）；下层 = 导航（歌单/喜欢/播放源/歌曲/专辑/歌手）。
///
/// [collapsed] 为窄屏内容页的收起状态：true 时搜索行与分组 Tab 一起收起
/// （只留状态栏占位），由 AppShell 按滚动方向驱动，口径与右下角悬浮按钮一致
/// （向下浏览收起、向上浏览展开、停手保持）。设置/工具页变体不参与收起。
class TopBar extends StatelessWidget {
  final VoidCallback onSidebarToggle;

  /// 内容顶栏收起状态；null = 常显（无外壳的旧用法/测试）。
  final ValueListenable<bool>? collapsed;

  const TopBar({
    super.key,
    required this.onSidebarToggle,
    this.collapsed,
  });

  @override
  Widget build(BuildContext context) {
    // 订阅收窄（T004）：顶栏只关注"设置分区 / 工具页标题"。
    final nav = context.read<NavigationProvider>();
    final (inSettings, _, toolTitle) =
        context.select<NavigationProvider, (bool, SettingsItem?, String?)>(
            (n) => (n.inSettings, n.settings, n.toolPageTitle));

    final Widget bar;
    if (inSettings) {
      bar = _SettingsTopBar(nav: nav, onSidebarToggle: onSidebarToggle);
    } else if (toolTitle != null) {
      bar = _ToolTopBar(
        nav: nav,
        title: toolTitle,
        onSidebarToggle: onSidebarToggle,
      );
    } else {
      bar = _collapsible(
        collapsed,
        Column(
          children: [
            _UpperRow(nav: nav, onSidebarToggle: onSidebarToggle),
            _NavBar(nav: nav),
          ],
        ),
      );
    }
    // 适配手机状态栏：无 AppBar 时顶栏会顶到状态栏，这里让出顶部安全区。
    // 收起时这层占位仍保留，内容不会顶进状态栏。
    //
    // 顶栏**不另起底色**：与内容区同底色，只用一根浅线收口，避免在
    // 内容上方再横一条色带。线以下才是内容（这里也不投阴影——顶栏是
    // Column 的第一个子节点，后面的内容是不透明 Material 且后绘制，会把
    // 向下扩散的阴影整条盖住，写了只是多一遍绘制）。
    final surfaces = surfacesOf(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: surfaces.hairline)),
      ),
      child: SafeArea(bottom: false, child: bar),
    );
  }

  /// 有收起状态时按它收缩；没有则原样返回。
  static Widget _collapsible(ValueListenable<bool>? collapsed, Widget child) {
    if (collapsed == null) return child;
    return ValueListenableBuilder<bool>(
      valueListenable: collapsed,
      child: child,
      builder: (c, hidden, body) =>
          _CollapsedHeight(hidden: hidden, child: body!),
    );
  }
}

/// 在「原高 ↔ 0」之间收缩（顶部对齐裁切），时长/曲线与全 App 页面动效一致。
///
/// 子树保持挂载：搜索框的 controller/focus 在收起再展开后不丢。
class _CollapsedHeight extends StatelessWidget {
  final bool hidden;
  final Widget child;
  const _CollapsedHeight({required this.hidden, required this.child});

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: hidden ? 1 : 0),
      duration: kPageMotion,
      curve: kPageMotionCurve,
      child: child,
      builder: (c, t, body) => ClipRect(
        child: Align(
          alignment: Alignment.topCenter,
          heightFactor: 1 - t,
          child: body,
        ),
      ),
    );
  }
}

class _UpperRow extends StatefulWidget {
  final NavigationProvider nav;
  final VoidCallback onSidebarToggle;
  const _UpperRow({required this.nav, required this.onSidebarToggle});

  @override
  State<_UpperRow> createState() => _UpperRowState();
}

class _UpperRowState extends State<_UpperRow> {
  /// 输入状态由 State 持有：build 中新建 controller 会让输入法每次按键
  /// 收到非法 selection/composing（-1），表现为"输入后失焦、键盘收起"。
  late final TextEditingController _searchCtrl;
  late final FocusNode _searchFocus;

  @override
  void initState() {
    super.initState();
    _searchCtrl = TextEditingController(text: widget.nav.search);
    _searchFocus = FocusNode();
    widget.nav.addListener(_syncFromNav);
    _searchCtrl.addListener(_onTextChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _maybeFocusSearch());
  }

  @override
  void dispose() {
    widget.nav.removeListener(_syncFromNav);
    _searchCtrl.removeListener(_onTextChanged);
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  /// 外部清空（clearSearch）时同步文本；只改文本、给合法光标位，保留焦点。
  void _syncFromNav() {
    _maybeFocusSearch();
    if (widget.nav.search == _searchCtrl.text) return;
    _searchCtrl.value = TextEditingValue(
      text: widget.nav.search,
      selection: TextSelection.collapsed(offset: widget.nav.search.length),
    );
  }

  void _maybeFocusSearch() {
    if (!mounted || !widget.nav.consumeSearchFocusRequest()) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocus.requestFocus();
    });
  }

  /// clear 图标随文本自更新（不再依赖整树重建）。
  void _onTextChanged() => setState(() {});

  @override
  Widget build(BuildContext context) {
    final nav = widget.nav;
    // 提示语随区域变化（源名/源内歌曲/歌单歌曲……）；输入期间不变，
    // 故不会因每次按键重建输入行。
    final hint =
        context.select<NavigationProvider, String>((n) => n.searchHint);
    return Padding(
      padding:
          const EdgeInsets.symmetric(horizontal: kSpace8, vertical: kSpace8),
      child: LayoutBuilder(builder: (context, constraints) {
        // 搜索框封顶后，右侧补一个与汉堡按钮等宽的占位。
        // 只封顶不补占位的话，输入框会在「按钮右侧的剩余区」里居中，
        // 看起来整体偏右半个按钮宽。窄屏补上会白占宽度，所以只在
        // 输入框已达上限（窗口够宽）时才补。
        final capSearch = constraints.maxWidth >=
            kTopSearchMaxWidth + 2 * (kTopSearchSideSlot + kSpace4);
        return Row(
          children: [
            IconButton(
                icon: const Icon(Icons.menu),
                tooltip: '伸缩侧边栏',
                onPressed: widget.onSidebarToggle),
            const SizedBox(width: kSpace4),
            Expanded(
              child: Center(
                child: ConstrainedBox(
                  constraints:
                      const BoxConstraints(maxWidth: kTopSearchMaxWidth),
                  child: TextField(
                    controller: _searchCtrl,
                    focusNode: _searchFocus,
                    onChanged: (v) => nav.setSearch(v),
                    onSubmitted: (v) {
                      nav.setSearch(v);
                      // 键盘「搜索/完成」视为手动收起输入框 → 失焦（焦点保持仅限搜索期）。
                      _searchFocus.unfocus();
                    },
                    onTapOutside: (_) => _searchFocus.unfocus(),
                    textAlignVertical: TextAlignVertical.center,
                    textInputAction: TextInputAction.search,
                    // 输入文字保持默认字号（不覆盖）；提示语 13 比它小一档。
                    //
                    // 这里必须显式给 `style` 一个**非空**的样式：Material 用输入
                    // 文字的 font metrics 定位提示语，`style` 为 null 时它回退到
                    // 主题的 `bodyLarge`（其 fontSize 为 null，实际落到引擎默认 14），
                    // 提示语字号一变，两者行高就不再一致。
                    //
                    // 已知限制：提示语比输入文字小，就会有约 (字号差 × 1px) 的竖直
                    // 偏移。实测 14/13 差 1px、14/13.5 才完全抵消；要彻底归零就得
                    // 让两者同字号。这里选择保留 1px 差以换取「提示语更小」的层次。
                    style: const TextStyle(fontSize: 14),
                    decoration: InputDecoration(
                      hintText: hint,
                      // 提示语比输入文字小一档，层次更清楚。
                      hintStyle: secondaryTextStyle(context, fontSize: 13),
                      // 图标自带左右内边距：这是唯一能同时撑开「字段→图标」与
                      // 「图标→文字」的办法。`prefixIcon` 存在时 `contentPadding`
                      // 的横向值会被忽略（实测 h12 与 h0 的图标→文字都是 4px），
                      // 而放大 `prefixIconConstraints` 只会把图标整体右移、间隙不变。
                      prefixIcon: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: kSpace12),
                        child: Icon(Icons.search),
                      ),
                      prefixIconConstraints:
                          const BoxConstraints(minHeight: kSpace24),
                      isDense: true,
                      // 横向保留 12：它管的是**无图标一侧**（右侧清除按钮/文字右缘），
                      // 与上面的图标内边距配合，使输入框左右两端都有留白。
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: kSpace12, vertical: kSpace8),
                      suffixIcon: _searchCtrl.text.isEmpty
                          ? null
                          : IconButton(
                              icon: const Icon(Icons.clear, size: 18),
                              tooltip: '清空搜索',
                              onPressed: () {
                                // 仅清空并保持焦点（手动去焦用键盘收起/点击别处）。
                                _searchCtrl.clear();
                                nav.clearSearch();
                                _searchFocus.requestFocus();
                              },
                            ),
                    ),
                  ),
                ),
              ),
            ),
            if (capSearch) ...[
              const SizedBox(width: kSpace4),
              const SizedBox(width: kTopSearchSideSlot),
            ],
          ],
        );
      }),
    );
  }
}

class _NavBar extends StatefulWidget {
  final NavigationProvider nav;
  const _NavBar({required this.nav});

  @override
  State<_NavBar> createState() => _NavBarState();
}

class _NavBarState extends State<_NavBar> with SingleTickerProviderStateMixin {
  final ScrollController _scroll = ScrollController();

  /// 条带实际显示的页码：拖拽/邻项切换由 [NavigationProvider.pageOffset]
  /// 逐帧驱动；隔项切换时 pageOffset 一步跳多页（PageView 直接跳页 +
  /// 整页滑入），这里补一段 [kPageMotion] 插值，让条带与高亮也滚动过去。
  late final ValueNotifier<double> _shownPage;
  late final AnimationController _jumpCtrl;
  late final CurvedAnimation _jumpCurve;
  Tween<double>? _jumpTween;
  late double _targetPage;

  /// 单帧跳变超过一页才算隔项切换；拖拽/吸附每帧远小于一页。
  static const double _jumpThreshold = 1.0;

  @override
  void initState() {
    super.initState();
    _targetPage = widget.nav.pageOffset.value;
    _shownPage = ValueNotifier<double>(_targetPage);
    _jumpCtrl = AnimationController(vsync: this, duration: kPageMotion);
    _jumpCurve = CurvedAnimation(parent: _jumpCtrl, curve: kPageMotionCurve);
    _jumpCtrl.addListener(_onJumpTick);
    widget.nav.pageOffset.addListener(_onPageOffset);
    // 首帧布局后条带才拿到 maxScrollExtent：先对齐到当前分组，
    // 避免挂载时停在最左端（恢复的非首个分组可能不在可视区）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _followStrip(_shownPage.value);
    });
  }

  @override
  void dispose() {
    widget.nav.pageOffset.removeListener(_onPageOffset);
    _jumpCurve.dispose();
    _jumpCtrl.dispose();
    _shownPage.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onJumpTick() {
    final tween = _jumpTween;
    if (tween != null) _shownPage.value = tween.transform(_jumpCurve.value);
  }

  void _onPageOffset() {
    final page = widget.nav.pageOffset.value;
    final far = (page - _targetPage).abs() > _jumpThreshold;
    _targetPage = page;
    if (far) {
      _jumpTween = Tween<double>(begin: _shownPage.value, end: page);
      _jumpCtrl.forward(from: 0);
    } else {
      _jumpCtrl.stop();
      _jumpTween = null;
      _shownPage.value = page;
    }
  }

  /// 条带跟随：按显示页码比例滚动（jumpTo 不触发 ValueNotifier，无重建循环）。
  void _followStrip(double page) {
    if (!_scroll.hasClients) return;
    final max = _scroll.position.maxScrollExtent;
    if (max <= 0) return;
    final target = max *
        (page.clamp(0.0, NavSection.values.length - 1.0) /
            (NavSection.values.length - 1));
    if ((_scroll.offset - target).abs() > 0.5) {
      _scroll.jumpTo(target);
    }
  }

  @override
  Widget build(BuildContext context) {
    // 订阅收窄（T004）：高亮只依赖 `section`；拖拽期跟手条带/高亮由
    // pageOffset（ValueNotifier）独立逐帧驱动，避免每次区段变更牵连整树。
    final section =
        context.select<NavigationProvider, NavSection>((n) => n.section);
    // 窄屏下导航项横排可横向滑动；宽屏下居中分布。
    final colorScheme = Theme.of(context).colorScheme;
    return SizedBox(
      height: 48,
      child: ValueListenableBuilder<double>(
        valueListenable: _shownPage,
        builder: (c, page, _) {
          _followStrip(page);
          return ListView.separated(
            controller: _scroll,
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: kSpace12),
            itemCount: NavSection.values.length,
            separatorBuilder: (_, __) => const SizedBox(width: kSpace4),
            itemBuilder: (c, i) {
              final s = NavSection.values[i];
              // 跟手高亮：按与实时页码的距离在相邻两项间插值。
              final w = (1 - (page - i).abs()).clamp(0.0, 1.0);
              final selected = section == s && w > 0.5;
              final color = Color.lerp(
                  colorScheme.onSurface.withValues(alpha: 0.75),
                  colorScheme.primary,
                  w)!;
              return InkWell(
                borderRadius: BorderRadius.circular(kRadius8),
                onTap: () {
                  Haptics.fire(HapticStrength.selection);
                  widget.nav.select(s);
                },
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: kSpace16),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(s.icon,
                              size: 18,
                              color: Color.lerp(
                                  colorScheme.onSurface.withValues(alpha: 0.6),
                                  colorScheme.primary,
                                  w)),
                          const SizedBox(width: kSpace8),
                          Text(
                            s.label,
                            style: TextStyle(
                              color: color,
                              fontWeight: selected
                                  ? FontWeight.w600
                                  : FontWeight.normal,
                            ),
                          ),
                        ],
                      ),
                    ),
                    // 选中下划线：与文字同色、跟手淡入淡出，宽度贴合图标+文字。
                    Positioned(
                      left: 16,
                      right: 16,
                      bottom: 5,
                      child: Opacity(
                        opacity: w,
                        child: Container(
                          height: 3,
                          decoration: BoxDecoration(
                            color: colorScheme.primary,
                            borderRadius: BorderRadius.circular(kRadius4),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
  }
}

class _SettingsTopBar extends StatelessWidget {
  final NavigationProvider nav;
  final VoidCallback onSidebarToggle;
  const _SettingsTopBar({required this.nav, required this.onSidebarToggle});

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(
              horizontal: kSpace8, vertical: kSpace8),
          child: Row(
            children: [
              IconButton(
                  icon: const Icon(Icons.menu),
                  tooltip: '伸缩侧边栏',
                  onPressed: onSidebarToggle),
              const SizedBox(width: kSpace4),
              IconButton(
                  icon: const Icon(Icons.arrow_back),
                  tooltip: '返回',
                  onPressed: nav.closeSettings),
              const SizedBox(width: kSpace8),
              Text(nav.settings?.label ?? '设置',
                  style: Theme.of(context).textTheme.titleMedium),
            ],
          ),
        ),
      ],
    );
  }
}

/// 歌曲信息等工具页的顶栏：保留侧栏入口 + 返回，不显示分组导航与搜索。
class _ToolTopBar extends StatelessWidget {
  final NavigationProvider nav;
  final String title;
  final VoidCallback onSidebarToggle;
  const _ToolTopBar({
    required this.nav,
    required this.title,
    required this.onSidebarToggle,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(
              horizontal: kSpace8, vertical: kSpace8),
          child: Row(
            children: [
              IconButton(
                  icon: const Icon(Icons.menu),
                  tooltip: '伸缩侧边栏',
                  onPressed: onSidebarToggle),
              const SizedBox(width: kSpace4),
              IconButton(
                  icon: const Icon(Icons.arrow_back),
                  tooltip: '返回',
                  onPressed: () => nav.backToPrevious(keepSearch: true)),
              const SizedBox(width: kSpace8),
              Text(title, style: Theme.of(context).textTheme.titleMedium),
            ],
          ),
        ),
      ],
    );
  }
}
