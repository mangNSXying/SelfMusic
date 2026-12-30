import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable, listEquals;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../data/local/app_settings.dart';
import '../data/local/table_column_weights.dart';
import '../data/sources/music_source.dart';
import '../models/collection_filter.dart';
import '../models/song.dart';
import '../providers/direct_source_manager.dart';
import '../providers/player_provider.dart';
import '../utils/collection_sort.dart';
import '../utils/song_groups.dart';
import '../utils/source_folders.dart';
import '../utils/toggle_cycle.dart';
import '../utils/zh_variant.dart';
import 'app_icons.dart';
import 'collection_filter_button.dart';
import 'count_header.dart';
import 'current_song_focus.dart';
import 'list_selection.dart';
import 'locate_current_button.dart';
import 'row_action_button.dart';
import 'row_list.dart';
import 'section_title.dart' show secondaryTextStyle;
import 'selection_back_level.dart';
import 'selection_badge.dart';
import 'selection_bar.dart';
import 'song_row_view.dart';
import 'song_display.dart';
import 'song_table.dart';
import 'song_tile.dart';
import 'sort_menu_button.dart';
import 'table_columns.dart';
import 'toolbar_icon_button.dart';
import '../theme/app_metrics.dart';
import '../theme/app_spacing.dart';

/// 文件夹模式下的导航方式：
/// - [flat]：按「直接父级文件夹」平铺分组（歌单详情 / 喜欢 / 歌曲）；
/// - [recursive]：逐级钻取 + 就地树形展开（播放源页，保留面包屑与写操作目标）。
enum FolderNavigation { flat, recursive }

/// 四个歌曲列表页（歌单详情 / 喜欢 / 歌曲 / 播放源详情）的统一实现。
///
/// 负责：分类方式（无 / 文件夹 / 专辑）、折叠与源页树形展开持久化、
/// 分组缓存、多选、计数/排序栏、行渲染；分页语义（播放队列/锚点/菜单项）
/// 由调用方以回调注入。
class SongCollectionView extends StatefulWidget {
  /// 展示/选择/播放的歌曲列表（已按排列方式排序、已按搜索词过滤）。
  final List<Song> songs;

  /// 搜索中：强制平铺（不分组、不钻取），与各页现状一致。
  final bool searching;

  /// 折叠状态的持久化 key（`playlist:12` / `favorites` / `songs` / `source:xxx`）。
  final String collectionKey;

  final SongGroupMode groupMode;
  final ValueChanged<SongGroupMode> onGroupModeChanged;

  final CollectionSort sort;
  final ValueChanged<CollectionSort> onSortChanged;
  final SortScope sortScope;

  /// 当前筛选；[onFilterChanged] 为空时不显示筛选按钮（未接入筛选的页面）。
  final CollectionFilter? filter;
  final ValueChanged<CollectionFilter?>? onFilterChanged;

  /// 是否显示排列按钮（所有接入页均显示）。
  final bool showSort;

  /// 文件夹选项的显式文案（播放源页传「文件夹（逐级）」）。
  final String? folderLabel;

  /// 点歌：`list` 为当前层级展示列表，`index` 为其中下标。
  final void Function(List<Song> list, int index) onPlay;

  /// 组播/文件夹递归播：传入该组（或该文件夹下递归）歌曲。
  final void Function(List<Song> list) onPlayGroup;

  /// 行内歌曲的源（缓存/删除菜单）；为 null 时不提供直连源操作。
  final MusicSource? Function(Song song)? sourceOf;

  /// 追加到行菜单末尾的自定义项（歌单上移/下移/移除）。
  final List<PopupMenuEntry<String>> Function(Song song, int index)?
      extraMenuItems;
  final void Function(Song song, String value)? onExtraMenu;

  /// 多选栏动作（selected 为当前选择集内的歌曲；clear 用于动作完成后退出多选）。
  final List<SelectionAction> Function(List<Song> selected, VoidCallback clear)
      selectionActions;

  /// 空状态文案。
  final String emptyText;

  /// 自定义空状态（如歌曲页带「刷新」按钮）；为空时用 [emptyText]。
  final Widget? emptyPlaceholder;

  /// 计数行文案（参数：展示歌曲数、组/文件夹数）。
  final String Function(int songs, int folders)? countLabel;

  final Future<void> Function()? onRefresh;

  /// 打开时追焦到当前播放歌曲（播放器带的歌单页）。
  final bool focusCurrent;

  /// 重进页面时重新追焦的信号（歌单页由 PageView 保活后重进）。
  final ValueListenable<int>? focusTick;

  /// 当前曲在展示列表中的行号提示（重复曲时指定「正在播的那一份」）。
  /// 仅当该行歌曲与当前曲身份一致时才采用，否则退回身份首匹配。
  final int? currentIndexHint;

  /// 文件夹导航方式；仅 [FolderNavigation.recursive] 使用 [folderPaths]/[dir]。
  final FolderNavigation folderNavigation;

  /// 递归模式：与 [songs] 等长的「源内相对路径」列表。
  final List<String>? folderPaths;

  /// 递归模式：应用内新建过、可能还没有歌曲的空文件夹（源内相对路径）。
  final Set<String> extraFolders;

  /// 递归模式当前目录（受控；`''` = 源根）。
  final String dir;
  final ValueChanged<String>? onDirChanged;

  const SongCollectionView({
    super.key,
    required this.songs,
    required this.searching,
    required this.collectionKey,
    required this.groupMode,
    required this.onGroupModeChanged,
    required this.sort,
    required this.onSortChanged,
    this.sortScope = SortScope.songs,
    this.filter,
    this.onFilterChanged,
    this.showSort = true,
    this.folderLabel,
    required this.onPlay,
    required this.onPlayGroup,
    this.sourceOf,
    this.extraMenuItems,
    this.onExtraMenu,
    required this.selectionActions,
    required this.emptyText,
    this.emptyPlaceholder,
    this.countLabel,
    this.onRefresh,
    this.focusCurrent = false,
    this.focusTick,
    this.currentIndexHint,
    this.folderNavigation = FolderNavigation.flat,
    this.folderPaths,
    this.extraFolders = const {},
    this.dir = '',
    this.onDirChanged,
  }) : assert(folderPaths == null || folderPaths.length == songs.length,
            'folderPaths 必须与 songs 等长（逐级模式下按同一顺序取源内相对路径）');

