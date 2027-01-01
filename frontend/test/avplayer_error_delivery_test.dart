import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:selfmusic/platform/harmonyos/just_audio_avplayer.dart';

/// 回归 2026-12-03 真机事故：AVPlayer 报错后 **13.9 秒无声音**。
///
/// 根因是适配层在 `case 'error'` 里先 `_emit(processingState=idle)`、后
/// `addError`。just_audio 收到 idle 会同步调用 `_setPlatformActive(false)`，
/// 它开头就 `_playbackEventSubscription?.cancel()`——紧随其后排队的 error 因
/// 订阅已取消而永久丢失，PlayerProvider 的 onError 一次都没被调用。
///
/// 这组用例把「错误必须先于 idle 送达」钉成契约。
class _FakePlatform extends JustAudioPlatform {
  final players = <String, _FakeHandle>{};

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async =>
      players[request.id] = _FakeHandle(request.id);

  @override
  Future<DisposePlayerResponse> disposePlayer(
          DisposePlayerRequest request) async =>
      DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
          DisposeAllPlayersRequest request) async =>
      DisposeAllPlayersResponse();
}

class _FakeHandle extends AudioPlayerPlatform {
  _FakeHandle(super.id);

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream =>
      const Stream.empty();

  @override
  Stream<PlayerDataMessage> get playerDataMessageStream => const Stream.empty();

  @override
  Future<LoadResponse> load(LoadRequest request) async =>
      LoadResponse(duration: null);

  @override
  Future<PlayResponse> play(PlayRequest request) async => PlayResponse();

  @override
  Future<PauseResponse> pause(PauseRequest request) async => PauseResponse();

