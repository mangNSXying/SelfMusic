import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../control/control_context.dart';
import '../data/local/local_index.dart';
import '../data/local/song_weight_store.dart';
import '../models/collection_filter.dart';
import '../models/song.dart';
import '../providers/direct_source_manager.dart';
import '../providers/navigation_provider.dart';
import '../providers/player_provider.dart';
import '../providers/playlists_provider.dart';
import '../utils/collection_sort.dart';
import '../utils/song_groups.dart';
import '../utils/song_search.dart';
import 'app_dialog_actions.dart';
import 'app_icons.dart';
import 'header_action_button.dart';
import '../theme/app_metrics.dart';
import 'list_selection.dart';
import 'playback_device_sheet.dart';
import 'search_input.dart';
import 'selection_bar.dart';
import 'song_collection_view.dart';
import 'song_selection_actions.dart';
import 'song_tile.dart';
import '../theme/app_spacing.dart';

export 'song_tile.dart';

/// 统一歌单歌曲列表（歌曲列表的标准化实现）。
///
/// 内容区歌单详情与播放器带的「歌单页」共用这一份代码路径，保证：
/// 同源（同一持久化歌单 [playlists_provider]）、同一行形态（[SongTile] 完整行）、
/// 同一增删写回语义（[PlaylistsProvider.removeSongs] / [PlaylistsProvider.moveItemRow]，
/// 并联动播放器 [PlayerProvider.onPlaylistSongsRemoved]）、同一排序键
/// （[DirectSourceManager.settings.sortPlaylistDetail]）。
///
/// 分类/折叠/多选/计数栏由 [SongCollectionView] 统一实现。
///
/// 差异点收敛为参数：
/// - [onBack]：非空时头部左侧显示返回按钮（内容区详情返回内容层）；歌单页
///   传 null，不显示任何箭头/关闭（横向滑动即返回播放页）。
/// - [globalSearch]：true 时跟随全局搜索框（`NavigationProvider.search`，内容区）；
///   false 时列表自带搜索框（歌单页）。
class SongList extends StatefulWidget {
  final int playlistId;

  /// 头部左侧返回按钮；null 表示不显示（歌单页无左上箭头/右上关闭）。
  final VoidCallback? onBack;

  /// 头部左侧自定义入口（播放器歌单页放侧栏汉堡按钮/回内容页箭头）；
  /// 非空时优先于 [onBack]。
  final Widget? leading;

  /// true：搜索跟随全局搜索框；false：页内自带搜索框。
  final bool globalSearch;

  /// 重进歌单页的追焦信号（每进一次 +1）：歌单页被 PageView 预热保活后重进
  /// 不重挂载，仅靠挂载追焦不够，tick 时重新定位当前播放歌曲。
  final ValueListenable<int>? focusTick;

  const SongList({
    super.key,
    required this.playlistId,
    this.onBack,
    this.leading,
    this.globalSearch = false,
    this.focusTick,
  });

  @override
  State<SongList> createState() => _SongListState();
}

class _SongListState extends State<SongList> {
  /// 页内自带搜索（[widget.globalSearch] 为 false 时使用）。
  final TextEditingController _searchCtrl = TextEditingController();
  String _localQuery = '';

  /// 歌单数据按 [PlaylistsProvider.dataRevision] / 元数据版本 / 排序缓存，
  /// 避免每次重建重查 SQLite；排序偏好变化时同样重排（平行数组按同一顺序
  /// 重排，行与歌不拆散）。
  int _songsRevision = -1;
  int _metaVersion = -1;
  int _playMetaVersion = -1;
  CollectionSort _sort = CollectionSort.defaultOrder;
  List<Song> _songs = const [];
  List<PlaylistItemRow> _items = const [];

  /// 搜索过滤结果缓存（按歌单列表身份 + 搜索词 + 筛选）：build 重跑不重扫全单。
  List<Song>? _filterBase;
  String? _filterQuery;
  CollectionFilter? _filterValue;
  List<int> _visible = const [];
  List<Song> _displaySongs = const [];

