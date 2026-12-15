import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/data/sources/media_proxy.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/providers/playback_fault.dart';

class _Src extends MusicSource {
  _Src(this.key);

  @override
  final String key;
  @override
  String get name => key;
  @override
  SourceKind get kind => SourceKind.webdav;
  @override
  bool get supportsDirect => true;
}

LineProbeResult _probe(LineProbeStatus st, {int line = 0, String key = 'k'}) =>
    LineProbeResult(source: _Src(key), line: line, status: st);

void main() {
  group('classifyProbeFailure', () {
    test('鉴权 → auth', () {
      expect(classifyProbeFailure(const SourceAuthException('401')),
          LineProbeStatus.auth);
    });

    test('404/不存在 → missing', () {
      expect(classifyProbeFailure(StateError('404 not found')),
          LineProbeStatus.missing);
      expect(classifyProbeFailure(const MediaProxyUnavailableException('文件不存在')),
          LineProbeStatus.missing);
    });

    test('超时/连接失败 → unreachable', () {
      expect(classifyProbeFailure(TimeoutException('t')),
          LineProbeStatus.unreachable);
      expect(classifyProbeFailure(const SocketException('refused')),
          LineProbeStatus.unreachable);
    });

    test('429 / 5xx → busy', () {
      expect(classifyProbeFailure(StateError('HTTP 429 Too Many Requests')),
          LineProbeStatus.busy);
      expect(classifyProbeFailure(StateError('WebDAV 请求失败（HTTP 503）')),
          LineProbeStatus.busy);
    });

    test('空/中止 → unknown', () {
      expect(classifyProbeFailure(null), LineProbeStatus.unknown);
      expect(classifyProbeFailure(const PreloadAbortedException()),
          LineProbeStatus.unknown);
    });
  });

  group('decideFailureScope', () {
    const transient = PlaybackFault(
        kind: PlaybackFaultKind.transient, message: 't');
    const auth = PlaybackFault(kind: PlaybackFaultKind.auth, message: '401');
    const gone = PlaybackFault(kind: PlaybackFaultKind.gone, message: '404');

    test('aborted 直接归 aborted', () {
      const f = PlaybackFault(
          kind: PlaybackFaultKind.aborted, message: 'cut');
      expect(
        decideFailureScope(fault: f, probes: [_probe(LineProbeStatus.ok)]),
        FailureScope.aborted,
      );
    });

    test('任一 ok → mechanism（即便其它线路鉴权失败）', () {
      expect(
        decideFailureScope(fault: transient, probes: [
          _probe(LineProbeStatus.auth, line: 0),
          _probe(LineProbeStatus.ok, line: 1),
        ]),
        FailureScope.mechanism,
      );
    });

    test('无可达 + 有 auth → credentials（不跳歌）', () {
      expect(
        decideFailureScope(fault: auth, probes: [
          _probe(LineProbeStatus.auth, line: 0),
          _probe(LineProbeStatus.missing, line: 1),
        ]),
        FailureScope.credentials,
      );
    });

    test('全部 missing → missing', () {
      expect(
        decideFailureScope(fault: gone, probes: [
          _probe(LineProbeStatus.missing, line: 0),
          _probe(LineProbeStatus.missing, line: 1),
        ]),
        FailureScope.missing,
      );
    });

    test('missing 与 unreachable 混合 → environment（不误判缺歌）', () {
      expect(
        decideFailureScope(fault: transient, probes: [
          _probe(LineProbeStatus.missing, line: 0),
          _probe(LineProbeStatus.unreachable, line: 1),
        ]),
        FailureScope.environment,
      );
    });

    test('全不可达/忙碌/空探测 → environment', () {
      expect(
        decideFailureScope(fault: transient, probes: [
          _probe(LineProbeStatus.unreachable),
        ]),
        FailureScope.environment,
      );
      expect(
        decideFailureScope(fault: transient, probes: [
          _probe(LineProbeStatus.busy),
        ]),
        FailureScope.environment,
      );
      expect(decideFailureScope(fault: transient, probes: const []),
          FailureScope.environment);
    });

    test('无候选线路时按异常语义判定（gone→missing，不误判成网络）', () {
      expect(decideFailureScope(fault: gone, probes: const []),
          FailureScope.missing);
      expect(decideFailureScope(fault: auth, probes: const []),
          FailureScope.credentials);
    });
  });
}