  @override
  Future<SeekResponse> seek(SeekRequest request) async => SeekResponse();

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async =>
      SetVolumeResponse();

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async =>
      SetSpeedResponse();

  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest request) async =>
      SetPitchResponse();

  @override
  Future<SetSkipSilenceResponse> setSkipSilence(
          SetSkipSilenceRequest request) async =>
      SetSkipSilenceResponse();

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async =>
      SetLoopModeResponse();

  @override
  Future<SetShuffleModeResponse> setShuffleMode(
          SetShuffleModeRequest request) async =>
      SetShuffleModeResponse();

  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(
          SetShuffleOrderRequest request) async =>
      SetShuffleOrderResponse();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late JustAudioPlatform saved;

  setUp(() {
    saved = JustAudioPlatform.instance;
    JustAudioPlatform.instance = _FakePlatform();
  });

  tearDown(() {
    JustAudioPlatform.instance = saved;
  });

  /// 直接驱动适配层的 handleEvent 需要拿到 EventChannel 的 sink；
  /// 用平台实例的事件通道把消息送进 AvPlayerHandle。
  Future<void> emitToHandle(
      AvPlayerHandle handle, Map<String, dynamic> ev) async {
    // 通过公开入口投递：AvPlayerHandle.handleEvent 是公开方法。
    handle.handleEvent(ev);
  }

  test('错误事件必须送达 just_audio（不能被随后的 idle 吞掉）', () async {
    final handle = AvPlayerHandle('p1');
    final errors = <Object>[];
    // 与 PlayerProvider 同款订阅：onError 是唯一可见通道。
    final sub = handle.playbackEventMessageStream.listen(
      (_) {},
      onError: (Object e) => errors.add(e),
    );

    // 真机顺序（修复后）：先 error，不额外发 idle。
    await emitToHandle(handle, {
      'type': 'error',
      'playerId': 'p1',
      'code': 5400104,
      'message': 'AVPlayer 进入 error 状态',
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(errors, hasLength(1), reason: '错误必须被 onError 收到');
    final e = errors.single;
    expect(e, isA<PlatformException>());
    expect((e as PlatformException).code, '5400104',
        reason: '真实错误码必须透传，不能压成 -1');

    await sub.cancel();
    await handle.release(notifyNative: false);
  });

  test('错误后紧跟 idle 也不影响已送达的错误', () async {
    final handle = AvPlayerHandle('p2');
    final errors = <Object>[];
    final sub = handle.playbackEventMessageStream.listen(
      (_) {},
      onError: (Object e) => errors.add(e),
    );

    await emitToHandle(handle, {
      'type': 'error',
      'playerId': 'p2',
      'code': 5400103,
      'message': 'IO 错误',
    });
    // 平台可能仍会补一条 idle（例如 error 之后进 idle 态）。
    await emitToHandle(handle, {
      'type': 'state',
      'playerId': 'p2',
      'state': 'idle',
      'positionMs': 0,
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(errors, hasLength(1));
    expect((errors.single as PlatformException).code, '5400103');

    await sub.cancel();
    await handle.release(notifyNative: false);
  });

  test('seek 等待原生 seekDone 后才完成并清除未决状态', () async {
    final handle = AvPlayerHandle('p3');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('selfmusic/avplayer'), (call) async => null);
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('selfmusic/avplayer'), null);
    });

    var completed = false;
    final future = handle
        .seek(SeekRequest(position: const Duration(seconds: 42)))
        .then((_) => completed = true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(handle.pendingSeekTarget, const Duration(seconds: 42),
        reason: '发出 seek 后必须记下未决目标，且不能提前完成');
    expect(completed, isFalse, reason: 'seekDone 未到前平台 seek Future 必须挂起');

    await emitToHandle(handle, {
      'type': 'seekDone',
      'playerId': 'p3',
      'value': 42000,
    });
    await future;
    expect(completed, isTrue);
    expect(handle.pendingSeekTarget, isNull, reason: 'seekDone 到位后必须清除未决状态');

    await handle.release(notifyNative: false);
  });

  test('seekDone 与目标不符时保留未决状态，并最终以失败收口', () async {
    final handle = AvPlayerHandle('p4');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('selfmusic/avplayer'), (call) async => null);
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('selfmusic/avplayer'), null);
    });

    Object? error;
    final future = handle
        .seek(SeekRequest(position: const Duration(seconds: 217)))
        .then<void>((_) {}, onError: (Object e) => error = e);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    // 原生回到开头（无感重连/被新建的请求覆盖）：不能当成 seek 成功。
    await emitToHandle(handle, {
      'type': 'seekDone',
      'playerId': 'p4',
      'value': 0,
    });
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(handle.pendingSeekTarget, const Duration(seconds: 217),
        reason: '落到别处不算确认，必须让上层按超时处理');
    expect(error, isNull, reason: '尚未确认/超时前不能提前完成 seek Future');

    await emitToHandle(handle, {
      'type': 'seekTimeout',
      'playerId': 'p4',
      'targetMs': 217000,
    });
    await future;
    expect(error, isA<PlatformException>());
    expect(handle.pendingSeekTarget, isNull);

    await handle.release(notifyNative: false);
  });

  test('seek 超时事件同时失败平台 seek Future 并通知错误流', () async {
    final handle = AvPlayerHandle('p4b');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('selfmusic/avplayer'), (call) async => null);
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('selfmusic/avplayer'), null);
    });
    final errors = <Object>[];
    final sub = handle.playbackEventMessageStream.listen(
      (_) {},
      onError: (Object e) => errors.add(e),
    );
    Object? seekError;
    final future = handle
        .seek(SeekRequest(position: const Duration(seconds: 10)))
        .then<void>((_) {}, onError: (Object e) => seekError = e);
    await emitToHandle(handle, {
      'type': 'seekTimeout',
      'playerId': 'p4b',
      'targetMs': 10000,
    });
    await future;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(seekError, isA<PlatformException>());
    expect((seekError as PlatformException).code, 'seekTimeout');
    expect(errors, hasLength(1));
    expect((errors.single as PlatformException).code, 'seekTimeout');
    expect(handle.pendingSeekTarget, isNull);
    await sub.cancel();
    await handle.release(notifyNative: false);
  });

  test('新装载清除上一个 seek 的未决状态并失败旧 Future', () async {
    final handle = AvPlayerHandle('p5');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('selfmusic/avplayer'),
            (call) async {
      if (call.method == 'load') {
        return <String, dynamic>{'durationMs': 1000};
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('selfmusic/avplayer'), null);
    });

    Object? error;
    final future = handle
        .seek(SeekRequest(position: const Duration(seconds: 42)))
        .then<void>((_) {}, onError: (Object e) => error = e);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(handle.pendingSeekTarget, isNotNull);

    await handle.load(LoadRequest(
      audioSourceMessage: ProgressiveAudioSourceMessage(
        id: 's1',
        uri: 'https://example.com/a.flac',
      ),
    ));
    await future;
    expect(handle.pendingSeekTarget, isNull, reason: 'reset 后旧 seek 的目标不再有意义');
    expect(error, isA<PlatformException>());

    await handle.release(notifyNative: false);
  });

  test('setSpeed 转发原生 setPlaybackRate，失败时让调用方回退', () async {
    final handle = AvPlayerHandle('p6');
    var failSetRate = false;
    String? calledMethod;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('selfmusic/avplayer'),
            (call) async {
      calledMethod = call.method;
      if (call.method == 'setPlaybackRate' && failSetRate) {
        throw PlatformException(
            code: 'setPlaybackRate', message: 'unsupported');
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('selfmusic/avplayer'), null);
    });

    await handle.setSpeed(SetSpeedRequest(speed: 1.0125));
    expect(calledMethod, 'setPlaybackRate');

    failSetRate = true;
    await expectLater(
      handle.setSpeed(SetSpeedRequest(speed: 1.02)),
      throwsA(isA<PlatformException>()),
    );

    await handle.release(notifyNative: false);
  });
}
