import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../models/album.dart';
import '../../models/artist.dart';
import '../../models/song.dart';
import '../../providers/direct_source_manager.dart';
import '../../providers/library_provider.dart';
import '../../services/artist_resolver.dart';
import '../../services/haptics.dart';
import '../../utils/zh_variant.dart';
import '../../widgets/marquee_text.dart';
import '../../widgets/single_choice_dialog.dart';
import '../../widgets/song_display.dart';
import '../../widgets/song_info_dialog.dart';
import '../library/album_detail.dart';
import '../library/artist_entries.dart';

/// 封面的更多菜单与播放页署名共用相同目标，菜单不受副标题排列方式限制。
SongCredits playerCredits(BuildContext context, Song song) {
  final settings = context.read<DirectSourceManager>().settings;
  return SongCredits(song, (
    format: settings.songArtistFormat,
    mode: settings.artistDisplayMode,
    directory: context.read<LibraryProvider?>()?.directory ??
        defaultSongDisplay.directory
  ));
}

Future<T?> _choose<T extends Object>(BuildContext context, String title,
    List<T> choices, String Function(T) label) {
  if (choices.length == 1) return Future.value(choices.single);
  return showSingleChoiceDialog<T?>(
      context: context,
      title: title,
      values: choices,
      current: null,
      labelOf: (v) => label(v!));
}

Future<void> openPlayerArtists(BuildContext context, Song song,
    {bool fromPlayer = true}) async {
  final choices =
      playerCredits(context, song).artists.where((p) => p.interactive).toList();
  if (choices.isEmpty) return;
  final part = await _choose(context, '选择歌手', choices, (p) => p.text);
  if (part != null && context.mounted) {
    await openCredit(context, song, part, fromPlayer: fromPlayer);
  }
}

Future<void> openCredit(BuildContext context, Song song, SongTextPart part,
    {bool fromPlayer = true}) async {
  if (part.album) {
    // 复用专辑页分组键。详情会用该键读取整张专辑的歌曲。
    await openAlbum(context, Album.fromSongs([song]).single,
        fromPlayer: fromPlayer);
    return;
  }
  if (part.artists.isEmpty) return;
  final artist = await _choose<Artist>(
      context, '选择配音演员', part.artists, (a) => zhDisplay(a.name));
  if (artist == null || !context.mounted) return;
  openArtist(context, artist, context.read<ArtistResolver>(),
      fromPlayer: fromPlayer);
}

/// 歌曲信息窗返回的详情请求：弹窗已先关闭，这里按打开入口决定导航落点。
///
/// 播放页入口走临时覆盖层（返回回播放页）；列表入口走普通内容栈/分栏规则。
Future<void> openSongInfoJump(
  BuildContext context,
  SongInfoJump jump, {
  required bool fromPlayer,
}) async {
  final song = jump.song;
  switch (jump.kind) {
    case SongInfoDetailKind.artist:
      await openPlayerArtists(context, song, fromPlayer: fromPlayer);
    case SongInfoDetailKind.album:
      final album = playerCredits(context, song).album;
      if (album == null || !album.interactive) return;
      await openCredit(context, song, album, fromPlayer: fromPlayer);
  }
}

class PlayerCreditLine extends StatelessWidget {
  const PlayerCreditLine(
      {super.key,
      required this.parts,
      required this.style,
      required this.onOpen});
  final List<SongTextPart> parts;
  final TextStyle? style;
  final ValueChanged<SongTextPart> onOpen;

  @override
  Widget build(BuildContext context) {
    if (!parts.any((part) => part.interactive)) {
      return MarqueeText(parts.plain, style: style);
    }
    final styles = [
      for (final part in parts) creditStyle(context, style, part)
    ];
    return MarqueeText(
      parts.plain,
      style: style,
      measureSpan: TextSpan(children: [
        for (final (i, p) in parts.indexed)
          TextSpan(text: p.text, style: styles[i]),
      ]),
      content: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          for (final (i, p) in parts.indexed)
            if (p.interactive)
              _CreditLink(
                  key: ValueKey((i, p.text, p.album)),
                  part: p,
                  style: styles[i],
                  onOpen: () => onOpen(p))
            else
              Text(p.text, style: styles[i], maxLines: 1, softWrap: false),
        ],
      ),
    );
  }
}

class _CreditLink extends StatefulWidget {
  const _CreditLink(
      {super.key,
      required this.part,
      required this.style,
      required this.onOpen});
  final SongTextPart part;
  final TextStyle style;
  final VoidCallback onOpen;

  @override
  State<_CreditLink> createState() => _CreditLinkState();
}

class _CreditLinkState extends State<_CreditLink> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final p = widget.part;
    final label = p.album
        ? '查看专辑详情'
        : p.artists.length > 1
            ? '选择配音演员'
            : '查看歌手详情';
    return Semantics(
      link: true,
      onTap: widget.onOpen,
      hint: label,
      child: Tooltip(
        message: '双击$label',
        triggerMode: TooltipTriggerMode.manual,
        excludeFromSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            excludeFromSemantics: true,
            onDoubleTap: widget.onOpen,
            onLongPressDown: (_) => setState(() => _down = true),
            onLongPressCancel: () => setState(() => _down = false),
            onLongPressEnd: (_) => setState(() => _down = false),
            onLongPress: () {
              Haptics.fire(HapticStrength.confirm);
              widget.onOpen();
            },
            child: Text(p.text,
                maxLines: 1,
                softWrap: false,
                style: _hover || _down
                    ? widget.style.copyWith(
                        color: Theme.of(context).colorScheme.primary,
                        decoration: _hover ? TextDecoration.underline : null)
                    : widget.style),
          ),
        ),
      ),
    );
  }
}
