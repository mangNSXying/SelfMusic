import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../services/haptics.dart';
import '../../theme/app_spacing.dart';
import '../../widgets/app_icons.dart';
import '../../widgets/row_list.dart' show rowListInsetOf;
import '../../widgets/app_panel.dart';

/// 歌曲信息各子页的统一宽度/断点口径。
const double kInfoContentMaxWidth = 1080;
const double kInfoTwoColumnMinWidth = 680;
const double kInfoCardGap = 16;
const double kInfoTableMinWidth = 800;

/// 信息页「真正能放内容」的宽度：外框宽度扣掉左右留白。
///
/// 留白有两层，页内的 `LayoutBuilder` 在外框上，必须自己扣掉：
/// 1. 页面级接缝留白（[rowListInsetOf]，宽屏 16）——由 `LibraryInfoPane` 施加；
/// 2. 页面自身的 16（各页 ListView 的 `EdgeInsets`）。
///
/// 之前这里写死 `- 32`，加上第一层后就会多扣/少扣 32，宽屏直接 Overflow。
double infoContentWidthOf(BuildContext context, double outerWidth) =>
    math.max(
      0,
      math.min(outerWidth, kInfoContentMaxWidth) -
          (kSpace16 + rowListInsetOf(context)) * 2,
    );

/// 占比文案；分母为 0 时显示 `—`。
String infoPercent(int got, int total) =>
    total <= 0 ? '—' : '${(got / total * 100).toStringAsFixed(0)}%';

/// 歌曲信息各子页的统一骨架：工具栏与正文共用同一条宽度基准并居中。
///
/// [maxWidth] 为 null 时不设上限（表格态铺满内容区）；否则居中约束到该宽度
/// （卡片态沿用 [kInfoContentMaxWidth]）。两种形态由页面按当前视图切换，
/// 因为开关是全局的，五个子页会同时处于同一形态，切页签不会横向跳位。
class LibraryInfoPane extends StatelessWidget {
  final Widget? toolbar;
  final Widget child;
  final double? maxWidth;

  const LibraryInfoPane({
    super.key,
    this.toolbar,
    required this.child,
    this.maxWidth = kInfoContentMaxWidth,
  });

  @override
  Widget build(BuildContext context) {
    // 左右让开侧栏/队列的接缝阴影：信息页的左缘与内容页列表行同一基线。
    final side = rowListInsetOf(context);
    final column = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (toolbar != null) toolbar!,
        if (toolbar != null) const SizedBox(height: kSpace4),
        Expanded(child: child),
      ],
    );
    final inset = Padding(
      padding: EdgeInsets.symmetric(horizontal: side),
      child: column,
    );
    if (maxWidth == null) return inset;
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth!),
        child: inset,
      ),
    );
  }
}

/// 详情页首次加载：失败显示重试，否则转圈。
class DetailLoadingGuard extends StatelessWidget {
  final bool failed;
  final VoidCallback onRetry;

  const DetailLoadingGuard({
    super.key,
    required this.failed,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: failed
          ? Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('加载失败'),
                const SizedBox(height: kSpace8),
                OutlinedButton(onPressed: onRetry, child: const Text('重试')),
              ],
            )
          : const CircularProgressIndicator(),
    );
  }
}

/// 详情页「标签 + 值」行；[ok] 非空时在尾部显示对勾/叉号。
class DetailInfoRow extends StatelessWidget {
  final String label;
  final String value;
  final double labelWidth;
  final bool? ok;

