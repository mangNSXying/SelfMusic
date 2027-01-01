import 'dart:convert';

import 'package:flutter/material.dart';
import '../models/album.dart';
import '../models/artist.dart';
import '../models/song.dart';
import '../theme/app_theme.dart';
import '../utils/enum_parse.dart';
import '../utils/perf_log.dart';
import '../utils/source_folders.dart';

/// 「歌曲统计」工具页的子页（内容栈 L2）。
enum LibraryInfoPage {
  overview('歌曲统计', '总览'),
  meta('元数据信息', '元数据'),
  artists('歌手信息', '歌手'),
  formats('格式分布', '格式'),
  play('播放数据', '播放'),
  traffic('流量统计', '流量');

  const LibraryInfoPage(this.label, this.tabLabel);

  /// 完整展示名（页签 tooltip / 路由展示）。
  final String label;

  /// 页签短名（总览 / 元数据 / 歌手 / 格式 / 播放）。
  final String tabLabel;
}

/// 内容栈里的同一族页面：不同族互斥，进新族会清掉旧族；
/// 全局层（设置 / 歌曲信息）返回 null，可以压在任何族之上。
enum ContentFamily { playlist, source, albumArtist }

/// 按枚举 `name` 反解（持久化状态恢复用；未知值返回 null）。

/// 内容区路由（底 → 顶由 [NavigationProvider.contentRoutes] 持有）。
///
/// 设置、歌单详情、源内目录、专辑/歌手详情、歌曲统计全部走这一条栈：
/// 返回就是弹一层，不再按类型分支。
sealed class ContentRoute {
  const ContentRoute();

  /// 退出该层时是否清空搜索词（分栏 keepSearch 优先）。
  bool get clearsSearchOnPop => true;

  /// 同一时刻只保留同族层；null = 全局层。
  ContentFamily? get family => null;
}

class SettingsRoute extends ContentRoute {
  const SettingsRoute(this.item);

  final SettingsItem item;

  @override
  bool get clearsSearchOnPop => false;
}

class LibraryInfoRoute extends ContentRoute {
  const LibraryInfoRoute(this.page);

  final LibraryInfoPage page;

  @override
  bool get clearsSearchOnPop => false;
}

/// 关于软件（L2 工具页）：保留侧栏、占内容区。
class AboutRoute extends ContentRoute {
  const AboutRoute();

  @override
  bool get clearsSearchOnPop => false;
}

class PlaylistRoute extends ContentRoute {
  const PlaylistRoute(this.id);

  final int id;

  @override
  ContentFamily get family => ContentFamily.playlist;
}

class SourceBrowseRoute extends ContentRoute {
  const SourceBrowseRoute(this.sourceKey, this.dir);

  final String sourceKey;

  /// 源内相对路径；`''` = 源根。
  final String dir;

  @override
  ContentFamily get family => ContentFamily.source;
}

class AlbumDetailRoute extends ContentRoute {
  const AlbumDetailRoute(this.album, this.songs);

  final Album album;
  final List<Song> songs;

  @override
  ContentFamily get family => ContentFamily.albumArtist;
}

class ArtistDetailRoute extends ContentRoute {
  const ArtistDetailRoute(this.artist, this.songs);

  final Artist artist;
  final List<Song> songs;

  @override
  ContentFamily get family => ContentFamily.albumArtist;
}

/// 导航状态：驱动首页（全屏播放页）与 AppShell 内容区切换。
///
/// ── 层级模型 ─────────────────────────────────────────────────────────
/// L0 首页：播放页（根）；播放器横滑带里的歌单页/歌词页是首页子页。
/// L1 内容基座：六分组 SectionPager（常驻保活）。
/// L2 内容栈：设置 / 歌单详情 / 源内目录 / 专辑·歌手详情 / 歌曲统计。
/// L3 模态浮层：窄屏队列弹层（宽屏队列面板是常驻 chrome，不参与返回）。
/// L4 路由：对话框 / 菜单 / 设置子页 / 窄屏歌曲弹层（Navigator 先 pop）。
///
/// 返回：路由 → 窄屏浮层 → 内容栈 → 内容基座 → 首页子页 → 首页根。
/// 首页展开时返回只作用于首页本身（离场），不会弹掉下面看不见的内容栈。
///
/// ── 订阅契约（R-1 / T003）──────────────────────────────────────────────
/// 保留单一 [NavigationProvider]，全局 `notifyListeners()` 继续广播；消费方
/// **MUST** 只订阅其渲染所必需的最小字段（`context.select`）。内容区路由
/// 订阅 `(section, contentRevision)`，不要 watch 整个导航对象。
///
/// ── 冷启动记忆内容页 ───────────────────────────────────────────────────
/// 分组与内容栈经 [readState] / [writeState] 持久化（设备本地设置）；启动时
/// 恢复「播放页下面是什么」，但 [playerView] 恒为 true（首页仍是播放页）。
/// 专辑/歌手详情只存模型元信息，歌曲列表由页面在曲库加载后自行解析。
/// ───────────────────────────────────────────────────────────────────────
class NavigationProvider extends ChangeNotifier {
  NavigationProvider({
    String? Function()? readState,
    void Function(String state)? writeState,
  })  : _readState = readState,
        _writeState = writeState {
    _restoreState();
  }

