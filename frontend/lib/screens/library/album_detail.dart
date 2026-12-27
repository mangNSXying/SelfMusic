import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:provider/provider.dart';
import '../../providers/library_provider.dart';
import '../../providers/player_provider.dart';
import '../../layout/app_shell.dart';
import '../../navigation/detail_target.dart';
import '../../models/song.dart';
import '../../models/album.dart';
import '../../utils/zh_variant.dart';
import '../../theme/app_surfaces.dart';
import '../../widgets/app_icons.dart';
import '../../widgets/detail_presentation.dart';
import '../../widgets/draggable_sheet.dart';
import '../../widgets/section_title.dart' show secondaryTextStyle;
import '../../widgets/song_tile.dart';
import '../../widgets/square_card.dart';
import 'entry_songs_view.dart';
import 'shared.dart';

/// 专辑副标题 spans：主歌手正常色、其余合作者淡化，末尾跟曲目数。
/// 列表行与方形卡片共用，保证两处展示一致。
InlineSpan albumSubtitleSpan(BuildContext context, Album album) {
  final scheme = Theme.of(context).colorScheme;
  final main = scheme.onSurface.withValues(alpha: 0.6);
  final faint = scheme.onSurface.withValues(alpha: 0.38);
  final parts = album.artists.isEmpty ? [album.artist] : album.artists;
  final spans = <InlineSpan>[];
  for (var i = 0; i < parts.length; i++) {
    if (i > 0) {
      spans.add(TextSpan(text: '、', style: TextStyle(color: faint)));
    }
    spans.add(TextSpan(
        text: zhDisplay(parts[i]),
        style: TextStyle(color: i == 0 ? main : faint)));
  }
  spans.add(
      TextSpan(text: ' · ${album.trackCount}首', style: TextStyle(color: main)));
  return TextSpan(children: spans);
}

/// 打开专辑歌曲详情：宽屏=内容区整页（叠层，底层列表保活），窄屏=统一拖拽弹层。
///
/// 大横屏分栏时详情进右栏（同一份 [detailPageOf]），左栏列表原地保活。
/// 歌曲由详情视图自行后台解析（入口不再同步扫描整库，见
/// [LibraryProvider.albumSongsAsync]），点开即出页面。
Future<void> openAlbum(BuildContext context, Album album,
    {bool fromPlayer = false}) async {
  if (AppShell.isWide(context)) {
    openDetail(context, AlbumTarget(album, const []), fromPlayer: fromPlayer);
    return;
  }
  await showAppDraggableSheet<void>(
    context,
    builder: (c, scrollCtrl) =>
        AlbumSongsSheet(album: album, scrollCtrl: scrollCtrl),
  );
}

class AlbumListTile extends StatelessWidget {
  final Album album;

  /// 分栏时是否为「当前详情」对应的左栏行（只做底色提示，不改文字色）。
  final bool active;
  const AlbumListTile({required this.album, this.active = false});

  @override
  Widget build(BuildContext context) {
    return ListTile(
      // 底色与 hover 形状同源：两者都由 `listTileTheme.shape` 裁剪。
      tileColor: active ? surfacesOf(context).selectedFill : null,
      leading: CoverThumb(
        coverPath: album.coverPath,
        fallbackAppIcon: AppIconData.albumFilled,
      ),
      title: Text(zhDisplay(album.album),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context)
              .textTheme
              .bodyLarge
              ?.copyWith(fontWeight: FontWeight.w600)),
      subtitle: RichText(
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          text: TextSpan(
              // 字号/字重取次要样式；颜色由 albumSubtitleSpan 内部按
              // 歌手顺序分档（首位较实、其余更淡），这里只做基底。
              style: secondaryTextStyle(context),
              children: [albumSubtitleSpan(context, album)])),
      onTap: () => openAlbum(context, album),
    );
  }
}

class AlbumCard extends StatelessWidget {
  final Album album;

  /// 点按行为；为空时打开整张专辑。歌手页用它只打开「该歌手在这张专辑里的
  /// 曲目」（合辑不会带进同专辑的其他歌手）。
  final VoidCallback? onTap;

  const AlbumCard({required this.album, this.onTap});

  @override
  Widget build(BuildContext context) {
    final parts = album.artists.isEmpty ? [album.artist] : album.artists;
    return SquareCard(
      title: zhDisplay(album.album),
      subtitle: '${parts.map(zhDisplay).join('、')} · ${album.trackCount}首',
      subtitleSpan: albumSubtitleSpan(context, album),
      coverPath: album.coverPath,
      fallbackAppIcon: AppIconData.albumFilled,
      onTap: onTap ?? () => openAlbum(context, album),
    );
  }
}

class AlbumSongsSheet extends StatelessWidget {
  final Album album;

  /// 打开时的歌曲快照（歌手页的专辑只带该歌手的曲目）；为空时按专辑解析。
  final List<Song> songs;

  /// 统一拖拽式窗口下发的共享滚动轴（头部与列表共轴，见 [showAppDraggableSheet]）。
  final ScrollController scrollCtrl;
  const AlbumSongsSheet({
    super.key,
    required this.album,
    required this.scrollCtrl,
    this.songs = const [],
  });