  const DetailInfoRow({
    super.key,
    required this.label,
    required this.value,
    this.labelWidth = 150,
    this.ok,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final muted = Theme.of(context)
        .textTheme
        .bodySmall
        ?.copyWith(color: cs.onSurface.withValues(alpha: 0.7));
    final body = ok == null
        ? Theme.of(context).textTheme.bodySmall
        : Theme.of(context).textTheme.bodySmall?.copyWith(
              color: ok! ? null : cs.error,
              fontWeight: ok! ? null : FontWeight.w600,
            );
    return Padding(
      padding:
          const EdgeInsets.symmetric(horizontal: kSpace16, vertical: kSpace4),
      child: Row(
        children: [
          SizedBox(
            width: labelWidth,
            child: Text(label, style: muted),
          ),
          Expanded(
            child: Text(
              value,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: body,
            ),
          ),
          if (ok != null)
            Icon(
              ok! ? Icons.check : Icons.close,
              size: 14,
              color: ok! ? cs.primary : cs.error,
            ),
        ],
      ),
    );
  }
}

/// 统计卡外壳：统一标题、留白与右上角「查看明细」入口。
class InfoCard extends StatelessWidget {
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final Widget child;
  final VoidCallback? onTap;
  final EdgeInsetsGeometry padding;

  const InfoCard({
    super.key,
    required this.title,
    this.subtitle,
    this.trailing,
    required this.child,
    this.onTap,
    this.padding = const EdgeInsets.all(kSpace16),
  });

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final body = Padding(
      padding: padding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: text.titleSmall
                          ?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    if (subtitle != null) ...[
                      const SizedBox(height: kSpace4),
                      Text(
                        subtitle!,
                        style: text.bodySmall?.copyWith(
                          color: cs.onSurface.withValues(alpha: 0.6),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (trailing != null) ...[
                const SizedBox(width: kSpace8),
                trailing!,
              ],
            ],
          ),
          const SizedBox(height: kSpace12),
          child,
        ],
      ),
    );
    return AppPanel(
      child: onTap == null
          ? body
          : InkWell(
              onTap: () {
                Haptics.fire(HapticStrength.light);
                onTap!();
              },
              child: body,
            ),
    );
  }
}

/// 信息卡右上角的「查看明细 >」。
class InfoCardLink extends StatelessWidget {
  const InfoCardLink({super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '查看明细',
          style: Theme.of(context)
              .textTheme
              .bodySmall
              ?.copyWith(color: cs.primary),
        ),
        Icon(Icons.chevron_right, size: 18, color: cs.primary),
      ],
    );
  }
}

/// 概览 KPI：大号数字 + 标签 + 可选说明。
class StatTile extends StatelessWidget {
  final String label;
  final String value;
  final String? hint;
  final Color? valueColor;

  const StatTile({
    super.key,
    required this.label,
    required this.value,
    this.hint,
    this.valueColor,
  });

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: text.headlineSmall?.copyWith(
            fontWeight: FontWeight.w700,
            color: valueColor ?? cs.onSurface,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        const SizedBox(height: kSpace4),
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: text.bodySmall?.copyWith(
            color: cs.onSurface.withValues(alpha: 0.75),
          ),
        ),
        if (hint != null)
          Text(
            hint!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: text.bodySmall?.copyWith(
              color: cs.onSurface.withValues(alpha: 0.5),
            ),
          ),
      ],
    );
  }
}

/// 条状指标项：标签 + 右侧文案（默认百分比）+ 4px 细条。
class CoverageItem {
  final String label;
  final int got;

  /// 右侧文案；null 时显示百分比（例如「84 个 · 66%」）。
  final String? valueLabel;

  const CoverageItem(this.label, this.got, {this.valueLabel});
}

class CoverageCell extends StatelessWidget {
  final String label;
  final int got;
  final int total;

  /// 低于 50% 是否标红（元数据覆盖 = true；分布/占比 = false）。
  final bool lowIsBad;

  /// 右侧文案；null 时显示百分比。
  final String? valueLabel;