  /// 本歌单的稳定 uuid：用于判断播放器是否正锚定在本歌单，进而给出
  /// 「正在播的那一份」行号提示（重复曲定位，见 [SongCollectionView.currentIndexHint]）。
  String? _playlistUuid;

  @override
  void initState() {
    super.initState();
    _playlistUuid = context
        .read<PlaylistsProvider>()
        .store
        .index
        .playlistUuidOf(widget.playlistId);
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant SongList oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 切换歌单后强制重取数据。
    if (widget.playlistId != oldWidget.playlistId) {
      _songsRevision = -1;
      _metaVersion = -1;
      _playMetaVersion = -1;
      _playlistUuid = context
          .read<PlaylistsProvider>()
          .store
          .index
          .playlistUuidOf(widget.playlistId);
    }
  }

  /// 按数据版本拉取歌单条目；数据未变且排序未变时直接复用缓存（0 次 SQLite）。
  void _syncSongs(PlaylistsProvider provider, CollectionSort sort,
      SongWeightStore weight, int metaVersion, int playMetaVersion) {
    final rev = provider.dataRevision;
    if (rev == _songsRevision &&
        sort == _sort &&
        metaVersion == _metaVersion &&
        playMetaVersion == _playMetaVersion) {
      return;
    }
    _songsRevision = rev;
    _metaVersion = metaVersion;
    _playMetaVersion = playMetaVersion;
    _sort = sort;
    final items = provider.itemsOf(widget.playlistId);
    // 与歌曲页/喜欢页同源：条目快照优先解析为本机索引实时行
    // （封面、标题显示格式、歌手·专辑元数据即时可用）；源不在本机时保留快照。
    // 批量按源分组 IN 查询解析（resolveLiveSongs），代替逐行 songByRef 的
    // N+1 逐条 SELECT——整单首装曾把横滑进歌单页的帧拖到 300ms+。
    final songs = provider.store.index
        .resolveLiveSongs([for (final r in items) provider.songOf(r)]);
    if (sort == CollectionSort.defaultOrder) {
      _items = items;
      _songs = List.unmodifiable(songs);
      return;
    }
    // 权重/播放统计排序批量预取（一次分片查询），不再逐首同步查库。
    final keys = weight.sortKeysOf(songs,
        factors: sort.isWeight,
        playSecs: sort.isPlayStat,
        progresses: sort.isProgress,
        counters: sort.isCounter);
    final order = songSortOrder(songs, sort,
        factorOf: keys.factorOf,
        playSecOf: keys.playSecOf,
        averageProgressOf: keys.averageProgressOf,
        progressOf: keys.progressOf,
        countersOf: keys.countersOf);
    _items = [for (final i in order) items[i]];
    _songs = List.unmodifiable([for (final i in order) songs[i]]);
  }

  /// 播放本组歌曲（播完即止），锚点与整单播放一致。
  Future<void> _playGroup(BuildContext c, List<Song> list) async {
    if (list.isEmpty) return;
    final provider = c.read<PlaylistsProvider>();
    final uuid =
        await provider.store.index.ensurePlaylistUuid(widget.playlistId);
    if (!c.mounted) return;
    final player = c.read<PlayerProvider>();
    player.playQueue(list,
        index: 0,
        playlistUuid: uuid,
        contextKey: PlayerProvider.anchorForPlaylist(uuid),
        resetAnchor: true,
        resumeFromBreakpoint: false);
    c.read<NavigationProvider>().openPlayer();
  }