  @override
  State<SongCollectionView> createState() => _SongCollectionViewState();
}

class _SongCollectionViewState extends State<SongCollectionView>
    with SelectionBackLevelMixin<SongCollectionView> {
  final Selection<String> _sel = Selection<String>();

  @override
  Selection<dynamic> get selection => _sel;

  @override
  void cancelSelection() {
    setState(() {
      _sel.cancel();
      _selEpoch++;
    });
  }

  final SongRowCache _rowCache = SongRowCache();
  final SongGroupCache _groupCache = SongGroupCache();
  final SourceFolderTreeCache _folderTreeCache = SourceFolderTreeCache();
  final ScrollController _scroll = ScrollController();

  String _collectionKey = '';
  Set<String> _collapsed = {};

  /// 源页目录树已展开的路径（按 collectionKey 持久化；默认全部折叠）。
  Set<String> _expandedFolders = {};
  int _expandRev = 0;

  /// 最近一次 build 的展示行（供 [focusTick] 在 build 外复用）。
  List<SongListRow> _rows = const [];

  /// 最近一次 build 的平铺分组（定位时判断当前曲是否被折叠的组藏起）。
  List<SongGroup> _groups = const [];

  /// 行高前缀偏移：递归块表头（32）与歌曲/文件夹（73）混排时，滚动定位
  /// 不能再用 `row * kRowExtent`。
  Object? _rowOffsetsRows;
  bool _rowOffsetsBlockHeaders = false;
  List<double> _rowOffsets = const [];

  /// 用户手调的列权重（持久化在 AppSettings）；默认值 = 自适应权重。
  List<double> _columnWeights = defaultTableWeights(songTableColumns);
  bool _columnWeightsLoaded = false;

  /// 逐级模式的展示列表缓存：树、根目录与展开版本不变时复用，避免每次
  /// build 新建列表导致行缓存整表失效。
  Object? _folderRowsKey;
  List<SongListRow> _folderRows = const [];
  List<int> _folderVisibleIndices = const [];
  Object? _folderDisplayRows;
  Object? _folderSongsRef;
  List<Song> _folderDisplay = const [];

  /// 当前根目录下所有后代文件夹路径（树/根目录不变时复用，供工具条判断）。
  Object? _treeFoldersKey;
  List<String> _treeFolders = const [];

  /// songKey 列表缓存（按展示列表身份）。
  Object? _keysRef;
  List<String> _keys = const [];

  /// 平铺行列表缓存：分组结果与折叠版本不变时复用，避免每帧重建 O(n) 行。
  List<SongGroup>? _flatRowsGroups;
  int _flatRowsRev = -1;
  List<SongListRow> _flatRows = const [];
  Object? _noneRowsBase;
  List<SongListRow> _noneRows = const [];
  int _collapseRev = 0;

  /// 组名 → 组数据（组头行 O(1) 取计数，避免每个组头 firstWhere 扫全组）。
  Object? _groupsByNameRef;
  Map<String, SongGroup> _groupsByName = const {};

  /// 整个集合（`widget.songs`）的 songKey 列表：组/文件夹批量选择不能只取
  /// 当前展示层（折叠组、子文件夹里的歌也要能被选中）。
  Object? _collectionKeysRef;
  List<String> _collectionKeys = const [];

  /// 选择版本号：任何选择变更自增。选择汇总与歌曲行缓存都以它为准，
  /// 避免每次播放进度 tick 做 O(n) 的已选键哈希/计数。
  int _selEpoch = 0;
  Object? _selectionSummaryKey;
  _SelectionSummary _selectionSummary = _SelectionSummary.empty;

  /// 当前播放曲下标缓存（展示列表/当前曲不变时复用）。
  Object? _currentBaseRef;
  String? _currentKey;
  int? _currentHint;
  int _currentIdx = -1;

  /// 与展示列表同序的身份键（不含库内 id，见 [identityKey]）。
  List<String> _identityKeys = const [];

  /// 「定位当前曲」的统一调度（挂载/tick/按钮共用，见 [CurrentSongFocusController]）。
  late final CurrentSongFocusController _focus;

  /// 挂载后是否已请求过自动追焦。
  bool _focusRequested = false;

  /// 上次参与「待重试」判定的行模型/目标行/折叠版本。
  Object? _focusRowsRef;
  int _focusRowIdx = -1;
  int _focusCollapseRev = -1;

  @override
  void initState() {
    super.initState();
    _focus = CurrentSongFocusController(
      scroll: _scroll,
      isActive: () => mounted,
      rowIndexOfCurrent: () {
        final idx = _currentIdx;
        if (idx < 0) return -1;
        return _rows.indexWhere((r) => r.song == idx);
      },
      rowTopOf: (row) => row >= 0 && row < _rowOffsets.length
          ? _rowOffsets[row]
          : row * kRowExtent,
      revealCurrent: _revealCurrentIfHidden,
    );
    widget.focusTick?.addListener(_onFocusTick);
    TableColumnWeightsRevision.instance.addListener(_reloadColumnWeights);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_columnWeightsLoaded) {
      _columnWeightsLoaded = true;
      final stored = context
          .read<DirectSourceManager>()
          .settings
          .tableColumnWeights(kSongTableColumnsId);
      _columnWeights = sanitizeTableWeights(songTableColumns, stored);
    }
    if (_collectionKey != widget.collectionKey) {
      _collectionKey = widget.collectionKey;
      final settings = context.read<DirectSourceManager>().settings;
      _collapsed = settings.groupCollapsed(widget.collectionKey);
      _expandedFolders = settings.folderExpanded(widget.collectionKey);
      _expandRev++;
    }
  }

  @override
  void didUpdateWidget(covariant SongCollectionView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.focusTick != oldWidget.focusTick) {
      oldWidget.focusTick?.removeListener(_onFocusTick);
      widget.focusTick?.addListener(_onFocusTick);
    }
    if (widget.collectionKey != oldWidget.collectionKey) {
      _focusRequested = false;
      _focus.reset();
      _sel.cancel();
      _selEpoch++;
      final s = context.read<DirectSourceManager>().settings;
      _collapsed = s.groupCollapsed(widget.collectionKey);
      _expandedFolders = s.folderExpanded(widget.collectionKey);
      _collapseRev++;
      _expandRev++;
      if (_scroll.hasClients) _scroll.jumpTo(0);
    }
    // 进入子文件夹 / 面包屑跳转不改变当前选择：递归选中的歌曲可跨目录继续
    // 累积或反选。切集合、切分类仍清空（歌单详情与源页各自独立）。
    if (widget.groupMode != oldWidget.groupMode) {
      _sel.cancel();
      _selEpoch++;
    }
    syncSelectionBackLevel();
  }

  @override
  void dispose() {
    widget.focusTick?.removeListener(_onFocusTick);
    TableColumnWeightsRevision.instance.removeListener(_reloadColumnWeights);
    _scroll.dispose();
    super.dispose();
  }

  /// 折叠集合按页面（collectionKey）保存，不按当前分类裁剪：切到专辑再切回
  /// 文件夹时，各分类此前的折叠状态都还在。
  void _persistCollapsed(AppSettings settings) {
    settings.setGroupCollapsed(widget.collectionKey, _collapsed);
  }

  void _onColumnWeightsChanged(List<double> weights) {
    setState(() => _columnWeights = weights);
  }

  /// 其它页手调列宽后同步（页面保活时不会重挂载）。
  void _reloadColumnWeights() {
    if (!mounted || !_columnWeightsLoaded) return;
    final stored = context
        .read<DirectSourceManager>()
        .settings
        .tableColumnWeights(kSongTableColumnsId);
    final next = sanitizeTableWeights(songTableColumns, stored);
    if (listEquals(next, _columnWeights)) return;
    setState(() => _columnWeights = next);
  }

  void _onColumnWeightsCommitted(List<double> weights) {
    _columnWeights = weights;
    context
        .read<DirectSourceManager>()
        .settings
        .setTableColumnWeights(kSongTableColumnsId, weights);
  }

  void _resetColumnWeights() {
    context
        .read<DirectSourceManager>()
        .settings
        .setTableColumnWeights(kSongTableColumnsId, null);
    setState(() => _columnWeights = defaultTableWeights(songTableColumns));
  }

  void _toggleCollapse(AppSettings settings, String name) {
    setState(() {
      if (!_collapsed.remove(name)) _collapsed.add(name);
      _collapseRev++;
      _persistCollapsed(settings);
    });
  }

  /// 全部展开/折叠（工具条图标）：只改当前分类的组名，不影响其他分类。
  void _setAllCollapsed(
      AppSettings settings, List<SongGroup> groups, bool collapsed) {
    setState(() {
      final names = {for (final g in groups) g.name};
      if (collapsed) {
        _collapsed = {..._collapsed, ...names};
      } else {
        _collapsed = {..._collapsed}..removeAll(names);
      }
      _collapseRev++;
      _persistCollapsed(settings);
    });
  }

  /// B 模式长按组头：当前分类有展开组则全折叠，否则全展开。
  void _toggleAllCollapse(AppSettings settings, List<SongGroup> groups) {
    final anyExpanded = groups.any((g) => !_collapsed.contains(g.name));
    _setAllCollapsed(settings, groups, anyExpanded);
  }

  /// 单个文件夹就地展开/折叠（箭头或 B 模式长按）。
  void _toggleFolderExpanded(AppSettings settings, String path) {
    setState(() {
      if (!_expandedFolders.remove(path)) _expandedFolders.add(path);
      _expandRev++;
      settings.setFolderExpanded(widget.collectionKey, _expandedFolders);
    });
  }

  /// 全部展开/折叠当前根目录下的所有后代文件夹。
  void _setAllFoldersExpanded(
      AppSettings settings, SourceFolderTree tree, bool expanded) {
    final paths = tree.descendantFolders(widget.dir);
    if (paths.isEmpty) return;
    setState(() {
      if (expanded) {
        _expandedFolders = {..._expandedFolders, ...paths};
      } else {
        _expandedFolders = {..._expandedFolders}..removeAll(paths);
      }
      _expandRev++;
      settings.setFolderExpanded(widget.collectionKey, _expandedFolders);
    });
  }

  /// 整个集合（按 `widget.songs` 顺序）的 songKey；按列表身份缓存。
  List<String> _collectionKeysOf(List<Song> songs) {
    if (!identical(_collectionKeysRef, songs)) {
      _collectionKeysRef = songs;
      _collectionKeys = [for (final s in songs) selectionKey(s)];
    }
    return _collectionKeys;
  }

  List<String> _keysForGroup(SongGroup g) {
    final all = _collectionKeysOf(widget.songs);
    return [for (final i in g.songIndices) all[i]];
  }

  List<String> _keysForFolder(SourceFolder f) {
    final all = _collectionKeysOf(widget.songs);
    final paths = widget.folderPaths ?? const <String>[];
    return [for (final i in indicesUnder(paths, f.path)) all[i]];
  }

  /// 工具条多选图标：进入多选但不预选（行点击切换选中，组头点击切整组）。
  void _startSelectionMode() {
    setState(() {
      _sel.cancel();
      _sel.active = true;
      _selEpoch++;
    });
  }

  void _startGroupSelection(SongGroup g) {
    final keys = _keysForGroup(g);
    if (keys.isEmpty) return;
    setState(() {
      _sel.startWithAll(keys);
      _selEpoch++;
    });
  }

  void _toggleGroupSelection(SongGroup g) {
    final keys = _keysForGroup(g);
    if (keys.isEmpty) return;
    setState(() {
      _sel.setAll(keys);
      _selEpoch++;
    });
  }

  void _startFolderSelection(SourceFolder f) {
    if (f.total == 0) return;
    final keys = _keysForFolder(f);
    if (keys.isEmpty) return;
    setState(() {
      _sel.startWithAll(keys);
      _selEpoch++;
    });
  }

  void _toggleFolderSelection(SourceFolder f) {
    if (f.total == 0) return;
    final keys = _keysForFolder(f);
    if (keys.isEmpty) return;
    setState(() {
      _sel.setAll(keys);
      _selEpoch++;
    });
  }

  /// 三态勾选：全选 / 半选 / 未选。
  static bool? _checkState(int selected, int total) {
    if (total <= 0 || selected <= 0) return false;
    if (selected >= total) return true;
    return null;
  }

  /// 重进页面：请求重新定位（调度与失败重试见 [CurrentSongFocusController]）。
  /// 当前曲/行映射可能在本帧才更新，延后到帧末再算。
  void _onFocusTick() => _focus.request(immediate: false);

  /// 计数栏「定位当前曲」：滚到当前播放歌曲所在行；被折叠组藏起时先展开该组。
  void _locateCurrent() => _focus.request();

  /// 目标行当前不在 rows 里时，先展开包含当前曲的折叠分组。
  ///
  /// 自动追焦与手动按钮共用这一条路径：分组模式下「进入页面不定位、点按钮才
  /// 定位」的历史差异由此消除。
  bool _revealCurrentIfHidden() {
    final idx = _currentIdx;
    if (idx < 0) return false;
    if (_rows.any((r) => r.song == idx)) return false;
    return _expandGroupOf(idx);
  }

  /// 展开包含 [songIndex] 的折叠分组；已展开或不属于任何分组时返回 false。
  bool _expandGroupOf(int songIndex) {
    for (final g in _groups) {
      if (!g.songIndices.contains(songIndex)) continue;
      if (!_collapsed.contains(g.name)) return false;
      final settings = context.read<DirectSourceManager>().settings;
      setState(() {
        _collapsed.remove(g.name);
        _collapseRev++;
        _persistCollapsed(settings);
      });
      return true;
    }
    return false;
  }

  /// 每行顶部的滚动偏移（行模型/块表头模式不变时复用）。
  List<double> _offsetsOf(List<SongListRow> rows, bool blockHeaders) {
    if (identical(_rowOffsetsRows, rows) &&
        _rowOffsetsBlockHeaders == blockHeaders) {
      return _rowOffsets;
    }
    _rowOffsetsRows = rows;
    _rowOffsetsBlockHeaders = blockHeaders;
    final out = List<double>.filled(rows.length, 0);
    var y = 0.0;
    for (var i = 0; i < rows.length; i++) {
      out[i] = y;
      y += blockHeaders && rows[i].header ? kSongTableHeaderHeight : kRowExtent;
    }
    return _rowOffsets = out;
  }

  /// 筛选后无结果：给出明确原因与一键清除入口。
  Widget _filterEmptyState() {
    final primary = Theme.of(context).colorScheme.primary;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.filter_alt_off,
              size: 64, color: primary.withValues(alpha: 0.4)),
          const SizedBox(height: kSpace16),
          const Text('没有符合筛选的歌曲'),
          const SizedBox(height: kSpace8),
          TextButton.icon(
            icon: const Icon(Icons.filter_alt_off),
            label: const Text('清除筛选'),
            onPressed: () => widget.onFilterChanged?.call(null),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 表格模式按**本列表实际可用宽度**判定，而不是窗口宽：大横屏分栏时
    // 右栏比窗口窄得多（例如窗口 900 / 分栏后右栏 360），按窗口宽判定会
    // 把多列塞进窄行，尾部撑爆 ListTile（Trailing widget consumes the entire
    // tile width 断言）。
    //
    // 只在本层做一次 LayoutBuilder：行级判定仍由 [SongRowView] 预计算，
    // 不回到"每行一个 LayoutBuilder"的老路（R-1 性能口径）。
    return LayoutBuilder(
      builder: (context, constraints) =>
          _buildBody(context, constraints.maxWidth),
    );
  }

  /// 列表本体；[availableWidth] 为本列表实际可用宽度（见 [build]）。
  Widget _buildBody(BuildContext context, double availableWidth) {
    final direct = context.watch<DirectSourceManager>();
    final player = context.watch<PlayerProvider>();
    final settings = direct.settings;

    final mode = widget.searching ? SongGroupMode.none : widget.groupMode;
    final recursive = !widget.searching &&
        widget.folderNavigation == FolderNavigation.recursive &&
        mode == SongGroupMode.folder;
    final table = SongTableLayout.fit(availableWidth, weights: _columnWeights);

    /// 递归树 + 表格形态：每个文件夹的直属歌曲块重复一份表头。
    /// 列宽按 flex 权重自适应，深层块变窄也不会放不下，因此只看 800 阈值。
    final useBlockHeaders = recursive && table != null;

    List<Song> displaySongs;
    List<SongListRow> rows;
    List<SongGroup> groups = const [];
    SourceFolderTree? folderTree;
    int folderCount = 0;

    if (recursive) {
      final paths = widget.folderPaths ?? const <String>[];
      final tree = _folderTreeCache.resolve(
        relRefs: paths,
        extraFolders: widget.extraFolders,
      );
      folderTree = tree;
      folderCount = tree.nodeOf(widget.dir)?.children.length ?? 0;
      final rowsKey = (tree, widget.dir, _expandRev, useBlockHeaders);
      if (_folderRowsKey != rowsKey) {
        _folderRowsKey = rowsKey;
        final built = buildSourceTreeRows(
          tree: tree,
          dir: widget.dir,
          expanded: _expandedFolders,
          includeBlockHeaders: useBlockHeaders,
        );
        _folderRows = built.rows;
        _folderVisibleIndices = built.visibleSongIndices;
      }
      rows = _folderRows;
      if (!identical(_folderDisplayRows, _folderRows) ||
          !identical(_folderSongsRef, widget.songs)) {
        _folderDisplayRows = _folderRows;
        _folderSongsRef = widget.songs;
        _folderDisplay = [
          for (final i in _folderVisibleIndices) widget.songs[i],
        ];
      }
      displaySongs = _folderDisplay;
    } else {
      groups = _groupCache.resolve(
        songs: widget.songs,
        mode: mode,
        sourcesRev: direct.sourcesRevision,
        stripPrefixOf: (s) {
          final src = direct.sourceByKey(s.sourceKey);
          return src == null ? '' : stripPrefixForSource(src);
        },
      );
      displaySongs = widget.songs;
      folderCount = groups.length;
      if (groups.isNotEmpty && !identical(_groupsByNameRef, groups)) {
        _groupsByNameRef = groups;
        _groupsByName = {for (final g in groups) g.name: g};
      }
      if (groups.isEmpty) {
        if (!identical(_noneRowsBase, displaySongs)) {
          _noneRowsBase = displaySongs;
          _noneRows = [
            for (var i = 0; i < displaySongs.length; i++)
              (group: null, folder: null, song: i, depth: 0, header: false),
          ];
        }
        rows = _noneRows;
      } else {
        if (!identical(_flatRowsGroups, groups) ||
            _flatRowsRev != _collapseRev) {
          _flatRowsGroups = groups;
          _flatRowsRev = _collapseRev;
          _flatRows = buildFlatRows(groups, _collapsed);
        }
        rows = _flatRows;
      }
    }
    _groups = groups;

    // 追焦：以当前播放歌曲在展示列表中的位置为准（递归层级不在本层则跳过）。
    // 当前曲身份用 identityKey（sourceKey+sourceRef，与播放器 isCurrent 同口径）：
    // 两侧库内 id 不一致时仍能高亮/定位。
    if (!identical(_keysRef, displaySongs)) {
      _keysRef = displaySongs;
      _keys = [for (final s in displaySongs) selectionKey(s)];
      _identityKeys = [for (final s in displaySongs) identityKey(s)];
    }
    final keys = _keys;
    final selection = _buildSelectionSummary(
      displayKeys: keys,
      groups: groups,
      folderTree: folderTree,
      dir: widget.dir,
      recursive: recursive,
    );
    final cur = player.current;
    final curKey = cur == null ? null : identityKey(cur);
    final hint = widget.currentIndexHint;
    if (!identical(_currentBaseRef, displaySongs) ||
        _currentKey != curKey ||
        _currentHint != hint) {
      _currentBaseRef = displaySongs;
      _currentKey = curKey;
      _currentHint = hint;
      var idx = curKey == null ? -1 : _identityKeys.indexOf(curKey);
      // 重复曲（同一歌单里出现多次）：优先采用调用方给出的「正在播的那一份」。
      if (idx >= 0 &&
          hint != null &&
          hint >= 0 &&
          hint < displaySongs.length &&
          _identityKeys[hint] == curKey) {
        idx = hint;
      }
      _currentIdx = idx;
    }
    final currentIdx = _currentIdx;
    _rows = rows;
    _rowOffsets = _offsetsOf(rows, useBlockHeaders);

    _rowCache.begin(
      (
        identityHashCode(displaySongs),
        direct.favoriteVersion,
        direct.metaVersion,
        direct.settingsVersion,
        direct.sourcesRevision,
        settings.songTitleFormat,
        table != null,
        currentIdx,
        _sel.active,
        _selEpoch,
      ),
      displaySongs.length,
      display: watchSongDisplay(context, settings),
      onWarm: () => direct.weight.warmMetaOf(displaySongs),
    );

    // 打开后自动定位到当前播放歌曲（只请求一次；失败由 controller 保留 pending，
    // 数据/布局后来就绪时重试，见 [CurrentSongFocusController]）。
    if (widget.focusCurrent && currentIdx >= 0) {
      if (!_focusRequested) {
        _focusRequested = true;
        _focus.request();
      } else if (_focus.pending &&
          (!identical(_focusRowsRef, rows) ||
              _focusRowIdx != currentIdx ||
              _focusCollapseRev != _collapseRev)) {
        _focusRowsRef = rows;
        _focusRowIdx = currentIdx;
        _focusCollapseRev = _collapseRev;
        _focus.retryIfPending();
      }
    }

    final selected = selection.songs;
    // 源页树形模式的展开/折叠口径：当前根目录下所有后代文件夹。
    if (recursive && folderTree != null) {
      final key = (folderTree, widget.dir);
      if (_treeFoldersKey != key) {
        _treeFoldersKey = key;
        _treeFolders = folderTree.descendantFolders(widget.dir);
      }
    } else {
      _treeFoldersKey = null;
      _treeFolders = const [];
    }
    final treeFolders = _treeFolders;
    final allExpanded = groups.isNotEmpty
        ? groups.every((g) => !_collapsed.contains(g.name))
        : treeFolders.isNotEmpty &&
            treeFolders.every((p) => _expandedFolders.contains(p));
    // 展开/折叠单按钮：已全展开 → 折叠；否则（含混合态）→ 展开。
    final expandAll = nextInCycle(allExpanded, const [true, false]);
    // 多选 / 展开折叠与分类、排序平级；[AppSettings.longPressCollapseGroups]
    // 只决定长按组头/文件夹行的行为，不再影响工具条可见性。
    final trailing = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        LocateCurrentButton(
          onPressed: currentIdx < 0 ? null : _locateCurrent,
        ),
        if (keys.isNotEmpty || folderCount > 0)
          ToolbarIconButton(
            icon: Icons.checklist,
            tooltip: '多选',
            onPressed: _startSelectionMode,
          ),
        if (groups.isNotEmpty || treeFolders.isNotEmpty)
          ToolbarIconButton(
            icon: expandAll ? Icons.unfold_more : Icons.unfold_less,
            tooltip: expandAll ? '全部展开' : '全部折叠',
            onPressed: () {
              if (groups.isNotEmpty) {
                _setAllCollapsed(settings, groups, !expandAll);
              } else {
                _setAllFoldersExpanded(settings, folderTree!, expandAll);
              }
            },
          ),
        SongGroupButton(
          value: widget.groupMode,
          onChanged: widget.onGroupModeChanged,
          folderLabel: widget.folderLabel,
        ),
        if (widget.showSort)
          SortMenuButton(
            value: widget.sort,
            scope: widget.sortScope,
            onChanged: widget.onSortChanged,
          ),
        if (widget.onFilterChanged != null)
          CollectionFilterButton(
            value: widget.filter,
            onChanged: widget.onFilterChanged!,
          ),
      ],
    );

    Widget rowAt(BuildContext c, int i) {
      final row = rows[i];
      if (row.header) {
        final layout = table;
        if (layout == null) return const SizedBox.shrink();
        final indent = _treeIndent(row.depth);
        return Padding(
          padding: EdgeInsets.only(left: indent),
          child: SongTableHeader(
            layout: layout,
            sort: widget.sort,
            onSort: widget.showSort ? widget.onSortChanged : null,
            onWeightsChanged: _onColumnWeightsChanged,
            onWeightsCommitted: _onColumnWeightsCommitted,
            onResetWeights: _resetColumnWeights,
          ),
        );
      }
      if (row.folder != null) {
        final f = row.folder!;
        return _folderRow(
            c, direct, f, row.depth, selection.folderSelected[f.path] ?? 0);
      }
      if (row.group != null) {
        final g = _groupsByName[row.group!];
        return g == null
            ? const SizedBox.shrink()
            : _groupRow(
                c, direct, groups, g, selection.groupSelected[g.name] ?? 0);
      }
      final si = row.song!;
      final s = displaySongs[si];
      final key = keys[si];
      final blockIndent = useBlockHeaders ? _treeIndent(row.depth) : 0.0;
      return _songRow(
          direct, displaySongs, si, s, key, currentIdx, table, row.depth,
          blockIndent: blockIndent);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_sel.active)
          SelectionBar(
            total: keys.length,
            selectedCount: selection.songs.length,
            allSelected: selection.allVisibleSelected,
            onSelectAll: () => setState(() {
              _sel.addAll(keys);
              _selEpoch++;
            }),
            onSelectNone: () => setState(() {
              _sel.clearAll();
              _selEpoch++;
            }),
            onCancel: () => setState(() {
              _sel.cancel();
              _selEpoch++;
            }),
            actions: widget.selectionActions(
              selected,
              () => setState(() {
                _sel.cancel();
                _selEpoch++;
              }),
            ),
          )
        else
          CountHeader(
            count: displaySongs.length,
            label: widget.countLabel?.call(displaySongs.length, folderCount),
            trailing: trailing,
            scrollCtrl: _scroll,
          ),
        Expanded(
          child: NotificationListener<ScrollMetricsNotification>(
            // 首帧布局/窗口缩放后度量才就绪：补上迟到的定位（见 controller）。
            onNotification: (_) {
              _focus.onMetricsAvailable();
              return false;
            },
            child: rows.isEmpty
                ? (widget.filter != null && widget.onFilterChanged != null
                    ? _filterEmptyState()
                    : (widget.emptyPlaceholder ??
                        Center(
                          child: Padding(
                            padding: const EdgeInsets.all(kSpace24),
                            child: Text(widget.emptyText,
                                textAlign: TextAlign.center),
                          ),
                        )))
                : useBlockHeaders
                    ? VariableRowList(
                        controller: _scroll,
                        count: rows.length,
                        onRefresh: widget.onRefresh,
                        rowHeightOf: (i) => rows[i].header
                            ? kSongTableHeaderHeight
                            : kRowHeight,
                        showDividerOf: (i) =>
                            !rows[i].header && i != rows.length - 1,
                        dividerIndentOf: (i) => rows[i].header
                            ? 0
                            : rows[i].folder != null
                                ? kRowDividerIndent
                                : _treeIndent(rows[i].depth) +
                                    kRowDividerIndent,
                        itemBuilder: rowAt,
                      )
                    : SongTableList(
                        table: table,
                        controller: _scroll,
                        count: rows.length,
                        sort: widget.sort,
                        onSort: widget.showSort ? widget.onSortChanged : null,
                        onWeightsChanged: _onColumnWeightsChanged,
                        onWeightsCommitted: _onColumnWeightsCommitted,
                        onResetWeights: _resetColumnWeights,
                        onRefresh: widget.onRefresh,
                        itemBuilder: rowAt,
                      ),
          ),
        ),
      ],
    );
  }

  /// 选择态汇总：仅选择版本、列表、分组/目录变化时重算。
  ///
  /// 批量操作与已选数基于整个集合 [SongCollectionView.songs]（源页递归时为
  /// 全源歌曲；搜索时为搜索结果），组/文件夹已选数则从组索引与目录前缀派生。
  _SelectionSummary _buildSelectionSummary({
    required List<String> displayKeys,
    required List<SongGroup> groups,
    required SourceFolderTree? folderTree,
    required String dir,
    required bool recursive,
  }) {
    if (!_sel.active) return _SelectionSummary.empty;
    final key = (
      _selEpoch,
      widget.songs,
      displayKeys,
      groups,
      folderTree,
      widget.folderPaths,
      dir,
      recursive,
    );
    if (_selectionSummaryKey == key) return _selectionSummary;

    final songs = widget.songs;
    final allKeys = _collectionKeysOf(songs);
    final selectedIndices = <int>[];
    for (var i = 0; i < songs.length; i++) {
      if (_sel.contains(allKeys[i])) selectedIndices.add(i);
    }
    final selectedSet = selectedIndices.toSet();
    final selected = [for (final i in selectedIndices) songs[i]];

    // 递归目录视图的「本层已选」只算当前展示的歌曲；平铺模式整个列表就是
    // 集合本身。
    var visibleSelected = 0;
    if (recursive) {
      for (final k in displayKeys) {
        if (_sel.contains(k)) visibleSelected++;
      }
    } else {
      visibleSelected = selectedIndices.length;
    }

    var groupSelected = const <String, int>{};
    if (groups.isNotEmpty) {
      final counts = <String, int>{};
      for (final g in groups) {
        var n = 0;
        for (final i in g.songIndices) {
          if (selectedSet.contains(i)) n++;
        }
        counts[g.name] = n;
      }
      groupSelected = counts;
    }

    // 每个已选歌曲向其所有祖先目录累加，树形视图任意层的文件夹行都能
    // 显示三态勾选与「已选 N / 总数」。
    var folderSelected = const <String, int>{};
    if (recursive && widget.folderPaths != null) {
      final paths = widget.folderPaths!;
      final counts = <String, int>{};
      final current = normalizeDir(dir);
      final prefix = current.isEmpty ? '' : '$current/';
      for (final i in selectedIndices) {
        final rel = normalizeDir(paths[i]);
        if (prefix.isNotEmpty && !rel.startsWith(prefix)) continue;
        final rest = prefix.isEmpty ? rel : rel.substring(prefix.length);
        if (rest.isEmpty) continue;
        final segments = rest.split('/');
        var acc = prefix;
        for (var s = 0; s < segments.length - 1; s++) {
          acc = acc.isEmpty ? segments[s] : '$acc/${segments[s]}';
          counts[acc] = (counts[acc] ?? 0) + 1;
        }
      }
      folderSelected = counts;
    }

    final summary = _SelectionSummary(
      songs: selected,
      visibleSelected: visibleSelected,
      allVisibleSelected:
          displayKeys.isNotEmpty && visibleSelected == displayKeys.length,
      groupSelected: groupSelected,
      folderSelected: folderSelected,
    );
    _selectionSummaryKey = key;
    _selectionSummary = summary;
    return summary;
  }

  /// 树形缩进：每层 18px，最多 4 层（窄屏保证标题仍有空间）。
  static double _treeIndent(int depth) => 18.0 * math.min(depth, 4);

  Widget _folderRow(BuildContext c, DirectSourceManager direct, SourceFolder f,
      int depth, int selected) {
    final scheme = Theme.of(c).colorScheme;
    final selectable = f.total > 0;
    final expanded = _expandedFolders.contains(f.path);
    return ListTile(
      contentPadding:
          EdgeInsets.only(left: 16 + _treeIndent(depth), right: kSpace16),
      leading: _selectableLeading(
        _leadingIcon(AppIconData.folder, scheme),
        enabled: selectable,
        state: _checkState(selected, f.total),
        onTap: () => _toggleFolderSelection(f),
      ),
      title: Text(
        f.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontWeight: FontWeight.w600),
      ),
      subtitle: Text(
        _sel.active && selectable
            ? '已选 $selected / ${f.total} 首'
            : '${f.total} 首',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: secondaryTextStyle(context),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!_sel.active)
            RowActionIconButton(
              appIcon: AppIconData.play,
              iconSize: kContentPlayIconSize,
              iconPadding: kContentPlayIconPadding,
              tooltip: '播放该文件夹',
              onPressed: f.total == 0
                  ? null
                  : () {
                      final paths = widget.folderPaths ?? const <String>[];
                      final idx = indicesUnder(paths, f.path);
                      widget
                          .onPlayGroup([for (final i in idx) widget.songs[i]]);
                    },
            ),
          if (f.hasChildren)
            RowActionIconButton(
              icon: expanded ? Icons.expand_less : Icons.expand_more,
              tooltip: expanded ? '折叠文件夹' : '展开文件夹',
              onPressed: () => _toggleFolderExpanded(direct.settings, f.path),
            ),
        ],
      ),
      // 多选态点击整行 = 选中/取消整个子树；右侧只保留展开/折叠箭头。
      onTap: _sel.active
          ? (selectable ? () => _toggleFolderSelection(f) : null)
          : () => widget.onDirChanged?.call(f.path),
      // A（默认）长按选中整个子树；B 长按切换该文件夹展开。
      onLongPress: selectable || f.hasChildren
          ? () {
              if (_sel.active) {
                if (selectable) _toggleFolderSelection(f);
              } else if (direct.settings.longPressCollapseGroups) {
                if (f.hasChildren) {
                  _toggleFolderExpanded(direct.settings, f.path);
                }
              } else if (selectable) {
                _startFolderSelection(f);
              }
            }
          : null,
    );
  }

  Widget _groupRow(BuildContext c, DirectSourceManager direct,
      List<SongGroup> groups, SongGroup g, int selected) {
    final scheme = Theme.of(c).colorScheme;
    final name = g.name;
    final collapsed = _collapsed.contains(name);
    final longPressCollapse = direct.settings.longPressCollapseGroups;
    return ListTile(
      leading: _selectableLeading(
        _leadingIcon(
          widget.groupMode == SongGroupMode.album
              ? AppIconData.albumFilled
              : AppIconData.folder,
          scheme,
        ),
        enabled: true,
        state: _checkState(selected, g.count),
        onTap: () => _toggleGroupSelection(g),
      ),
      title: Text(
        // 专辑分组的组头是专辑名（元数据，跟随简繁显示）；文件夹组头是
        // 文件系统路径（用户内容），保持原文。
        widget.groupMode == SongGroupMode.album ? zhDisplay(name) : name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontWeight: FontWeight.w600),
      ),
      subtitle: Text(
        _sel.active ? '已选 $selected / ${g.count} 首' : '${g.count} 首',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: secondaryTextStyle(context),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!_sel.active)
            RowActionIconButton(
              appIcon: AppIconData.play,
              iconSize: kContentPlayIconSize,
              iconPadding: kContentPlayIconPadding,
              tooltip: '播放该分组',
              onPressed: () => widget.onPlayGroup(
                  [for (final i in g.songIndices) widget.songs[i]]),
            ),
          RowActionIconButton(
            icon: collapsed ? Icons.expand_more : Icons.expand_less,
            tooltip: collapsed ? '展开分组' : '折叠分组',
            onPressed: () => _toggleCollapse(direct.settings, name),
          ),
        ],
      ),
      // 多选态点击组头 = 全选/取消整组；箭头单独负责折叠。
      onTap: _sel.active
          ? () => _toggleGroupSelection(g)
          : () => _toggleCollapse(direct.settings, name),
      onLongPress: () {
        if (_sel.active) {
          _toggleGroupSelection(g);
        } else if (longPressCollapse) {
          _toggleAllCollapse(direct.settings, groups);
        } else {
          _startGroupSelection(g);
        }
      },
    );
  }

  /// 多选态在行首图标左上角叠加三态勾选；非选择态/不可选（空文件夹）原样返回。
  Widget _selectableLeading(
    Widget leading, {
    required bool enabled,
    required bool? state,
    required VoidCallback onTap,
  }) {
    if (!_sel.active || !enabled) return leading;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        leading,
        Positioned(
          left: -4,
          top: -4,
          child: SelectionBadge(selected: state, onTap: onTap),
        ),
      ],
    );
  }

  void _ensureMetaWindow(
      DirectSourceManager direct, List<Song> songs, int displayIndex) {
    final from = math.max(0, displayIndex - 24);
    final to = math.min(songs.length, displayIndex + 96);
    direct.weight.ensureMetaOf([
      for (var i = from; i < to; i++) songs[i],
    ]);
  }

  /// 表格模式行缩进：每层 10px、最多 3 层，只作用于标题格，列与表头保持对齐。
  static double _tableTitleIndent(int depth) => 10.0 * math.min(depth, 3);

  Widget _songRow(
    DirectSourceManager direct,
    List<Song> displaySongs,
    int si,
    Song s,
    String key,
    int currentIdx,
    SongTableLayout? table,
    int depth, {
    double blockIndent = 0,
  }) {
    final src = widget.sourceOf?.call(s);
    final tile = SongTile(
      song: s,
      source: src,
      row: _rowCache.rowAt(si, () {
        if (!direct.weight.hasMetaCached(s)) {
          _ensureMetaWindow(direct, displaySongs, si);
        }
        final meta = direct.weight.metaOf(s);
        return SongRowView.of(
          song: s,
          titleFormat: direct.settings.songTitleFormat,
          display: _rowCache.display,
          sourceName: src?.name ?? direct.sourceByKey(s.sourceKey)?.name,
          playing: si == currentIdx,
          selected: _sel.contains(key),
          favorite: meta.favorite,
          disliked: meta.frozen,
          isFirst: si == 0,
          isLast: si == displaySongs.length - 1,
          table: table != null,
        );
      }),
      table: table,
      titleIndent:
          table == null || blockIndent > 0 ? 0 : _tableTitleIndent(depth),
      playing: si == currentIdx,
      selectionMode: _sel.active,
      selected: _sel.contains(key),
      onSelect: () => setState(() {
        _sel.toggle(key);
        _selEpoch++;
      }),
      onStartSelect: () => setState(() {
        _sel.startWith(key);
        _selEpoch++;
      }),
      onPlay: () => widget.onPlay(displaySongs, si),
      extraMenuItems: widget.extraMenuItems?.call(s, si),
      onExtraMenu: (v) => widget.onExtraMenu?.call(s, v),
    );
    // 块模式：整个 wrap（表头 + 歌曲）共用同一左缩进，列在块内对齐。
    if (blockIndent > 0) {
      return Padding(
        padding: EdgeInsets.only(left: blockIndent),
        child: tile,
      );
    }
    // 表格模式的层级缩进在标题格内处理；普通行仍整行右移（树形层级）。
    if (depth <= 0 || table != null) return tile;
    return Padding(
      padding: EdgeInsets.only(left: _treeIndent(depth)),
      child: tile,
    );
  }

  static Widget _leadingIcon(AppIconData icon, ColorScheme scheme) => Container(
        width: 44,
        height: 44,
        decoration: ShapeDecoration(
          color: scheme.primary.withValues(alpha: 0.10),
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(kRadius8)),
        ),
        child: AppIcon(icon: icon, color: scheme.primary, size: 24),
      );
}