  const CoverageCell({
    super.key,
    required this.label,
    required this.got,
    required this.total,
    this.lowIsBad = true,
    this.valueLabel,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final pct = total <= 0 ? 0.0 : (got / total).clamp(0.0, 1.0);
    final low = lowIsBad && pct < 0.5;
    final color = low ? cs.error : cs.primary;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: text.bodySmall?.copyWith(
                  color: cs.onSurface.withValues(alpha: 0.75),
                ),
              ),
            ),
            const SizedBox(width: kSpace8),
            Text(
              valueLabel ?? '${(pct * 100).toStringAsFixed(0)}%',
              style: text.bodySmall?.copyWith(
                color: low ? cs.error : cs.onSurface,
                fontWeight: FontWeight.w600,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
        const SizedBox(height: kSpace4),
        ClipRRect(
          borderRadius: BorderRadius.circular(kRadius4),
          child: LinearProgressIndicator(
            value: pct,
            minHeight: 4,
            backgroundColor: color.withValues(alpha: 0.12),
            color: color,
          ),
        ),
      ],
    );
  }
}

/// 条状指标网格：按可用宽度排 2/3 列。
class CoverageGrid extends StatelessWidget {
  final List<CoverageItem> items;
  final int total;
  final bool lowIsBad;
  final double spacing;
  final double runSpacing;

  const CoverageGrid({
    super.key,
    required this.items,
    required this.total,
    this.lowIsBad = true,
    this.spacing = 20,
    this.runSpacing = 12,
  });

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, c) {
        // 很窄时回退单列，避免「标签 + 数量/百分比」挤成省略号。
        final cols = c.maxWidth >= 620 ? 3 : (c.maxWidth < 320 ? 1 : 2);
        // 预留半像素，避免浮点误差把最后一格挤到下一行。
        final width = (c.maxWidth - spacing * (cols - 1)) / cols - 0.5;
        return Wrap(
          spacing: spacing,
          runSpacing: runSpacing,
          children: [
            for (final item in items)
              SizedBox(
                width: width,
                child: CoverageCell(
                  label: item.label,
                  got: item.got,
                  total: total,
                  lowIsBad: lowIsBad,
                  valueLabel: item.valueLabel,
                ),
              ),
          ],
        );
      },
    );
  }
}

/// 数量 + 百分比文案（「84 个 · 66%」）。
String infoCountLabel(int got, int total, String unit) =>
    '$got $unit · ${infoPercent(got, total)}';

class _InfoPill extends StatelessWidget {
  final IconData? icon;
  final AppIconData? appIcon;
  final String text;
  final bool active;

  const _InfoPill({
    this.icon,
    this.appIcon,
    required this.text,
    required this.active,
  }) : assert(icon != null || appIcon != null);

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = active ? cs.primary : cs.onSurface.withValues(alpha: 0.72);
    return Container(
      padding:
          const EdgeInsets.symmetric(horizontal: kSpace12, vertical: kSpace8),
      decoration: BoxDecoration(
        border: Border.all(
          color: active ? cs.primary.withValues(alpha: 0.6) : cs.outlineVariant,
        ),
        borderRadius: BorderRadius.circular(kRadius16),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (appIcon != null)
            AppIcon(icon: appIcon!, size: 16, color: color)
          else
            Icon(icon, size: 16, color: color),
          const SizedBox(width: kSpace4),
          Text(
            text,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: color,
                  fontWeight: active ? FontWeight.w600 : null,
                ),
          ),
          const SizedBox(width: kSpace4),
          Icon(Icons.arrow_drop_down, size: 18, color: color),
        ],
      ),
    );
  }
}

/// 扁平开关 pill：与筛选/排序 pill 同一视觉（无填充底色）。
class LibraryTogglePill extends StatelessWidget {
  final String label;
  final bool selected;
  final IconData? icon;
  final AppIconData? appIcon;
  final ValueChanged<bool> onChanged;

  const LibraryTogglePill({
    super.key,
    required this.label,
    required this.selected,
    this.icon,
    this.appIcon,
    required this.onChanged,
  }) : assert(icon != null || appIcon != null);

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(kRadius16),
      onTap: () {
        Haptics.fire(HapticStrength.selection);
        onChanged(!selected);
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: kSpace4),
        child: _InfoPill(
          icon: selected ? Icons.check : (appIcon == null ? icon : null),
          appIcon: selected ? null : appIcon,
          text: label,
          active: selected,
        ),
      ),
    );
  }
}

