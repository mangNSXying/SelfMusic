import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/models/artist.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/screens/player/player_credits.dart';
import 'package:selfmusic/services/artist_resolver.dart';
import 'package:selfmusic/widgets/marquee_text.dart';
import 'package:selfmusic/widgets/song_display.dart';

Artist _artist(String name) =>
    Artist(name: name, songCount: 1, albumCount: 1, identityKey: name);
final _directory = ArtistDirectory(
  byKey: {
    for (final name in ['组合', '角色', '多人角色', '甲', '乙']) name: _artist(name)
  },
  keys: {
    for (final name in ['组合', '角色', '多人角色', '甲', '乙']) name: name,
    '别名': '甲'
  },
  types: const {
    '组合': 'group',
    '角色': 'character',
    '多人角色': 'character',
    '甲': 'person',
    '乙': 'person'
  },
  children: const {
    '组合': ['角色', '乙'],
    '角色': ['甲'],
    '多人角色': ['甲', '乙']
  },
);
SongCredits _credits(String? raw,
        {String? extra,
        String? album = '专辑',
        SongArtistFormat format = SongArtistFormat.artistAlbum,
        ArtistDisplayMode mode = ArtistDisplayMode.smart}) =>
    SongCredits(
        Song(
            id: 1,
            sourceKey: 'local',
            sourceRef: '/track.flac',
            source: 'local',
            fileSize: 42,
            artist: raw,
            albumArtist: extra,
            albumName: album,
            title: '歌名'),
        (format: format, mode: mode, directory: _directory));

void main() {
  test('智能署名按角色跳到声优，组合直达，附加署名紧跟歌手', () {
    final credits = _credits('角色（CV.甲） & 乙', extra: '别名 & 组合');
    expect(credits.subtitle.plain, '角色（CV.甲） / 乙、组合 · 专辑');
    expect(credits.artists.expand((p) => p.artists).map((a) => a.identityKey),
        ['甲', '乙', '组合']);
    expect(credits.subtitle.where((p) => p.secondary).plain, '、组合');
    expect(
        credits.title(SongTitleFormat.titleArtist).plain, '歌名 - 角色（CV.甲） / 乙');
    expect(credits.title(SongTitleFormat.artistTitle).first.artists.single.name,
        '甲');
    expect(credits.title(SongTitleFormat.fileName).single.interactive, isFalse);
    expect(
        _credits('甲', extra: '组合', format: SongArtistFormat.albumArtist)
            .subtitle
            .plain,
        '专辑 · 甲、组合');
    expect(
        _credits('甲', extra: '组合', format: SongArtistFormat.artistOnly)
            .subtitle
            .plain,
        '甲、组合');
    expect(
        _credits('甲', extra: '组合', format: SongArtistFormat.albumOnly)
            .subtitle
            .plain,
        '专辑');
  });

  test('展开成员按身份去重，专辑歌手依然保留组合名，原始署名保留注释和分隔符', () {
    final split = _credits('组合、甲', extra: '组合', mode: ArtistDisplayMode.split);
    expect(split.subtitle.plain, '乙 / 甲、组合 · 专辑');
    final original =
        _credits('角色(CV.甲 & 乙) feat. 乙', mode: ArtistDisplayMode.original);
    expect(original.subtitle.plain, '角色(CV.甲 & 乙) feat. 乙 · 专辑');
    expect(original.artists.where((p) => p.interactive), hasLength(2));
    expect(_credits('多人角色').artists.single.artists, hasLength(2));
    expect(_credits('甲', album: null).subtitle.plain, '甲');
    expect(_credits(null, extra: '组合').artists.single.secondary, isFalse);
    expect(_credits(null).subtitle.plain, '专辑');
    expect(
        _credits('Unknown', album: null).subtitle.single.interactive, isFalse);
  });

  testWidgets('双击组合、长按专辑分别打开已有详情，分隔符和单击不跳转', (tester) async {
    final credits = _credits('甲 & 乙 & 多人角色', extra: '组合');
    final nav = NavigationProvider();
    final resolver = ArtistResolver(LocalIndex());
    addTearDown(resolver.dispose);
    addTearDown(nav.dispose);
    await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: nav),
          ChangeNotifierProvider.value(value: resolver),
        ],
        child: MaterialApp(
            home: Scaffold(
                body: Builder(
                    builder: (context) => PlayerCreditLine(
                          parts: credits.subtitle,
                          style: Theme.of(context).textTheme.bodyMedium,
                          onOpen: (p) => openCredit(context, credits.song, p),
                        ))))));
    expect(tester.widget<Text>(find.text('组合')).style?.fontWeight,
        FontWeight.w300);
    await tester.tap(find.text('甲'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.longPress(find.text(' · '));
    expect(nav.playerView, isTrue);
    await tester.tap(find.text('组合'));
    await tester.pump(const Duration(milliseconds: 90));
    await tester.tap(find.text('组合'));
    await tester.pump();
    expect((nav.contentTop as ArtistDetailRoute).artist.identityKey, '组合');
    nav.exitDetail();
    await tester.longPress(find.text('专辑'));
    await tester.pump();
    expect(
        (nav.contentTop as AlbumDetailRoute).album.containsSong(credits.song),
        isTrue);
    nav.exitDetail();
    await tester.longPress(find.text('乙'));
    await tester.pump();
    expect((nav.contentTop as ArtistDetailRoute).artist.identityKey, '乙');
    nav.exitDetail();
    await tester.longPress(find.text('多人角色'));
    await tester.pumpAndSettle();
    expect(find.text('选择配音演员'), findsOneWidget);
    await tester.tap(find.widgetWithText(SimpleDialogOption, '甲'));
    await tester.pumpAndSettle();
    expect((nav.contentTop as ArtistDetailRoute).artist.identityKey, '甲');
  });

  testWidgets('超长署名单击暂停和继续，长按选中滚动后的文字', (tester) async {
    final opened = <String>[];
    final credits = _credits('甲 & 乙', album: '很长的专辑名' * 8);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SizedBox(
      width: 180,
      child: PlayerCreditLine(
          parts: credits.subtitle,
          style: const TextStyle(fontSize: 12),
          onOpen: (p) => opened.add(p.text)),
    ))));
    final transform = find
        .descendant(
            of: find.byType(MarqueeText), matching: find.byType(Transform))
        .first;
    double x() =>
        tester.widget<Transform>(transform).transform.getTranslation().x;
    await tester.pump();
    await tester.tap(find.text('乙'));
    await tester.pump(const Duration(milliseconds: 400));
    final paused = x();
    await tester.pump(const Duration(milliseconds: 500));
    expect(x(), paused);
    expect(opened, isEmpty);
    await tester.tap(find.text('乙'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 500));
    expect(x(), lessThan(paused));
    await tester.longPressAt(tester.getCenter(find.byType(MarqueeText)));
    expect(opened, [credits.album!.text]);
  });
}
