import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../data/sources/music_source.dart';
import '../../data/sources/scan_worker.dart';
import '../../models/collection_filter.dart';
import '../../models/song.dart';
import '../../providers/direct_source_manager.dart';
import '../../providers/library_provider.dart';
import '../../providers/player_provider.dart';
import '../../providers/navigation_provider.dart';
import '../../utils/collection_sort.dart';
import '../../utils/media_kinds.dart';
import '../../utils/song_groups.dart';
import '../../utils/source_folders.dart';
import '../../utils/zh_variant.dart';
import '../../widgets/app_icons.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/inline_spinner.dart';
import '../../widgets/detail_presentation.dart';
import '../../widgets/header_action_button.dart';
import '../../widgets/song_collection_view.dart';
import '../../widgets/song_selection_actions.dart';
import '../../widgets/text_input_dialog.dart';
import '../../widgets/toolbar_icon_button.dart';
import '../../theme/app_metrics.dart';
import '../../theme/app_spacing.dart';

/// 源内浏览组件：在 AppContent 内容区原地渲染。
///
/// 分类方式（无 / 文件夹（逐级）/ 专辑）与喜欢/歌曲/歌单详情共用
/// [SongCollectionView]：
/// - 文件夹（逐级）：按 `sourceRef` 推导文件夹钻取（面包屑 + 文件夹行 +
///   本层歌曲；应用内新建的空文件夹也会显示）；
/// - 专辑：全源按专辑平铺分组；
/// - 无：全源平铺。
/// - 有搜索词时回落全源平铺搜索（标题/歌手/专辑）；搜索词复用顶栏
///   （`NavigationProvider.search`，进入/退出源时由导航层清空）。
/// - 直连源：本地索引（扫描后）检索，提供「扫描」按钮建立/刷新本地索引。
class SourceBrowseView extends StatefulWidget {
  final String sourceKey;

  /// 内容栈层携带的目录（每层一条 SourceRoute）。
  ///
  /// 非空时本页按该目录渲染，不订阅全局 sourceDir；分栏右栏仍传 null，
  /// 由导航层当前目录驱动（右栏只有一层）。
  final String? dirOverride;

  /// 呈现形态：整页保留分组横滑；分栏右栏不包 SectionSwipe 且自绘不透明底
  /// （见 [DetailPresentationShell]）。
  final DetailPresentation presentation;

  const SourceBrowseView({
    super.key,
    required this.sourceKey,
    this.dirOverride,
    this.presentation = DetailPresentation.page,
  });

  @override
  State<SourceBrowseView> createState() => _SourceBrowseViewState();
}

