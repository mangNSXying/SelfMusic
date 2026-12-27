import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:provider/provider.dart';
import '../../providers/library_provider.dart';
import '../../providers/player_provider.dart';
import '../../providers/navigation_provider.dart';
import '../../data/local/local_index.dart';
import '../../layout/screen_metrics.dart';
import '../../models/song.dart';
import '../../models/album.dart';
import '../../models/artist.dart';
import '../../services/artist_resolver.dart';
import '../../utils/zh_variant.dart';
import '../../widgets/app_dialog_actions.dart';
import '../../widgets/app_icons.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/column_grid.dart';
import '../../widgets/corner_add_button.dart';
import '../../widgets/detail_presentation.dart';
import '../../widgets/draggable_sheet.dart';
import '../../widgets/row_list.dart' show contentInsetLeft;
import '../../widgets/section_title.dart';
import 'artist_albums_section.dart';
import 'artist_entries.dart';
import 'entry_songs_view.dart';
import 'shared.dart';
import '../../theme/app_spacing.dart';

class ArtistSongsSheet extends StatelessWidget {
  final Artist artist;

  /// 统一拖拽式窗口下发的共享滚动轴（头部与列表共轴，见 [showAppDraggableSheet]）。
  final ScrollController scrollCtrl;
  const ArtistSongsSheet({required this.artist, required this.scrollCtrl});

  @override
  Widget build(BuildContext context) {
    return ArtistSongsView(
      artist: artist,
      scrollCtrl: scrollCtrl,
      fromSheet: true,
    );
  }
}

/// 歌手歌曲视图（窄屏弹层 / 宽屏整页共用）：
/// 标题栏 + 专辑横条 + 详情块 + 歌曲列表 + 右下「重新解析」。
///
/// 歌曲（身份映射递归查询）与人物详情（全库递归聚合）都在后台 isolate 解析：
/// 入口只带身份模型，页面首帧即刻出现，数据回来再补。
class ArtistSongsView extends StatefulWidget {
  final Artist artist;

  /// 打开时的歌曲快照；为空表示由本视图自行后台解析（入口不再同步查库）。
  final List<Song> songs;
  final ScrollController scrollCtrl;

  /// true=窄屏弹层（点歌/重新解析先关窗）；false=宽屏整页（保持页面）。
  final bool fromSheet;

  const ArtistSongsView({
    super.key,
    required this.artist,
    required this.scrollCtrl,
    required this.fromSheet,
    this.songs = const [],
  });

  @override
  State<ArtistSongsView> createState() => _ArtistSongsViewState();
}

class _ArtistSongsViewState extends State<ArtistSongsView> {
  List<Song>? _songs;

  /// 本歌手的专辑：与列表行「N 张专辑」同一分组口径（Album.fromSongs）。
  List<Album> _albums = const [];

  /// 详情只在人物身份下有内容（组合/角色的关系挂在成员树上，不在这里展开）；
  /// 非人物身份解析结果为 null（与「尚未解析完」区分：靠 _songs 是否就绪）。
  ArtistDetail? _detail;

  /// 无歌曲快照时为 true：标题栏与返回键先出，列表位置给进度。
  bool _loading = false;

  /// 无身份键且首份曲库快照尚未发布导致匹配为空，等 loadedOnce 翻转后只补一次。
  bool _retrySongsOnReady = false;
  bool _retrySongsScheduled = false;

  String get _key => widget.artist.identityKey ?? widget.artist.name;

  @override
  void initState() {
    super.initState();
    _apply(widget.songs);
  }

