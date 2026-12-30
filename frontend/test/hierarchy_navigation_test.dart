import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/models/album.dart';
import 'package:selfmusic/models/artist.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/theme/app_theme.dart';

Album _album(int id, String name) => Album(
      id: id,
      artist: '歌手',
      album: name,
      groupKey: 'album\x00$name',
      trackCount: 1,
      totalDuration: 100,
    );

const _artist =
    Artist(name: '歌手', songCount: 10, albumCount: 2, identityKey: 'artist-key');
const _member =
    Artist(name: '成员', songCount: 3, albumCount: 1, identityKey: 'member-key');

void main() {
  group('层级返回 v2', () {
    test('从歌词页查看组合、专辑，逐层返回并保留原歌单、搜索和横滑位置', () {
      final nav = NavigationProvider()
        ..select(NavSection.playlists)
        ..enterPlaylist(7)
        ..setSearch('test')
        ..openPlayer()
        ..reportHomeBand(2)
        ..openPlayerDetail(const ArtistDetailRoute(_artist, []))
        ..enterAlbum(_album(1, '专辑一'), const []);
      expect(nav.playerView, isFalse);
      expect(nav.contentTop, isA<AlbumDetailRoute>());
      expect(nav.isPlayerDetail(1), isTrue);
      expect(nav.isPlayerDetail(0), isFalse);
      nav.exitDetail();
      expect(nav.contentTop, isA<ArtistDetailRoute>());
      expect(nav.backToPrevious(), isTrue);
      expect(nav.playerView, isTrue);
      expect(nav.homeBand, 2);
      expect(nav.contentRoutes.single, isA<PlaylistRoute>());
      expect(nav.browsingPlaylistId, 7);
      expect(nav.search, 'test');
    });

    test('播放页再次打开底层同一歌手，分栏选中项仍保留', () {
      final nav = NavigationProvider()
        ..select(NavSection.artists)
        ..enterArtist(_artist, const [])
        ..openPlayer();
      final selected = nav.contentTop;
      nav.openPlayerDetail(const ArtistDetailRoute(_artist, []));
      expect(nav.details.single, same(selected));
      nav.enterArtist(_member, const []);
      nav.enterArtist(_artist, const []);
      expect(nav.contentRoutes, hasLength(2));
      nav.exitDetail();
      expect(nav.playerView, isTrue);
      expect(nav.contentTop, same(selected));
    });
    test('首页是根：展开时返回不弹下面看不见的内容栈', () {
      final nav = NavigationProvider()..select(NavSection.songs);
      nav.enterPlaylist(3);

      nav.openPlayer();
      expect(nav.playerView, isTrue);
      expect(nav.browsingPlaylistId, 3, reason: '首页只是封面，不弹内容栈');

      // 首页根：返回 false（调用方转后台/不动作），歌单仍保留。
      expect(nav.backToPrevious(), isFalse);
      expect(nav.browsingPlaylistId, 3);

      // 首页子页先回播放页；再返回才离开首页。
      nav.reportHomeBand(2);
      expect(nav.backToPrevious(), isTrue);
      expect(nav.homeBand, 1);
      expect(nav.backToPrevious(), isFalse);

      // 收起首页后，返回作用在内容栈上。
      nav.closePlayer();
      expect(nav.backToPrevious(), isTrue);
      expect(nav.browsingPlaylistId, isNull);
    });

    test('设置压在详情上，返回回到原详情', () {
      final nav = NavigationProvider()
        ..select(NavSection.artists)
        ..enterArtist(_artist, const []);

      nav.openSettings(SettingsItem.system);
      expect(nav.contentTop, isA<SettingsRoute>());

      expect(nav.backToPrevious(), isTrue);
      expect(nav.settings, isNull);
      expect(nav.details.single, isA<ArtistDetailRoute>());
    });

    test('设置分区同层替换，不叠多层', () {
      final nav = NavigationProvider()..openSettings(SettingsItem.appearance);
      nav.openSettings(SettingsItem.songs);

      expect(nav.contentRoutes, hasLength(1));
      expect(nav.settings, SettingsItem.songs);
      expect(nav.backToPrevious(), isTrue);
      expect(nav.contentRoutes, isEmpty);
    });

    test('点回栈内已有的歌手：回退到那一层，不重复压栈', () {
      final nav = NavigationProvider()
        ..select(NavSection.artists)
        ..enterArtist(_artist, const [])
        ..enterAlbum(_album(1, '专辑一'), const [])
        ..enterArtist(_artist, const []);

      expect(nav.contentRoutes, hasLength(1));
      expect(nav.contentTop, isA<ArtistDetailRoute>());

      nav.enterArtist(_member, const []);
      nav.enterArtist(_artist, const []);
      expect(nav.contentTop, isA<ArtistDetailRoute>());
      expect((nav.contentTop as ArtistDetailRoute).artist.name, '歌手');
    });

    test('歌曲信息五个页签平级：切换只替换栈顶，返回回下层内容', () {
      final nav = NavigationProvider()..select(NavSection.songs);

      nav.openLibraryInfo(LibraryInfoPage.overview);
      expect(nav.libraryInfoPage, LibraryInfoPage.overview);
      expect(nav.playerView, isFalse);
      expect(nav.contentRoutes.whereType<LibraryInfoRoute>(), hasLength(1));

      // 页签平级：总览 -> 明细只替换栈顶，不再把总览垫在下面。
      nav.openLibraryInfo(LibraryInfoPage.meta);
      expect(nav.libraryInfoPage, LibraryInfoPage.meta);
      expect(nav.contentRoutes.whereType<LibraryInfoRoute>(), hasLength(1));
      nav.openLibraryInfo(LibraryInfoPage.artists);
      expect(nav.libraryInfoPage, LibraryInfoPage.artists);
      expect(nav.contentRoutes.whereType<LibraryInfoRoute>(), hasLength(1));
      nav.openLibraryInfo(LibraryInfoPage.overview);
      expect(nav.libraryInfoPage, LibraryInfoPage.overview);
      expect(nav.contentRoutes.whereType<LibraryInfoRoute>(), hasLength(1));

      // 返回：直接回内容基座，不经过其它页签。
      expect(nav.backToPrevious(keepSearch: true), isTrue);
      expect(nav.contentRoutes, isEmpty);
      expect(nav.playerView, isFalse);
      expect(nav.backToPrevious(), isTrue);
      expect(nav.playerView, isTrue);

      // 设置 + 歌曲信息：返回先弹歌曲信息，再弹设置。
      nav.closePlayer();
      nav.openSettings(SettingsItem.system);
      nav.openLibraryInfo(LibraryInfoPage.overview);
      expect(nav.libraryInfoPage, LibraryInfoPage.overview);
      expect(nav.backToPrevious(keepSearch: true), isTrue);
      expect(nav.libraryInfoPage, isNull);
      expect(nav.settings, SettingsItem.system);

      // 从明细切回总览：只替换，不叠总览。
      nav.openLibraryInfo(LibraryInfoPage.meta);
      nav.openLibraryInfo(LibraryInfoPage.overview);
      expect(nav.contentRoutes.whereType<LibraryInfoRoute>(), hasLength(1));
      expect(nav.libraryInfoPage, LibraryInfoPage.overview);
    });

    test('宽屏队列面板是 chrome：不消费返回，也不影响内容栈', () {
      final nav = NavigationProvider()..select(NavSection.songs);
      nav.openQueue();
      expect(nav.backToPrevious(), isTrue);
      expect(nav.queueOpen, isTrue);
      expect(nav.playerView, isTrue);
    });

    test('关于软件是 L2 内容栈：返回回原内容，设置可压在其上', () {
      final nav = NavigationProvider()..select(NavSection.songs);

      nav.openAbout();
      expect(nav.contentTop, isA<AboutRoute>());
      expect(nav.toolPageTitle, '关于软件');
      expect(nav.playerView, isFalse);

      nav.openSettings(SettingsItem.system);
      expect(nav.settings, SettingsItem.system);
      expect(nav.toolPageTitle, isNull);

      expect(nav.backToPrevious(), isTrue);
      expect(nav.settings, isNull);
      expect(nav.toolPageTitle, '关于软件');

      expect(nav.backToPrevious(keepSearch: true), isTrue);
      expect(nav.contentRoutes, isEmpty);
      expect(nav.toolPageTitle, isNull);
    });

    test('多选层：返回先退出最上层多选，再走页面导航', () {
      final nav = NavigationProvider()
        ..select(NavSection.songs)
        ..enterPlaylist(3);
      final log = <String>[];
      final a = nav.registerSelectionLevel(() => log.add('a'));
      nav.registerSelectionLevel(() => log.add('b'));
      expect(nav.hasSelectionLevel, isTrue);

      // 后注册的多选层在上：第一次返回只退出它，不弹页面。
      expect(nav.backToPrevious(), isTrue);
      expect(log, ['b']);
      expect(nav.browsingPlaylistId, 3);
      expect(nav.hasSelectionLevel, isTrue);

      // 安全注销剩余层（不触发取消回调）后，返回才作用于页面导航。
      nav.unregisterSelectionLevel(a);
      expect(nav.hasSelectionLevel, isFalse);
      expect(log, ['b']);
      expect(nav.backToPrevious(), isTrue);
      expect(nav.browsingPlaylistId, isNull);
    });

    test('播放页内多选：返回先退出多选，再回播放页', () {
      final nav = NavigationProvider()
        ..openPlayer()
        ..reportHomeBand(0);
      var cancelled = false;
      nav.registerSelectionLevel(() => cancelled = true);

      expect(nav.backToPrevious(), isTrue);
      expect(cancelled, isTrue);
      expect(nav.homeBand, 0, reason: '多选层优先于首页子页返回');

      expect(nav.backToPrevious(), isTrue);
      expect(nav.homeBand, 1);
    });
  });
}
