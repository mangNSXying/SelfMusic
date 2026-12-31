import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/platform/android_file_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.shamiko.selfmusic/file');
  final calls = <MethodCall>[];

  void mockChannel(Future<Object?>? Function(MethodCall call) handler) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, handler);
  }

  setUp(calls.clear);

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('方法名与参数透传：suggestedName/sourcePath/mimeType', () async {
    mockChannel((call) async {
      calls.add(call);
      return 'content://com.android.providers.downloads.documents/document/1';
    });

    final saved = await AndroidFileBridge.saveFile(
      suggestedName: 'selfmusic_logs_20261231_000000.txt',
      sourcePath: '/cache/selfmusic_logs/a.txt',
      mimeType: 'text/plain',
    );

    expect(saved, contains('content://'));
    expect(calls.single.method, 'saveFile');
    expect(calls.single.arguments, <String, Object?>{
      'suggestedName': 'selfmusic_logs_20261231_000000.txt',
      'sourcePath': '/cache/selfmusic_logs/a.txt',
      'mimeType': 'text/plain',
    });
  });

  test('取消返回 null', () async {
    mockChannel((call) async => null);

    expect(
      await AndroidFileBridge.saveFile(
        suggestedName: 'logs.txt',
        sourcePath: '/cache/logs.txt',
      ),
      isNull,
    );
  });

  test('原生错误向上抛 PlatformException，由调用方记录并提示', () async {
    mockChannel((call) async {
      throw PlatformException(
          code: 'WRITE_FAILED', message: 'permission denied');
    });

    await expectLater(
      AndroidFileBridge.saveFile(
        suggestedName: 'logs.txt',
        sourcePath: '/cache/logs.txt',
      ),
      throwsA(isA<PlatformException>()),
    );
  });
}
