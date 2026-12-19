import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/local/sync_event_types.dart';
import 'package:selfmusic/services/api_client.dart';
import 'package:selfmusic/services/sync_engine.dart';
import 'package:sqlite3/open.dart';

/// 退出前补推（睡眠定时「播放结束退出软件」/ 侧栏退出 / 通知栏退出共用）。
///
/// `PlayerProvider.shutdown()` 只把最终断点与播放时长写进本机 outbox，退进程会
/// 连同 2s tick 一起带走：不在这里补推一轮，最后一段进度要等下次启动才回传。
/// 收口必须 push-only（pull 的快照回调会去动已 teardown 的播放器）、必须有超时
/// （服务端不可达时用户要的是退出）、且收口后不得再有自动轮偷偷起网络请求。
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

class _ExitApi extends ApiClient {
  int pushes = 0;
  int pulls = 0;

  /// 挂起 push/send，用来观察超时与「一条也推不出去」的收口。
  Completer<void>? pushGate;
  bool failPush = false;

  /// 收到的 event_uuid（断言最终事件真的发出去了）。
  final sentTypes = <String>[];

  @override
  String get baseUrl => 'https://sync.example';
  @override
  Future<String?> getClientId() async => 'test-client';
  @override
  Future<Map<String, dynamic>?> syncPush(
      String clientId, List<Map<String, dynamic>> events) async {
    pushes++;
    final gate = pushGate;
    if (gate != null) await gate.future;
    if (failPush) throw Exception('boom');
    for (final e in events) {
      final t = e['type'];
      if (t is String) sentTypes.add(t);
    }
    return {
      'applied': [
        for (final e in events)
          if (e['event_uuid'] is String) e['event_uuid'] as String
      ],
      'duplicates': [],
    };
  }

  @override
  Future<Map<String, dynamic>?> syncPull(
      int cursor,
      {Map<String, int>? historyRevs,
      bool settingsDelta = false,
      bool settingsFull = false}) async {
    pulls++;
    return {'cursor': cursor + 1, 'has_more': false, 'songs': []};
  }
}

void main() {
  late LocalIndex index;
  late Directory tmp;
  late SyncEngine engine;
  late _ExitApi api;
  late Duration savedTick;

  setUp(() async {
    open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
    tmp = await Directory.systemTemp.createTemp('selfmusic_exitflush_');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    index = LocalIndex();
    await index.open();
    api = _ExitApi();
    engine = SyncEngine(api: api, index: index, settings: AppSettings(index));
    savedTick = SyncEngine.tickFast;
    SyncEngine.tickFast = const Duration(seconds: 30);
  });

  tearDown(() async {
    engine.stop();
    SyncEngine.tickFast = savedTick;
    try {
      await engine.syncNow(force: true);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    } catch (_) {}
    index.close();
    try {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    } catch (_) {
      // Windows 上 sqlite 句柄释放滞后：临时目录清不掉不影响断言。
    }
  });

  test('退出前把 shutdown 落的断点/播放时长推完，且只推不拉', () async {
    engine.start();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await index.enqueueOutbox(SyncEventTypes.breakpointSet, {
      'playlist_uuid': 'p1',
      'source': 'webdav',
      'source_ref': 'a.mp3',
      'position_ms': 12345,
    });
    await index.enqueueOutbox(SyncEventTypes.songState, {
      'source': 'webdav',
      'source_ref': 'a.mp3',
      'play_sec': 90,
    });

    final pullsBefore = api.pulls;
    await engine.syncBeforeExit();

    expect(await index.pendingOutboxCount(), 0,
        reason: '退出前必须把最终断点/播放时长推走，否则要等下次启动');
    expect(api.sentTypes,
        containsAll([SyncEventTypes.breakpointSet, SyncEventTypes.songState]));
    expect(api.pulls, pullsBefore,
        reason: '收口只推不拉：pull 的回调会去动已 teardown 的播放器');
    expect(engine.isPolling, isFalse, reason: '收口后定时器必须停');
  });

  test('收口后不再发起任何同步（迟到的 tick/poke 不得再起网络请求）', () async {
    engine.start();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await engine.syncBeforeExit();

    final pushesBefore = api.pushes;
    final pullsBefore = api.pulls;
    engine.poke();
    engine.resume();
    await engine.syncNow(force: true);
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(api.pushes, pushesBefore, reason: '收口后 syncNow 必须空操作');
    expect(api.pulls, pullsBefore, reason: '收口后不该再拉取');
  });

  test('服务端不可达：超时封顶后正常返回，不抛给退出路径', () async {
    final gate = Completer<void>();
    api.pushGate = gate;
    await index.enqueueOutbox(SyncEventTypes.songState, {
      'source': 'webdav',
      'source_ref': 'a.mp3',
      'play_sec': 30,
    });

    final sw = Stopwatch()..start();
    await engine.syncBeforeExit(timeout: const Duration(milliseconds: 300));
    sw.stop();
    gate.complete();

    expect(sw.elapsed, lessThan(const Duration(seconds: 2)),
        reason: '服务端不可达时必须按时退出，不能挂住用户');
    expect(await index.pendingOutboxCount(), 1,
        reason: '推不出去的事件留在本机，下次启动补推');
  });

  test('同步开关关闭 / 未配对：直接跳过，不发请求', () async {
    final disabled = SyncEngine(
      api: api,
      index: index,
      settings: AppSettings(index)..syncEnabled = false,
    );
    await disabled.syncBeforeExit();
    expect(api.pushes, 0, reason: '同步关着不该发请求');
    expect(api.pulls, 0);

    final unpaired = _UnpairedApi();
    final engine2 =
        SyncEngine(api: unpaired, index: index, settings: AppSettings(index));
    await index.enqueueOutbox(SyncEventTypes.songState, {'a': 1});
    await engine2.syncBeforeExit();
    expect(unpaired.pushes, 0, reason: '未配置服务器地址时不该发请求');
  });
}

class _UnpairedApi extends ApiClient {
  int pushes = 0;
  @override
  String get baseUrl => '';
  @override
  Future<String?> getClientId() async => null;
  @override
  Future<Map<String, dynamic>?> syncPush(
      String clientId, List<Map<String, dynamic>> events) async {
    pushes++;
    return null;
  }
}