  @override
  void didUpdateWidget(covariant ArtistSongsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.songs, oldWidget.songs) ||
        _key != (oldWidget.artist.identityKey ?? oldWidget.artist.name)) {
      _apply(widget.songs);
    }
  }

  void _apply(List<Song> songs) {
    final artist = widget.artist;
    _detail = null;
    _retrySongsOnReady = false;
    if (songs.isNotEmpty) {
      _songs = songs;
      _albums = Album.fromSongs(songs);
      _loading = false;
    } else {
      _songs = null;
      _albums = const [];
      _loading = true;
      _loadSongs(artist);
    }
    _loadDetail(artist);
  }

  Future<void> _loadSongs(Artist artist) async {
    final lib = context.read<LibraryProvider>();
    // 无身份键时退回内存曲库匹配：冷启动需主动等首份快照，不能只等别人加载。
    if (artist.identityKey == null && !lib.loadedOnce) {
      await lib.ensureLoaded();
      if (!mounted || (artist.identityKey ?? artist.name) != _key) return;
    }
    final songs = await lib.artistSongsAsync(artist);
    if (!mounted || (artist.identityKey ?? artist.name) != _key) return;
    if (songs.isEmpty && artist.identityKey == null && !lib.loadedOnce) {
      // 冷启动恢复（无身份键，退回曲库内存匹配）：等首份快照发布后补一次。
      _retrySongsOnReady = true;
      if (lib.loadedOnce) _scheduleSongsRetry();
      return;
    }
    _retrySongsOnReady = false;
    setState(() {
      _songs = songs;
      _albums = Album.fromSongs(songs);
      _loading = false;
    });
  }

  void _scheduleSongsRetry() {
    if (_retrySongsScheduled) return;
    _retrySongsScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _retrySongsScheduled = false;
      if (!mounted ||
          !_loading ||
          !_retrySongsOnReady ||
          widget.artist.identityKey != null) {
        return;
      }
      if (!context.read<LibraryProvider>().loadedOnce) return;
      _retrySongsOnReady = false;
      _loadSongs(widget.artist);
    });
  }

  Future<void> _loadDetail(Artist artist) async {
    final detail =
        await context.read<LibraryProvider>().artistDetailAsync(artist);
    if (!mounted ||
        detail == null ||
        (artist.identityKey ?? artist.name) != _key) {
      return;
    }
    setState(() => _detail = detail);
  }

  @override
  Widget build(BuildContext context) {
    // 订阅收窄：只看「首份快照是否已发布」，库内其它通知不重建本页。
    final libReady = context.select<LibraryProvider, bool>((l) => l.loadedOnce);
    // 冷启动恢复（无快照、无身份键）：仅在因首份快照未发布而提前返回后补一次。
    if (_loading &&
        _retrySongsOnReady &&
        widget.artist.identityKey == null &&
        libReady) {
      _scheduleSongsRetry();
    }
    final songs = _songs ?? const <Song>[];
    final detail = _detail;
    final leading = (_albums.isEmpty && detail == null)
        ? null
        : Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_albums.isNotEmpty)
                ArtistAlbumsSection(albums: _albums, artistSongs: songs),
              if (detail != null) ArtistDetailBlock(detail: detail),
            ],
          );
    return CornerFabLayer(
      content: EntrySongsView(
        songs: songs,
        scrollCtrl: widget.scrollCtrl,
        title: zhDisplay(widget.artist.name),
        headerLeading: widget.fromSheet ? null : const DetailBackButton(),
        showClose: widget.fromSheet,
        fromSheet: widget.fromSheet,
        contextKey: PlayerProvider.anchorForArtist(widget.artist.name),
        leading: leading,
        loading: _loading,
      ),
      // 「重新解析」放歌手详情页右下角：只重拉这一位（含成员展开）。
      fab: widget.artist.identityKey == null &&
              widget.artist.canonicalKey == null
          ? const SizedBox.shrink()
          : CornerAddButton(
              icon: Icons.sync_alt,
              label: '重新解析',
              tooltip: '重新解析 ${zhDisplay(widget.artist.name)}',
              onPressed: () => _forceReParse(context),
            ),
    );
  }

  /// 把这一位歌手打回 pending 并直跑一轮（含已解析成功的），受 MB 1 req/s 限流。
  Future<void> _forceReParse(BuildContext context) async {
    final artist = widget.artist;
    final resolver = context.read<ArtistResolver>();
    final nav = context.read<NavigationProvider>();
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('重新解析「${zhDisplay(artist.name)}」？'),
        content: const Text('会清掉这一位歌手已有的 MusicBrainz 绑定，重新搜索并拉取关系；'
            '可能改判到另一个同名实体，组合成员也会重新展开。'),
        actions: appDialogActions(
          c,
          confirmLabel: '开始',
          onCancel: () => Navigator.of(c).pop(false),
          onConfirm: () => Navigator.of(c).pop(true),
        ),
      ),
    );
    if (ok != true) return;
    // 弹页/整页里的歌曲/详情是打开那一刻的快照，解析完身份可能变（合流、改判
    // 真人），留着旧数据容易误读：先退出详情（弹层关窗/整页出栈），列表会就
    // 地刷新。
    if (!context.mounted) return;
    if (widget.fromSheet) {
      Navigator.of(context).pop();
    } else {
      nav.exitDetail(keepSearch: splitDetailActive(context));
    }
    await resolver.forceRetryOne(
        artistKey: artist.identityKey, canonicalKey: artist.canonicalKey);
    AppToast.show('已开始重新解析 ${zhDisplay(artist.name)}', isError: false);
  }
}

