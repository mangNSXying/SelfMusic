import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/data/sources/media_proxy.dart';
import 'package:selfmusic/data/sources/music_source.dart';
import 'package:selfmusic/providers/playback_fault.dart';

/// 故障分类回归：决定「重试 / 重建 / 挂起等待 / 跳下一首 / 静默丢弃」。
///
/// 重点是**结构化错误码优先**：旧实现用 `toString().toLowerCase()` 找关键词，
/// 鸿蒙只给 `code=-1 "AVPlayer 进入 error 状态"`，一个关键词都不含，于是
/// 「该等网络恢复」被误判成「该跳下一首」（2026-12-03 真机事故）。
void main() {
  group('结构化类型优先', () {
    test('SourceAuthException → auth（不可重试、不等待网络）', () {
      final f = classifyFault(const SourceAuthException('HTTP 401'));
      expect(f.kind, PlaybackFaultKind.auth);
      expect(f.retryable, isFalse);
      expect(f.waitForNetwork, isFalse);
    });

    test('MediaProxyUnavailableException → gone', () {
      final f = classifyFault(const MediaProxyUnavailableException('文件不存在'));
      expect(f.kind, PlaybackFaultKind.gone);
      expect(f.retryable, isFalse);
      expect(f.waitForNetwork, isFalse);
    });

    test('PreloadAbortedException → aborted（不得触发恢复）', () {
      final f = classifyFault(const PreloadAbortedException());
      expect(f.kind, PlaybackFaultKind.aborted);
      expect(f.retryable, isFalse);
    });
  });

  group('鸿蒙 AVPlayer 错误码映射', () {
    PlaybackFault classifyCode(int code) => classifyFault(
          PlatformException(code: '$code', message: 'AVPlayer 错误'),
        );

    test('5400103 (IO_ERROR) → transient', () {
      expect(classifyCode(5400103).kind, PlaybackFaultKind.transient);
    });

    test('5400104 (TIME_OUT) → transient', () {
      expect(classifyCode(5400104).kind, PlaybackFaultKind.transient);
    });

    test('5400104 保留原始码供日志归因', () {
      expect(classifyCode(5400104).code, 5400104);
    });

    test('5400105 (SERVICE_DIED) → protocol（需重建实例）', () {
      final f = classifyCode(5400105);
      expect(f.kind, PlaybackFaultKind.protocol);
      expect(f.retryable, isTrue);
      expect(f.waitForNetwork, isFalse);
    });

    test('5400106 (UNSUPPORT_FORMAT) → gone（跳下一首）', () {
      expect(classifyCode(5400106).kind, PlaybackFaultKind.gone);
    });

    test('未登记的原生码按 transient 处理（宁可多试一轮）', () {
      expect(classifyCode(999999).kind, PlaybackFaultKind.transient);
    });
  });

  group('dart:io 与关键字兜底', () {
    test('SocketException → transient', () {
      final f = classifyFault(const SocketException('Network is unreachable'));
      expect(f.kind, PlaybackFaultKind.transient);
      expect(f.waitForNetwork, isTrue);
    });

    test('TimeoutException → transient', () {
      expect(classifyFault(TimeoutException('t')).kind,
          PlaybackFaultKind.transient);
    });

    test('ExoPlayer 文本连接重置 → transient（无结构化码时的兜底）', () {
      final f = classifyFault(
          PlatformException(code: '1003', message: 'Source error: connection reset'));
      expect(f.kind, PlaybackFaultKind.transient);
    });

    test('文本 401 → auth', () {
      final f = classifyFault(PlatformException(code: 'x', message: 'HTTP 401'));
      expect(f.kind, PlaybackFaultKind.auth);
    });

    test('文本 404 → gone', () {
      final f = classifyFault(PlatformException(code: 'x', message: 'HTTP 404'));
      expect(f.kind, PlaybackFaultKind.gone);
    });

    test('无法归类的异常默认 transient（交给阶梯去试）', () {
      expect(classifyFault(StateError('莫名其妙')).kind,
          PlaybackFaultKind.transient);
    });

    test('null 也按 transient 处理，不抛', () {
      expect(classifyFault(null).kind, PlaybackFaultKind.transient);
    });
  });
}
