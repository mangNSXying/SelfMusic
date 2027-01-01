import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../control/control_context.dart';
import '../../control/playback_control_provider.dart';
import '../../models/collection_filter.dart';
import '../../models/song.dart';
import '../../data/local/app_settings.dart';
import '../../providers/direct_source_manager.dart';
import '../../providers/player_provider.dart';
import '../../utils/collection_sort.dart';
import '../../utils/song_title_format.dart';
import '../../utils/zh_variant.dart';
import '../../widgets/app_icons.dart';
import '../../widgets/collection_filter_button.dart';
import '../../widgets/confirm_dialog.dart';
import '../../widgets/current_song_focus.dart';
import '../../widgets/list_selection.dart';
import '../../widgets/locate_current_button.dart';
import '../../widgets/row_list.dart';
import '../../widgets/selection_back_level.dart';
import '../../widgets/selection_bar.dart';
import '../../widgets/search_input.dart';
import '../../widgets/song_list.dart';
import '../../widgets/song_list_locator.dart';
import '../../widgets/queue_position.dart';
import '../../widgets/queue_song_tile.dart';
import '../../widgets/song_row_view.dart';
import '../../widgets/song_display.dart';
import '../../widgets/sort_menu_button.dart';
import '../../widgets/toolbar_icon_button.dart';
import '../../theme/app_spacing.dart';

/// 当前播放队列页（改进.txt UI6）：无绑定歌单（全部歌曲/喜欢/专辑/歌手/播放源
/// 点播等）时右滑进入的兜底页，展示运行时播放队列。
///
/// 全屏 + 顶部搜索框 + 排序（按设置规则，仅展示层重排，不影响播放顺序），
/// 点行按真实队列序号切歌、当前曲高亮；支持单曲移除 / 清空 / 多选批量移除
/// （只改运行时队列）。行统一为完整形态（[SongTile] 完整行）。
class QueuePage extends StatefulWidget {
  /// 为 true 时返回无 Scaffold/AppBar 的嵌入式 Column（标题行 + 搜索/多选栏 +
  /// 列表），供横屏「左歌单右播放」分栏的左栏直接复用；完整功能（搜索/排序/
  /// 多选移除/清空）与整页形态一致。
  final bool embedded;

  /// 重进歌单页的追焦信号（每进一次 +1）：歌单页被 PageView 预热保活后重进
  /// 不重挂载，仅靠 initState 的挂载追焦不够，tick 时重新定位当前播放歌曲。
  final ValueListenable<int>? focusTick;

  /// 头部左侧自定义入口（播放器歌单页放侧栏汉堡按钮等）。
  final Widget? leading;

  const QueuePage({
    super.key,
    this.embedded = false,
    this.focusTick,
    this.leading,
  });

  @override
  State<QueuePage> createState() => _QueuePageState();
}

