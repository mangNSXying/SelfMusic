import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/data/sources/scan_worker.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/providers/library_provider.dart';
import 'package:selfmusic/providers/navigation_provider.dart';
import 'package:selfmusic/providers/player_provider.dart';
import 'package:selfmusic/screens/sources/source_browse_view.dart';
import 'package:selfmusic/theme/app_theme.dart';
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

/// 扫描由测试手动推进：`scanSource` 挂起，进度由 [progress] 推入。
class _ManualScanManager extends DirectSourceManager {
  final progress = StreamController<ScanProgress>.broadcast();
  final done = Completer<ScanSummary>();

  @override
  Stream<ScanProgress> get scanProgressStream => progress.stream;

  @override
  Future<ScanSummary> scanSource(String key) => done.future;
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump();
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
  }
  await tester.pump();
}

void main() {
  setUpAll(() {
    if (!Platform.isLinux) return;
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
  });

  setUp(() {
    FlutterSecureStoragePlatform.instance =
        TestFlutterSecureStoragePlatform(<String, String>{});
  });

  testWidgets('扫描进度以标题栏背景呈现，扫完恢复', (tester) async {
    late final Directory root;
    late final _ManualScanManager direct;
    late final String sourceKey;

    await tester.runAsync(() async {
      root = await Directory.systemTemp.createTemp('selfmusic_scan_fill_');
      PathProviderPlatform.instance = _FakePathProvider(root.path);
      direct = _ManualScanManager();
      await direct.init();
      final musicDir = Directory('${root.path}/music')..createSync();
      await direct.addLocal(name: '测试源', path: musicDir.path);
      sourceKey = direct.sources.single.key;
    });

    final nav = NavigationProvider();
    final lib = LibraryProvider()..attachDirectManager(direct);
    addTearDown(() {
      nav.dispose();
      lib.dispose();
      direct.progress.close();
      direct.dispose();
      root.deleteSync(recursive: true);
    });

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
          ChangeNotifierProvider<LibraryProvider>.value(value: lib),
          ChangeNotifierProvider<PlayerProvider>(
              create: (_) => PlayerProvider()),
          ChangeNotifierProvider<NavigationProvider>.value(value: nav),
        ],
        child: MaterialApp(
          theme: AppTheme.build().themeData,
          home: Scaffold(body: SourceBrowseView(sourceKey: sourceKey)),
        ),
      ),
    );
    // 首帧的 post-frame 回调触发自动扫描；再 pump 一帧让 _scanning 生效。
    await tester.pump();
    await tester.pump();

    // 旧的独立进度条已移除。
    expect(find.byType(LinearProgressIndicator), findsNothing);
    // 枚举阶段（还没有进度）是扫光。
    expect(find.byKey(const ValueKey('scan-progress-sweep')), findsOneWidget);
    expect(find.byKey(const ValueKey('scan-progress-fill')), findsNothing);

    // 探测阶段有比例：浅色从左铺到 progress 的比例。
    direct.progress.add(const ScanProgress(listing: false, done: 3, total: 10));
    await tester.pump();

    final fill = find.byKey(const ValueKey('scan-progress-fill'));
    expect(fill, findsOneWidget);
    expect(find.byKey(const ValueKey('scan-progress-sweep')), findsNothing);
    final frac = tester.widget<FractionallySizedBox>(
      find.descendant(of: fill, matching: find.byType(FractionallySizedBox)),
    );
    expect(frac.widthFactor, closeTo(0.3, 1e-6));
    // 填充的底边必须正好落在那条 1px 分隔线上。
    final divider = find.byType(Divider).first;
    expect(tester.widget<Divider>(divider).height, 1);
    expect(tester.getRect(fill).bottom, tester.getRect(divider).bottom);

    // 扫描完成：填充消失，标题栏恢复原底色。
    direct.done.complete(const ScanSummary(added: 0, updated: 0, total: 0));
    await _settle(tester);

    expect(find.byKey(const ValueKey('scan-progress-fill')), findsNothing);
    expect(find.byKey(const ValueKey('scan-progress-sweep')), findsNothing);
  });
}