/// 筛选 pill：点开是「全部 / 有缺失 / 缺歌手…」菜单。
class LibraryFilterButton<T> extends StatelessWidget {
  final String label;
  final T value;
  final List<(T, String)> options;
  final ValueChanged<T> onChanged;
  final bool active;

  /// 可选分组名；连续同组选项前插入不可选的分组标题。
  final String Function(T value)? groupOf;

  const LibraryFilterButton({
    super.key,
    required this.label,
    required this.value,
    required this.options,
    required this.onChanged,
    this.active = false,
    this.groupOf,
  });

  @override
  Widget build(BuildContext context) {
    assert(options.isNotEmpty);
    final cs = Theme.of(context).colorScheme;
    final current = options
        .firstWhere((option) => option.$1 == value, orElse: () => options.first)
        .$2;
    return PopupMenuButton<T>(
      tooltip: '筛选',
      position: PopupMenuPosition.under,
      onOpened: () => Haptics.fire(HapticStrength.light),
      onSelected: (v) {
        Haptics.fire(HapticStrength.light);
        onChanged(v);
      },
      itemBuilder: (context) {
        String? group;
        final items = <PopupMenuEntry<T>>[];
        for (final option in options) {
          final g = groupOf?.call(option.$1);
          if (groupOf != null && g != group) {
            group = g;
            items.add(PopupMenuItem<T>(
              enabled: false,
              height: 30,
              child: Text(
                g ?? '',
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: cs.onSurface.withValues(alpha: 0.55),
                      fontWeight: FontWeight.w600,
                    ),
              ),
            ));
          }
          items.add(PopupMenuItem<T>(
            value: option.$1,
            height: 40,
            child: Row(
              children: [
                SizedBox(
                  width: 18,
                  child: option.$1 == value
                      ? Icon(Icons.check, size: 16, color: cs.primary)
                      : null,
                ),
                const SizedBox(width: kSpace8),
                Text(
                  option.$2,
                  style: option.$1 == value
                      ? TextStyle(
                          color: cs.primary,
                          fontWeight: FontWeight.w600,
                        )
                      : null,
                ),
              ],
            ),
          ));
        }
        return items;
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: kSpace4),
        child: _InfoPill(
          icon: Icons.filter_list,
          text: '$label：$current',
          active: active,
        ),
      ),
    );
  }
}

/// 排序 pill：字段 + 方向；当前字段再点一次翻转方向。
class LibrarySortMenu extends StatelessWidget {
  final String label;
  final int value;
  final bool ascending;
  final List<(int, String)> options;
  final ValueChanged<int> onSelected;

  const LibrarySortMenu({
    super.key,
    required this.label,
    required this.value,
    required this.ascending,
    required this.options,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    assert(options.isNotEmpty);
    final cs = Theme.of(context).colorScheme;
    final current = options
        .firstWhere((option) => option.$1 == value, orElse: () => options.first)
        .$2;
    return PopupMenuButton<int>(
      tooltip: '排序',
      position: PopupMenuPosition.under,
      onOpened: () => Haptics.fire(HapticStrength.light),
      onSelected: (v) {
        Haptics.fire(HapticStrength.light);
        onSelected(v);
      },
      itemBuilder: (context) => [
        for (final option in options)
          PopupMenuItem<int>(
            value: option.$1,
            height: 42,
            child: Row(
              children: [
                SizedBox(
                  width: 18,
                  child: option.$1 == value
                      ? Icon(Icons.check, size: 16, color: cs.primary)
                      : null,
                ),
                const SizedBox(width: kSpace8),
                Expanded(
                  child: Text(
                    option.$2,
                    style: option.$1 == value
                        ? TextStyle(
                            color: cs.primary,
                            fontWeight: FontWeight.w600,
                          )
                        : null,
                  ),
                ),
                if (option.$1 == value)
                  Icon(
                    ascending ? Icons.arrow_upward : Icons.arrow_downward,
                    size: 16,
                    color: cs.primary,
                  ),
              ],
            ),
          ),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: kSpace4),
        child: _InfoPill(
          icon: Icons.sort,
          text: '$label：$current ${ascending ? '↑' : '↓'}',
          active: false,
        ),
      ),
    );
  }
}

