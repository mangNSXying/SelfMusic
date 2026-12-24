import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../data/local/app_settings.dart';
import '../data/local/local_index.dart';
import '../providers/library_provider.dart';
import '../utils/song_display.dart';

export '../utils/song_display.dart';

/// 一张列表只订阅一次；快照替换或格式变化时，行缓存随之失效。
SongDisplay watchSongDisplay(BuildContext context, AppSettings settings) => (
      format: settings.songArtistFormat,
      mode: settings.artistDisplayMode,
      directory: context.select<LibraryProvider?, ArtistDirectory>(
          (lib) => lib?.directory ?? const ArtistDirectory()),
    );

TextStyle creditStyle(
    BuildContext context, TextStyle? base, SongTextPart part) {
  final style = DefaultTextStyle.of(context).style.merge(base);
  if (!part.secondary) return style;
  final color = style.color ?? Theme.of(context).colorScheme.onSurfaceVariant;
  return style.copyWith(
      fontWeight: FontWeight.w300,
      color: color.withValues(alpha: color.a * 0.76));
}

/// 普通行维持单个 Text，仅有附加署名时需要富文本。
Widget songSubtitle(BuildContext context, String text,
    List<SongTextPart>? parts, TextStyle? style) {
  if (parts == null || !parts.any((p) => p.secondary)) {
    return Text(text,
        style: style, maxLines: 1, overflow: TextOverflow.ellipsis);
  }
  return Text.rich(
      TextSpan(children: [
        for (final p in parts)
          TextSpan(text: p.text, style: creditStyle(context, style, p)),
      ]),
      style: style,
      maxLines: 1,
      overflow: TextOverflow.ellipsis);
}
