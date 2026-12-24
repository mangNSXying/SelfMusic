import '../data/local/app_settings.dart';
import '../data/local/artist_names.dart';
import '../data/local/local_index.dart';
import '../models/artist.dart';
import '../models/song.dart';
import 'song_title_format.dart';
import 'zh_variant.dart';

/// 一段署名保留对应的身份，简繁转换、别名、换序均不影响跳转。
/// 只有一角多声优时 artists 才包含多个目标。
class SongTextPart {
  final String text;
  final List<Artist> artists;
  final bool album;
  final bool secondary;
  const SongTextPart(this.text,
      {this.artists = const [], this.album = false, this.secondary = false});
  bool get interactive => album || artists.isNotEmpty;
}

extension SongTextLine on Iterable<SongTextPart> {
  String get plain => map((part) => part.text).join();
}

typedef SongDisplay = ({
  SongArtistFormat format,
  ArtistDisplayMode mode,
  ArtistDirectory directory
});
const defaultSongDisplay = (
  format: SongArtistFormat.artistAlbum,
  mode: ArtistDisplayMode.smart,
  directory: ArtistDirectory()
);

/// 仅用于展示。标题和副标题共享拆分结果，专辑歌手只追加到副标题。
class SongCredits {
  final Song song;
  final SongDisplay display;
  SongCredits(this.song, [this.display = defaultSongDisplay]);

  late final List<SongTextPart> _main = _artists(song.artist);
  late final List<SongTextPart> artists = _withAlbumArtists();
  late final SongTextPart? album = _album();

  SongTextPart? _album() {
    final name = song.albumName?.trim() ?? '';
    if (name.isEmpty) return null;
    return SongTextPart(zhDisplay(name), album: !_placeholder(name));
  }

  List<SongTextPart> title(SongTitleFormat format) {
    if (format == SongTitleFormat.fileName ||
        format == SongTitleFormat.titleOnly) {
      return [SongTextPart(formatSongTitle(song, format))];
    }
    final name = SongTextPart(formatSongTitle(song, SongTitleFormat.titleOnly));
    if (_main.isEmpty) return [name];
    const separator = SongTextPart(' - ');
    return format == SongTitleFormat.artistTitle
        ? [..._main, separator, name]
        : [name, separator, ..._main];
  }

  List<SongTextPart> get subtitle {
    final names = display.format == SongArtistFormat.albumOnly
        ? const <SongTextPart>[]
        : artists;
    final record = display.format == SongArtistFormat.artistOnly ? null : album;
    if (record == null && names.isEmpty) {
      return [
        SongTextPart(song.metaUnread
            ? Song.unreadLabel
            : display.format == SongArtistFormat.albumOnly
                ? 'Unknown Album'
                : 'Unknown')
      ];
    }
    if (record == null) return names;
    if (names.isEmpty) return [record];
    const dot = SongTextPart(' · ');
    return display.format == SongArtistFormat.albumArtist
        ? [record, dot, ...names]
        : [...names, dot, record];
  }

  static bool _placeholder(String name) => const {
        'unknown',
        'unknown artist',
        'unknown album',
        '未知',
        '未知艺术家',
        '[unknown]',
        '[no artist]',
        '未知歌手',
        '未知专辑',
        Song.unreadLabel
      }.contains(name.toLowerCase());

  static String _id(Artist a) => a.identityKey ?? a.name;

  List<SongTextPart> _withAlbumArtists() {
    if ((song.albumArtist ?? '').trim().isEmpty ||
        song.albumArtist == song.artist) {
      return _main;
    }
    final primary = _main.any((p) => p.interactive);
    final seen = {
      for (final p in _main)
        for (final a in p.artists) _id(a)
    };
    final extra = _artists(song.albumArtist,
        albumArtist: true, secondary: primary, exclude: seen);
    if (extra.isEmpty) return _main;
    if (!primary) return extra;
    return [..._main, const SongTextPart('、', secondary: true), ...extra];
  }

  List<SongTextPart> _artists(String? value,
      {bool albumArtist = false,
      bool secondary = false,
      Set<String>? exclude}) {
    final raw = value?.trim() ?? '';
    if (raw.isEmpty) return const [];
    if (_placeholder(raw)) {
      return albumArtist ? const [] : [SongTextPart(zhDisplay(raw))];
    }
    final original = !albumArtist && display.mode == ArtistDisplayMode.original;
    final split = !albumArtist && display.mode == ArtistDisplayMode.split;
    final out = <SongTextPart>[];
    final seen = exclude ?? <String>{};
    final dir = display.directory;
    void append(String name, List<Artist> targets, String id) {
      if (!original && !seen.add(id)) return;
      if (!original && out.isNotEmpty) {
        out.add(SongTextPart(' / ', secondary: secondary));
      }
      out.add(SongTextPart(zhDisplay(name),
          artists: targets, secondary: secondary));
    }

    // 屏蔽括号内的分隔符，保留原串偏移，原始模式可原样还原标点与注释。
    final masked = raw.replaceAllMapped(_annotation, (m) => '#' * m[0]!.length);
    var end = 0;
    for (final part in artistCollabParts(masked)) {
      final start = masked.indexOf(part, end);
      if (original && start > end) {
        out.add(SongTextPart(zhDisplay(raw.substring(end, start))));
      }
      end = start + part.length;
      final label = raw.substring(start, end);
      final name = artistCanonicalOf(label);
      if (_placeholder(name)) {
        if (original) out.add(SongTextPart(zhDisplay(label)));
        continue;
      }
      final artist =
          dir.lookup(name) ?? Artist(name: name, songCount: 0, albumCount: 0);
      final key = artist.identityKey;
      final role = dir.types[key] == 'character';
      final people = key != null &&
              artist.resolveState == ArtistResolveState.normal &&
              (role || (split && dir.types[key] != 'person'))
          ? dir.people(key)
          : const <Artist>[];
      if (split && people.isNotEmpty) {
        for (final person in people) {
          append(person.name, [person], _id(person));
        }
        continue;
      }
      final targets = role && people.isNotEmpty ? people : [artist];
      final annotated = role && people.length == 1
          ? '$name（CV.${people.single.name}）'
          : split
              ? artist.name
              : name;
      // 原始模式不改写署名；未解析时保留文件中已有的 CV 说明。
      final keepLabel = original || (people.isEmpty && _cv.hasMatch(label));
      append(keepLabel ? label : annotated, targets, _id(artist));
    }
    if (original && end < raw.length) {
      out.add(SongTextPart(zhDisplay(raw.substring(end))));
    }
    return out;
  }

  static final _annotation = RegExp(r'[（(][^()（）]*[）)]');
  static final _cv = RegExp(r'[（(]\s*CV\s*[.:：．]', caseSensitive: false);
}
