import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_toggle.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/screens/player/player_now_playing.dart';
import 'package:selfmusic/theme/app_metrics.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/widgets/app_icons.dart';
import 'package:selfmusic/widgets/count_header.dart';
import 'package:selfmusic/widgets/header_action_button.dart';
import 'package:selfmusic/widgets/row_action_button.dart';
import 'package:selfmusic/widgets/song_tile.dart';
import 'package:selfmusic/widgets/square_card.dart';

/// 音量各档位墨迹的并集（同一套归一化变换下应保持同样的视觉框）。
Rect _volumeUnionBounds() {
  var result = appIconInkBounds(AppIconData.volume, volume: 0);
  for (final v in const [10, 50, 90, 100]) {
    result =
        result.expandToInclude(appIconInkBounds(AppIconData.volume, volume: v));
  }
  return result;
}

void main() {
  group('统一矢量图标几何口径', () {
    test('所有图标墨迹居中于 (12,12)，最长边按光学缩放入框，次长边不塌缩', () {
      // 与 SVG 导出同一口径：归一化到 20 后，实心偏重的图标再按光学比例缩小。
      double optical(AppIconData icon) => switch (icon) {
            AppIconData.play => 0.72,
            AppIconData.skipPrevious => 0.66,
            AppIconData.skipNext => 0.66,
            AppIconData.plus => 0.72,
            AppIconData.moreVert => 0.80,
            AppIconData.moreHoriz => 0.80,
            _ => 1.0,
          };
      for (final icon in AppIconData.values) {
        final k = optical(icon);
        final bounds =
            icon == AppIconData.volume || icon == AppIconData.volumeFilled
                ? _volumeUnionBounds()
                : appIconInkBounds(icon);
        final reason = '$icon 墨迹框 $bounds';
        expect(bounds.center.dx, closeTo(12, 0.15), reason: reason);
        expect(bounds.center.dy, closeTo(12, 0.15), reason: reason);
        // 光学缩放只缩放路径坐标，描边仍固定 1.8；圆点无描边、整体等比缩放。
        final expectedMax =
            icon == AppIconData.moreVert || icon == AppIconData.moreHoriz
                ? 20 * k
                : (20 - kAppIconStroke) * k + kAppIconStroke;
        expect(
            math.max(bounds.width, bounds.height), closeTo(expectedMax, 0.25),
            reason: reason);
        // 三点（纵向/横向）天然只有一边撑满，豁免最小边与高度；锁约 17×20。
        // 文件夹/云天然宽扁，保持自然比例（不拉高）但仍需有足够高度；
        // playlist_* 三行收紧后也是宽扁紧凑比例（高约 13.3~16.6）。
        // 其余图标宽高都应接近视觉方框，不再出现旧版 playlist_add_check
        // 那种 13/24 的扁平小字形。
        final wide = icon == AppIconData.folder ||
            icon == AppIconData.folderOpen ||
            icon == AppIconData.folderAdd ||
            icon == AppIconData.cloud ||
            icon == AppIconData.cloudDownload ||
            icon == AppIconData.queueMusic ||
            icon == AppIconData.queueMusicFilled ||
            icon == AppIconData.playlistAdd ||
            icon == AppIconData.playlistCheck ||
            icon == AppIconData.playlistPlay ||
            icon == AppIconData.playlistRemove;
        if (wide) {
          expect(bounds.width, greaterThan(bounds.height), reason: reason);
          expect(bounds.height, greaterThanOrEqualTo(12), reason: reason);
        } else if (icon != AppIconData.moreVert &&
            icon != AppIconData.moreHoriz) {
          expect(math.min(bounds.width, bounds.height),
              greaterThanOrEqualTo(17 * k - 0.01),
              reason: reason);
          expect(bounds.height, greaterThanOrEqualTo(18.5 * k - 0.01),
              reason: reason);
        }
      }
    });

    test('填充态与线框态外轮廓完全一致（激活切换不改变大小）', () {
      for (final pair in const [
        (AppIconData.heart, AppIconData.heartFilled),
        (AppIconData.thumbDown, AppIconData.thumbDownFilled),
        (AppIconData.lyrics, AppIconData.lyricsFilled),
        (AppIconData.queueMusic, AppIconData.queueMusicFilled),
        (AppIconData.musicNote, AppIconData.musicNoteFilled),
        (AppIconData.album, AppIconData.albumFilled),
        (AppIconData.person, AppIconData.personFilled),
        (AppIconData.storage, AppIconData.storageFilled),
        (AppIconData.lock, AppIconData.lockFilled),
        (AppIconData.sleep, AppIconData.sleepFilled),
        (AppIconData.volume, AppIconData.volumeFilled),
      ]) {
        final outline = appIconInkBounds(pair.$1);
        final filled = appIconInkBounds(pair.$2);
        expect(filled.left, closeTo(outline.left, 1e-6));
        expect(filled.top, closeTo(outline.top, 1e-6));
        expect(filled.right, closeTo(outline.right, 1e-6));
        expect(filled.bottom, closeTo(outline.bottom, 1e-6));
      }
      expect(appIconShape(AppIconData.heartFilled).fill, isNotNull);
      expect(appIconShape(AppIconData.thumbDownFilled).knockout, isNotNull);
      expect(appIconShape(AppIconData.lyricsFilled).knockout, isNotNull);
      expect(appIconShape(AppIconData.queueMusic).fill, isNull);
      expect(appIconShape(AppIconData.queueMusicFilled).fill, isNotNull);
      expect(appIconShape(AppIconData.skipPrevious).fill, isNotNull);
      expect(appIconShape(AppIconData.skipNext).fill, isNotNull);
      expect(appIconShape(AppIconData.musicNoteFilled).fill, isNotNull);
      expect(appIconShape(AppIconData.albumFilled).fill, isNotNull);
      expect(appIconShape(AppIconData.albumFilled).knockoutFill, isNotNull);
      expect(appIconShape(AppIconData.personFilled).fill, isNotNull);
      expect(appIconShape(AppIconData.storageFilled).fill, isNotNull);
      expect(appIconShape(AppIconData.storageFilled).knockoutFill, isNotNull);
      expect(appIconShape(AppIconData.lockFilled).fill, isNotNull);
      expect(appIconShape(AppIconData.lockFilled).knockoutFill, isNotNull);
      expect(appIconShape(AppIconData.sleepFilled).fill, isNotNull);
      expect(appIconShape(AppIconData.volumeFilled).fill, isNotNull);
      expect(appIconShape(AppIconData.volumeFilled).outline, isNotNull);
      // 播放/暂停为实心圆底 + 整块镂空符号。
      for (final icon in const [
        AppIconData.playCircle,
        AppIconData.pauseCircle,
      ]) {
        final shape = appIconShape(icon);
        expect(shape.fill, isNotNull, reason: '$icon');
        expect(shape.knockoutFill, isNotNull, reason: '$icon');
      }
      expect(appIconShape(AppIconData.play).fill, isNotNull);
      expect(appIconShape(AppIconData.info).dots, isNotEmpty);
      expect(appIconShape(AppIconData.moreVert).dots, hasLength(3));
      // P2：播放圆圈为线框圆 + 内部实心三角；三点横向排列。
      final playOutline = appIconShape(AppIconData.playCircleOutline);
      expect(playOutline.outline, isNotNull);
      expect(playOutline.fill, isNotNull);
      expect(appIconShape(AppIconData.moreHoriz).dots, hasLength(3));
      // 存储/服务器靠实心指示灯区分盘位；定位用中心圆点。
      expect(appIconShape(AppIconData.storage).dots, hasLength(3));
      expect(appIconShape(AppIconData.server).dots, hasLength(2));
      expect(appIconShape(AppIconData.myLocation).dots, hasLength(1));
      // 其余 P2 新符号均具备可绘制线框。
      for (final icon in const [
        AppIconData.musicNote,
        AppIconData.album,
        AppIconData.person,
        AppIconData.folder,
        AppIconData.folderOpen,
        AppIconData.folderAdd,
        AppIconData.cloud,
        AppIconData.upload,
        AppIconData.copy,
        AppIconData.edit,
        AppIconData.subtitles,
        AppIconData.subtitlesOff,
        AppIconData.translate,
        AppIconData.replay,
        AppIconData.openInNew,
      ]) {
        expect(appIconShape(icon).outline, isNotNull, reason: '$icon');
      }
    });

    test('音量各档共用同一归一化：喇叭不随档位漂移', () {
      final baseLeft = appIconInkBounds(AppIconData.volume).left;
      Rect? speakerBox;
      for (final v in const [0, 10, 35, 50, 70]) {
        final bounds = appIconInkBounds(AppIconData.volume, volume: v);
        expect(bounds.left, closeTo(baseLeft, 1e-6),
            reason: '音量 $v 档不应改变喇叭尺寸（左缘）');
        // 0~2 格声波都在喇叭上下缘之内，墨迹外接框应与喇叭一致。
        speakerBox ??= bounds;
        expect(bounds.top, closeTo(speakerBox.top, 1e-6),
            reason: '音量 $v 档不应改变喇叭尺寸（上缘）');
        expect(bounds.bottom, closeTo(speakerBox.bottom, 1e-6),
            reason: '音量 $v 档不应改变喇叭尺寸（下缘）');
      }
      // 0 档（静音）与有声波档位确实不同（声波格数不同）。
      final paths = [
        for (final v in const [0, 20, 50, 100])
          appIconShape(AppIconData.volume, volume: v).outline,
      ];
      for (var i = 0; i < paths.length; i++) {
        for (var j = i + 1; j < paths.length; j++) {
          expect(identical(paths[i], paths[j]), isFalse);
        }
      }
    });

    test('声波档位阈值不变', () {
      expect(appVolumeWaveCount(0), 0);
      expect(appVolumeWaveCount(1), 1);
      expect(appVolumeWaveCount(35), 1);
      expect(appVolumeWaveCount(36), 2);
      expect(appVolumeWaveCount(70), 2);
      expect(appVolumeWaveCount(71), 3);
      expect(appVolumeWaveCount(100), 3);
    });
  });

  group('AppIcon 组件', () {
    testWidgets('显式 size 生效，IconTheme 兜底尺寸/颜色', (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
          body: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AppIcon(icon: AppIconData.heart, size: 22),
                IconTheme(
                  data: IconThemeData(size: 18, color: Colors.red),
                  child: AppIcon(icon: AppIconData.download),
                ),
              ],
            ),
          ),
        ),
      ));
      final icons = find.byType(AppIcon);
      expect(tester.getSize(icons.at(0)), const Size(22, 22));
      expect(tester.getSize(icons.at(1)), const Size(18, 18));
      final paint = tester.widget<CustomPaint>(
          find.descendant(of: icons.at(0), matching: find.byType(CustomPaint)));
      expect(paint.painter, isNotNull);
      expect(paint.painter!.shouldRepaint(paint.painter!), isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('全部图标与音量四档可正常绘制', (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Wrap(
            children: [
              for (final icon in AppIconData.values)
                AppIcon(icon: icon, size: 24),
              for (final v in const [0, 20, 50, 80, 100])
                AppIcon(icon: AppIconData.volume, size: 24, volume: v),
            ],
          ),
        ),
      ));
      expect(tester.takeException(), isNull);
      expect(find.byType(CustomPaint), findsWidgets);
    });

    testWidgets('紧约束容器里仍按 size 居中绘制，padding 只收缩绘制区', (tester) async {
      Future<void> pump({double padding = 0}) => tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: Center(
                  child: SizedBox(
                    width: 100,
                    height: 100,
                    child: AppIcon(
                      icon: AppIconData.albumFilled,
                      size: 40,
                      padding: padding,
                    ),
                  ),
                ),
              ),
            ),
          );

      await pump();
      final appIcon = find.byType(AppIcon);
      final paint =
          find.descendant(of: appIcon, matching: find.byType(CustomPaint));
      expect(tester.getSize(appIcon), const Size(100, 100));
      expect(tester.getSize(paint), const Size(40, 40));

      await pump(padding: 4);
      expect(tester.getSize(find.byType(AppIcon)), const Size(100, 100));
      expect(
        tester.getSize(find.descendant(
            of: find.byType(AppIcon), matching: find.byType(CustomPaint))),
        const Size(32, 32),
      );
    });

    testWidgets('内容页播放按钮统一规格：头部与行内图标尺寸/绘制区一致', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Row(
              children: [
                HeaderActionButton(
                  primary: true,
                  icon: const AppIcon(
                    icon: AppIconData.play,
                    size: kContentPlayIconSize,
                    padding: kContentPlayIconPadding,
                  ),
                  label: '播放',
                  onPressed: () {},
                ),
                RowActionIconButton(
                  appIcon: AppIconData.play,
                  iconSize: kContentPlayIconSize,
                  iconPadding: kContentPlayIconPadding,
                  tooltip: '播放该分组',
                  onPressed: () {},
                ),
              ],
            ),
          ),
        ),
      );
      final icons = find
          .byWidgetPredicate((w) => w is AppIcon && w.icon == AppIconData.play);
      expect(icons, findsNWidgets(2));
      final paints =
          find.descendant(of: icons, matching: find.byType(CustomPaint));
      expect(paints, findsNWidgets(2));
      const paintSize =
          Size.square(kContentPlayIconSize - kContentPlayIconPadding * 2);
      for (var i = 0; i < 2; i++) {
        final widget = tester.widget<AppIcon>(icons.at(i));
        expect(widget.size, kContentPlayIconSize);
        expect(widget.padding, kContentPlayIconPadding);
        expect(tester.getSize(icons.at(i)),
            const Size(kContentPlayIconSize, kContentPlayIconSize));
        expect(tester.getSize(paints.at(i)), paintSize);
      }
    });
  });

  group('高亮填充态', () {
    test('桌面歌词状态映射：锁定态使用填充锁', () {
      expect(desktopLyricsButtonIcon(DesktopLyricsButtonState.hidden),
          AppIconData.lyrics);
      expect(desktopLyricsButtonIcon(DesktopLyricsButtonState.visible),
          AppIconData.lyricsFilled);
      expect(desktopLyricsButtonIcon(DesktopLyricsButtonState.locked),
          AppIconData.lockFilled);
    });

    testWidgets('睡眠定时激活时切换为填充月牙', (tester) async {
      final player = PlayerProvider();
      addTearDown(player.dispose);
      final cs = AppTheme.build().themeData.colorScheme;
      Finder icon(AppIconData data) =>
          find.byWidgetPredicate((w) => w is AppIcon && w.icon == data);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: player,
              builder: (_, __) => SleepButton(player: player, cs: cs),
            ),
          ),
        ),
      );
      expect(icon(AppIconData.sleep), findsOneWidget);
      expect(icon(AppIconData.sleepFilled), findsNothing);

      player.setSleepEndOfList();
      await tester.pump();
      expect(icon(AppIconData.sleepFilled), findsOneWidget);
      expect(icon(AppIconData.sleep), findsNothing);

      player.cancelSleepTimer();
      await tester.pump();
      expect(icon(AppIconData.sleep), findsOneWidget);
      expect(icon(AppIconData.sleepFilled), findsNothing);
    });
  });

  group('P2 组件接入', () {
    test('导航与设置分区配置暴露统一矢量图标（页签为填充态）', () {
      expect(NavSection.sources.appIcon, AppIconData.storageFilled);
      expect(NavSection.songs.appIcon, AppIconData.musicNoteFilled);
      expect(NavSection.albums.appIcon, AppIconData.albumFilled);
      expect(NavSection.artists.appIcon, AppIconData.personFilled);
      expect(SettingsItem.playback.appIcon, AppIconData.playCircleOutline);
      expect(SettingsItem.storage.appIcon, AppIconData.storage);
      expect(SettingsItem.network.appIcon, AppIconData.server);
    });

    testWidgets('CountHeader 各量词默认映射到统一矢量图标', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                CountHeader(count: 1, unit: '首'),
                CountHeader(count: 1, unit: '张'),
                CountHeader(count: 1, unit: '位'),
                CountHeader(count: 1, unit: '个播放源'),
                CountHeader(count: 1, unit: '个歌单'),
              ],
            ),
          ),
        ),
      );
      final icons = tester
          .widgetList<AppIcon>(find.byType(AppIcon))
          .map((w) => w.icon)
          .toList();
      expect(icons, const [
        AppIconData.musicNoteFilled,
        AppIconData.albumFilled,
        AppIconData.personFilled,
        AppIconData.storageFilled,
        AppIconData.queueMusicFilled,
      ]);
      expect(find.byIcon(Icons.music_note), findsNothing);
      expect(find.byIcon(Icons.album), findsNothing);
      expect(find.byIcon(Icons.person_outline), findsNothing);
      expect(find.byIcon(Icons.storage), findsNothing);
    });

    testWidgets('SquareCard / CoverThumb 默认占位改用矢量图标，仍兼容自定义 Material',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const CoverThumb(),
                const CoverThumb(fallbackAppIcon: AppIconData.albumFilled),
                const CoverThumb(fallbackIcon: Icons.folder_off_outlined),
                SizedBox(
                  width: 120,
                  child: SquareCard(title: '默认', onTap: () {}),
                ),
                SizedBox(
                  width: 120,
                  child: SquareCard(
                    title: '自定义',
                    fallbackIcon: Icons.folder_off_outlined,
                    onTap: () {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      final appIconWidgets = tester.widgetList<AppIcon>(find.byType(AppIcon));
      final appIcons = appIconWidgets.map((w) => w.icon).toList();
      expect(appIcons, const [
        AppIconData.musicNoteFilled,
        AppIconData.albumFilled,
        AppIconData.albumFilled,
      ]);
      expect(appIconWidgets.map((w) => w.padding).toList(), const [2, 2, 4]);
      expect(find.byIcon(Icons.folder_off_outlined), findsNWidgets(2));
    });
  });
}
