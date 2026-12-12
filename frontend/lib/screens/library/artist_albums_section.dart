import 'package:flutter/material.dart';

import '../../layout/app_shell.dart';
import '../../navigation/detail_target.dart';
import '../../models/song.dart';
import '../../models/album.dart';
import '../../widgets/draggable_sheet.dart';
import '../../widgets/row_list.dart' show contentInsetLeft;
import '../../widgets/section_title.dart';
import '../../widgets/square_card.dart';
import 'album_detail.dart';

/// 歌手详情页的「专辑」区：可折叠的分区标题 + 与专辑页同款的方形卡片。
///
/// 以前这里是一条自造的 72px 横滑条（封面比专辑页小一圈、标题 12px、永远是
/// 单行），同一个「专辑」概念两种外观。现在卡片直接复用 [AlbumCard]，卡宽也
/// 走专辑页同一套口径（[SquareCardGrid.itemWidthFor]），两处封面一样大。
///
/// 排列方式随宽度切：**宽屏换行成网格**；**窄屏保持单行横滑**——手机上换行
/// 会让封面占掉整屏、把歌曲列表整个挤出首屏（歌手页的主体是歌，不是封面）。
class ArtistAlbumsSection extends StatefulWidget {
  final List<Album> albums;
  final List<Song> artistSongs;
  const ArtistAlbumsSection({
    super.key,
    required this.albums,
    required this.artistSongs,
  });

  @override
  State<ArtistAlbumsSection> createState() => _ArtistAlbumsSectionState();
}

class _ArtistAlbumsSectionState extends State<ArtistAlbumsSection> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final side = contentInsetLeft(context);
    final wide = AppShell.isWide(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        DetailSectionHeader(
          '专辑',
          count: widget.albums.length,
          expanded: _open,
          onTap: () => setState(() => _open = !_open),
        ),
        if (_open)
          LayoutBuilder(
            builder: (context, constraints) {
              final itemWidth =
                  SquareCardGrid.itemWidthFor(constraints.maxWidth, side);
              Widget card(Album album) => SizedBox(
                    width: itemWidth,
                    child: AlbumCard(
                      album: album,
                      onTap: () => _openAlbumOfArtist(context, album),
                    ),
                  );
              if (!wide) {
                // 单行横滑：高度按卡宽 + 文本区算，与网格里的卡片同尺寸。
                return SizedBox(
                  height: itemWidth + SquareCardGrid.textHeightOf(context),
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: EdgeInsets.symmetric(horizontal: side),
                    itemCount: widget.albums.length,
                    separatorBuilder: (_, __) =>
                        const SizedBox(width: SquareCardGrid.gap),
                    itemBuilder: (c, i) => card(widget.albums[i]),
                  ),
                );
              }
              return Padding(
                padding: EdgeInsets.symmetric(horizontal: side),
                child: Wrap(
                  spacing: SquareCardGrid.gap,
                  runSpacing: SquareCardGrid.gap,
                  children: [
                    for (final album in widget.albums) card(album),
                  ],
                ),
              );
            },
          ),
      ],
    );
  }

  void _openAlbumOfArtist(BuildContext context, Album album) {
    final songs =
        widget.artistSongs.where((s) => album.containsSong(s)).toList();
    if (AppShell.isWide(context)) {
      // 详情内部进入：压在歌手层之上，不重置详情栈。
      openDetail(context, AlbumTarget(album, songs, fromDetail: true));
      return;
    }
    showAppDraggableSheet<void>(
      context,
      builder: (c, scrollCtrl) =>
          AlbumSongsSheet(album: album, songs: songs, scrollCtrl: scrollCtrl),
    );
  }
}
