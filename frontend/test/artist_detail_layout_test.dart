import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/models/album.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/screens/library/album_detail.dart';
import 'package:selfmusic/screens/library/artist_albums_section.dart';
import 'package:selfmusic/screens/library/artist_detail.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/widgets/draggable_sheet.dart';
import 'package:selfmusic/widgets/square_card.dart';

/// 守卫：歌手详情页（宽屏整页）的表头与「专辑 / 详情」两个分区。
///
/// 三条都是真机反馈：
/// 1. 表头底色必须与整页外壳一致——用 `surface`（≈5% 强调色）会在宽屏上留下
///    一条横贯全宽的色带；且底色不能越过自己的分隔线（多出的那一截会压在
///    专辑区上方，看起来像「溢出到专辑栏」）。
/// 2. 层级只有一套：分区标题（titleMedium/w700）→ 组标题（titleSmall/主色）→
///    卡片；折叠只由行尾箭头表达。
/// 3. 组合/角色/成员在宽屏排成多列卡片，不再是拉满整行的裸行；专辑卡片与
///    专辑页同宽。
void main() {
  List<Song> buildSongs() => [
        for (var i = 0; i < 6; i++)
          Song(
            id: i,
            sourceKey: 'local:test',
            title: '歌曲 $i',
            artist: '测试组合',
            albumName: '专辑 ${i ~/ 2}',
            source: 'local',
            sourceRef: 'r$i',
            fileSize: 1024,
          ),
      ];

  /// 2 组合（其一本地未建档）+ 1 角色 + 5 成员。
  ArtistDetail buildDetail() => ArtistDetail(
        bands: const [
          ArtistRef(
              name: '组合甲', type: 'group', artistKey: 'k-b1', songCount: 10),
          // 本地没身份：可看不可点。
          ArtistRef(name: '组合乙', type: 'group'),
        ],
        roles: const [
          ArtistRef(
              name: '角色甲',
              type: 'character',
              artistKey: 'k-r1',
              songCount: 8,
              disambiguation: '某作品'),
        ],
        members: [
          for (var i = 0; i < 5; i++)
            ArtistRef(name: '成员$i', artistKey: 'k-m$i', songCount: 3),
        ],
      );

  /// 固定在给定宽度里 pump 一个组件（宽窄屏判定读窗口尺寸，与布局宽度可以不同）。
  Future<void> pumpIn(
    WidgetTester tester,
    Widget child, {
    double width = 1280,
  }) async {
    tester.view.physicalSize = Size(width, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.build().themeData,
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(width: width, child: child),
        ),
      ),
    ));
    await tester.pump();
  }

  group('表头', () {
    testWidgets('底色跟随外壳：整页传页面底色即可抹掉强调色带', (tester) async {
      // Windows 下 IconButton 受 visualDensity 影响只有 40 高：标题行不钉高，
      // 表头盒子就会比内容高 8px，底色多出一截压在内容上（真机那条「溢出到
      // 专辑栏」的色条）。
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      await pumpIn(
        tester,
        Builder(builder: (context) {
          final theme = Theme.of(context);
          return CustomScrollView(
            slivers: [
              AppSheetHeader(
                height: AppSheetTitleBar.heightOf(context),
                color: theme.scaffoldBackgroundColor,
                child: AppSheetTitleBar(
                  title: 'A测试歌手',
                  count: 50,
                  showClose: false,
                  leading: IconButton(
                    icon: const Icon(Icons.arrow_back),
                    onPressed: () {},
                  ),
                ),
              ),
            ],
          );
        }),
      );

      final context = tester.element(find.byType(AppSheetTitleBar));
      final theme = Theme.of(context);
      final header = tester.widget<Material>(find
          .ancestor(
              of: find.byType(AppSheetTitleBar),
              matching: find.byType(Material))
          .first);
      expect(header.color, theme.scaffoldBackgroundColor);
      expect(header.color, isNot(theme.colorScheme.surface),
          reason: 'surface 带约 5% 强调色，用它会成一条横贯全宽的色带');

      final bar = tester.getRect(find.byType(AppSheetTitleBar));
      final divider = tester.getRect(find.descendant(
          of: find.byType(AppSheetTitleBar), matching: find.byType(Divider)));
      expect(divider.bottom, closeTo(bar.bottom, 0.5),
          reason: '分隔线要落在表头盒子底边，否则底色会溢到内容上方');

      debugDefaultTargetPlatformOverride = null;
    });
  });

  group('专辑区', () {
    testWidgets('宽屏：分区标题 + 与专辑页同宽的卡片网格', (tester) async {
      final songs = buildSongs();
      await pumpIn(
        tester,
        ArtistAlbumsSection(
            albums: Album.fromSongs(songs), artistSongs: songs),
      );

      // 默认收起：标题带数量，卡片不出现。
      expect(find.text('专辑'), findsOneWidget);
      expect(find.text('(3)'), findsOneWidget);
      expect(find.byType(AlbumCard), findsNothing);

      await tester.tap(find.text('专辑'));
      await tester.pumpAndSettle();

      expect(find.byType(AlbumCard), findsNWidgets(3));
      // 卡宽走专辑页同一口径（宽屏左右留白 32）：两处封面一样大。
      expect(tester.getSize(find.byType(AlbumCard).at(0)).width,
          closeTo(SquareCardGrid.itemWidthFor(1280, 32), 0.01));

      final first = tester.getTopLeft(find.byType(AlbumCard).at(0));
      final second = tester.getTopLeft(find.byType(AlbumCard).at(1));
      expect(second.dy, first.dy, reason: '宽屏应换行成网格，不是单行横滑');
      expect(second.dx, greaterThan(first.dx));
    });

    testWidgets('窄屏：单行横滑（不把歌曲列表挤出首屏）', (tester) async {
      final songs = buildSongs();
      await pumpIn(
        tester,
        ArtistAlbumsSection(
            albums: Album.fromSongs(songs), artistSongs: songs),
        width: 400,
      );
      await tester.tap(find.text('专辑'));
      await tester.pumpAndSettle();

      final listView = tester.widget<ListView>(find.byType(ListView));
      expect(listView.scrollDirection, Axis.horizontal);

      final cards = find.byType(AlbumCard);
      expect(cards.evaluate().length, greaterThan(1));
      final first = tester.getTopLeft(cards.at(0));
      final second = tester.getTopLeft(cards.at(1));
      expect(second.dy, first.dy, reason: '窄屏保持一行');
      expect(second.dx, greaterThan(first.dx));
    });
  });

  group('详情区', () {
    testWidgets('标题带内垂直居中：文字与箭头都落在带子正中', (tester) async {
      await pumpIn(tester, ArtistDetailBlock(detail: buildDetail()));

      final band = tester.getRect(find
          .ancestor(of: find.text('成员'), matching: find.byType(InkWell))
          .first);
      expect(tester.getRect(find.text('成员')).center.dy,
          closeTo(band.center.dy, 0.5),
          reason: '上下内边距要等距，否则文字整体偏移');
      expect(tester.getRect(find.text('(5)')).center.dy,
          closeTo(band.center.dy, 0.5));
      expect(tester.getRect(find.byIcon(Icons.expand_more).last).center.dy,
          closeTo(band.center.dy, 0.5));
    });

    testWidgets('每组各自折叠：标题带数量，默认收起不铺内容', (tester) async {
      await pumpIn(tester, ArtistDetailBlock(detail: buildDetail()));

      // 没有「详情」这层总开关：组合/角色/成员 与「专辑」平级。
      expect(find.text('详情'), findsNothing);
      expect(find.text('组合'), findsOneWidget);
      expect(find.text('角色'), findsOneWidget);
      expect(find.text('成员'), findsOneWidget);
      expect(find.text('(2)'), findsOneWidget);
      expect(find.text('(1)'), findsOneWidget);
      expect(find.text('(5)'), findsOneWidget);

      // 收起态没有卡片，三行标题的箭头都是「展开」。
      expect(find.text('成员0'), findsNothing);
      expect(find.byIcon(Icons.expand_more), findsNWidgets(3));

      final style = tester.widget<Text>(find.text('成员')).style!;
      expect(style.fontWeight, FontWeight.w700);
      expect(style.fontSize, greaterThan(14));
    });

    testWidgets('展开某一组：只展开它自己，宽屏多列、孤列不拉伸', (tester) async {
      await pumpIn(tester, ArtistDetailBlock(detail: buildDetail()));
      await tester.tap(find.text('成员'));
      await tester.pumpAndSettle();

      expect(find.text('成员0'), findsOneWidget);
      expect(find.text('组合甲'), findsNothing, reason: '只展开被点的那一组');
      expect(find.byIcon(Icons.expand_more), findsNWidgets(2));
      expect(find.byIcon(Icons.expand_less), findsOneWidget);

      // 内容区 1280 - 左右 32 = 1216，列宽 240–360 → 4 列；5 位成员的最后
      // 一位是孤列，换行但保持列宽（不拉成整行）。
      final pos = [
        for (var i = 0; i < 5; i++) tester.getTopLeft(find.text('成员$i')),
      ];
      for (var i = 1; i < 4; i++) {
        expect(pos[i].dy, pos[0].dy, reason: '第 ${i + 1} 位应与第一位同行');
      }
      expect(pos[4].dy, greaterThan(pos[0].dy), reason: '第 5 位应换行');
      expect(pos[1].dx - pos[0].dx, greaterThan(240));
      final lastCard = tester.getSize(find
          .ancestor(of: find.text('成员4'), matching: find.byType(Material))
          .first);
      expect(lastCard.width, lessThan(400), reason: '孤列保持列宽，不跨满整行');
    });

    testWidgets('窄屏：一行一枚', (tester) async {
      await pumpIn(
        tester,
        ArtistDetailBlock(detail: buildDetail()),
        width: 360,
      );
      await tester.tap(find.text('成员'));
      await tester.pumpAndSettle();

      final first = tester.getTopLeft(find.text('成员0'));
      final second = tester.getTopLeft(find.text('成员1'));
      expect(second.dx, first.dx);
      expect(second.dy, greaterThan(first.dy));
    });

    testWidgets('卡片：浅强调色描边；未建档的项不可点、无箭头', (tester) async {
      await pumpIn(tester, ArtistDetailBlock(detail: buildDetail()));
      await tester.tap(find.text('组合'));
      await tester.tap(find.text('成员'));
      await tester.pumpAndSettle();

      final cs = Theme.of(tester.element(find.byType(ArtistDetailBlock)))
          .colorScheme;

      Material cardOf(String name) => tester.widget<Material>(find
          .ancestor(of: find.text(name), matching: find.byType(Material))
          .first);

      final card = cardOf('成员0');
      final shape = card.shape! as RoundedRectangleBorder;
      expect(card.color, cs.primary.withValues(alpha: 0.05));
      expect(shape.side.color, cs.primary.withValues(alpha: 0.20));

      // 可点的 6 张（1 组合 + 5 成员）各有一个箭头；未建档的那张没有。
      expect(find.byIcon(Icons.chevron_right), findsNWidgets(6));
      expect(
          find.descendant(
              of: find
                  .ancestor(
                      of: find.text('组合乙'), matching: find.byType(Material))
                  .first,
              matching: find.byIcon(Icons.chevron_right)),
          findsNothing);
    });
  });
}
