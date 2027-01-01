import 'dart:convert';
import 'dart:ffi' hide Size;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/screens/player/player_now_playing.dart';
import 'package:selfmusic/screens/settings/appearance_section.dart';
import 'package:selfmusic/screens/settings/settings_focus.dart';
import 'package:selfmusic/theme/app_theme.dart' show SettingsItem;
import 'package:selfmusic/theme/theme_provider.dart';
import 'package:selfmusic/utils/player_info_fields.dart';
import 'package:selfmusic/widgets/app_toast.dart';
import 'package:selfmusic/widgets/marquee_text.dart';
import 'package:selfmusic/widgets/player_info_bar.dart';
import 'package:sqlite3/open.dart';

DynamicLibrary _openOnLinux() {
  try {
    return DynamicLibrary.open('libsqlite3.so');
  } on ArgumentError {
    return DynamicLibrary.open('libsqlite3.so.0');
  }
}

class _FakePathProvider extends PathProviderPlatform {
  final String dir;
  _FakePathProvider(this.dir);
  @override
  Future<String> getApplicationSupportPath() async => dir;
  @override
  Future<String> getApplicationCachePath() async => dir;
}

class _FakeSource extends MusicSource {
  @override
  String get key => 'webdav:preview';
  @override
  String get name => 'Preview NAS';
  @override
  SourceKind get kind => SourceKind.webdav;
  @override
  bool get supportsDirect => true;
  @override
  DirectStream? directStream(Song song) =>
      const DirectStream('https://example.com/a.mp3');
}

Song _song() => Song(
      id: 1,
      sourceKey: 'webdav:nas',
      title: '测试曲目',
      albumName: '测试专辑',
      genre: '流行',
      year: 2021,
      trackNo: 3,
      duration: 222,
      source: 'webdav',
      sourceRef: 'a.flac',
      fileSize: 10 * 1024 * 1024,
      format: 'flac',
    );

PlayerInfoBarContext _ctx(
  Song song, {
  String? sourceName,
  bool hasFallbackLine = false,
  int lineIndex = 0,
  double? weightFactor,
  int? playSec,
  int? queueIndex,
  int? queueLength,
  PlaybackTranscodeSnapshot transcode = const PlaybackTranscodeSnapshot.none(),
}) =>
    PlayerInfoBarContext(
      song: song,
      sourceName: sourceName,
      hasFallbackLine: hasFallbackLine,
      lineIndex: lineIndex,
      weightFactor: weightFactor,
      playSec: playSec,
      queueIndex: queueIndex,
      queueLength: queueLength,
      transcode: transcode,
    );

