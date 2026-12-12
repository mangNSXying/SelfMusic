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
Future<void> openAlbum(BuildContext context, Album album) async {
  final lib = context.read<LibraryProvider>();
  final songs = lib.albumSongs(album);
  if (!context.mounted) return;
  if (AppShell.isWide(context)) {
    openDetail(context, AlbumTarget(album, songs));
    return;
  }
  await showAppDraggableSheet<void>(
    context,
    builder: (c, scrollCtrl) =>
        AlbumSongsSheet(album: album, songs: songs, scrollCtrl: scrollCtrl),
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
      leading:
          CoverThumb(coverPath: album.coverPath, fallbackIcon: Icons.album),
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
      fallbackIcon: Icons.album,
      onTap: onTap ?? () => openAlbum(context, album),
    );
  }
}

class AlbumSongsSheet extends StatelessWidget {
  final Album album;
  final List<Song> songs;

  /// 统一拖拽式窗口下发的共享滚动轴（头部与列表共轴，见 [showAppDraggableSheet]）。
  final ScrollController scrollCtrl;
  const AlbumSongsSheet(
      {required this.album, required this.songs, required this.scrollCtrl});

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
class AlbumSongsView extends StatelessWidget {
  final Album album;
  final List<Song> songs;
  final ScrollController scrollCtrl;

  /// true=窄屏弹层（点歌先 pop 关窗）；false=宽屏整页（保持页面）。
  final bool fromSheet;

  const AlbumSongsView({
    required this.album,
    required this.songs,
    required this.scrollCtrl,
    required this.fromSheet,
  });

  @override
  Widget build(BuildContext context) {
    return EntrySongsView(
      songs: songs,
      scrollCtrl: scrollCtrl,
      title: zhDisplay(album.album),
      headerLeading: fromSheet ? null : const DetailBackButton(),
      showClose: fromSheet,
      fromSheet: fromSheet,
      contextKey: PlayerProvider.anchorForAlbum(album.id),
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
    // 冷启动恢复的详情路由只带专辑元信息（不持久化歌曲快照）：曲库加载
    // 完成后按 groupKey 从这里补出歌曲；正常进入仍用打开时的快照。
    final lib = context.watch<LibraryProvider>();
    final songs =
        widget.songs.isEmpty ? lib.albumSongs(widget.album) : widget.songs;
    return DetailPresentationShell(
      presentation: DetailPresentation.overlay,
      child: AlbumSongsView(
        album: widget.album,
        songs: songs,
        scrollCtrl: _scroll,
        fromSheet: false,
      ),
    );
  }
}