class _SourceBrowseViewState extends State<SourceBrowseView>
    with SingleTickerProviderStateMixin {
  bool _scanning = false;
  ScanProgress? _progress;
  StreamSubscription<ScanProgress>? _progressSub;

  /// 枚举阶段（总量未知）的扫光动画：标题栏背景上的浅色条循环走过整条。
  late final AnimationController _scanSweep = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  );

  /// 源歌曲查询缓存：源/搜索词/元数据/设置/简繁词库版本变化时重查。
  (String, String, int, int, int)? _songsKey;
  List<Song> _cachedSongs = const [];

  /// 排序缓存：歌曲列表身份 + 排序偏好 + 影响权重的版本号。
  List<Song>? _sortedBase;
  (CollectionSort, CollectionFilter?, int, int, int, int)? _sortedKey;
  List<Song> _sortedSongs = const [];

  /// 源内相对路径（与 [_sortedSongs] 平行）缓存。
  List<Song>? _relsBase;
  String? _relsSourceKey;
  int? _relsSourceRev;
  List<String> _rels = const [];

  @override
  void didUpdateWidget(covariant SourceBrowseView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.sourceKey != oldWidget.sourceKey) {
      _songsKey = null;
      _sortedBase = null;
      _relsBase = null;
    }
  }

  @override
  void initState() {
    super.initState();
    // 打开直连源即自动触发扫描（增量式，mtime/size 未变则快速跳过），
    // 建立/刷新该源本地索引。分栏来回点源会反复挂载本组件：按源节流，
    // 手动「扫描」按钮不受影响。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final manager = context.read<DirectSourceManager>();
      final source = manager.sourceByKey(widget.sourceKey);
      if (source == null || _scanning) return;
      if (!manager.claimAutoScan(widget.sourceKey)) return;
      _scan();
    });
  }

  Future<void> _scan() async {
    final lib = context.read<LibraryProvider>();
    final manager = context.read<DirectSourceManager>();
    setState(() {
      _scanning = true;
      _progress = null;
    });
    _syncScanSweep();
    _progressSub?.cancel();
    _progressSub = manager.scanProgressStream.listen((p) {
      if (!mounted) return;
      setState(() => _progress = p);
      _syncScanSweep();
    });
    try {
      final summary = await manager.scanSource(widget.sourceKey);
      // 扫描后刷新全局合并库，使歌曲/专辑/歌手栏目同步出现该源曲目。
      await lib.loadSongs();
      if (mounted) {
        AppToast.show(
            summary.cancelled
                ? '扫描已取消'
                : '扫描完成：新增 ${summary.added} 首，减少 ${summary.removed} 首，'
                    '共 ${summary.total} 首',
            isError: false);
      }
    } catch (e) {
      AppToast.error(e, '扫描失败');
    } finally {
      _progressSub?.cancel();
      _progressSub = null;
      if (mounted) {
        setState(() {
          _scanning = false;
          _progress = null;
        });
        _syncScanSweep();
      }
    }
  }

  /// 枚举阶段总量未知（`ScanProgress.value` 为 null），扫光才需要循环；
  /// 一旦有比例就停掉，避免白跑动画。
  void _syncScanSweep() {
    final sweep = _scanning && _progress?.value == null;
    if (sweep) {
      if (!_scanSweep.isAnimating) {
        _scanSweep
          ..value = 0
          ..repeat();
      }
    } else if (_scanSweep.isAnimating) {
      _scanSweep.stop();
    }
  }

  void _cancel() {
    final manager = context.read<DirectSourceManager>();
    manager.cancelScan(widget.sourceKey);
  }

  /// 上传/新建只在「文件夹（逐级）」模式下有明确目标目录。
  bool _requireFolderMode() {
    final mode = context.read<DirectSourceManager>().settings.groupSource;
    if (mode == SongGroupMode.folder) return true;
    AppToast.show('请先切换到「文件夹（逐级）」模式，再上传/新建', isError: true);
    return false;
  }

  /// 上传音频到当前文件夹：选文件 → 流式 PUT → 增量扫描刷新。
  Future<void> _upload(MusicSource source) async {
    if (!source.supportsWrite) {
      AppToast.show('该源不支持上传', isError: true);
      return;
    }
    if (!_requireFolderMode()) return;
    final manager = context.read<DirectSourceManager>();
    final lib = context.read<LibraryProvider>();
    // 目标目录在选文件前定下：异步选择期间用户可能已切目录。
    final parentRef = context.read<NavigationProvider>().sourceDir;
    try {
      final picked = await openFile();
      if (!mounted) return;
      if (picked == null) return;
      final name = picked.name;
      if (!isAudioFileName(name)) {
        if (mounted) AppToast.show('仅支持上传音频文件', isError: true);
        return;
      }
      final f = File(picked.path);
      final len = await f.length();
      if (len <= 0) {
        if (mounted) AppToast.show('文件为空，无法上传', isError: true);
        return;
      }
      if (mounted) AppToast.show('正在上传 $name…', isError: false);
      await manager.uploadAudio(widget.sourceKey, name, f.openRead(), len,
          parentRef: parentRef);
      if (!mounted) return;
      await lib.loadSongs();
      if (mounted) AppToast.show('上传完成：$name', isError: false);
    } catch (e) {
      AppToast.error(e, '上传失败');
    }
  }

  /// 在当前文件夹下新建文件夹。
  Future<void> _mkdir(MusicSource source) async {
    if (!source.supportsWrite) {
      AppToast.show('该源不支持新建文件夹', isError: true);
      return;
    }
    if (!_requireFolderMode()) return;
    final dir = context.read<NavigationProvider>().sourceDir;
    final where = dir.isEmpty ? '源根目录' : '/$dir';
    final name = await showTextInputDialog(
      context: context,
      title: '新建文件夹',
      description: '位置：$where',
      hintText: '文件夹名',
    );
    if (name == null || name.isEmpty || !mounted) return;
    try {
      // 新建成功后 manager 会记录该空文件夹并 notify，逐级视图立刻显示。
      await context.read<DirectSourceManager>().createFolder(
            widget.sourceKey,
            name,
            parentRef: dir,
          );
      if (mounted) AppToast.show('已创建文件夹：$name', isError: false);
    } catch (e) {
      AppToast.error(e, '创建失败');
    }
  }

  void _up() {
    final nav = context.read<NavigationProvider>();
    nav.setSourceDir(parentDirOf(nav.sourceDir));
  }

  void _go(String path) =>
      context.read<NavigationProvider>().setSourceDir(path);

  /// 播放该源全部歌曲（文件夹视图下保留老平铺行为的入口）。
  Future<void> _playAll(
      BuildContext c, MusicSource source, List<Song> allSongs) async {
    if (allSongs.isEmpty) return;
    await _play(c, source, allSongs, 0);
  }

  @override
  void dispose() {
    _progressSub?.cancel();
    _scanSweep.dispose();
    super.dispose();
  }

  /// 扫描进度以标题栏自己的背景表现：浅色从左往右铺满整条，扫完即无。
  ///
  /// 探测阶段有比例按比例铺；枚举阶段总量未知，用一条 30% 宽的扫光循环。
  Widget _scanFill(BuildContext context) {
    if (!_scanning) return const SizedBox.shrink();
    final fill = Theme.of(context).colorScheme.primary.withValues(alpha: 0.10);
    final value = _progress?.value;
    if (value != null) {
      return Align(
        key: const ValueKey('scan-progress-fill'),
        alignment: Alignment.centerLeft,
        child: FractionallySizedBox(
          widthFactor: value.clamp(0.0, 1.0),
          heightFactor: 1,
          child: ColoredBox(color: fill),
        ),
      );
    }
    return ClipRect(
      key: const ValueKey('scan-progress-sweep'),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          final band = width * 0.3;
          return AnimatedBuilder(
            animation: _scanSweep,
            builder: (context, _) => Stack(
              children: [
                Positioned(
                  left: -band + (width + band) * _scanSweep.value,
                  top: 0,
                  bottom: 0,
                  width: band,
                  child: ColoredBox(color: fill),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _play(
      BuildContext c, MusicSource source, List<Song> songs, int i) async {
    if (songs.isEmpty) return;
    final player = c.read<PlayerProvider>();
    final nav = c.read<NavigationProvider>();
    // 先进播放页（立即切过去），播放是否成功由 toast/红字提示，避免卡在列表里。
    nav.openPlayer();
    try {
      await player.playQueue(songs,
          index: i,
          source: source,
          contextKey: PlayerProvider.anchorForSource(widget.sourceKey));
    } catch (_) {
      // playQueue 内部捕获音频错误；此处分外异常也保证导航已生效。
    }
  }

  /// 查当前源歌曲（搜索词非空时走全源检索），按版本缓存。
  List<Song> _songsOf(DirectSourceManager direct, String query) {
    final key = (
      widget.sourceKey,
      query,
      direct.metaVersion,
      direct.settingsVersion,
      zhVariantRevision,
    );
    if (_songsKey == key) return _cachedSongs;
    _songsKey = key;
    _cachedSongs =
        direct.songsOf(widget.sourceKey, query: query.isEmpty ? null : query);
    return _cachedSongs;
  }

  /// 按播放源页的排列偏好排序（默认排序保持索引原序）；筛选在排序前。
  List<Song> _sorted(DirectSourceManager direct, List<Song> songs) {
    final pref = direct.settings.sortSourceSongs;
    final filter = direct.settings.filterSourceSongs;
    final key = (
      pref,
      filter,
      direct.metaVersion,
      direct.favoriteVersion,
      direct.settingsVersion,
      zhVariantRevision,
    );
    if (identical(_sortedBase, songs) && _sortedKey == key) {
      return _sortedSongs;
    }
    final keys = direct.weight.sortKeysOf(songs,
        factors: pref.isWeight || (filter?.usesWeight ?? false),
        playSecs: pref.isPlayStat || (filter?.usesPlaySec ?? false),
        progresses: pref.isProgress || (filter?.usesProgress ?? false),
        counters: pref.isCounter || (filter?.usesCounters ?? false));
    final visible = filter == null
        ? songs
        : songs
            .where((s) => filter.matchesSong(s,
                factorOf: keys.factorOf,
                playSecOf: keys.playSecOf,
                averageProgressOf: keys.averageProgressOf,
                progressOf: keys.progressOf,
                countersOf: keys.countersOf))
            .toList();
    _sortedBase = songs;
    _sortedKey = key;
    _sortedSongs = sortSongs(visible, pref,
        factorOf: keys.factorOf,
        playSecOf: keys.playSecOf,
        averageProgressOf: keys.averageProgressOf,
        progressOf: keys.progressOf,
        countersOf: keys.countersOf);
    return _sortedSongs;
  }

  /// 源内相对路径（WebDAV/SMB 需先剥 base 前缀），与歌曲列表平行。
  List<String> _relsOf(
      DirectSourceManager direct, List<Song> songs, MusicSource source) {
    if (identical(_relsBase, songs) &&
        _relsSourceKey == source.key &&
        _relsSourceRev == direct.sourcesRevision) {
      return _rels;
    }
    _relsBase = songs;
    _relsSourceKey = source.key;
    _relsSourceRev = direct.sourcesRevision;
    final strip = stripPrefixForSource(source);
    _rels = [
      for (final s in songs) displayRelRef(s.sourceRef, stripPrefix: strip),
    ];
    return _rels;
  }

  /// 页面外壳：整页形态保留分组横滑；分栏右栏不包并自绘不透明底
  /// （换源时的栏内过渡不透出上一个源）。
  Widget _wrap(Widget child) => DetailPresentationShell(
        presentation: widget.presentation,
        child: child,
      );

  @override
  Widget build(BuildContext context) {
    // 订阅收窄（T010）：源内浏览的目标 sourceKey 由 widget 参数承载（父级路由
    // 变更会重建本组件）；搜索词复用顶栏（NavigationProvider.search），目录
    // 状态由导航层持有（系统返回统一经 backToPrevious 先退一层目录）。两者都
    // 以 select 订阅，区段/播放页等导航通知不重建。
    final nav = context.read<NavigationProvider>();
    final query =
        context.select<NavigationProvider, String>((n) => n.search).trim();
    final dir = widget.dirOverride ??
        context.select<NavigationProvider, String>((n) => n.sourceDir);
    final direct = context.watch<DirectSourceManager>();
    final source = direct.sourceByKey(widget.sourceKey);
    if (source == null) {
      return _wrap(const Center(child: Text('源不存在')));
    }
    final settings = direct.settings;
    final mode = settings.groupSource;
    final searching = query.isNotEmpty;
    final songs = _sorted(direct, _songsOf(direct, query));
    final rels = _relsOf(direct, songs, source);
    final total = direct.countOf(widget.sourceKey);
    // 只有「文件夹（逐级）」模式（且非搜索）才是按目录浏览：专辑/无为全源
    // 视图，不显示目录标题/面包屑，返回键直接退出播放源。
    final inFolder =
        !searching && mode == SongGroupMode.folder && dir.isNotEmpty;
    final titleText = inFolder ? baseNameOf(dir) : source.name;

    return _wrap(
      Column(
        children: [
          // 扫描进度用标题栏自身的背景表现：浅色从左往右铺满标题栏，
          // 底边恰好落在下方那条 1px 分隔线上（Divider 高 1，线即边界）；
          // 扫完不再绘制，即恢复原本的底色。
          Stack(
            children: [
              Positioned.fill(child: _scanFill(context)),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                        kSpace8, kSpace8, kSpace16, kSpace8),
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        // 窄屏：上传/新建文件夹收进三点菜单，把宽度留给标题与
                        // 「播放 / 扫描」两个头部动作；宽屏直接平铺工具图标。
                        final compact = constraints.maxWidth < 520;
                        final playable = !searching && songs.isNotEmpty;
                        // 源里还没有歌时，扫描才是这一页唯一的主操作。
                        final scanPrimary = songs.isEmpty && !searching;
                        final scanIcon = _scanning
                            ? const InlineSpinner(size: 16)
                            : const Icon(Icons.refresh, size: 18);

                        final scanButton = HeaderActionButton(
                          primary: scanPrimary,
                          icon: scanIcon,
                          label: '扫描',
                          onPressed: _scanning ? null : _scan,
                        );

                        // 扫描中上传/新建本来就不可用，顺带隐藏给「取消扫描」腾位。
                        final writeActions = _scanning || !source.supportsWrite
                            ? const <Widget>[]
                            : compact
                                ? <Widget>[
                                    ToolbarPopupMenuButton<String>(
                                      tooltip: '更多操作',
                                      appIcon: AppIconData.moreVert,
                                      onSelected: (v) {
                                        if (_scanning) return;
                                        if (v == 'upload') {
                                          unawaited(_upload(source));
                                        } else if (v == 'mkdir') {
                                          unawaited(_mkdir(source));
                                        }
                                      },
                                      itemBuilder: (_) => const [
                                        PopupMenuItem(
                                          value: 'upload',
                                          child: Row(
                                            children: [
                                              AppIcon(icon: AppIconData.upload),
                                              SizedBox(width: kSpace12),
                                              Text('上传音频到当前文件夹'),
                                            ],
                                          ),
                                        ),
                                        PopupMenuItem(
                                          value: 'mkdir',
                                          child: Row(
                                            children: [
                                              AppIcon(
                                                  icon: AppIconData.folderAdd),
                                              SizedBox(width: kSpace12),
                                              Text('在当前文件夹新建'),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  ]
                                : <Widget>[
                                    ToolbarIconButton(
                                      appIcon: AppIconData.upload,
                                      tooltip: '上传音频到当前文件夹',
                                      onPressed: _scanning
                                          ? null
                                          : () => _upload(source),
                                    ),
                                    ToolbarIconButton(
                                      appIcon: AppIconData.folderAdd,
                                      tooltip: '在当前文件夹新建',
                                      onPressed: _scanning
                                          ? null
                                          : () => _mkdir(source),
                                    ),
                                  ];

                        return Row(
                          children: [
                            IconButton(
                              icon: const Icon(Icons.arrow_back),
                              tooltip: inFolder ? '返回上一级' : '返回播放源',
                              // 分栏右栏的返回只清右栏：左栏（源列表）的过滤词保留。
                              // 多选态先退出多选，再处理目录/源退出。
                              onPressed: () {
                                if (nav.exitSelectionLevel()) return;
                                if (inFolder) {
                                  _up();
                                } else if (widget.presentation ==
                                    DetailPresentation.pane) {
                                  nav.exitSource(keepSearch: true);
                                } else {
                                  nav.exitSource();
                                }
                              },
                            ),
                            const SizedBox(width: kSpace4),
                            AppIcon(
                              icon: AppIconData.folder,
                              size: 20,
                              color: Theme.of(context).colorScheme.primary,
                            ),
                            const SizedBox(width: kSpace8),
                            Expanded(
                              child: Text(
                                titleText,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.titleMedium,
                              ),
                            ),
                            if (playable) ...[
                              HeaderActionButton(
                                primary: true,
                                icon: const AppIcon(
                                  icon: AppIconData.play,
                                  size: kContentPlayIconSize,
                                  padding: kContentPlayIconPadding,
                                ),
                                label: '播放',
                                onPressed: () =>
                                    _playAll(context, source, songs),
                              ),
                              const SizedBox(width: kSpace8),
                            ],
                            scanButton,
                            const SizedBox(width: kSpace4),
                            ...writeActions,
                            if (_scanning)
                              ToolbarIconButton(
                                icon: Icons.close,
                                tooltip: '取消扫描',
                                onPressed: _cancel,
                              ),
                          ],
                        );
                      },
                    ),
                  ),
                  if (inFolder) ...[
                    const Divider(height: 1),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                          kSpace16, kSpace8, kSpace16, kSpace8),
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            InkWell(
                              onTap: () => _go(''),
                              borderRadius: BorderRadius.circular(kRadius4),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: kSpace4, vertical: kSpace4),
                                child: Text(source.name,
                                    style: TextStyle(
                                        color: Theme.of(context)
                                            .colorScheme
                                            .primary)),
                              ),
                            ),
                            for (var i = 0;
                                i < splitSourceRef(dir).length;
                                i++) ...[
                              Text(' / ',
                                  style: Theme.of(context).textTheme.bodySmall),
                              InkWell(
                                onTap: i == splitSourceRef(dir).length - 1
                                    ? null
                                    : () => _go(splitSourceRef(dir)
                                        .sublist(0, i + 1)
                                        .join('/')),
                                borderRadius: BorderRadius.circular(kRadius4),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: kSpace4, vertical: kSpace4),
                                  child: Text(
                                    splitSourceRef(dir)[i],
                                    style: i == splitSourceRef(dir).length - 1
                                        ? Theme.of(context).textTheme.bodyMedium
                                        : TextStyle(
                                            color: Theme.of(context)
                                                .colorScheme
                                                .primary),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ],
                  const Divider(height: 1),
                ],
              ),
            ],
          ),
          // 分隔线原高 16、线居中，线下的那半截留白随高度一起没了；
          // 这里补回同样的呼吸量（在 Stack 外，不参与扫描填充）。
          const SizedBox(height: kSpace8),
          if (direct.error != null)
            Padding(
              padding: const EdgeInsets.all(kSpace8),
              child: Text(direct.error!,
                  style: const TextStyle(color: Colors.red),
                  textAlign: TextAlign.center),
            ),
          Expanded(
            child: SongCollectionView(
              songs: songs,
              searching: searching,
              collectionKey: 'source:${widget.sourceKey}',
              groupMode: mode,
              onGroupModeChanged: (v) {
                // 非逐级模式下目录不可见；清掉，避免系统返回先"退"一个
                // 看不见的目录层级。
                if (v != SongGroupMode.folder) nav.setSourceDir('');
                setState(() => settings.groupSource = v);
              },
              sort: settings.sortSourceSongs,
              onSortChanged: (v) =>
                  setState(() => settings.sortSourceSongs = v),
              filter: settings.filterSourceSongs,
              onFilterChanged: (v) =>
                  setState(() => settings.filterSourceSongs = v),
              folderLabel: '文件夹（逐级）',
              folderNavigation: FolderNavigation.recursive,
              folderPaths: rels,
              extraFolders: settings.sourceCreatedFolders(widget.sourceKey),
              dir: dir,
              onDirChanged: (d) => nav.setSourceDir(d),
              sourceOf: (_) => source,
              emptyText: searching
                  ? '该源内没有匹配的歌曲'
                  : (mode == SongGroupMode.folder && dir.isNotEmpty)
                      ? '该文件夹暂无歌曲'
                      : '暂无索引曲目，点击"扫描"建立本地索引',
              countLabel: (n, folders) {
                if (searching) return '搜索到 $n 首';
                if (mode == SongGroupMode.folder) {
                  if (dir.isEmpty) return '已索引 $total 首 · ${source.name}';
                  return '$folders 个文件夹 · 已显示 $n 首 · 共 $total 首';
                }
                if (mode == SongGroupMode.album) {
                  return '共 $total 首 · $folders 个专辑';
                }
                return '已索引 $total 首 · ${source.name}';
              },
              onRefresh: _scan,
              onPlay: (list, i) => _play(context, source, list, i),
              onPlayGroup: (list) => _play(context, source, list, 0),
              selectionActions: (selected, clear) => [
                ...collectionPlayAddActions(
                  context,
                  selected,
                  clear,
                  play: () => _play(context, source, selected, 0),
                ),
                ...songSelectionActions(context, selected, clear),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