  /// 冷启动恢复用的持久化读口（生产接 AppSettings.navigationState）。
  final String? Function()? _readState;

  /// 内容页状态写口（fire-and-forget，随写隔离落库）。
  final void Function(String state)? _writeState;

  /// 上次写入的序列化结果：状态没变就不重复落库。
  String? _lastPersistedState;

  static const int _stateVersion = 1;

  NavSection _section = NavSection.songs;
  String _search = '';

  /// 播放页为首页（ui-playpage.html 理念）：启动即全屏展示播放页。
  bool _playerView = true;

  /// 首页当前横滑带页：0=歌单页 / 1=播放页 / 2=歌词页（横屏只有 0/1）。
  int _homeBand = 1;

  /// 返回键要求首页横滑带回播放页（PlayerScreen 监听并播放动画）。
  final ValueNotifier<int> homeBandRequests = ValueNotifier<int>(0);

  /// 内容栈（底 → 顶）：设置 / 歌单 / 源内目录 / 专辑·歌手 / 歌曲统计。
  final List<ContentRoute> _content = <ContentRoute>[];

  // 从播放页进入的详情临时叠在原内容上，不替换底层歌单/目录或分栏选中项。
  ContentRoute? _playerDetail;
  int get _playerDetailStart => _playerDetail == null
      ? _content.length
      : _content.indexOf(_playerDetail!);
  bool isPlayerDetail(int index) => index >= _playerDetailStart;

  void openPlayerDetail(ContentRoute route) {
    assert(route.family == ContentFamily.albumArtist);
    _discardPlayerDetails();
    _playerDetail = route;
    _content.add(route);
    _playerView = false;
    _notifyContent();
  }

  void _discardPlayerDetails() {
    if (_playerDetail == null) return;
    _content.removeRange(_playerDetailStart, _content.length);
    _playerDetail = null;
  }

  /// 内容栈版本号：任何进/出栈或同层替换时 +1，供内容区最小字段订阅。
  int _contentRevision = 0;

  /// 播放队列面板是否展开（宽屏右侧常驻 / 窄屏弹层镜像）。
  bool _queueOpen = false;

  bool _searchFocusPending = false;
  int _sidebarToggleTick = 0;

  /// 内容 PageView 的实时页码（double，拖拽中连续变化），顶栏高亮跟随。
  final ValueNotifier<double> pageOffset = ValueNotifier(3);

  /// 播放页悬浮层进度（0=完全展示，1=完全隐藏）。
  final ValueNotifier<double> playerProgress = ValueNotifier(0);

  /// 设置页当前「看到」的分区：由滚动驱动，只给顶栏标题与侧栏高亮用。
  ///
  /// 不进 `notifyListeners`：滚动手势里每次变化都通知整棵监听树会很贵，这里
  /// 沿用 [pageOffset] 的做法，只让两个 `ValueListenableBuilder` 重建。
  /// 滚动也不改路由——`settings` 仍是「最后点过的分区」，返回键与会话恢复
  /// 都不受滚动影响。
  final ValueNotifier<SettingsItem?> settingsInView = ValueNotifier(null);

  /// 「定位到某分区」请求：(tick, item)。
  ///
  /// 带单调递增的 tick 是因为 `ValueNotifier` 只在值变化时通知——重复点同一
  /// 个侧栏入口也要能滚回去。
  final ValueNotifier<(int, SettingsItem)> settingsScrollRequest =
      ValueNotifier((0, SettingsItem.appearance));