/// 分类方式按钮（挂在计数栏右侧、排序按钮左边）：无 / 文件夹 / 专辑。
class SongGroupButton extends StatelessWidget {
  final SongGroupMode value;
  final ValueChanged<SongGroupMode> onChanged;
  final String? folderLabel;

  const SongGroupButton({
    super.key,
    required this.value,
    required this.onChanged,
    this.folderLabel,
  });

  @override
  Widget build(BuildContext context) {
    final active = value != SongGroupMode.none;
    return ToolbarPopupMenuButton<SongGroupMode>(
      tooltip: '分类方式：${value.labelFor(folderLabel: folderLabel)}',
      appIcon: switch (value) {
        SongGroupMode.folder => AppIconData.folder,
        SongGroupMode.album => AppIconData.album,
        SongGroupMode.none => null,
      },
      icon: value == SongGroupMode.none ? Icons.category_outlined : null,
      color: active ? Theme.of(context).colorScheme.primary : null,
      onSelected: onChanged,
      itemBuilder: (_) => [
        for (final m in SongGroupMode.values)
          PopupMenuItem(
            value: m,
            child: Row(
              children: [
                SizedBox(
                  width: 28,
                  child: m == value
                      ? Icon(Icons.check,
                          size: 18,
                          color: Theme.of(context).colorScheme.primary)
                      : null,
                ),
                Text(m.labelFor(folderLabel: folderLabel)),
              ],
            ),
          ),
      ],
    );
  }
}

/// 一次多选构建的派生汇总（见 [_SongCollectionViewState._buildSelectionSummary]）。
class _SelectionSummary {
  /// 全集合中已选歌曲，按 [SongCollectionView.songs] 原顺序。
  final List<Song> songs;

  /// 当前展示层已选数（递归目录视图只算当前树中可见的歌曲）。
  final int visibleSelected;
  final bool allVisibleSelected;

  /// 组名 / 文件夹路径 → 已选歌曲数（用于三态勾选与组头计数）。
  final Map<String, int> groupSelected;
  final Map<String, int> folderSelected;

  const _SelectionSummary({
    required this.songs,
    required this.visibleSelected,
    required this.allVisibleSelected,
    required this.groupSelected,
    required this.folderSelected,
  });

  static const empty = _SelectionSummary(
    songs: [],
    visibleSelected: 0,
    allVisibleSelected: false,
    groupSelected: {},
    folderSelected: {},
  );
}