Future<ColorScheme> _pumpBar(
  WidgetTester tester, {
  required List<String> items,
  required PlayerInfoBarContext data,
  double scale = 1.0,
  double? width,
}) async {
  late ColorScheme cs;
  await tester.pumpWidget(
    MaterialApp(
      navigatorKey: appNavigatorKey,
      theme:
          ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal)),
      home: Scaffold(
        body: Builder(
          builder: (context) {
            cs = Theme.of(context).colorScheme;
            final bar = PlayerInfoBar(
              items: items,
              data: data,
              cs: cs,
              scale: scale,
            );
            return Center(
              child: width == null ? bar : SizedBox(width: width, child: bar),
            );
          },
        ),
      ),
    ),
  );
  await tester.pump();
  return cs;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PlayerInfoBar 渲染', () {
    testWidgets('默认字段按顺序渲染、分隔符仅处于可见项之间、音质高亮', (tester) async {
      final cs = await _pumpBar(
        tester,
        items: const ['sourceName', 'format', 'quality', 'line', 'weight'],
        data: _ctx(
          _song(),
          sourceName: '我的 NAS',
          hasFallbackLine: true,
          lineIndex: 1,
          weightFactor: 1.2,
          transcode: PlaybackTranscodeSnapshot.transcoding(
              bitrate: 192, loudnorm: '18'),
        ),
      );

      for (final text in ['我的 NAS', 'FLAC', '192k', '备用1', '权重 1.2']) {
        expect(find.text(text), findsOneWidget, reason: text);
      }
      expect(find.text(' · '), findsNWidgets(4));

      final quality = tester.widget<Text>(find.text('192k'));
      expect(quality.style?.color, cs.primary);
      expect(quality.style?.fontWeight, FontWeight.w600);

      final source = tester.widget<Text>(find.text('我的 NAS'));
      expect(source.style?.fontFamily, 'monospace');
      expect(source.style?.color, cs.onSurface.withValues(alpha: 0.6));

      // 线路、权重与其他字段使用同一文本样式，不再使用独立徽标。
      for (final text in ['备用1', '权重 1.2']) {
        final field = tester.widget<Text>(find.text(text));
        expect(field.style?.fontFamily, 'monospace', reason: text);
        expect(
          field.style?.color,
          cs.onSurface.withValues(alpha: 0.6),
          reason: text,
        );
        expect(field.style?.fontSize, source.style?.fontSize, reason: text);
      }

      // 顺序与配置一致。
      final xs = [
        for (final text in ['我的 NAS', 'FLAC', '192k', '备用1', '权重 1.2'])
          tester.getTopLeft(find.text(text)).dx,
      ];
      for (var i = 1; i < xs.length; i++) {
        expect(xs[i], greaterThan(xs[i - 1]));
      }
    });

    testWidgets('条件隐藏项不产生悬空分隔符，也不占用可见位置', (tester) async {
      await _pumpBar(
        tester,
        items: const ['quality', 'line', 'sourceName', 'format', 'weight'],
        data: _ctx(_song(), sourceName: '我的 NAS'),
      );
      expect(find.text('我的 NAS'), findsOneWidget);
      expect(find.text('FLAC'), findsOneWidget);
      expect(find.text('192k'), findsNothing);
      expect(find.text('主源'), findsNothing);
      expect(find.textContaining('权重'), findsNothing);
      expect(find.text(' · '), findsOneWidget);
    });

    testWidgets('仅一项可见时没有分隔符；全隐藏时为空', (tester) async {
      await _pumpBar(
        tester,
        items: const ['quality', 'sourceName'],
        data: _ctx(_song(), sourceName: '我的 NAS'),
      );
      expect(find.text('我的 NAS'), findsOneWidget);
      expect(find.text(' · '), findsNothing);

      await _pumpBar(
        tester,
        items: const ['quality', 'line', 'weight'],
        data: _ctx(_song()),
      );
      expect(find.text(' · '), findsNothing);
      expect(find.byType(Text), findsNothing);
    });

    testWidgets('音质无损档与未开启响度均衡不高亮', (tester) async {
      final cs = await _pumpBar(
        tester,
        items: const ['quality'],
        data: _ctx(
          _song(),
          transcode: PlaybackTranscodeSnapshot.transcoding(
              bitrate: 384, loudnorm: 'off'),
        ),
      );
      final text = tester.widget<Text>(find.text('384k'));
      expect(text.style?.color, cs.onSurface.withValues(alpha: 0.6));
      expect(text.style?.fontWeight, isNot(FontWeight.w600));

      await _pumpBar(
        tester,
        items: const ['quality'],
        data: _ctx(
          _song(),
          transcode:
              PlaybackTranscodeSnapshot.transcoding(bitrate: 0, loudnorm: '18'),
        ),
      );
      final lossless = tester.widget<Text>(find.text('无损'));
      expect(lossless.style?.color, cs.primary);
      expect(lossless.style?.fontWeight, FontWeight.w600);
    });

    testWidgets('信息栏超宽时单行滚动，字段点击 toast 仍生效', (tester) async {
      await _pumpBar(
        tester,
        width: 250,
        items: const ['sourceName', 'format', 'quality', 'line', 'weight'],
        data: _ctx(
          _song(),
          sourceName: '我的很长很长很长的播放源名称',
          hasFallbackLine: true,
          lineIndex: 1,
          weightFactor: 1.2,
          transcode: PlaybackTranscodeSnapshot.transcoding(
              bitrate: 192, loudnorm: 'off'),
        ),
      );

      expect(find.byType(MarqueeText), findsOneWidget);
      // 字段点击仍弹出 toast。
      await tester.tap(find.byKey(const ValueKey('player-info-token-format')));
      await tester.pump();
      expect(find.text('当前歌曲的格式为 FLAC'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 3000));
      expect(find.text('当前歌曲的格式为 FLAC'), findsNothing);

      final transform = find
          .descendant(
              of: find.byType(MarqueeText), matching: find.byType(Transform))
          .first;
      double x() =>
          tester.widget<Transform>(transform).transform.getTranslation().x;
      final a = x();
      await tester.pump(const Duration(seconds: 1));
      final b = x();
      expect(b, lessThan(a), reason: '超宽信息栏应单向持续向左滚动');
    });

    testWidgets('普通字段随 scale 缩放；各字段点击弹出对应 toast', (tester) async {
      await _pumpBar(
        tester,
        items: const ['sourceName'],
        data: _ctx(_song(), sourceName: '我的 NAS'),
        scale: 1.0,
      );
      final base = tester.widget<Text>(find.text('我的 NAS')).style!.fontSize!;

      await _pumpBar(
        tester,
        items: const ['sourceName'],
        data: _ctx(_song(), sourceName: '我的 NAS'),
        scale: 1.5,
      );
      final scaled = tester.widget<Text>(find.text('我的 NAS')).style!.fontSize!;
      expect(scaled, closeTo(base * 1.5, 0.01));

      await _pumpBar(
        tester,
        items: const ['format', 'quality', 'line', 'weight'],
        data: _ctx(
          _song(),
          hasFallbackLine: true,
          lineIndex: 1,
          weightFactor: 1.2,
          transcode: PlaybackTranscodeSnapshot.transcoding(
              bitrate: 192, loudnorm: '18'),
        ),
      );
      const toasts = {
        'format': '当前歌曲的格式为 FLAC',
        'quality': '当前歌曲的音质为 192k（已开启响度均衡）',
        'line': '当前歌曲的线路为 备用1',
        'weight': '当前歌曲的权重为 1.2',
      };
      for (final entry in toasts.entries) {
        await tester
            .tap(find.byKey(ValueKey('player-info-token-${entry.key}')));
        await tester.pump();
        expect(find.text(entry.value), findsOneWidget, reason: entry.key);
      }
      // 让最后一个 toast 自然过期，避免遗留计时器。
      await tester.pump(const Duration(milliseconds: 3000));
      expect(find.text('当前歌曲的权重为 1.2'), findsNothing);
    });
  });

  group('MetaLine 与弹窗预览接入', () {
    Future<DirectSourceManager> openDirect() async {
      open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
      final dir = await Directory.systemTemp.createTemp('selfmusic_metaline_');
      PathProviderPlatform.instance = _FakePathProvider(dir.path);
      final direct = DirectSourceManager();
      await direct.init();
      return direct;
    }

    testWidgets('MetaLine 使用配置字段渲染并隐藏无数据条件项', (tester) async {
      late DirectSourceManager direct;
      late PlayerProvider player;
      await tester.runAsync(() async {
        direct = await openDirect();
        player = PlayerProvider();
        player.loadOverride = (s, src) async {};
        await player.playQueue([_song()], source: _FakeSource());
      });
      addTearDown(() {
        player.dispose();
        direct.dispose();
      });

      final song = _song();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => MetaLine(
                player: player,
                direct: direct,
                cs: Theme.of(context).colorScheme,
                song: song,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // 默认 5 项：无转码/无备用线路/无权重时只显示播放源回退文本与格式。
      expect(find.text('WebDAV'), findsOneWidget);
      expect(find.text('FLAC'), findsOneWidget);
      expect(find.text('192k'), findsNothing);
      expect(find.text('主源'), findsNothing);
      expect(find.text(' · '), findsOneWidget);
    });

    testWidgets('有播放曲时弹窗显示同一组件预览并随添加实时更新', (tester) async {
      late DirectSourceManager direct;
      late PlayerProvider player;
      await tester.runAsync(() async {
        direct = await openDirect();
        player = PlayerProvider();
        player.loadOverride = (s, src) async {};
        await player.playQueue([_song()], source: _FakeSource());
      });
      addTearDown(() {
        player.dispose();
        direct.dispose();
      });
      expect(player.hasCurrent, isTrue);

      final nav = NavigationProvider()..openSettings(SettingsItem.appearance);
      tester.view.physicalSize = const Size(1200, 3200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<NavigationProvider>.value(value: nav),
          ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
          ChangeNotifierProvider<ThemeProvider>.value(
              value: ThemeProvider(autoLoad: false)),
          ChangeNotifierProvider<PlayerProvider>.value(value: player),
        ],
        child: const MaterialApp(
            home: Scaffold(
                body: SingleChildScrollView(child: AppearanceSection()))),
      ));
      await tester.pump();

      await tester.tap(find.text('播放页信息栏'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('预览'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(PlayerInfoBar),
        ),
        findsOneWidget,
      );
      expect(find.text('测试专辑'), findsNothing);

      final addAlbum = find.byKey(const ValueKey('player-info-add-album'));
      await tester.ensureVisible(addAlbum);
      await tester.tap(addAlbum);
      await tester.pump();
      expect(find.text('测试专辑'), findsOneWidget);
      expect(direct.settings.playerInfoBarItems, contains('album'));
    });
  });

  group('设置入口与信息栏弹窗', () {
    late Directory dir;
    late LocalIndex index;

    setUp(() async {
      open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
      dir = await Directory.systemTemp.createTemp('selfmusic_infoui_');
      PathProviderPlatform.instance = _FakePathProvider(dir.path);
      index = LocalIndex();
      await index.open();
    });

    tearDown(() async {
      await index.closeAndWait();
      await dir.delete(recursive: true);
    });

    Future<void> pumpAppearance(
      WidgetTester tester, {
      required AppSettings settings,
      required DirectSourceManager direct,
      PlayerProvider? player,
    }) async {
      final nav = NavigationProvider()..openSettings(SettingsItem.appearance);
      tester.view.physicalSize = const Size(1200, 3200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<NavigationProvider>.value(value: nav),
          ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
          ChangeNotifierProvider<ThemeProvider>.value(
              value: ThemeProvider(autoLoad: false)),
          if (player != null)
            ChangeNotifierProvider<PlayerProvider>.value(value: player),
        ],
        child: const MaterialApp(
            home: Scaffold(
                body: SingleChildScrollView(child: AppearanceSection()))),
      ));
      await tester.pump();
    }

    testWidgets('入口替换旧权重开关并显示已选摘要', (tester) async {
      final settings = AppSettings(index);
      final direct = DirectSourceManager()..settings = settings;
      await pumpAppearance(tester, settings: settings, direct: direct);

      expect(find.text('播放页信息栏'), findsOneWidget);
      expect(find.text('自定义播放页显示的歌曲信息与顺序'), findsOneWidget);
      expect(find.text('已选 5 / 6 项'), findsOneWidget);
      expect(find.text('播放页显示权重'), findsNothing);
    });

    testWidgets('弹窗添加至 6 项后禁用添加并提示；移除即时持久化', (tester) async {
      final settings = AppSettings(index);
      final direct = DirectSourceManager()..settings = settings;
      await pumpAppearance(tester, settings: settings, direct: direct);

      await tester.tap(find.text('播放页信息栏'));
      await tester.pumpAndSettle();
      expect(find.text('自定义播放页信息栏'), findsOneWidget);
      expect(find.text('已选 5 / 6'), findsOneWidget);
      expect(find.text('预览'), findsNothing);

      final addAlbum = find.byKey(const ValueKey('player-info-add-album'));
      await tester.ensureVisible(addAlbum);
      await tester.tap(addAlbum);
      await tester.pump();

      expect(settings.playerInfoBarItems,
          [...PlayerInfoFields.defaultIds, 'album']);
      expect(find.text('已选 6 / 6'), findsOneWidget);
      expect(find.text('最多可选 6 项'), findsOneWidget);
      expect(
        tester
            .widget<OutlinedButton>(
                find.byKey(const ValueKey('player-info-add-year')))
            .onPressed,
        isNull,
      );

      // 移除权重：即时生效且旧键镜像为不含权重。
      await tester.tap(find.byKey(const ValueKey('player-info-remove-weight')));
      await tester.pump();
      expect(settings.playerInfoBarItems, isNot(contains('weight')));
      expect(settings.playerInfoBarItems, hasLength(5));
      expect(settings.playerShowWeight, isFalse);
      expect(index.settingsGet(AppSettings.kPlayerShowWeight), '0');
      expect(find.text('已选 5 / 6'), findsOneWidget);
      expect(
          find.byKey(const ValueKey('player-info-add-weight')), findsOneWidget);

      await tester.tap(find.descendant(
          of: find.byType(AlertDialog), matching: find.text('关闭')));
      await tester.pumpAndSettle();
      expect(find.text('已选 5 / 6 项'), findsOneWidget);
    });

    testWidgets('仅剩 1 项时禁用移除并提示；恢复默认始终恢复 5 项', (tester) async {
      final settings = AppSettings(index);
      // 模拟旧开关为关的迁移结果：4 项不含权重。
      settings.playerInfoBarItems = PlayerInfoFields.defaultWithoutWeightIds;
      final direct = DirectSourceManager()..settings = settings;
      await pumpAppearance(tester, settings: settings, direct: direct);
      expect(find.text('已选 4 / 6 项'), findsOneWidget);

      await tester.tap(find.text('播放页信息栏'));
      await tester.pumpAndSettle();
      expect(find.text('已选 4 / 6'), findsOneWidget);
      expect(find.text('至少保留 1 项'), findsNothing);

      // 逐项移除到只剩 1 项。
      for (final id in ['line', 'quality', 'format']) {
        await tester.tap(find.byKey(ValueKey('player-info-remove-$id')));
        await tester.pump();
      }
      expect(settings.playerInfoBarItems, ['sourceName']);
      expect(find.text('已选 1 / 6'), findsOneWidget);
      expect(find.text('至少保留 1 项'), findsOneWidget);
      expect(
        tester
            .widget<IconButton>(
                find.byKey(const ValueKey('player-info-remove-sourceName')))
            .onPressed,
        isNull,
      );

      // 恢复默认恢复含权重的 5 项（不受旧开关影响）。
      await tester.tap(find.descendant(
          of: find.byType(AlertDialog), matching: find.text('恢复默认')));
      await tester.pump();
      expect(settings.playerInfoBarItems, PlayerInfoFields.defaultIds);
      expect(settings.playerShowWeight, isTrue);
      expect(index.settingsGet(AppSettings.kPlayerShowWeight), '1');
      expect(find.text('已选 5 / 6'), findsOneWidget);
      expect(find.text('至少保留 1 项'), findsNothing);
    });

    testWidgets('拖动排序手柄调整字段顺序并持久化', (tester) async {
      final settings = AppSettings(index);
      final direct = DirectSourceManager()..settings = settings;
      await pumpAppearance(tester, settings: settings, direct: direct);

      await tester.tap(find.text('播放页信息栏'));
      await tester.pumpAndSettle();

      final handle = find.byKey(const ValueKey('player-info-drag-format'));
      final start = tester.getCenter(handle);
      final gesture = await tester.startGesture(start);
      await tester.pump(const Duration(milliseconds: 100));
      await gesture.moveBy(const Offset(0, 170));
      await tester.pump(const Duration(milliseconds: 100));
      await gesture.up();
      await tester.pumpAndSettle();

      expect(settings.playerInfoBarItems.first, 'sourceName');
      expect(settings.playerInfoBarItems.indexOf('format'), greaterThan(1));
      expect(settings.playerInfoBarItems, hasLength(5));
      expect(
        (jsonDecode(index.settingsGet(AppSettings.kPlayerInfoBarItems)!)
                as List)
            .cast<String>(),
        settings.playerInfoBarItems,
      );
    });
  });

  group('信息栏双击/长按动作', () {
    setUp(() {
      FlutterSecureStoragePlatform.instance =
          TestFlutterSecureStoragePlatform(<String, String>{});
    });

    Future<DirectSourceManager> openDirectForBar(String prefix) async {
      open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
      final dir = await Directory.systemTemp.createTemp(prefix);
      PathProviderPlatform.instance = _FakePathProvider(dir.path);
      final direct = DirectSourceManager();
      await direct.init();
      return direct;
    }

    Future<void> pumpActionBar(
      WidgetTester tester, {
      required NavigationProvider nav,
      required List<String> items,
      required PlayerInfoBarContext data,
      DirectSourceManager? direct,
      SettingsFocusController? focus,
    }) async {
      Widget app = MultiProvider(
        providers: [
          ChangeNotifierProvider<NavigationProvider>.value(value: nav),
          if (direct != null)
            ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
        ],
        child: MaterialApp(
          navigatorKey: appNavigatorKey,
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: PlayerInfoBar(
                  items: items,
                  data: data,
                  cs: Theme.of(context).colorScheme,
                ),
              ),
            ),
          ),
        ),
      );
      if (focus != null) {
        app = SettingsFocusScope(controller: focus, child: app);
      }
      await tester.pumpWidget(app);
      await tester.pump();
    }

    testWidgets('音质：单击即时 toast；双击进入设置并锚定音质', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final nav = NavigationProvider();
      final focus = SettingsFocusController();
      addTearDown(nav.dispose);
      addTearDown(focus.dispose);
      addTearDown(focus.clear);
      final token = find.byKey(const ValueKey('player-info-token-quality'));
      const toast = '当前歌曲的音质为 192k';
      await pumpActionBar(
        tester,
        nav: nav,
        focus: focus,
        items: const ['quality'],
        data: _ctx(
          _song(),
          transcode: PlaybackTranscodeSnapshot.transcoding(
              bitrate: 192, loudnorm: 'off'),
        ),
      );

      // 单击即时弹 toast，不等待双击时限，也不切页。
      await tester.tap(token);
      await tester.pump();
      expect(find.text(toast), findsOneWidget);
      expect(nav.contentRoutes, isEmpty);
      expect(focus.pending.value, isNull);
      await tester.pump(const Duration(seconds: 3));
      expect(nav.contentRoutes, isEmpty);

      // 手动双击：第一次点击先弹 toast，时限内第二次点击触发设置定位。
      await tester.tap(token);
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tap(token);
      await tester.pump();
      final route = nav.contentTop;
      expect(route, isA<SettingsRoute>());
      expect((route as SettingsRoute).item, SettingsItem.network);
      expect(
        focus.pending.value,
        settingsAnchorId(SettingsItem.network, '音质'),
      );
      await tester.pump(const Duration(seconds: 3));
      focus.clear();
    });

    testWidgets('间隔超过双击时限的两次单击只弹 toast，不跳转', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final nav = NavigationProvider();
      final focus = SettingsFocusController();
      addTearDown(nav.dispose);
      addTearDown(focus.dispose);
      addTearDown(focus.clear);
      await pumpActionBar(
        tester,
        nav: nav,
        focus: focus,
        items: const ['quality'],
        data: _ctx(
          _song(),
          transcode: PlaybackTranscodeSnapshot.transcoding(
              bitrate: 192, loudnorm: 'off'),
        ),
      );
      final token = find.byKey(const ValueKey('player-info-token-quality'));
      await tester.tap(token);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(token);
      await tester.pump();
      expect(nav.contentRoutes, isEmpty);
      expect(focus.pending.value, isNull);
      expect(find.text('当前歌曲的音质为 192k'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('音质：同分区设置已在栈顶时从播放页双击仍会切回设置', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final nav = NavigationProvider()
        ..openSettings(SettingsItem.network)
        ..openPlayer();
      final focus = SettingsFocusController();
      addTearDown(nav.dispose);
      addTearDown(focus.dispose);
      addTearDown(focus.clear);
      await pumpActionBar(
        tester,
        nav: nav,
        focus: focus,
        items: const ['quality'],
        data: _ctx(
          _song(),
          transcode: PlaybackTranscodeSnapshot.transcoding(
              bitrate: 192, loudnorm: 'off'),
        ),
      );
      expect(nav.playerView, isTrue);
      var notified = 0;
      nav.addListener(() => notified++);
      final token = find.byKey(const ValueKey('player-info-token-quality'));
      await tester.tap(token);
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tap(token);
      await tester.pump();
      expect(nav.playerView, isFalse);
      expect(notified, greaterThan(0));
      expect(
        focus.pending.value,
        settingsAnchorId(SettingsItem.network, '音质'),
      );
      await tester.pump(const Duration(seconds: 3));
      focus.clear();
    });

    testWidgets('音质：长按直接进设置且不先弹 toast', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final nav = NavigationProvider();
      final focus = SettingsFocusController();
      addTearDown(nav.dispose);
      addTearDown(focus.dispose);
      addTearDown(focus.clear);
      await pumpActionBar(
        tester,
        nav: nav,
        focus: focus,
        items: const ['quality'],
        data: _ctx(
          _song(),
          transcode: PlaybackTranscodeSnapshot.transcoding(
              bitrate: 192, loudnorm: 'off'),
        ),
      );

      await tester
          .longPress(find.byKey(const ValueKey('player-info-token-quality')));
      await tester.pump();
      expect(nav.contentTop, isA<SettingsRoute>());
      expect((nav.contentTop as SettingsRoute).item, SettingsItem.network);
      expect(
        focus.pending.value,
        settingsAnchorId(SettingsItem.network, '音质'),
      );
      expect(find.text('当前歌曲的音质为 192k'), findsNothing);
      focus.clear();
    });

    testWidgets('队列位置：长按打开播放队列', (tester) async {
      final nav = NavigationProvider();
      addTearDown(nav.dispose);
      await pumpActionBar(
        tester,
        nav: nav,
        items: const ['queuePosition'],
        data: _ctx(_song(), queueIndex: 0, queueLength: 2),
      );
      expect(nav.queueOpen, isFalse);
      await tester
          .longPress(find.byKey(const ValueKey('player-info-token-queuePosition')));
      await tester.pump();
      expect(nav.queueOpen, isTrue);
    });

    testWidgets('播放源未配置时双击/长按不跳转，单击 toast 保留', (tester) async {
      final nav = NavigationProvider();
      addTearDown(nav.dispose);
      await pumpActionBar(
        tester,
        nav: nav,
        items: const ['sourceName'],
        data: _ctx(_song(), sourceName: '未配置源'),
      );
      final token = find.byKey(const ValueKey('player-info-token-sourceName'));
      await tester.longPress(token);
      await tester.pump();
      expect(nav.contentRoutes, isEmpty);
      await tester.tap(token);
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tap(token);
      await tester.pump();
      expect(nav.contentRoutes, isEmpty);
      expect(find.text('当前歌曲的播放源为 未配置源'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('播放源：长按进入该源详情页（普通内容栈，离开播放页）', (tester) async {
      late final DirectSourceManager direct;
      late final Directory musicDir;
      await tester.runAsync(() async {
        direct = await openDirectForBar('selfmusic_bar_src_');
        musicDir = Directory.systemTemp.createTempSync('selfmusic_bar_src_audio_');
        await direct.addLocal(name: '导航源', path: musicDir.path);
      });
      addTearDown(() {
        direct.dispose();
        try {
          musicDir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final sourceKey = direct.sources.single.key;
      final song = Song(
        id: 2,
        sourceKey: sourceKey,
        title: '本地曲',
        source: 'local',
        sourceRef: 'a.flac',
        fileSize: 1,
      );
      final nav = NavigationProvider();
      addTearDown(nav.dispose);
      nav.openPlayer();
      await pumpActionBar(
        tester,
        nav: nav,
        direct: direct,
        items: const ['sourceName'],
        data: _ctx(song, sourceName: '导航源'),
      );
      await tester
          .longPress(find.byKey(const ValueKey('player-info-token-sourceName')));
      await tester.pump();
      expect(nav.playerView, isFalse);
      final top = nav.contentTop;
      expect(top, isA<SourceBrowseRoute>());
      expect((top as SourceBrowseRoute).sourceKey, sourceKey);
      expect(top.dir, '');
    });

    testWidgets('线路：长按弹出独立线路菜单并切到主用', (tester) async {
      late final DirectSourceManager direct;
      late final Directory musicDir;
      await tester.runAsync(() async {
        direct = await openDirectForBar('selfmusic_bar_line_');
        musicDir = Directory.systemTemp.createTempSync('selfmusic_bar_line_audio_');
        await direct.addLocal(name: '线路源', path: musicDir.path);
        final sourceKey = direct.sources.single.key;
        final row = direct.index.getSource(sourceKey)!;
        final cfg = jsonDecode(row.config) as Map<String, dynamic>;
        cfg['fallbacks'] = [
          {
            'kind': 'webdav',
            'baseUrl': 'https://fb.example.com',
            'username': 'u',
          }
        ];
        await direct.index.upsertSource(
            sourceKey, row.kind, row.name, jsonEncode(cfg));
      });
      addTearDown(() {
        direct.dispose();
        try {
          musicDir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final sourceKey = direct.sources.single.key;
      expect(direct.fallbackCountOf(sourceKey), 1);
      final song = Song(
        id: 3,
        sourceKey: sourceKey,
        title: '线路曲',
        source: 'local',
        sourceRef: 'a.flac',
        fileSize: 1,
      );
      final nav = NavigationProvider();
      addTearDown(nav.dispose);
      await pumpActionBar(
        tester,
        nav: nav,
        direct: direct,
        items: const ['line'],
        data: _ctx(song, sourceName: '线路源', hasFallbackLine: true),
      );

      await tester
          .longPress(find.byKey(const ValueKey('player-info-token-line')));
      await tester.pumpAndSettle();
      expect(find.textContaining('线路：自动'), findsOneWidget);
      expect(find.textContaining('线路：主用'), findsOneWidget);
      expect(find.textContaining('线路：备用1'), findsOneWidget);
      expect(find.textContaining('线路：备用2'), findsNothing);
      await tester.tap(find.textContaining('线路：主用'));
      await tester.pumpAndSettle();
      expect(direct.linePrefOf(sourceKey), SourceLine.primary);
      expect(nav.contentRoutes, isEmpty);
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('专辑：长按进入专辑详情，播放页入口进临时覆盖层', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      late final DirectSourceManager direct;
      await tester.runAsync(() async {
        direct = await openDirectForBar('selfmusic_bar_album_');
      });
      addTearDown(direct.dispose);
      final nav = NavigationProvider();
      addTearDown(nav.dispose);
      await pumpActionBar(
        tester,
        nav: nav,
        direct: direct,
        items: const ['album'],
        data: _ctx(_song()),
      );
      await tester
          .longPress(find.byKey(const ValueKey('player-info-token-album')));
      await tester.pumpAndSettle();
      expect(nav.contentTop, isA<AlbumDetailRoute>());
      expect((nav.contentTop as AlbumDetailRoute).album.album, '测试专辑');
      expect(nav.playerView, isFalse);
      expect(nav.isPlayerDetail(nav.contentRoutes.length - 1), isTrue);
    });

    testWidgets('设置页预览关闭动作：双击/长按不跳转，单击仍 toast', (tester) async {
      final nav = NavigationProvider();
      addTearDown(nav.dispose);
      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<NavigationProvider>.value(value: nav),
        ],
        child: MaterialApp(
          navigatorKey: appNavigatorKey,
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: PlayerInfoBar(
                  items: const ['quality'],
                  data: _ctx(
                    _song(),
                    transcode: PlaybackTranscodeSnapshot.transcoding(
                        bitrate: 192, loudnorm: 'off'),
                  ),
                  cs: Theme.of(context).colorScheme,
                  enableActions: false,
                ),
              ),
            ),
          ),
        ),
      ));
      final token = find.byKey(const ValueKey('player-info-token-quality'));
      await tester.longPress(token);
      await tester.pump();
      expect(nav.contentRoutes, isEmpty);
      await tester.tap(token);
      await tester.pump();
      expect(find.text('当前歌曲的音质为 192k'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
    });
  });
}