  int _settingsScrollTick = 0;

  static const int homePlayerBand = 1;

  void setPlayerProgress(double p) {
    playerProgress.value = p.clamp(0.0, 1.0);
  }

  NavSection get section => _section;
  String get search => _search;

  /// 内容栈快照（底 → 顶）。
  List<ContentRoute> get contentRoutes =>
      List<ContentRoute>.unmodifiable(_content);

  /// 内容栈版本号（订阅收窄用）。
  int get contentRevision => _contentRevision;

  /// 兼容旧调用：详情栈变化即内容栈变化。
  int get detailRevision => _contentRevision;

  ContentRoute? get contentTop => _content.isEmpty ? null : _content.last;

  T? _nearest<T extends ContentRoute>() {
    for (var i = _content.length - 1; i >= 0; i--) {
      final route = _content[i];
      if (route is T) return route;
    }
    return null;
  }

  /// 当前设置分区，null 表示设置页不在栈顶。
  SettingsItem? get settings {
    final top = contentTop;
    return top is SettingsRoute ? top.item : null;
  }

  /// 是否正在设置页（设置必须是栈顶，否则被工具页盖住）。
  bool get inSettings => settings != null;

  /// 当前歌曲统计子页，null 表示不在歌曲统计页（仅看栈顶）。
  LibraryInfoPage? get libraryInfoPage {
    final top = contentTop;
    return top is LibraryInfoRoute ? top.page : null;
  }

  /// 当前工具页标题（歌曲统计 / 关于软件）；null = 非工具页。
  ///
  /// 顶栏据此切换为「菜单 + 返回 + 标题」变体，不显示分组导航与搜索。
  String? get toolPageTitle {
    final top = contentTop;
    // 子页由页签表达；顶栏标题稳定为「歌曲统计」，避免每个页签都换标题。
    if (top is LibraryInfoRoute) return '歌曲统计';
    if (top is AboutRoute) return '关于软件';
    return null;
  }

  /// 当前正在浏览的源 key（取最近一层源内路由）。
  String? get browsingSourceKey => _nearest<SourceBrowseRoute>()?.sourceKey;

  /// 源内浏览的当前目录（`''` = 源根）。
  String get sourceDir => _nearest<SourceBrowseRoute>()?.dir ?? '';

  /// 当前歌单详情 id（取最近一层歌单路由）。
  int? get browsingPlaylistId => _nearest<PlaylistRoute>()?.id;

  /// 专辑/歌手详情层（内容栈里的子集；供分栏右栏/高亮使用）。
  List<ContentRoute> get details => [
        for (final route in _content.take(_playerDetailStart))
          if (route is AlbumDetailRoute || route is ArtistDetailRoute) route,
      ];

  bool get playerView => _playerView;

  /// 首页横滑带当前页（0=歌单 / 1=播放 / 2=歌词）。
  int get homeBand => _homeBand;

  /// PlayerScreen 横滑翻页时上报；只影响返回判定，不广播重建。
  void reportHomeBand(int band) {
    final next = band.clamp(0, 2);
    if (next == _homeBand) return;
    _homeBand = next;
  }

  /// 播放队列面板是否展开。
  bool get queueOpen => _queueOpen;

  /// 顶栏搜索提示语（随当前区域变化）。
  String get searchHint {
    final top = contentTop;
    if (top is SettingsRoute || top is LibraryInfoRoute || top is AboutRoute) {
      return '搜索';
    }
    if (top is SourceBrowseRoute) return '搜索该源全部曲目';
    if (top is PlaylistRoute) return '搜索歌单内歌曲';
    return switch (_section) {
      NavSection.sources => '搜索播放源',
      NavSection.playlists => '搜索歌单 / 歌曲',
      NavSection.albums => '搜索专辑 / 艺术家',
      NavSection.artists => '搜索歌手',
      NavSection.songs || NavSection.liked => '搜索标题 / 艺术家',
    };
  }

  void _clearSearchForDetail() {
    _search = '';
  }

  void _notifyContent() {
    _contentRevision++;
    _persistState();
    notifyListeners();
  }

  // ---------- 冷启动内容页记忆 ----------

