import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../providers/navigation_provider.dart';
import 'list_selection.dart';

/// 把页面的 [selection] 接入统一返回链：多选模式是导航返回链上的一级
/// （见 DEVELOPER.md「导航层级与返回」）。
///
/// 多选激活且所在表面可见（`TickerMode` 启用；被内容栈盖住的页、离屏分组 /
/// 播放页横滑带会关闭）时注册到 [NavigationProvider]；返回指令先退出最上层
/// 多选，再交给页面导航。页内没有 [NavigationProvider]（如独立组件测试）时
/// 自动跳过注册。
mixin SelectionBackLevelMixin<T extends StatefulWidget> on State<T> {
  /// 当前页的多选状态。
  Selection<dynamic> get selection;

  /// 执行退出多选（通常 `setState(() => selection.cancel())`）。
  void cancelSelection();

  NavigationProvider? _selectionNav;
  Object? _selectionToken;
  bool _surfaceVisible = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // TickerMode 关闭代表所在表面被盖住或不在当前分组/横滑页。
    _surfaceVisible = TickerMode.valuesOf(context).enabled;
    _syncSelectionBackLevel();
  }

  @override
  void dispose() {
    _unregisterSelectionBackLevel();
    super.dispose();
  }

  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    // 所有选择变更都经 setState 生效；统一在此刷新注册，避免漏点。
    _syncSelectionBackLevel();
  }

  /// 在非 setState 路径（如 didUpdateWidget 内直接取消选择）后手动刷新注册。
  void syncSelectionBackLevel() => _syncSelectionBackLevel();

  void _syncSelectionBackLevel() {
    if (mounted && _surfaceVisible && selection.active) {
      final nav = context.read<NavigationProvider?>();
      if (nav == null) {
        _unregisterSelectionBackLevel();
        return;
      }
      if (!identical(_selectionNav, nav)) {
        _unregisterSelectionBackLevel();
        _selectionNav = nav;
      }
      _selectionToken ??= nav.registerSelectionLevel(_onSelectionBack);
      return;
    }
    _unregisterSelectionBackLevel();
  }

  void _unregisterSelectionBackLevel() {
    final nav = _selectionNav;
    final token = _selectionToken;
    _selectionToken = null;
    if (nav != null && token != null) nav.unregisterSelectionLevel(token);
  }

  void _onSelectionBack() {
    _selectionToken = null;
    if (!mounted) return;
    cancelSelection();
  }
}