  @override
  Widget build(BuildContext context) {
    return AlbumSongsView(
      album: album,
      songs: songs,
      scrollCtrl: scrollCtrl,
      fromSheet: true,
    );
  }
}

/// 专辑歌曲视图（窄屏弹层 / 宽屏整页共用）。
///
/// 只差外壳：弹层带把手/关闭按钮、点歌先关窗；整页带返回箭头、点歌不关页
///（播放页盖在上方，关掉播放页回到详情）。列表与计数口径完全一致。
class AlbumSongsView extends StatefulWidget {
  final Album album;

  /// 打开时的歌曲快照；为空表示由本视图自行后台解析（入口不再整库扫描）。
  final List<Song> songs;
  final ScrollController scrollCtrl;

  /// true=窄屏弹层（点歌先 pop 关窗）；false=宽屏整页（保持页面）。
  final bool fromSheet;

  const AlbumSongsView({
    super.key,
    required this.album,
    required this.scrollCtrl,
    required this.fromSheet,
    this.songs = const [],
  });

  @override
  State<AlbumSongsView> createState() => _AlbumSongsViewState();
}

class _AlbumSongsViewState extends State<AlbumSongsView> {
  List<Song>? _songs;

  /// 无快照时为 true：标题栏与返回键先出，列表位置给进度。
  bool _loading = false;

  /// 首份曲库快照尚未发布导致查询为空，等 loadedOnce 翻转后只补一次。
  bool _retryOnReady = false;
  bool _retryScheduled = false;

  @override
  void initState() {
    super.initState();
    _apply(widget.songs);
  }

  @override
  void didUpdateWidget(covariant AlbumSongsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.songs, oldWidget.songs) ||
        widget.album.groupKey != oldWidget.album.groupKey) {
      _apply(widget.songs);
    }
  }

  void _apply(List<Song> songs) {
    _retryOnReady = false;
    if (songs.isNotEmpty) {
      _songs = songs;
      _loading = false;
      return;
    }
    _songs = null;
    _loading = true;
    _load(widget.album);
  }

  Future<void> _load(Album album) async {
    final lib = context.read<LibraryProvider>();
    // 冷启动恢复的详情路由可能先于任何曲库分组页挂载：主动触发首份快照加载，
    // 不再依赖“恰好有别的页面调过 startup”。
    if (!lib.loadedOnce) {
      await lib.ensureLoaded();
      if (!mounted || album.groupKey != widget.album.groupKey) return;
    }
    final songs = await lib.albumSongsAsync(album);
    if (!mounted || album.groupKey != widget.album.groupKey) return;
    if (songs.isEmpty && !lib.loadedOnce) {
      // 冷启动恢复：曲库首份快照还没发布，保持加载态，等 loadedOnce
      // 翻转后补一次（不要在 build 里每次重建都重发请求）。
      _retryOnReady = true;
      if (lib.loadedOnce) _scheduleRetry();
      return;
    }
    _retryOnReady = false;
    setState(() {
      _songs = songs;
      _loading = false;
    });
  }

  void _scheduleRetry() {
    if (_retryScheduled) return;
    _retryScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _retryScheduled = false;
      if (!mounted || !_loading || !_retryOnReady) return;
      if (!context.read<LibraryProvider>().loadedOnce) return;
      _retryOnReady = false;
      _load(widget.album);
    });
  }

  @override
  Widget build(BuildContext context) {
    // 订阅收窄：只看「首份快照是否已发布」，库内其它通知不重建本页。
    final libReady = context.select<LibraryProvider, bool>((l) => l.loadedOnce);
    // 仅在因首份快照未发布而提前返回后，等它发布再补一次。
    if (_loading && _retryOnReady && libReady) _scheduleRetry();
    return EntrySongsView(
      songs: _songs ?? const <Song>[],
      scrollCtrl: widget.scrollCtrl,
      title: zhDisplay(widget.album.album),
      headerLeading: widget.fromSheet ? null : const DetailBackButton(),
      showClose: widget.fromSheet,
      fromSheet: widget.fromSheet,
      contextKey: PlayerProvider.anchorForAlbum(widget.album.id),
      loading: _loading,
    );
  }
}

class AlbumDetailPage extends StatefulWidget {
  final Album album;
  final List<Song> songs;
  const AlbumDetailPage({required this.album, required this.songs});

  @override
  State<AlbumDetailPage> createState() => _AlbumDetailPageState();
}

class _AlbumDetailPageState extends State<AlbumDetailPage> {
  final ScrollController _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 歌曲由视图自行解析：正常进入用打开时的快照，冷启动恢复的路由只带专辑
    // 元信息（不持久化歌曲快照），视图按 groupKey 在后台补出。
    return DetailPresentationShell(
      presentation: DetailPresentation.overlay,
      child: AlbumSongsView(
        album: widget.album,
        songs: widget.songs,
        scrollCtrl: _scroll,
        fromSheet: false,
      ),
    );
  }
}