class _QueuePageState extends State<QueuePage>
    with SelectionBackLevelMixin<QueuePage> {
  final TextEditingController _search = TextEditingController();
  String _query = '';
  late CollectionSort _sort;

  /// 多选状态：key 一律取「真实队列下标」（可含同名歌，规避按 ref 撞键）。
  final Selection<int> _sel = Selection<int>();

  @override
  Selection<dynamic> get selection => _sel;

  @override
  void cancelSelection() => setState(_sel.cancel);

  /// 可见序列缓存守卫：队列长度 / 查询词 / 排序 / 筛选任一变化才重算
  /// （播放事件频繁 notify，避免每次 build 重查权重库）。
  (CollectionSort, String, int, int, int, CollectionFilter?)? _sig;
  List<int> _visible = const [];

  /// 行级视图数据缓存（R-1）。
  final SongRowCache _rowCache = SongRowCache();

  /// 列表滚动控制器：打开即落实追焦（initialScrollOffset），重进经 tick 重定位。
  late final ScrollController _scroll;

  /// 统一的定位调度：首帧未就绪/队列迟到时自动补跳（见 [CurrentSongFocusController]）。
  late final CurrentSongFocusController _focus;

  /// 上一帧队列是否非空：用于「队列晚到」时补一次定位。
  bool _hadQueue = false;

  @override
  void initState() {
    super.initState();
    final direct = context.read<DirectSourceManager>();
    _sort = direct.settings.sortQueue;
    // 打开即定位到当前播放歌曲：进 state 时同步算出展示行位置（含排序映射），
    // 用 initialScrollOffset 让首帧直接落在目标行（与播放队列弹层/SongList
    // 同款口径：目标行置于列表顶下 96px）。
    final player = context.read<PlayerProvider>();
    final queue = player.queue;
    var offset = 0.0;
    if (queue.isNotEmpty) {
      _rebuildVisible(queue, '', direct);
      _sig = (
        _sort,
        '',
        queue.length,
        direct.settingsVersion,
        zhVariantRevision,
        direct.settings.filterQueue
      );
      final pos =
          _visible.indexOf(player.currentIndex.clamp(0, queue.length - 1));
      if (pos > 0) offset = SongListLocator.offsetForRow(pos);
    }
    _scroll = ScrollController(initialScrollOffset: offset);
    _hadQueue = queue.isNotEmpty;
    _focus = CurrentSongFocusController(
      scroll: _scroll,
      isActive: () => mounted,
      rowIndexOfCurrent: _currentDisplayRow,
      rowTopOf: (row) => row * kRowExtent,
    );
    widget.focusTick?.addListener(_onFocusTick);
  }

  /// 当前曲在展示序列中的行号（-1=不在队列/未就绪）。
  int _currentDisplayRow() {
    final player = context.read<PlayerProvider>();
    final queue = player.queue;
    if (queue.isEmpty) return -1;
    return _visible.indexOf(player.currentIndex.clamp(0, queue.length - 1));
  }

  @override
  void didUpdateWidget(covariant QueuePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.focusTick != oldWidget.focusTick) {
      oldWidget.focusTick?.removeListener(_onFocusTick);
      widget.focusTick?.addListener(_onFocusTick);
    }
  }

  @override
  void dispose() {
    widget.focusTick?.removeListener(_onFocusTick);
    _scroll.dispose();
    _search.dispose();
    super.dispose();
  }

  void _ensureMetaWindow(
      DirectSourceManager direct, List<Song> queue, int displayIndex) {
    final from = math.max(0, displayIndex - 24);
    final to = math.min(_visible.length, displayIndex + 96);
    direct.weight.ensureMetaOf([
      for (var i = from; i < to; i++) queue[_visible[i]],
    ]);
  }

  /// 重定位到当前播放歌曲（展示序可能有搜索/排序差异，按展示行位置映射）。
  void _jumpToCurrent() => _focus.request();

  /// 重进歌单页：请求重新定位（controller 统一 post-frame 调度，见其文档）。
  void _onFocusTick() => _focus.request(immediate: false);

  bool _matches(Song s, String q, SongTitleFormat fmt) {
    if (q.isEmpty) return true;
    if (zhSearchFold(formatSongTitle(s, fmt)).toLowerCase().contains(q)) {
      return true;
    }
    final artist = zhSearchFold(s.artist ?? '').toLowerCase();
    return artist.contains(q);
  }

  /// 先搜索/筛选、再按设置排序，产出「真实队列下标」的展示序列。
  /// 排序/筛选仅作用于展示层：行状态只与真实序列挂接，播放顺序不动。
  void _rebuildVisible(List<Song> queue, String q, DirectSourceManager direct) {
    final filter = direct.settings.filterQueue;
    final searched = <int>[
      for (var i = 0; i < queue.length; i++)
        if (_matches(queue[i], q, direct.settings.songTitleFormat)) i,
    ];
    // 权重/播放统计排序与筛选共用一次批量预取。
    final keys = direct.weight.sortKeysOf(queue,
        factors: _sort.isWeight || (filter?.usesWeight ?? false),
        playSecs: _sort.isPlayStat || (filter?.usesPlaySec ?? false),
        progresses: _sort.isProgress || (filter?.usesProgress ?? false),
        counters: _sort.isCounter || (filter?.usesCounters ?? false));
    final matched = <int>[
      for (final i in searched)
        if (filter == null ||
            filter.matchesSong(queue[i],
                factorOf: keys.factorOf,
                playSecOf: keys.playSecOf,
                averageProgressOf: keys.averageProgressOf,
                progressOf: keys.progressOf,
                countersOf: keys.countersOf))
          i,
    ];
    if (matched.length < 2 || _sort == CollectionSort.defaultOrder) {
      _visible = matched;
      return;
    }
    final songs = [for (final i in matched) queue[i]];
    _visible = [
      for (final i in songSortOrder(songs, _sort,
          factorOf: keys.factorOf,
          playSecOf: keys.playSecOf,
          averageProgressOf: keys.averageProgressOf,
          progressOf: keys.progressOf,
          countersOf: keys.countersOf))
        matched[i],
    ];
  }

  Future<bool> _confirm(String title, String content, String okLabel,
      {bool destructive = false}) async {
    final ok = await showConfirmDialog(
      context,
      title: title,
      content: content,
      confirmLabel: okLabel,
      destructive: destructive,
    );
    return ok && mounted;
  }

  Future<void> _removeOne(PlayerProvider player, int realIndex) async {
    if (!await _confirm('移除歌曲', '确定从队列中移除这首歌曲？', '移除')) return;
    player.removeAt(realIndex);
  }

  Future<void> _clearQueue(PlayerProvider player) async {
    if (!await _confirm('清空队列', '确定清空整个播放队列并停止播放？', '清空', destructive: true)) {
      return;
    }
    player.clearQueue();
  }

  Future<void> _removeSelected(PlayerProvider player) async {
    final selected = _sel.selected.toList()..sort((a, b) => b.compareTo(a));
    if (selected.isEmpty) return;
    if (!await _confirm('移除选中', '确定从队列中移除选中的 ${selected.length} 首歌曲？', '移除')) {
      return;
    }
    // 从大到小逐删：已删的更大下标不会影响仍待删的较小下标有效性。
    for (final i in selected) {
      player.removeAt(i);
    }
    setState(_sel.cancel);
  }

  /// 控制端队列页：展示会话队列（只读，点播走 PLAY_ITEM）；不可读时给占位，
  /// 绝不展示控制端自己的本地队列冒充目标队列。
  Widget _controllerQueuePage(
    BuildContext context,
    PlayerProvider player,
    DirectSourceManager direct,
    PlaybackControlProvider control,
  ) {
    final queue = control.displayQueue;
    final index = control.displayIndex;
    final readable = control.displayQueueReadable;
    final wide = MediaQuery.sizeOf(context).width >= kSongTileWideInfoWidth;
    final label = control.isGroup ? '共享队列' : control.activeTargetName;
    String placeholder = '';
    if (!readable) {
      placeholder = control.isGroup
          ? '共享队列当前无法读取'
          : '队列在$label上，当前无法在此展示';
    } else if (queue.isEmpty) {
      placeholder = '队列为空';
    }
    final body = placeholder.isNotEmpty
        ? Center(child: Text(placeholder))
        : Column(
            children: [
              if (widget.embedded)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                      kSpace8, kSpace8, kSpace8, kSpace4),
                  child: Row(
                    children: [
                      if (widget.leading != null) widget.leading!,
                      Expanded(
                        child: Text(
                          '播放队列（$label）',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context)
                              .textTheme
                              .titleLarge
                              ?.copyWith(fontWeight: FontWeight.bold),
                        ),
                      ),
                    ],
                  ),
                ),
              Expanded(
                child: NotificationListener<ScrollMetricsNotification>(
                  onNotification: (_) {
                    _focus.onMetricsAvailable();
                    return false;
                  },
                  child: RowList(
                    controller: _scroll,
                    count: queue.length,
                    itemBuilder: (c, i) {
                      final s = queue[i];
                      return QueueSongTile(
                        song: s,
                        index: i,
                        playing: i == index,
                        cache: _rowCache,
                        direct: direct,
                        wide: wide,
                        onEnsureMeta: () {},
                        onPlay: () => control.playQueueIndex(i),
                      );
                    },
                  ),
                ),
              ),
            ],
          );
    if (widget.embedded) return body;
    return Scaffold(
      appBar: AppBar(
        leading: widget.leading,
        title: Text('播放队列（$label）'),
      ),
      body: body,
    );
  }

  @override
  Widget build(BuildContext context) {
    final player = context.watch<PlayerProvider>();
    final direct = context.watch<DirectSourceManager>();
    final queueState = watchControlQueue(context);
    if (queueState.controllerView) {
      final control = readPlaybackControl(context);
      if (control != null) {
        return _controllerQueuePage(context, player, direct, control);
      }
    }
    final queue = player.queue;
    final q = zhSearchFold(_query.trim()).toLowerCase();
    // settingsVersion 覆盖简繁显示切换；zhVariantRevision 覆盖词库预热完成。
    final sig = (
      _sort,
      q,
      queue.length,
      direct.settingsVersion,
      zhVariantRevision,
      direct.settings.filterQueue
    );
    if (sig != _sig) {
      _sig = sig;
      _rebuildVisible(queue, q, direct);
    }
    // 队列晚于页面挂载才就绪（冷启动恢复/清空后重新入队）：补一次定位。
    if (queue.isNotEmpty != _hadQueue) {
      _hadQueue = queue.isNotEmpty;
      if (queue.isNotEmpty) _focus.request();
    }

    // 行级视图数据（R-1）：按展示序列计算派生文本/收藏态并缓存（懒求值）。
    final wide = MediaQuery.sizeOf(context).width >= kSongTileWideInfoWidth;
    _rowCache.begin(
      (
        queue.length,
        _sort,
        q,
        direct.metaVersion,
        direct.favoriteVersion,
        direct.settingsVersion,
        direct.sourcesRevision,
        direct.settings.songTitleFormat,
        wide,
      ),
      _visible.length,
      display: watchSongDisplay(context, direct.settings),
      onWarm: () {
        // 只预热当前曲附近一小段展示窗口（~10 屏）。此前整队 1291 首全量预热
        // 会在打开播放页/同步刷新后连续触发多批应用，造成 250ms+ 主线程停顿；
        // 视口外的行滚动到再单条兜底查询即可。
        if (!mounted || queue.isEmpty || _visible.isEmpty) return;
        final focus = math.max(0, _currentDisplayRow());
        final from = math.max(0, focus - 24);
        final to = math.min(_visible.length, focus + 96);
        direct.weight.warmMetaOf([
          for (var i = from; i < to; i++) queue[_visible[i]],
        ]);
      },
    );

    if (widget.embedded) return _embeddedBody(context, player, direct, queue);
    return Scaffold(
      appBar: AppBar(
        leading: widget.leading,
        title: Text(
            '播放队列（${queuePositionShort(player.currentIndex, queue.length)}）'),
        actions: [
          if (queue.isNotEmpty) ...[
            LocateCurrentButton(onPressed: _jumpToCurrent),
            SortMenuButton(
              value: direct.settings.sortQueue,
              scope: SortScope.songs,
              onChanged: (v) {
                setState(() => _sort = v);
                direct.settings.sortQueue = v;
              },
            ),
            CollectionFilterButton(
              value: direct.settings.filterQueue,
              onChanged: (v) => setState(() => direct.settings.filterQueue = v),
            ),
            ToolbarIconButton(
              appIcon: AppIconData.delete,
              tooltip: '清空队列',
              color: Theme.of(context).colorScheme.error,
              onPressed: () => _clearQueue(player),
            ),
          ],
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(56),
          child: _searchOrSelection(player, direct),
        ),
      ),
      body: _listBody(player, direct, queue),
    );
  }

  /// 搜索框与多选栏共用同一位置（整页 AppBar.bottom 与嵌入式共用）。
  Widget _searchOrSelection(PlayerProvider player, DirectSourceManager direct) {
    if (_sel.active) {
      return SelectionBar(
        total: _visible.length,
        selectedCount: _sel.of(_visible).length,
        onSelectAll: () => setState(() => _sel.addAll(_visible)),
        onSelectNone: () => setState(_sel.clearAll),
        onCancel: () => setState(_sel.cancel),
        actions: [
          SelectionAction(
            appIcon: AppIconData.playlistRemove,
            label: '移除选中',
            onPressed:
                _sel.selected.isEmpty ? null : () => _removeSelected(player),
          ),
        ],
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(kSpace12, 0, kSpace12, kSpace8),
      child: SearchInput(
        controller: _search,
        hintText: '搜索当前队列',
        radius: kRadiusPill,
        onChanged: (v) => setState(() => _query = v),
      ),
    );
  }

  /// 嵌入式：与 SongList 同形的 Column（标题行 + 搜索/多选栏 + Expanded 列表），
  /// 无 Scaffold/AppBar，可直接放进分栏 Row 的左栏（父级给足高度即可）。
  Widget _embeddedBody(BuildContext context, PlayerProvider player,
      DirectSourceManager direct, List<Song> queue) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(kSpace8, kSpace8, kSpace8, 0),
          child: Row(
            children: [
              if (widget.leading != null) widget.leading!,
              Expanded(
                child: Text(
                  '播放队列（${queuePositionShort(player.currentIndex, queue.length)}）',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context)
                      .textTheme
                      .titleLarge
                      ?.copyWith(fontWeight: FontWeight.bold),
                ),
              ),
              if (queue.isNotEmpty) ...[
                LocateCurrentButton(onPressed: _jumpToCurrent),
                SortMenuButton(
                  value: direct.settings.sortQueue,
                  scope: SortScope.songs,
                  onChanged: (v) {
                    setState(() => _sort = v);
                    direct.settings.sortQueue = v;
                  },
                ),
                CollectionFilterButton(
                  value: direct.settings.filterQueue,
                  onChanged: (v) =>
                      setState(() => direct.settings.filterQueue = v),
                ),
                ToolbarIconButton(
                  appIcon: AppIconData.delete,
                  tooltip: '清空队列',
                  color: Theme.of(context).colorScheme.error,
                  onPressed: () => _clearQueue(player),
                ),
              ],
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(0, kSpace4, 0, 0),
          child: _searchOrSelection(player, direct),
        ),
        const Divider(height: 1),
        Expanded(child: _listBody(player, direct, queue)),
      ],
    );
  }

  Widget _listBody(
      PlayerProvider player, DirectSourceManager direct, List<Song> queue) {
    final wide = MediaQuery.sizeOf(context).width >= kSongTileWideInfoWidth;
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (_) {
        _focus.onMetricsAvailable();
        return false;
      },
      child: _visible.isEmpty
          ? (direct.settings.filterQueue != null
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.filter_alt_off,
                          size: 64,
                          color: Theme.of(context)
                              .colorScheme
                              .primary
                              .withValues(alpha: 0.4)),
                      const SizedBox(height: kSpace16),
                      const Text('没有符合筛选的歌曲'),
                      const SizedBox(height: kSpace8),
                      TextButton.icon(
                        icon: const Icon(Icons.filter_alt_off),
                        label: const Text('清除筛选'),
                        onPressed: () =>
                            setState(() => direct.settings.filterQueue = null),
                      ),
                    ],
                  ),
                )
              : Center(child: Text(queue.isEmpty ? '队列为空' : '无匹配歌曲')))
          : RowList(
              controller: _scroll,
              count: _visible.length,
              itemBuilder: (c, i) {
                final realIndex = _visible[i];
                final s = queue[realIndex];
                // 下标判高亮（展示可重排，用真实队列下标；复本仅新播行亮）。
                final isCurrent = realIndex == player.currentIndex;
                return QueueSongTile(
                  song: s,
                  index: i,
                  playing: isCurrent,
                  cache: _rowCache,
                  direct: direct,
                  wide: wide,
                  onEnsureMeta: () {
                    if (!direct.weight.hasMetaCached(s)) {
                      _ensureMetaWindow(direct, queue, i);
                    }
                  },
                  onPlay: () => player.playAt(realIndex),
                  selectionMode: _sel.active,
                  selected: _sel.contains(realIndex),
                  onSelect: () => setState(() {
                    _sel.active = true;
                    _sel.toggle(realIndex);
                  }),
                  onStartSelect: () =>
                      setState(() => _sel.startWith(realIndex)),
                  showRemove: true,
                  onRemove: () => _removeOne(player, realIndex),
                );
              },
            ),
    );
  }
}