  /// 保存「当前分组 + 内容栈」。只存可重建的身份信息：
  /// 专辑/歌手详情不存歌曲快照（避免大 JSON 写 UI 线程），恢复后由详情页
  /// 按 groupKey / identityKey 从曲库解析。
  void _persistState() {
    final write = _writeState;
    if (write == null) return;
    try {
      final encoded = jsonEncode({
        'v': _stateVersion,
        'section': _section.name,
        'routes': [
          for (final route in _content.take(_playerDetailStart))
            _routeToJson(route)
        ],
      });
      if (encoded == _lastPersistedState) return;
      _lastPersistedState = encoded;
      write(encoded);
    } catch (e) {
      debugPrint('[nav] 保存内容页状态失败：$e');
    }
  }

  /// 启动时恢复分组与内容栈（播放页根状态不恢复，恒从播放页首屏进入）。
  void _restoreState() {
    final raw = _readState?.call();
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final state = Map<String, dynamic>.from(decoded);
      if (state['v'] != _stateVersion) return;

      final sectionName = state['section'];
      _section = enumByNameOrNull(NavSection.values, sectionName) ?? _section;

      final routes = state['routes'];
      if (routes is! List) return;
      final restored = <ContentRoute>[];
      for (final item in routes) {
        final route = _routeFromJson(item);
        // 损坏/未知类型：保留已解析的底层，整段恢复到此为止。
        if (route == null) break;
        restored.add(route);
      }
      _content
        ..clear()
        ..addAll(restored);
    } catch (e) {
      debugPrint('[nav] 恢复内容页状态失败，已忽略：$e');
    }
  }

  Map<String, dynamic> _routeToJson(ContentRoute route) => switch (route) {
        SettingsRoute(:final item) => {'t': 'settings', 'item': item.name},
        LibraryInfoRoute(:final page) => {'t': 'info', 'page': page.name},
        AboutRoute() => {'t': 'about'},
        PlaylistRoute(:final id) => {'t': 'playlist', 'id': id},
        SourceBrowseRoute(:final sourceKey, :final dir) => {
            't': 'source',
            'key': sourceKey,
            'dir': dir
          },
        AlbumDetailRoute(:final album) => {
            't': 'album',
            'album': album.toJson()
          },
        ArtistDetailRoute(:final artist) => {
            't': 'artist',
            'artist': artist.toJson(),
          },
      };

  ContentRoute? _routeFromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    try {
      switch (map['t']) {
        case 'settings':
          final item = enumByNameOrNull(SettingsItem.values, map['item']);
          return item == null ? null : SettingsRoute(item);
        case 'info':
          final page = enumByNameOrNull(LibraryInfoPage.values, map['page']);
          return page == null ? null : LibraryInfoRoute(page);
        case 'about':
          return const AboutRoute();
        case 'playlist':
          final id = map['id'];
          return id is int ? PlaylistRoute(id) : null;
        case 'source':
          final key = map['key'];
          final dir = map['dir'];
          if (key is! String || dir is! String) return null;
          return SourceBrowseRoute(key, dir);
        case 'album':
          final json = map['album'];
          if (json is! Map) return null;
          return AlbumDetailRoute(
              Album.fromJson(Map<String, dynamic>.from(json)), const []);
        case 'artist':
          final json = map['artist'];
          if (json is! Map) return null;
          return ArtistDetailRoute(
              Artist.fromJson(Map<String, dynamic>.from(json)), const []);
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  void openQueue() {
    _queueOpen = true;
    notifyListeners();
  }

  void closeQueue() {
    if (!_queueOpen) return;
    _queueOpen = false;
    notifyListeners();
  }

  void toggleQueue() {
    _queueOpen = !_queueOpen;
    notifyListeners();
  }

  bool get searchFocusPending => _searchFocusPending;

  void requestSearchFocus() {
    _searchFocusPending = true;
    notifyListeners();
  }

  bool consumeSearchFocusRequest() {
    if (!_searchFocusPending) return false;
    _searchFocusPending = false;
    return true;
  }

  int get sidebarToggleTick => _sidebarToggleTick;

  void requestSidebarToggle() {
    _sidebarToggleTick++;
    notifyListeners();
  }

  /// 顶部导航返回链的「多选层」栈（底 → 顶）。
  ///
  /// 多选模式本身是返回链上的一级：激活且所在表面可见时由页面注册，
  /// 返回指令先退出最上层多选，再交给页面导航。见 [SelectionBackLevelMixin]。
  final List<(Object, VoidCallback)> _selectionLevels = [];

  /// 当前是否有可被返回消费的多选层。
  bool get hasSelectionLevel => _selectionLevels.isNotEmpty;

  /// 注册多选层；返回 token 供 [unregisterSelectionLevel] 注销。
  Object registerSelectionLevel(VoidCallback onCancel) {
    final token = Object();
    _selectionLevels.add((token, onCancel));
    return token;
  }

  void unregisterSelectionLevel(Object token) {
    _selectionLevels.removeWhere((entry) => identical(entry.$1, token));
  }

  /// 退出最上层多选；没有多选层时返回 false。
  bool exitSelectionLevel() {
    if (_selectionLevels.isEmpty) return false;
    final (_, onCancel) = _selectionLevels.removeLast();
    onCancel();
    return true;
  }

  /// 统一返回：只作用于「当前呈现的表面」。
  ///
  /// - 多选态：先退出最上层多选（多选是返回链上的一级）。
  /// - 首页展开：首页子页 → 播放页；播放页根 → false（调用方转后台/不动作）。
  /// - 内容区：内容栈弹一层；栈空 → 展开首页。
  /// - 窄屏队列浮层 / 路由由调用方在此之前处理（见 main.dart / app_shortcuts）。
  /// - [keepSearch]：分栏时搜索框是左栏过滤器，退右栏不清词。
  bool backToPrevious({bool keepSearch = false}) {
    if (exitSelectionLevel()) return true;
    if (_playerView) {
      if (_homeBand != homePlayerBand) {
        _homeBand = homePlayerBand;
        homeBandRequests.value++;
        notifyListeners();
        return true;
      }
      return false;
    }
    if (_content.isNotEmpty) {
      _popContent(keepSearch: keepSearch);
      return true;
    }
    _showHome();
    return true;
  }

  void _showHome() {
    _playerView = true;
    _homeBand = homePlayerBand;
    homeBandRequests.value++;
    notifyListeners();
  }

  void _popContent({bool keepSearch = false}) {
    final top = _content.last;
    // 搜索态下目录不可见：返回直接退出整个源内。
    if (top is SourceBrowseRoute && _search.trim().isNotEmpty) {
      _content.removeWhere((route) => route is SourceBrowseRoute);
      if (!keepSearch) _clearSearchForDetail();
      _notifyContent();
      return;
    }
    _content.removeLast();
    if (identical(top, _playerDetail)) {
      _playerDetail = null;
      // PageView 保活，沿用原来的歌词/播放子页，不发送复位请求。
      _playerView = true;
      _notifyContent();
      return;
    }
    if (top is SettingsRoute) settingsInView.value = null;
    if (_playerDetail == null && !keepSearch && top.clearsSearchOnPop) {
      _clearSearchForDetail();
    }
    _notifyContent();
  }

  /// 切换顶级分组：清空内容栈（含设置/工具页），保留分组间搜索词语义。
  void select(NavSection s) {
    _playerDetail = null;
    final hadDetail = _content.any((route) =>
        route is! SettingsRoute &&
        route is! LibraryInfoRoute &&
        route is! AboutRoute);
    if (hadDetail) _clearSearchForDetail();
    final changed = _content.isNotEmpty || _section != s || _playerView;
    _content.clear();
    _section = s;
    _playerView = false;
    settingsInView.value = null;
    if (!changed) return;
    _notifyContent();
  }

  /// 进入播放源内部（文件夹式导航的源根）。
  void enterSource(String key, {bool keepSearch = false}) {
    _discardPlayerDetails();
    _playerView = false;
    if (!keepSearch) _clearSearchForDetail();
    _content.removeWhere((route) =>
        route.family != null && route.family != ContentFamily.source);
    _content.removeWhere((route) => route is SourceBrowseRoute);
    _content.add(SourceBrowseRoute(key, ''));
    _notifyContent();
  }

  /// 返回播放源列表（退出整个源内，含所有目录层）。
  void exitSource({bool keepSearch = false}) {
    final had = _content.any((route) => route is SourceBrowseRoute);
    if (!had) return;
    _content.removeWhere((route) => route is SourceBrowseRoute);
    if (!keepSearch) _clearSearchForDetail();
    _notifyContent();
  }

  /// 更新源内当前目录：按路径前缀重建源内路由层（每层一条）。
  ///
  /// 共同前缀的路由对象保留（State/滚动位置不重建），退回/前进都走这里。
  void setSourceDir(String dir) {
    final current = _nearest<SourceBrowseRoute>();
    if (current == null) return;
    final next = normalizeDir(dir);
    if (next == current.dir) return;

    final existing = <SourceBrowseRoute>[
      for (final route in _content)
        if (route is SourceBrowseRoute && route.sourceKey == current.sourceKey)
          route,
    ];
    final dirs = <String>[''];
    var acc = '';
    for (final seg in next.split('/').where((s) => s.isNotEmpty)) {
      acc = acc.isEmpty ? seg : '$acc/$seg';
      dirs.add(acc);
    }
    var common = 0;
    while (common < existing.length &&
        common < dirs.length &&
        existing[common].dir == dirs[common]) {
      common++;
    }
    final insertAt = _content.indexWhere((route) => route is SourceBrowseRoute);
    _content.removeWhere((route) => route is SourceBrowseRoute);
    _content.insertAll(insertAt < 0 ? _content.length : insertAt, [
      for (var i = 0; i < common; i++) existing[i],
      for (var i = common; i < dirs.length; i++)
        SourceBrowseRoute(current.sourceKey, dirs[i]),
    ]);
    _notifyContent();
  }

  /// 进入歌单详情（整页子视图 / 分栏右栏）。
  void enterPlaylist(int id, {bool keepSearch = false}) {
    _discardPlayerDetails();
    _playerView = false;
    if (!keepSearch) _clearSearchForDetail();
    _content.removeWhere((route) =>
        route.family != null && route.family != ContentFamily.playlist);
    _content.removeWhere((route) => route is PlaylistRoute);
    _content.add(PlaylistRoute(id));
    _notifyContent();
  }

  /// 返回歌单列表。
  void exitPlaylist({bool keepSearch = false}) {
    final had = _content.any((route) => route is PlaylistRoute);
    if (!had) return;
    _content.removeWhere((route) => route is PlaylistRoute);
    if (!keepSearch) _clearSearchForDetail();
    _notifyContent();
  }

  /// 宽屏/分栏进入专辑详情。
  ///
  /// [root] = true：从分组列表点选（分栏左栏）——清掉旧详情层再压入这一层。
  /// 详情内部的嵌套入口用 false，压在上一层之上。
  void enterAlbum(Album album, List<Song> songs,
      {bool keepSearch = false, bool root = false}) {
    _playerView = false;
    if (root) _discardPlayerDetails();
    if (_playerDetail == null) {
      _content.removeWhere((route) =>
          route.family != null && route.family != ContentFamily.albumArtist);
    }
    if (root) {
      _content.removeWhere(
          (route) => route is AlbumDetailRoute || route is ArtistDetailRoute);
    }
    final top = contentTop;
    if (!root &&
        top is AlbumDetailRoute &&
        top.album.groupKey == album.groupKey) {
      return;
    }
    if (_playerDetail == null && !keepSearch) _clearSearchForDetail();
    _content.add(AlbumDetailRoute(album, songs));
    _notifyContent();
  }

  /// 宽屏/分栏进入歌手详情。
  ///
  /// 已存在的同一歌手不再叠层：回退到那一层（成员链成环也不会无限堆栈）。
  void enterArtist(Artist artist, List<Song> songs,
      {bool keepSearch = false, bool root = false}) {
    _playerView = false;
    if (root) _discardPlayerDetails();
    if (_playerDetail == null) {
      _content.removeWhere((route) =>
          route.family != null && route.family != ContentFamily.albumArtist);
    }
    if (root) {
      _content.removeWhere(
          (route) => route is AlbumDetailRoute || route is ArtistDetailRoute);
    } else {
      final key = artist.identityKey ?? artist.name;
      var index = -1;
      final start = _playerDetail == null ? 0 : _playerDetailStart;
      for (var i = _content.length - 1; i >= start; i--) {
        final route = _content[i];
        if (route is ArtistDetailRoute &&
            (route.artist.identityKey ?? route.artist.name) == key) {
          index = i;
          break;
        }
      }
      if (index >= 0) {
        if (index == _content.length - 1) return;
        if (_playerDetail == null && !keepSearch) _clearSearchForDetail();
        _content.removeRange(index + 1, _content.length);
        _notifyContent();
        return;
      }
    }
    if (_playerDetail == null && !keepSearch) _clearSearchForDetail();
    _content.add(ArtistDetailRoute(artist, songs));
    _notifyContent();
  }

  /// 列表视图切到卡片时关闭当前分栏详情（歌单/源内/专辑/歌手），保留全局层。
  void closeSplitDetail({bool keepSearch = true}) {
    _playerDetail = null;
    final hasDetail = _content.any((route) => route.family != null);
    if (!hasDetail) return;
    _content.removeWhere((route) => route.family != null);
    if (!keepSearch) _clearSearchForDetail();
    _notifyContent();
  }

  /// 关闭栈顶的专辑/歌手详情（回到上一层详情/分组列表）。
  void exitDetail({bool keepSearch = false}) {
    final top = contentTop;
    if (top is! AlbumDetailRoute && top is! ArtistDetailRoute) return;
    _popContent(keepSearch: keepSearch);
  }

  /// 打开设置分区：同分区替换，其他情况压在内容栈顶。
  ///
  /// 设置页是**一张连续滚动的页面**，`item` 不再决定「渲染哪一页」，而是
  /// 「定位到哪一段」。所以每次调用都会发出一次定位请求——即使路由没变
  /// （重复点同一个侧栏入口）也要滚回去。
  ///
  /// [scrollToSection] 给搜索跳转用：那里由行级锚点负责滚动，再发分区定位
  /// 会和锚点的 `ensureVisible` 抢动画。
  void openSettings(SettingsItem item, {bool scrollToSection = true}) {
    final wasPlayerView = _playerView;
    _playerView = false;
    if (scrollToSection) {
      settingsScrollRequest.value = (++_settingsScrollTick, item);
    }
    final top = contentTop;
    if (top is SettingsRoute) {
      if (top.item == item) {
        // 同分区已在栈顶时不再压栈；但若此前停在播放页，仍需通知切回内容区。
        if (wasPlayerView) _notifyContent();
        return;
      }
      _content[_content.length - 1] = SettingsRoute(item);
      _notifyContent();
      return;
    }
    _content.add(SettingsRoute(item));
    _notifyContent();
  }

  /// 关闭设置页（仅当设置是栈顶）。
  void closeSettings() {
    final top = contentTop;
    if (top is! SettingsRoute) return;
    _content.removeLast();
    settingsInView.value = null;
    _notifyContent();
  }

  /// 打开歌曲统计工具页（L2 内容栈，保留侧栏）。
  ///
  /// 五个子页（总览 / 元数据 / 歌手 / 格式 / 播放）完全平级：切页签只替换
  /// 栈顶，不把总览垫在明细下面；从任意页签返回都直接回下层内容。
  void openLibraryInfo(LibraryInfoPage page) {
    final wasPlayerView = _playerView;
    _playerView = false;
    final top = contentTop;
    if (top is LibraryInfoRoute) {
      if (top.page == page) {
        // 同页已在栈顶时不再压栈；但若此前停在播放页，仍需通知切回内容区。
        if (wasPlayerView) _notifyContent();
        return;
      }
      _content[_content.length - 1] = LibraryInfoRoute(page);
      _notifyContent();
      return;
    }
    _content.removeWhere((route) => route is LibraryInfoRoute);
    _content.add(LibraryInfoRoute(page));
    _notifyContent();
  }

  /// 打开关于软件（L2 工具页，保留侧栏）。
  void openAbout() {
    _playerView = false;
    final top = contentTop;
    if (top is AboutRoute) return;
    _content.removeWhere((route) => route is AboutRoute);
    _content.add(const AboutRoute());
    _notifyContent();
  }

  /// 打开展示播放页（上滑/点按进入：新页从底部升起）。
  ///
  /// 首页是根：打开首页不弹内容栈、不关设置；关掉首页后原内容原样还在。
  void openPlayer() {
    perfLog('player.open intent');
    final temporary = _playerDetail != null;
    _discardPlayerDetails();
    _playerView = true;
    _homeBand = homePlayerBand;
    homeBandRequests.value++;
    if (temporary) return _notifyContent();
    notifyListeners();
  }

  /// 退出播放页回到内容区（下滑返回）。
  void closePlayer() {
    _playerView = false;
    notifyListeners();
  }

  void setSearch(String q) {
    if (q == _search) return;
    _search = q;
    notifyListeners();
  }

  void clearSearch() {
    _search = '';
    notifyListeners();
  }

  @override
  void dispose() {
    homeBandRequests.dispose();
    settingsInView.dispose();
    settingsScrollRequest.dispose();
    super.dispose();
  }
}
