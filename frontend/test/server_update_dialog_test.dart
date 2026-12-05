import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/services/server_update_service.dart';
import 'package:selfmusic/services/update_service.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/widgets/server_update_dialog.dart';

class _NoNotesService extends UpdateService {
  @override
  Future<ReleaseInfo?> fetchByVersion(
          UpdateSource source, String version) async =>
      null;
}

void main() {
  testWidgets('窄屏服务端版本弹窗渲染且不溢出', (tester) async {
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.build().themeData,
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: TextButton(
              onPressed: () => showServerUpdateDialog(
                context,
                serverVersion: '1.1.0',
                source: UpdateSource.gitea,
                imageSource: ServerImageSource.gitea,
                initialLatest: ServerImageRelease(
                  version: '1.2.0',
                  source: ServerImageSource.gitea,
                  releasedAt: DateTime.utc(2026, 12, 5),
                  latestAligned: true,
                  latestVersion: '1.2.0',
                ),
                releaseService: _NoNotesService(),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('服务端版本'), findsOneWidget);
    expect(find.text('发现新版本 1.2.0'), findsOneWidget);
    expect(find.text('Gitea 最新'), findsOneWidget);
    expect(find.text('关闭'), findsOneWidget);
    expect(find.text('打开发布页'), findsOneWidget);
    expect(tester.takeException(), isNull, reason: '窄屏不应溢出');

    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
  });
}