/// 宽屏歌手详情页：内容区整页（铺满，无宽度上限），内容与窄屏弹层同构。
class ArtistDetailPage extends StatefulWidget {
  final Artist artist;
  final List<Song> songs;
  const ArtistDetailPage({required this.artist, required this.songs});

  @override
  State<ArtistDetailPage> createState() => _ArtistDetailPageState();
}

class _ArtistDetailPageState extends State<ArtistDetailPage> {
  final ScrollController _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 歌曲/详情由视图自行解析：正常进入用打开时的快照，冷启动恢复的路由
    // 没有快照，视图按身份键在后台补出。
    return DetailPresentationShell(
      presentation: DetailPresentation.overlay,
      child: ArtistSongsView(
        artist: widget.artist,
        songs: widget.songs,
        scrollCtrl: _scroll,
        fromSheet: false,
      ),
    );
  }
}

/// 歌手详情页的关联身份：组合 / 角色 / 成员，**每组各自是一个折叠分区**。
///
/// 不再套一层「详情」总开关：那一层让 `详情` 和 `专辑` 同为分区标题、里面又
/// 缩进一组同名标题，层级只能靠缩进猜。现在 `专辑 / 组合 / 角色 / 成员` 是
/// 平级分区，标题行本身就是折叠开关，数量直接写在标题后面（`成员 (7)`），
/// 收起时也知道里面有多少。
///
/// 公开仅为布局测试能单独 pump（构建期不依赖 Provider：点进关联身份才用
/// [ArtistResolver]）。
class ArtistDetailBlock extends StatelessWidget {
  final ArtistDetail detail;
  const ArtistDetailBlock({required this.detail});

  @override
  Widget build(BuildContext context) {
    if (detail.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (detail.bands.isNotEmpty)
          _RefGroup(title: '组合', refs: detail.bands, icon: Icons.groups),
        if (detail.roles.isNotEmpty)
          _RefGroup(
              title: '角色', refs: detail.roles, icon: Icons.theater_comedy),
        if (detail.members.isNotEmpty)
          _RefGroup(
              title: '成员',
              refs: detail.members,
              appIcon: AppIconData.personFilled),
      ],
    );
  }
}

/// 一组关联身份：标题行即折叠开关（默认收起），展开后是多列卡片网格。
class _RefGroup extends StatefulWidget {
  final String title;
  final List<ArtistRef> refs;
  final IconData? icon;
  final AppIconData? appIcon;

  const _RefGroup({
    required this.title,
    required this.refs,
    this.icon,
    this.appIcon,
  }) : assert(icon != null || appIcon != null);

  /// 关联卡片的列宽口径：一项只有「名称 + 作品名」，所以比设置页窄，
  /// 240 起、360 封顶，1160 宽的内容区正好排 3–4 列。
  static const double cardMinWidth = 240;
  static const double cardMaxWidth = 360;

  @override
  State<_RefGroup> createState() => _RefGroupState();
}

