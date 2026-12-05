import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/direct_source_manager.dart';
import 'toolbar_icon_button.dart';

/// 歌曲信息子页读取「表格 / 卡片」「冻结首列」两个开关的辅助 mixin。
///
/// 两个开关本身常驻页签栏右侧（见 `LibraryInfoTabBar` 的
/// `LibraryInfoViewControls`），这里只负责让子页**感知到变化**。
///
/// 关键点：不 `watch<DirectSourceManager>`。那样每次切换都会让子页的
/// `didChangeDependencies` 重跑，进而重新调度全库后台查询（元数据页是
/// 14 列 JOIN 歌词表的全表扫描）——切换卡顿的根因就在这里。
/// 改订阅 `libraryInfoViewRevision`：只翻一个 int，只驱动 setState 重绘。
mixin LibraryInfoTableState<T extends StatefulWidget> on State<T> {
  ValueNotifier<int>? _revision;

  /// 当前是否表格形态。
  bool get tableEnabled =>
      context.read<DirectSourceManager>().settings.libraryInfoTable;

  /// 当前是否冻结首列（仅表格形态有意义）。
  bool get freezeEnabled =>
      context.read<DirectSourceManager>().settings.libraryInfoFreezeFirst;

  /// 订阅视图形态变化（在 `didChangeDependencies` 里调用）。
  void watchLibraryInfoView() {
    final direct = context.read<DirectSourceManager>();
    if (identical(_revision, direct.libraryInfoViewRevision)) return;
    _revision?.removeListener(_onViewChanged);
    _revision = direct.libraryInfoViewRevision..addListener(_onViewChanged);
  }

  void _onViewChanged() {
    if (mounted) setState(() {});
  }

  /// 解除订阅（在 `dispose` 里调用）。
  void unwatchLibraryInfoView() {
    _revision?.removeListener(_onViewChanged);
    _revision = null;
  }
}

/// 页签栏右侧的两个开关：表格/卡片 + 冻结首列。
///
/// 只订阅 `libraryInfoViewRevision`（一个 int），**不 watch 整个 provider**：
/// 后者会在每次切换时把五个子页的 `didChangeDependencies` 一起惊醒，
/// 触发全库后台查询重跑——那正是切换卡顿的根因。
class LibraryInfoViewControls extends StatelessWidget {
  const LibraryInfoViewControls({super.key});

  @override
  Widget build(BuildContext context) {
    final direct = context.read<DirectSourceManager>();
    final settings = direct.settings;
    return ValueListenableBuilder<int>(
      valueListenable: direct.libraryInfoViewRevision,
      builder: (context, _, __) {
        final table = settings.libraryInfoTable;
        final freeze = settings.libraryInfoFreezeFirst;
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            TableModeToggle(
              table: table,
              onChanged: (v) {
                settings.libraryInfoTable = v;
                direct.libraryInfoViewChanged();
              },
            ),
            // 冻结首列只在表格态有意义；卡片态置灰但不隐藏（位置固定）。
            ToolbarIconButton(
              tooltip: freeze ? '取消冻结首列' : '冻结首列',
              icon: freeze ? Icons.push_pin : Icons.push_pin_outlined,
              color: table ? null : Theme.of(context).disabledColor,
              onPressed: table
                  ? () {
                      settings.libraryInfoFreezeFirst = !freeze;
                      direct.libraryInfoViewChanged();
                    }
                  : null,
            ),
          ],
        );
      },
    );
  }
}

/// 表格/卡片切换按钮：形态与集合页的 `ViewModeToggle` 一致。
class TableModeToggle extends StatelessWidget {
  /// 当前是否表格形态。
  final bool table;
  final ValueChanged<bool> onChanged;

  const TableModeToggle({
    super.key,
    required this.table,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return ToolbarIconButton(
      tooltip: table ? '切换为卡片' : '切换为表格',
      icon: table ? Icons.grid_view : Icons.table_rows,
      onPressed: () => onChanged(!table),
    );
  }
}