  /// 批量「从歌单移除」。
  Future<void> _removeSelected(PlaylistsProvider provider, List<Song> selected,
      VoidCallback clearSelection) async {
    final count = selected.length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('从歌单移除'),
        content: Text('确定从歌单中移除选中的 $count 首歌曲？'),
        actions: appDialogActions(
          c,
          confirmLabel: '移除',
          onCancel: () => Navigator.of(c).pop(false),
          onConfirm: () => Navigator.of(c).pop(true),
        ),
      ),
    );
    if (ok != true || !mounted) return;
    clearSelection();
    final keys = {for (final s in selected) selectionKey(s)};
    // 从后往前收集，避免 store 序号移位问题（_items 与 _songs 按同序平行）。
    final removed = <Song>[];
    for (var i = _items.length - 1; i >= 0; i--) {
      if (keys.contains(selectionKey(_songs[i]))) {
        removed.add(_songs[i]);
      }
    }
    if (removed.isEmpty) return;
    final newCount = await provider.removeSongs(widget.playlistId, removed);
    if (!mounted) return;
    await _notifyPlayerRemoved(provider, removed, newCount);
  }

  /// 单曲移除（行菜单）：写库完成后再通知播放器。
  Future<void> _removeOne(PlaylistsProvider provider, Song s) async {
    final count = await provider.removeSongs(widget.playlistId, [s]);
    if (!mounted) return;
    await _notifyPlayerRemoved(provider, [s], count);
  }

  /// 歌单删歌后联动当前播放（删到当前曲则播下一首；深层列表移除引用）。
  Future<void> _notifyPlayerRemoved(
      PlaylistsProvider provider, List<Song> removed, int count) async {
    if (removed.isEmpty) return;
    final uuid = provider.store.index.playlistUuidOf(widget.playlistId);
    if (uuid == null) return;
    await context
        .read<PlayerProvider>()
        .onPlaylistSongsRemoved(uuid, removed, newPlaylistCount: count);
  }

  /// 「播放 / 重播」。
  ///
  /// 「播放」：当前已经锚定本歌单时直接继续（播放中保持、暂停则恢复），
  /// 否则切到本歌单并恢复它自己的深层历史/现场；起始曲仅在目标没有现场时
  /// 按当前播放顺序算法决定（随机=抽样、列表循环=接续、顺序/单曲=首曲）。
  /// 「重播」：清空本歌单深层历史，固定从第一首开始。
  Future<void> _playAll({required bool replay}) async {
    final provider = context.read<PlaylistsProvider>();
    final player = context.read<PlayerProvider>();
    final nav = context.read<NavigationProvider>();
    final uuid =
        await provider.store.index.ensurePlaylistUuid(widget.playlistId);
    if (!mounted) return;
    final sameAnchor = player.isAnchoredToPlaylist(uuid);
    if (!replay && sameAnchor && player.current != null) {
      await player.resumeCurrentIfPaused();
      nav.openPlayer();
      return;
    }
    // 切回已有现场的歌单时 playQueue 会恢复现场，传入下标不会被使用；
    // 此时不提前跑 startIndexForPlaylist，避免加权模式白记一次起播抽样。
    final restoresContext = !sameAnchor && player.hasPlaylistContext(uuid);
    player.playQueue(_songs,
        index: (replay || restoresContext)
            ? 0
            : player.startIndexForPlaylist(_songs),
        playlistUuid: uuid,
        contextKey: PlayerProvider.anchorForPlaylist(uuid),
        resetAnchor: replay,
        switchAnchor: !replay,
        resumeFromBreakpoint: !replay);
    nav.openPlayer();
  }

  @override
  Widget build(BuildContext context) {
    // 订阅收窄：仅在"全局搜索"场景（内容区歌单详情）订阅全局搜索词；
    // 播放器带的歌单页（globalSearch=false）选择恒定的 '' 值、不订阅搜索词，
    // 全局搜索变化不重建。
    final search = context.select<NavigationProvider, String>(
        (n) => widget.globalSearch ? n.search : '');
    final provider = context.watch<PlaylistsProvider>();
    final direct = context.watch<DirectSourceManager>();

    PlaylistRow? playlist;
    for (final p in provider.playlists) {
      if (p.id == widget.playlistId) playlist = p;
    }
    // 数据版本/元数据版本不变时复用缓存的歌单条目。
    _syncSongs(provider, direct.settings.sortPlaylistDetail, direct.weight,
        direct.metaVersion, direct.favoriteVersion);
    // 搜索/筛选：全局搜索框（内容区）或页内自带搜索框（歌单页）过滤；
    // visible 为「排序后 _songs」的原始下标映射，播放仍用完整歌单队列。
    final query = (widget.globalSearch ? search.trim() : _localQuery.trim())
        .toLowerCase();
    final searching = query.isNotEmpty;
    final filter = direct.settings.filterPlaylistDetail;
    if (!identical(_filterBase, _songs) ||
        _filterQuery != query ||
        _filterValue != filter) {
      _filterBase = _songs;
      _filterQuery = query;
      _filterValue = filter;
      final keys = filter == null
          ? null
          : direct.weight.sortKeysOf(_songs,
              factors: filter.usesWeight,
              playSecs: filter.usesPlaySec,
              progresses: filter.usesProgress,
              counters: filter.usesCounters);
      _visible = <int>[
        for (var i = 0; i < _songs.length; i++)
          if (songMatchesQuery(_songs[i], query) &&
              (filter == null ||
                  filter.matchesSong(_songs[i],
                      factorOf: keys!.factorOf,
                      playSecOf: keys.playSecOf,
                      averageProgressOf: keys.averageProgressOf,
                      progressOf: keys.progressOf,
                      countersOf: keys.countersOf)))
            i,
      ];
      _displaySongs = [for (final i in _visible) _songs[i]];
    }
    final visible = _visible;
    final displaySongs = _displaySongs;
    // 重复曲提示：本歌单正在播放时，用真实队列下标映射到展示行，避免按身份
    // 键取到同名复本的第一份（与队列页/侧板同一口径）。
    final currentIndexHint = context.select<PlayerProvider, int?>((p) {
      final uuid = _playlistUuid;
      if (uuid == null || !p.isAnchoredToPlaylist(uuid)) return null;
      if (_songs.isEmpty || p.queueLength != _songs.length) return null;
      final i = p.currentIndex;
      if (i < 0 || i >= _songs.length) return null;
      final di = visible.indexOf(i);
      return di < 0 ? null : di;
    });
    final groupMode = direct.settings.groupPlaylistDetail;
    final grouped = !searching && groupMode != SongGroupMode.none;
    final canPlayToDevice = selectPlaybackControl<bool>(
      context,
      (c) => c.showCapsule && c.hasControllableDevice && !c.isRemoteTarget,
      fallback: false,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding:
              const EdgeInsets.fromLTRB(kSpace8, kSpace8, kSpace8, kSpace8),
          child: Row(
            children: [
              if (widget.leading != null)
                widget.leading!
              else if (widget.onBack != null)
                IconButton(
                  icon: const Icon(Icons.arrow_back),
                  tooltip: '返回',
                  onPressed: widget.onBack,
                ),
              Expanded(
                child: Text(
                  playlist?.name ?? '歌单',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context)
                      .textTheme
                      .titleLarge
                      ?.copyWith(fontWeight: FontWeight.bold),
                ),
              ),
              if (_songs.isNotEmpty) ...[
                HeaderActionButton(
                  primary: true,
                  icon: const AppIcon(
                    icon: AppIconData.play,
                    size: kContentPlayIconSize,
                    padding: kContentPlayIconPadding,
                  ),
                  label: '播放',
                  onPressed: () => _playAll(replay: false),
                ),
                const SizedBox(width: kSpace8),
                HeaderActionButton(
                  primary: false,
                  icon: const AppIcon(icon: AppIconData.replay),
                  label: '重播',
                  onPressed: () => _playAll(replay: true),
                ),
                if (canPlayToDevice) ...[
                  const SizedBox(width: kSpace4),
                  PopupMenuButton<String>(
                    tooltip: '更多',
                    icon: const AppIcon(icon: AppIconData.moreVert, size: 20),
                    onSelected: (v) {
                      if (v == 'play_to_device') {
                        showPlayToDeviceSheet(context,
                            songs: List<Song>.of(_songs),
                            playlistUuid: _playlistUuid);
                      }
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(
                        value: 'play_to_device',
                        child: Text('播放到设备…'),
                      ),
                    ],
                  ),
                ],
              ],
            ],
          ),
        ),
        // 歌单页自带搜索框（内容区详情跟随全局搜索框，不重复渲染）。
        if (!widget.globalSearch)
          Padding(
            padding: const EdgeInsets.fromLTRB(kSpace12, 0, kSpace12, kSpace8),
            child: SearchInput(
              controller: _searchCtrl,
              hintText: '搜索当前歌单',
              radius: kRadiusPill,
              onChanged: (v) => setState(() => _localQuery = v),
            ),
          ),
        Expanded(
          child: SongCollectionView(
            songs: displaySongs,
            searching: searching,
            collectionKey: 'playlist:${widget.playlistId}',
            groupMode: groupMode,
            onGroupModeChanged: (v) =>
                setState(() => direct.settings.groupPlaylistDetail = v),
            sort: direct.settings.sortPlaylistDetail,
            onSortChanged: (v) =>
                setState(() => direct.settings.sortPlaylistDetail = v),
            filter: filter,
            onFilterChanged: (v) =>
                setState(() => direct.settings.filterPlaylistDetail = v),
            sortScope: SortScope.songs,
            focusCurrent: true,
            focusTick: widget.focusTick,
            currentIndexHint: currentIndexHint,
            sourceOf: null,
            emptyText: _songs.isEmpty ? '歌单为空' : '无匹配歌曲',
            countLabel: (n, _) => '共 $n 首歌曲',
            onPlay: (list, si) async {
              final full = visible[si];
              final player = context.read<PlayerProvider>();
              final nav = context.read<NavigationProvider>();
              final uuid = await provider.store.index
                  .ensurePlaylistUuid(widget.playlistId);
              if (!mounted) return;
              player.playQueue(_songs,
                  index: full,
                  playlistUuid: uuid,
                  contextKey: PlayerProvider.anchorForPlaylist(uuid));
              nav.openPlayer();
            },
            onPlayGroup: (list) => _playGroup(context, list),
            // 分组视图是重排展示，手动调序只在平铺下有意义：
            // 分组时隐藏上移/下移，仅保留移除。
            extraMenuItems: (s, si) {
              if (grouped) {
                return const [
                  PopupMenuItem(value: 'row:remove', child: Text('移除')),
                ];
              }
              final full = visible[si];
              return [
                PopupMenuItem(
                  value: 'row:up',
                  enabled: full > 0,
                  child: const Text('上移'),
                ),
                PopupMenuItem(
                  value: 'row:down',
                  enabled: full < _songs.length - 1,
                  child: const Text('下移'),
                ),
                const PopupMenuItem(
                  value: 'row:remove',
                  child: Text('移除'),
                ),
              ];
            },
            onExtraMenu: (s, v) {
              final full = _songs.indexOf(s);
              if (full < 0) return;
              final itemRow = _items[full];
              switch (v) {
                case 'row:up':
                  if (full > 0) {
                    provider.moveItemRow(widget.playlistId, itemRow, -1);
                  }
                case 'row:down':
                  if (full < _songs.length - 1) {
                    provider.moveItemRow(widget.playlistId, itemRow, 1);
                  }
                case 'row:remove':
                  unawaited(_removeOne(provider, provider.songOf(itemRow)));
              }
            },
            selectionActions: (selected, clear) => [
              ...collectionPlayAddActions(
                context,
                selected,
                clear,
                play: () => _playGroup(context, selected),
                playlistUuid: _playlistUuid,
              ),
              SelectionAction(
                appIcon: AppIconData.playlistRemove,
                label: '从歌单移除',
                onPressed: selected.isEmpty
                    ? null
                    : () => _removeSelected(provider, selected, clear),
              ),
              ...songSelectionActions(
                context,
                selected,
                clear,
                onDeleted: (deleted) {
                  provider.refresh();
                  if (!mounted || deleted.isEmpty) return;
                  final uuid =
                      provider.store.index.playlistUuidOf(widget.playlistId);
                  if (uuid == null) return;
                  final count = provider.countOf(widget.playlistId);
                  unawaited(context
                      .read<PlayerProvider>()
                      .onPlaylistSongsRemoved(uuid, deleted,
                          newPlaylistCount: count));
                },
              ),
            ],
          ),
        ),
      ],
    );
  }
}
