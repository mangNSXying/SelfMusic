import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/navigation_provider.dart';
import '../theme/app_spacing.dart';
import '../theme/app_theme.dart';
import '../utils/motion.dart';
import 'settings_layout.dart';

/// 连续滚动的设置页：六个分区排在同一张页面上。
///
/// 侧栏入口不再「换页」，而是**定位**到对应分区；顶栏标题与侧栏高亮跟随
/// 当前看到的分区（`NavigationProvider.settingsInView`）。滚动不改路由，所以
/// 返回键与会话恢复语义都不受影响。
class SettingsScrollPage extends StatefulWidget {
  const SettingsScrollPage({
    super.key,
    required this.items,
    required this.bodyOf,
    this.initial,
  });

  /// 分区顺序（决定页面顺序与页头）。
  final List<SettingsItem> items;

  /// 分区内容；调用方负责给出各分区的面板。
  final Widget Function(SettingsItem item) bodyOf;

  /// 进入时定位到的分区（路由里请求的那个）。null = 停在顶部。
  final SettingsItem? initial;

  @override
  State<SettingsScrollPage> createState() => _SettingsScrollPageState();
}

class _SettingsScrollPageState extends State<SettingsScrollPage> {
  final ScrollController _scroll = ScrollController();

  /// 各分区页头，用来量「这一段现在在哪」。
  final Map<SettingsItem, GlobalKey> _headerKeys = {};

  NavigationProvider? _nav;

  /// 跳到非第一个分区时首帧先不显示，避免「从顶部闪一下再跳」。
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    for (final item in widget.items) {
      _headerKeys[item] = GlobalKey();
    }
    _scroll.addListener(_syncInView);
    // 首帧之后才量得到页头位置。
    WidgetsBinding.instance
        .addPostFrameCallback((_) => _afterFirstLayout(widget.initial));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nav = context.read<NavigationProvider>();
    if (identical(nav, _nav)) return;
    _nav?.settingsScrollRequest.removeListener(_onScrollRequest);
    _nav = nav;
    nav.settingsScrollRequest.addListener(_onScrollRequest);
  }

  @override
  void dispose() {
    _nav?.settingsScrollRequest.removeListener(_onScrollRequest);
    _scroll.dispose();
    super.dispose();
  }

  void _afterFirstLayout(SettingsItem? target) {
    if (!mounted) return;
    final to = target ?? _nav?.settings;
    if (to != null) _scrollToSection(to, animate: false);
    if (!_ready) setState(() => _ready = true);
    _syncInView();
  }

  void _onScrollRequest() {
    final nav = _nav;
    if (nav == null) return;
    _scrollToSection(nav.settingsScrollRequest.value.$2, animate: true);
  }

  /// 页头相对滚动视图顶部的距离；还没布局时返回 null。
  double? _headerOffset(SettingsItem item) {
    final ctx = _headerKeys[item]?.currentContext;
    final page = context.findRenderObject();
    if (ctx == null || page is! RenderBox || !page.hasSize) return null;
    final box = ctx.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero, ancestor: page).dy;
  }

  void _scrollToSection(SettingsItem item,
      {required bool animate, int attempt = 0}) {
    if (!mounted) return;
    final dy = _headerOffset(item);
    if (dy == null) {
      // 还没排过版：等下一帧再来（有上限，避免死循环）。
      if (attempt >= 2) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _scrollToSection(item, animate: animate, attempt: attempt + 1);
        }
      });
      WidgetsBinding.instance.ensureVisualUpdate();
      return;
    }
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    if (!position.hasContentDimensions) return;
    final target =
        (_scroll.offset + dy).clamp(0.0, position.maxScrollExtent).toDouble();
    if (animate) {
      _scroll.animateTo(target,
          duration: kPageMotion, curve: kPageMotionCurve);
    } else {
      _scroll.jumpTo(target);
    }
    _syncInView();
  }

  /// 顶栏标题 / 侧栏高亮的唯一来源：最后一个「页头已经到顶」的分区。
  void _syncInView() {
    final nav = _nav;
    if (nav == null) return;
    final atBottom = _scroll.hasClients &&
        _scroll.position.hasContentDimensions &&
        _scroll.position.pixels >= _scroll.position.maxScrollExtent - 1;
    // 滚到底时，最后一个分区可能短到页头永远顶不满，仍应算作「看到了它」。
    var current = atBottom ? widget.items.last : widget.items.first;
    if (!atBottom) {
      for (final item in widget.items) {
        final dy = _headerOffset(item);
        if (dy != null && dy <= kSpace8) current = item;
      }
    }
    if (nav.settingsInView.value != current) {
      nav.settingsInView.value = current;
    }
  }

  @override
  Widget build(BuildContext context) {
    final page = SettingsPage(
      controller: _scroll,
      children: [
        for (final item in widget.items)
          SettingsSectionBlock(
            item: item,
            headerKey: _headerKeys[item],
            showGap: item != widget.items.first,
            child: widget.bodyOf(item),
          ),
      ],
    );
    // 首屏要跳到后面的分区时，等跳完再显示。
    // 注意**不要**改动树的形状（Opacity 一直在）：换掉外层会让 ScrollPosition
    // 重建、跳转白做。
    final hide = !_ready &&
        widget.initial != null &&
        widget.initial != widget.items.first;
    return Opacity(opacity: hide ? 0 : 1, child: page);
  }
}
