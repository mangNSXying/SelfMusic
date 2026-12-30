import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:provider/provider.dart';
import '../../providers/navigation_provider.dart';
import '../../layout/screen_metrics.dart';
import '../../models/song.dart';
import '../../theme/app_spacing.dart';

/// 过滤/排序结果快照（raw = 未过滤全集，用于空态提示）。
class SortedResult {
  const SortedResult(this.raw, this.songs);
  final List<Song> raw;
  final List<Song> songs;
}

/// 宽屏详情页标题栏左侧的返回箭头（弹层形态仍用右下/右上关闭）。
///
/// 分栏右栏里同样用它：返回只是把右栏退回上一层/空态（左栏过滤词保留）。
class DetailBackButton extends StatelessWidget {
  const DetailBackButton();

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: const Icon(Icons.arrow_back),
      tooltip: '返回',
      onPressed: () {
        final nav = context.read<NavigationProvider>();
        if (nav.exitSelectionLevel()) return;
        nav.exitDetail(keepSearch: splitDetailActive(context));
      },
    );
  }
}

class EmptyHint extends StatelessWidget {
  final VoidCallback onRefresh;

  /// 空态文案 / 图标与动作（默认「暂无内容」+「刷新/扫描」）。
  final String title;
  final IconData icon;
  final IconData actionIcon;
  final String actionLabel;

  const EmptyHint({
    required this.onRefresh,
    this.title = '暂无内容',
    this.icon = Icons.music_off,
    this.actionIcon = Icons.refresh,
    this.actionLabel = '刷新/扫描',
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon,
              size: 72,
              color:
                  Theme.of(context).colorScheme.primary.withValues(alpha: 0.4)),
          const SizedBox(height: kSpace16),
          Text(title),
          const SizedBox(height: kSpace8),
          TextButton.icon(
              icon: Icon(actionIcon),
              label: Text(actionLabel),
              onPressed: onRefresh),
        ],
      ),
    );
  }
}
