import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/services/online_meta/online_meta_models.dart';
import 'package:selfmusic/services/online_meta/online_meta_service.dart';
import 'package:selfmusic/widgets/online_meta_dialog.dart';
import 'package:sqlite3/open.dart';

ffi.DynamicLibrary _openSqlite() {
  try {
    return ffi.DynamicLibrary.open('libsqlite3.so');
  } on ArgumentError {
    return ffi.DynamicLibrary.open('libsqlite3.so.0');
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

/// 1×1 透明 PNG：字节可被 Image.memory 解码，避免测试引入真实网络图。
const List<int> _k1x1Png = [
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  0x00,
  0x00,
  0x00,
  0x0D,
  0x49,
  0x48,
  0x44,
  0x52,
  0x00,
  0x00,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x01,
  0x08,
  0x06,
  0x00,
  0x00,
  0x00,
  0x1F,
  0x15,
  0xC4,
  0x89,
  0x00,
  0x00,
  0x00,
  0x0A,
  0x49,
  0x44,
  0x41,
  0x54,
  0x78,
  0x9C,
  0x63,
  0x00,
  0x01,
  0x00,
  0x00,
  0x05,
  0x00,
  0x01,
  0x0D,
  0x0A,
  0x2D,
  0xB4,
  0x00,
  0x00,
  0x00,
  0x00,
  0x49,
  0x45,
  0x4E,
  0x44,
  0xAE,
  0x42,
  0x60,
  0x82,
];

Song _song() => Song(
      id: 1,
      sourceKey: 'server',
      title: '测试歌曲',
      artist: '测试歌手',
      albumName: '测试专辑',
      duration: 200,
      source: 'server',
      sourceRef: 'music/test.flac',
      fileSize: 1024,
    );

OnlineLyricCandidate _lyricCand(String source, String id, String name,
        {String? plain}) =>
    OnlineLyricCandidate(
      onlineId: id,
      source: source,
      trackName: name,
      artistName: '候选歌手',
      albumName: '候选专辑',
      durationSec: 200,
      plainLyrics: plain,
      matchWeight: 0.9,
    );

/// 可控的在线服务替身：按当前设置返回不同来源的候选，并记录调用次数。
class _FakeMetaService extends OnlineMetaService {
  _FakeMetaService({required super.index, required super.settings});

  final List<OnlineMetaLyricSource> lyricSearchSources = [];
  final List<OnlineMetaCoverSource> coverSearchSources = [];
  int ensureCalls = 0;
  int mbFetchCalls = 0;
  int trackFetchCalls = 0;
  Completer<void>? lrclibGate;
  Completer<void>? qqGate;
  Completer<void>? ensureGate;

  @override
  Future<List<OnlineLyricCandidate>> searchLyrics(
    Song song, {
    String? titleOverride,
    String? artistOverride,
    String? albumOverride,
  }) async {
    final src = settings.onlineMetaLyricSource;
    lyricSearchSources.add(src);
    switch (src) {
      case OnlineMetaLyricSource.lrclib:
        if (lrclibGate != null) await lrclibGate!.future;
        return [
          _lyricCand(OnlineMetaSource.lrclib, 'lr-1', 'LRCLIB候选',
              plain: 'LRCLIB自带正文'),
          _lyricCand(OnlineMetaSource.lrclib, 'lr-2', 'LRCLIB候选2'),
        ];
      case OnlineMetaLyricSource.qq:
        if (qqGate != null) await qqGate!.future;
        return [_lyricCand(OnlineMetaSource.qq, 'qq-1', 'QQ候选')];
      case OnlineMetaLyricSource.netease:
        return [_lyricCand(OnlineMetaSource.netease, 'ne-1', '网易候选')];
    }
  }

  @override
  Future<OnlineLyricCandidate> ensureLyrics(OnlineLyricCandidate c) async {
    ensureCalls++;
    if (ensureGate != null) await ensureGate!.future;
    return c.withLyrics(plainLyrics: '来自${c.source}的正文：${c.trackName}');
  }

  @override
  Future<List<MbRecordingCandidate>> searchRecordings(
    Song song, {
    String? titleOverride,
    String? artistOverride,
  }) async {
    coverSearchSources.add(OnlineMetaCoverSource.mbCaa);
    return [
      const MbRecordingCandidate(
        recordingId: 'rec-1',
        title: 'MB录音',
        artist: 'MB歌手',
        releaseId: 'rel-1',
        releaseTitle: 'MB专辑',
        matchWeight: 0.9,
      ),
    ];
  }

  @override
  Future<OnlineCoverCandidate?> fetchCover(MbRecordingCandidate rec) async {
    mbFetchCalls++;
    return OnlineCoverCandidate(
      releaseMbid: rec.releaseId,
      label: 'MB封面',
      bytes: _k1x1Png,
      matchWeight: rec.matchWeight,
    );
  }

  @override
  Future<List<OnlineLyricCandidate>> searchCoverTracks(
    Song song, {
    String? titleOverride,
    String? artistOverride,
    String? albumOverride,
  }) async {
    final src = settings.onlineMetaCoverSource;
    coverSearchSources.add(src);
    final source = src == OnlineMetaCoverSource.qq
        ? OnlineMetaSource.qq
        : OnlineMetaSource.netease;
    return [
      OnlineLyricCandidate(
        onlineId: 'cover-1',
        source: source,
        trackName: '$source封面曲',
        artistName: '封面歌手',
        albumName: '封面专辑',
        durationSec: 200,
        matchWeight: 0.88,
      ),
    ];
  }

  @override
  Future<OnlineCoverCandidate?> fetchTrackCover(
      OnlineLyricCandidate candidate) async {
    trackFetchCalls++;
    return OnlineCoverCandidate(
      releaseMbid: candidate.onlineId,
      label: '曲目封面',
      bytes: _k1x1Png,
      matchWeight: candidate.matchWeight,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late LocalIndex index;
  late AppSettings settings;
  late DirectSourceManager direct;

  setUp(() async {
    open.overrideFor(OperatingSystem.linux, () => _openSqlite());
    dir = await Directory.systemTemp.createTemp('selfmusic_onlinemeta_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    index = LocalIndex();
    await index.open();
    settings = AppSettings(index);
    direct = DirectSourceManager()..settings = settings;
  });

  tearDown(() {
    direct.dispose();
    index.close();
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<_FakeMetaService> pumpDialog(
    WidgetTester tester, {
    Size size = const Size(1280, 720),
    int initialTab = 0,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final svc = _FakeMetaService(index: index, settings: settings);
    await tester.pumpWidget(
      ChangeNotifierProvider<DirectSourceManager>.value(
        value: direct,
        child: MaterialApp(
          home: Scaffold(
            body: OnlineMetaDialog(
              song: _song(),
              initialTab: initialTab,
              service: svc,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pumpAndSettle();
    return svc;
  }

  testWidgets('宽屏左列表右预览：去掉行尾预览按钮，底部动作条仍在右下', (tester) async {
    final svc = await pumpDialog(tester);

    expect(find.text('在线获取元数据'), findsOneWidget);
    expect(find.text('预览'), findsOneWidget);
    expect(find.textContaining('LRCLIB自带正文'), findsOneWidget);
    expect(find.byTooltip('查看歌词详情'), findsNothing,
        reason: '宽屏由右栏承担预览，左栏不再出现行尾查看按钮');
    expect(svc.lyricSearchSources, [OnlineMetaLyricSource.lrclib]);
    expect(find.byType(TextField), findsNWidgets(3), reason: '标题/歌手/专辑各占一行搜索框');
    expect(find.textContaining('无自动串源'), findsNothing,
        reason: '搜索区不再显示来源/保存说明文字');
    expect(find.textContaining('仅应用缓存'), findsNothing);

    // 预览在左栏（以「重搜」按钮右沿为界）右侧。
    final previewLeft = tester.getTopLeft(find.text('预览')).dx;
    final leftRight = tester.getTopRight(find.text('重搜')).dx;
    expect(previewLeft, greaterThan(leftRight));

    // 保存/关闭仍在弹窗底部右侧。
    final save = find.widgetWithText(FilledButton, '保存歌词');
    final close = find.widgetWithText(TextButton, '关闭');
    expect(save, findsOneWidget);
    expect(close, findsOneWidget);
    expect(
      tester.getTopLeft(save).dy,
      greaterThan(tester.getBottomLeft(find.text('预览')).dy),
    );
    expect(tester.getTopLeft(close).dy, tester.getTopLeft(save).dy);
    expect(tester.getTopRight(close).dx,
        lessThanOrEqualTo(tester.getTopLeft(save).dx));
    expect(tester.takeException(), isNull);

    // 标签页：右栏预览将回填的标签，保存按钮切到「保存标签」。
    await tester.tap(find.text('标签'));
    await tester.pumpAndSettle();
    expect(find.text('保存标签'), findsOneWidget);
    expect(find.textContaining('以下标签将由底部「保存标签」回填'), findsOneWidget);
    expect(find.text('LRCLIB候选'), findsOneWidget);
    expect(find.byTooltip('查看标签详情'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('常见宽屏尺寸不溢出：分栏与底部动作条始终可见', (tester) async {
    for (final size in const [
      Size(1024, 680),
      Size(1280, 720),
      Size(1366, 768),
      Size(1920, 1080),
    ]) {
      await pumpDialog(tester, size: size);
      expect(tester.takeException(), isNull, reason: '$size 不应溢出');
      expect(find.text('预览'), findsOneWidget, reason: '$size 应走左右分栏');
      expect(tester.widget<AlertDialog>(find.byType(AlertDialog)).scrollable,
          isFalse,
          reason: '$size 显式关闭 AlertDialog 外层滚动，避免 HarmonyOS 默认整窗滚动');
      expect(find.widgetWithText(FilledButton, '保存歌词'), findsOneWidget,
          reason: '$size 底部保存按钮应可见');
      expect(tester.getBottomLeft(find.widgetWithText(FilledButton, '保存歌词')).dy,
          lessThanOrEqualTo(size.height),
          reason: '$size 保存按钮应在视口内');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });

  testWidgets('窄屏保持单列并保留行尾查看按钮，不堆叠预览', (tester) async {
    await pumpDialog(tester, size: const Size(800, 900));

    expect(find.text('预览'), findsNothing);
    expect(find.byTooltip('查看歌词详情'), findsNWidgets(2));
    expect(find.text('歌词源：LRCLIB'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '保存歌词'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('右栏跟随选中候选：缺正文时懒取一次，加载中禁用保存，切回已取候选不再请求', (tester) async {
    final svc = await pumpDialog(tester);
    expect(find.textContaining('LRCLIB自带正文'), findsOneWidget);
    expect(svc.ensureCalls, 0, reason: 'LRCLIB 搜索已自带正文，不该再取');

    svc.ensureGate = Completer<void>();
    await tester.tap(find.text('LRCLIB候选2 — 候选歌手'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(svc.ensureCalls, 1);
    final save = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '加载中…'),
    );
    expect(save.onPressed, isNull, reason: '右栏还在取正文时保存按钮禁用');
    expect(find.byType(CircularProgressIndicator), findsWidgets);

    svc.ensureGate!.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('来自LRCLIB的正文：LRCLIB候选2'), findsOneWidget);
    expect(find.textContaining('LRCLIB自带正文'), findsNothing);
    final ready = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '保存歌词'),
    );
    expect(ready.onPressed, isNotNull);
    expect(svc.ensureCalls, 1, reason: '取到的正文回填候选，保存直接复用同一份');

    // 切回第一个候选：已自带正文，预览立即变且不新增请求。
    await tester.tap(find.text('LRCLIB候选 — 候选歌手'));
    await tester.pumpAndSettle();
    expect(find.textContaining('LRCLIB自带正文'), findsOneWidget);
    expect(svc.ensureCalls, 1);
  });

  testWidgets('歌词页切源：写回设置并记住，只重搜歌词且右栏换成新来源正文', (tester) async {
    final svc = await pumpDialog(tester);
    expect(find.text('歌词源：LRCLIB'), findsOneWidget);
    expect(find.textContaining('LRCLIB自带正文'), findsOneWidget);

    await tester.tap(find.text('歌词源：LRCLIB'));
    await tester.pumpAndSettle();
    expect(find.text('歌词来源'), findsOneWidget);
    await tester.tap(find.text('QQ音乐'));
    await tester.pumpAndSettle();

    expect(settings.onlineMetaLyricSource, OnlineMetaLyricSource.qq);
    expect(AppSettings(index).onlineMetaLyricSource, OnlineMetaLyricSource.qq,
        reason: '关闭后重新读取设置仍是新来源');
    expect(settings.onlineMetaCoverSource, OnlineMetaCoverSource.mbCaa,
        reason: '切歌词源不应动封面源');
    expect(svc.lyricSearchSources,
        [OnlineMetaLyricSource.lrclib, OnlineMetaLyricSource.qq]);
    expect(find.text('歌词源：QQ音乐'), findsOneWidget);
    expect(find.textContaining('来自QQ音乐的正文：QQ候选'), findsOneWidget);
    expect(find.textContaining('LRCLIB自带正文'), findsNothing);
    expect(svc.ensureCalls, 1, reason: 'QQ 候选正文只懒取一次，预览与保存共用');
    expect(tester.takeException(), isNull);
  });

  testWidgets('旧来源搜索晚到不覆盖新来源（切源代次保护）', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final svc = _FakeMetaService(index: index, settings: settings)
      ..lrclibGate = Completer<void>();
    await tester.pumpWidget(
      ChangeNotifierProvider<DirectSourceManager>.value(
        value: direct,
        child: MaterialApp(
          home: Scaffold(
            body: OnlineMetaDialog(song: _song(), service: svc),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 首次 LRCLIB 搜索还挂着，直接切到 QQ。
    await tester.tap(find.text('歌词源：LRCLIB'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('QQ音乐'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.textContaining('来自QQ音乐的正文：QQ候选'), findsOneWidget);

    // 旧 LRCLIB 请求这时才返回：必须被丢弃。
    svc.lrclibGate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('歌词源：QQ音乐'), findsOneWidget);
    expect(find.textContaining('来自QQ音乐的正文：QQ候选'), findsOneWidget);
    expect(find.text('LRCLIB候选'), findsNothing);
    expect(find.textContaining('LRCLIB自带正文'), findsNothing);
    expect(svc.lyricSearchSources,
        [OnlineMetaLyricSource.lrclib, OnlineMetaLyricSource.qq]);
    expect(settings.onlineMetaLyricSource, OnlineMetaLyricSource.qq);
  });

  testWidgets('封面页切源：记住封面源，MB 与 QQ 曲目各自取图并更新右栏', (tester) async {
    settings.onlineMetaCoverSource = OnlineMetaCoverSource.mbCaa;
    final svc = await pumpDialog(tester, initialTab: 1);

    expect(find.text('封面源：MB→CAA'), findsOneWidget);
    expect(find.text('来源 MB→CAA'), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);
    expect(svc.mbFetchCalls, 1);
    expect(find.byTooltip('查看封面详情'), findsNothing);

    await tester.tap(find.text('封面源：MB→CAA'));
    await tester.pumpAndSettle();
    expect(find.text('封面来源'), findsOneWidget);
    await tester.tap(find.text('QQ音乐'));
    await tester.pumpAndSettle();

    expect(settings.onlineMetaCoverSource, OnlineMetaCoverSource.qq);
    expect(AppSettings(index).onlineMetaCoverSource, OnlineMetaCoverSource.qq);
    expect(settings.onlineMetaLyricSource, OnlineMetaLyricSource.lrclib,
        reason: '切封面源不应动歌词源');
    expect(svc.coverSearchSources,
        [OnlineMetaCoverSource.mbCaa, OnlineMetaCoverSource.qq]);
    expect(find.text('封面源：QQ音乐'), findsOneWidget);
    expect(find.text('来源 QQ音乐'), findsOneWidget);
    expect(find.text('QQ音乐封面曲 — 封面歌手'), findsWidgets);
    expect(find.byType(Image), findsOneWidget);
    expect(svc.trackFetchCalls, 1);
    expect(tester.takeException(), isNull);
  });
}