/// 明细页统一工具栏：可选摘要行 + 可选搜索行 + 动作/计数行。
class LibraryDetailToolbar extends StatelessWidget {
  final Widget? search;
  final String? summary;
  final List<Widget> actions;

  /// 右侧计数文案；null = 不显示（例如总览不需要计数）。
  final String? countLabel;

  const LibraryDetailToolbar({
    super.key,
    this.search,
    this.summary,
    this.actions = const [],
    this.countLabel,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final countStyle = Theme.of(context).textTheme.bodySmall?.copyWith(
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (summary != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(kSpace16, kSpace12, kSpace16, 0),
            child: Text(
              summary!,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: cs.onSurface.withValues(alpha: 0.7),
                  ),
            ),
          ),
        if (search != null)
          Padding(
            padding: EdgeInsets.fromLTRB(
                kSpace16, summary == null ? 12 : 8, kSpace16, 0),
            child: search!,
          ),
        // 动作与计数都为空时整行省略，避免留一条空白。
        if (actions.isNotEmpty || countLabel != null)
          Padding(
            padding: EdgeInsets.fromLTRB(
              kSpace16,
              summary == null && search == null ? 12 : 8,
              kSpace16,
              kSpace4,
            ),
            child: _actionsLine(countStyle),
          ),
      ],
    );
  }

  /// 动作 pill + 计数：宽屏同一行（计数贴右），窄屏装不下时计数落到下一行。
  ///
  /// 以前用 `Row + Expanded(Wrap)`，计数文案一长就把动作区压到 pill 的最小
  /// 宽度以下，pill 内部 Row 直接溢出（格式页"共 250 首 · 3 种格式"就会触发）。
  Widget _actionsLine(TextStyle? countStyle) {
    final label = countLabel;
    final count = label == null ? null : Text(label, style: countStyle);
    if (actions.isEmpty) {
      return count == null
          ? const SizedBox.shrink()
          : Align(alignment: Alignment.centerRight, child: count);
    }
    return Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: kSpace12,
      runSpacing: kSpace8,
      children: [
        Wrap(
          spacing: kSpace8,
          runSpacing: kSpace8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: actions,
        ),
        if (count != null) count,
      ],
    );
  }
}

/// 详情页全量数据的异步装载器（入场不冻帧）。
///
/// - [request] 在后台 isolate 查库（详见 `runOffThread`；测试环境内联，OHOS
///   与其它平台一样走真实子 isolate），查询期间保留 [data] 旧值不闪屏
///   （首次为 null，调用方显示 loading）；
/// - 查询在途时再次 [request] 只置脏，完成后补查一次，避免扫描期
///   高频通知把全量查询叠成一串；
/// - [onUpdate] 在数据落地（或失败）时回调，调用方 setState 驱动重建。
class DetailDataLoader<T> {
  DetailDataLoader(this._query);

  final Future<T> Function() _query;

  /// 最近一次装载成功的数据；null = 尚未装载成功。
  T? data;

  /// 首次装载失败（[data] 仍为 null）；重试成功后消除。
  bool failed = false;

  /// 数据落地/失败回调（调用方在此 setState）。
  VoidCallback? onUpdate;

  bool _inflight = false;
  bool _dirty = false;

  void request() {
    if (_inflight) {
      _dirty = true;
      return;
    }
    _inflight = true;
    unawaited(_run());
  }

  Future<void> _run() async {
    try {
      final v = await _query();
      data = v;
      failed = false;
    } catch (_) {
      failed = data == null; // 已有旧数据时静默保留，不打断浏览。
    } finally {
      _inflight = false;
      onUpdate?.call();
      if (_dirty) {
        _dirty = false;
        request();
      }
    }
  }
}
