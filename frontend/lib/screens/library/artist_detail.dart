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
  final List<Song> songs;

  /// 统一拖拽式窗口下发的共享滚动轴（头部与列表共轴，见 [showAppDraggableSheet]）。
  final ScrollController scrollCtrl;
  const ArtistSongsSheet(
      {required this.artist, required this.songs, required this.scrollCtrl});

  @override
  Widget build(BuildContext context) {
    final lib = context.read<LibraryProvider>();
    // 详情只在人物身份下有内容（组合/角色的关系挂在成员树上，不在这里展开）。
    // 只查一次：artistDetail 会跑展示曲目数统计，别在 build 里查两遍。
    final detail = lib.artistDetail(artist);
    // 本歌手的专辑：与列表行「N 张专辑」同一分组口径（Album.fromSongs），
    // 所以这里的专辑个数应与 artist.albumCount 一致。
    final albums = Album.fromSongs(songs);
    return ArtistSongsView(
      artist: artist,
      songs: songs,
      detail: detail,
      albums: albums,
      scrollCtrl: scrollCtrl,
      fromSheet: true,
    );
  }
}

/// 歌手歌曲视图（窄屏弹层 / 宽屏整页共用）：
/// 标题栏 + 专辑横条 + 详情块 + 歌曲列表 + 右下「重新解析」。
class ArtistSongsView extends StatelessWidget {
  final Artist artist;
  final List<Song> songs;
  final ArtistDetail? detail;
  final List<Album> albums;
  final ScrollController scrollCtrl;

  /// true=窄屏弹层（点歌/重新解析先关窗）；false=宽屏整页（保持页面）。
  final bool fromSheet;

  const ArtistSongsView({
    required this.artist,
    required this.songs,
    required this.detail,
    required this.albums,
    required this.scrollCtrl,
    required this.fromSheet,
  });

  @override
  Widget build(BuildContext context) {
    final leading = (albums.isEmpty && detail == null)
        ? null
        : Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (albums.isNotEmpty)
                ArtistAlbumsSection(albums: albums, artistSongs: songs),
              if (detail != null) ArtistDetailBlock(detail: detail!),
            ],
          );
    return CornerFabLayer(
      content: EntrySongsView(
        songs: songs,
        scrollCtrl: scrollCtrl,
        title: zhDisplay(artist.name),
        headerLeading: fromSheet ? null : const DetailBackButton(),
        showClose: fromSheet,
        fromSheet: fromSheet,
        contextKey: PlayerProvider.anchorForArtist(artist.name),
        leading: leading,
      ),
      // 「重新解析」放歌手详情页右下角：只重拉这一位（含成员展开）。
      fab: CornerAddButton(
        icon: Icons.sync_alt,
        label: '重新解析',
        tooltip: '重新解析 ${zhDisplay(artist.name)}',
        onPressed: () => _forceReParse(context),
      ),
    );
  }

  /// 把这一位歌手打回 pending 并直跑一轮（含已解析成功的），受 MB 1 req/s 限流。
  Future<void> _forceReParse(BuildContext context) async {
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
    if (fromSheet) {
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

  /// 正常进入时的打开时刻快照（与弹层一致）：只取一次，不随播放/后台通知重算。
  /// 冷启动恢复的路由没有歌曲快照，此时为 null / 空，改由曲库解析。
  ArtistDetail? _detail;
  List<Album> _albums = const [];
  List<Song>? _albumsBase;

  @override
  void initState() {
    super.initState();
    if (widget.songs.isNotEmpty) {
      _detail = context.read<LibraryProvider>().artistDetail(widget.artist);
      _albums = Album.fromSongs(widget.songs);
      _albumsBase = widget.songs;
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  List<Album> _albumsFor(List<Song> songs) {
    if (identical(songs, _albumsBase)) return _albums;
    _albumsBase = songs;
    return _albums = Album.fromSongs(songs);
  }

  @override
  Widget build(BuildContext context) {
    // 同专辑详情：冷启动恢复时 songs 为空，等曲库就绪后按身份键补出歌曲，
    // 让页面在加载完成的通知里自然重建。
    final lib = context.watch<LibraryProvider>();
    final songs =
        widget.songs.isEmpty ? lib.artistSongs(widget.artist) : widget.songs;
    return DetailPresentationShell(
      presentation: DetailPresentation.overlay,
      child: ArtistSongsView(
        artist: widget.artist,
        songs: songs,
        detail: _detail ?? lib.artistDetail(widget.artist),
        albums: _albumsFor(songs),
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
          _RefGroup(title: '成员', refs: detail.members, icon: Icons.person),
      ],
    );
  }
}

/// 一组关联身份：标题行即折叠开关（默认收起），展开后是多列卡片网格。
class _RefGroup extends StatefulWidget {
  final String title;
  final List<ArtistRef> refs;
  final IconData icon;

  const _RefGroup({
    required this.title,
    required this.refs,
    required this.icon,
  });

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
              // 同页有多组：列线只由宽度决定并靠左，几组的卡片左缘因此对齐；
              // 单项（如只有一个角色）保持列宽，不被拉成整行。
              align: ColumnGridAlign.start,
              capColumnsToCount: false,
              stretchOrphan: false,
              children: [
                for (final r in widget.refs)
                  _RefCard(
                    ref: r,
                    icon: widget.icon,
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
  final IconData icon;
  final VoidCallback? onTap;

  const _RefCard({required this.ref, required this.icon, this.onTap});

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