class _RefGroupState extends State<_RefGroup> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        DetailSectionHeader(
          widget.title,
          count: widget.refs.length,
          expanded: _open,
          onTap: () => setState(() => _open = !_open),
        ),
        if (_open)
          Padding(
            padding:
                EdgeInsets.symmetric(horizontal: contentInsetLeft(context)),
            child: ColumnGrid(
              minColumnWidth: _RefGroup.cardMinWidth,
              maxColumnWidth: _RefGroup.cardMaxWidth,
              // 同页有多组：列线只由宽度决定，几组的卡片左缘因此对齐；
              // 单项（如只有一个角色）保持列宽，不被拉成整行。
              capColumnsToCount: false,
              stretchOrphan: false,
              children: [
                for (final r in widget.refs)
                  _RefCard(
                    ref: r,
                    icon: widget.icon,
                    appIcon: widget.appIcon,
                    onTap: r.artistKey == null
                        ? null
                        : () => _openArtistByKey(context, r),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  void _openArtistByKey(BuildContext context, ArtistRef ref) {
    final key = ref.artistKey!;
    // 详情里的关联身份未必在歌手页当前列表里（没歌、没被筛进来），所以带
    // 显示名/曲目数兜一个临时条目，弹页标题和列表才对得上。
    openArtist(
        context,
        Artist(
          name: ref.name,
          songCount: ref.songCount ?? 0,
          albumCount: 0,
          identityKey: key,
          canonicalKey: key,
          status: 'resolved',
        ),
        context.read<ArtistResolver>(),
        // 从详情里的关联身份进入：压在上一层之上，可逐级返回。
        fromDetail: true);
  }
}

/// 一条关联身份：浅强调色描边的卡片。
///
/// 本地没建档的（`artistKey == null`）不可点：去掉 chevron、文字降一档，
/// 但仍然占位——用户能看见这里有关联，只是本地没有对应的歌。
class _RefCard extends StatelessWidget {
  final ArtistRef ref;
  final IconData? icon;
  final AppIconData? appIcon;
  final VoidCallback? onTap;

  const _RefCard({
    required this.ref,
    this.icon,
    this.appIcon,
    this.onTap,
  }) : assert(icon != null || appIcon != null);

  /// 边框/填充都取主色，只差透明度：一眼能看出「同类卡片」，又不会抢过标题。
  static const double _borderAlpha = 0.20;
  static const double _fillAlpha = 0.05;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final enabled = onTap != null;
    final sub = _subtitle();
    return Padding(
      // 列间距由卡片自己承担（[ColumnGrid] 不加间距）：右/下各 12，
      // 第一列左缘因此仍与组标题、分区标题同基线。
      padding: const EdgeInsets.only(right: kSpace12, bottom: kSpace12),
      child: Material(
        color: cs.primary.withValues(alpha: _fillAlpha),
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(kRadius8),
          side: BorderSide(color: cs.primary.withValues(alpha: _borderAlpha)),
        ),
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding:
                const EdgeInsets.fromLTRB(kSpace12, kSpace8, kSpace8, kSpace8),
            child: Row(
              children: [
                if (appIcon != null)
                  AppIcon(
                    icon: appIcon!,
                    size: 16,
                    color: cs.primary.withValues(alpha: enabled ? 1 : 0.4),
                  )
                else
                  Icon(
                    icon,
                    size: 16,
                    color: cs.primary.withValues(alpha: enabled ? 1 : 0.4),
                  ),
                const SizedBox(width: kSpace8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        zhDisplay(ref.name),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: cs.onSurface
                              .withValues(alpha: enabled ? 1 : 0.5),
                        ),
                      ),
                      if (sub != null)
                        Text(
                          sub,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: secondaryTextStyle(context, fontSize: 11),
                        ),
                    ],
                  ),
                ),
                if (enabled)
                  Icon(
                    Icons.chevron_right,
                    size: 18,
                    color: cs.onSurface.withValues(alpha: 0.4),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 第二行：作品名/副标题 + 曲目数。本地没身份就没有曲目数。
  String? _subtitle() {
    final parts = <String>[];
    if (ref.disambiguation != null) parts.add(zhDisplay(ref.disambiguation!));
    if (ref.songCount != null) {
      parts.add('${ref.songCount} 首');
    } else {
      parts.add('未建档');
    }
    return parts.join(' · ');
  }
}
