import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart' show PlayerInterruptedException;

import '../data/sources/media_proxy.dart';
import '../data/sources/music_source.dart';

/// 播放故障的语义分类：决定「重试 / 重建 / 挂起等待 / 跳下一首 / 静默丢弃」。
///
/// 旧实现用 `e.toString().toLowerCase()` 里找 `'socket'`/`'timeout'` 等子串来
/// 判断是否网络故障。这套做法在鸿蒙上直接失效——桥接层只给
/// `code=-1 "AVPlayer 进入 error 状态"`，一个关键词都不含，于是「该等待网络
/// 恢复」被判成「该跳下一首」（2026-12-03 真机日志）。分类必须以结构化错误码
/// 为主，字符串只作无法取码时的最后兜底。
enum PlaybackFaultKind {
  /// 网络/IO/超时：可重试，也可挂起等待网络恢复后从原位置续播。
  transient,

  /// 鉴权被拒（401/403）：重试同一凭据必然再失败，跳下一首并提示用户改配置。
  auth,

  /// 资源不存在/格式不支持（404/解码不支持）：重试无用，跳下一首。
  gone,

  /// 原生播放器/协议层异常（状态机损坏、实例丢失）：重建原生实例后重试。
  protocol,

  /// 切歌接管导致的打断：不是故障，静默丢弃，不得触发任何恢复动作。
  aborted,
}

/// 一次播放故障的结构化描述。
class PlaybackFault {
  const PlaybackFault({
    required this.kind,
    required this.message,
    this.code,
    this.cause,
  });

  final PlaybackFaultKind kind;

  /// 面向展示/日志的描述（不含堆栈）。
  final String message;

  /// 原生错误码（鸿蒙 AVPlayer 的 BusinessError.code 等）；无结构化码时为 null。
  final int? code;

  /// 原始异常对象，供上抛与调试。
  final Object? cause;

  /// 该故障是否值得重试同一音源（重建/换连接可能成功）。
  bool get retryable =>
      kind == PlaybackFaultKind.transient || kind == PlaybackFaultKind.protocol;

  /// 该故障是否应挂起等待网络恢复（而不是跳歌）。
  ///
  /// 只有 transient 才等待：鉴权/资源不存在/格式不支持等，等多久都不会好。
  bool get waitForNetwork => kind == PlaybackFaultKind.transient;

  @override
  String toString() =>
      'PlaybackFault(${kind.name}${code == null ? '' : '/$code'}: $message)';
}

/// 鸿蒙 AVPlayer 错误码 → 分类。
///
/// 码表来自 AVPlayer 的 `AVErrCode`；未列入的码按 transient 处理——原生播放器
/// 报错多为可重试的瞬时问题，宁可多等一轮也别误跳歌。
const Map<int, PlaybackFaultKind> _ohosCodeTable = {
  5400102: PlaybackFaultKind.protocol, // OPERATE_NOT_PERMIT：非法状态操作
  5400103: PlaybackFaultKind.transient, // IO_ERROR：网络/磁盘读取失败
  5400104: PlaybackFaultKind.transient, // TIME_OUT：装载/缓冲超时
  5400105: PlaybackFaultKind.protocol, // SERVICE_DIED：媒体服务进程退出
  5400106: PlaybackFaultKind.gone, // UNSUPPORT_FORMAT：格式不支持
  5400107: PlaybackFaultKind.protocol, // AUDIO_INTERRUPT_CB_ERROR
};

/// 无法取结构化码时，用消息里的关键词兜底（ExoPlayer / mpv 常只有文本）。
const List<String> _transientKeywords = [
  'socket',
  'connection',
  'connectexception',
  'unknownhost',
  'unreachable',
  'network',
  'timed out',
  'timeout',
  'broken pipe',
  'reset by peer',
  'failed to connect',
  'unable to resolve',
  'i/o error',
  'io_error',
  'source error',
];

/// 把任意异常归类为 [PlaybackFault]。
///
/// 判定顺序：结构化类型 → 原生错误码 → 关键字兜底 → 默认 transient。
/// 「默认 transient」是刻意的：无法归类的播放故障优先按可恢复处理，让恢复阶梯
/// 去试，试不动再由 [RecoveryCoordinator] 的预算升级为跳歌。
PlaybackFault classifyFault(Object? e) {
  if (e == null) {
    return const PlaybackFault(
      kind: PlaybackFaultKind.transient,
      message: '未知播放故障',
    );
  }

  // 1) 结构性类型优先：这些异常自带明确语义，不必依赖文本。
  if (e is PlayerInterruptedException || e is PreloadAbortedException) {
    return PlaybackFault(
      kind: PlaybackFaultKind.aborted,
      message: e.toString(),
      cause: e,
    );
  }
  if (e is SourceAuthException) {
    return PlaybackFault(kind: PlaybackFaultKind.auth, message: e.message, cause: e);
  }
  if (e is MediaProxyUnavailableException) {
    return PlaybackFault(kind: PlaybackFaultKind.gone, message: e.message, cause: e);
  }

  // 2) 原生错误码：鸿蒙经 PlatformException.code 透传（此前被统一压成 -1）。
  final code = _codeOf(e);
  if (code != null) {
    final mapped = _ohosCodeTable[code];
    if (mapped != null) {
      return PlaybackFault(
        kind: mapped,
        message: _messageOf(e),
        code: code,
        cause: e,
      );
    }
  }
  // 2b) 非数字的结构化错误码：原生 seek 看门狗到期等协议层故障。
  //     这类不是网络问题（网络可达但定位不动），必须重建实例才可能好。
  if (e is PlatformException && e.code == 'seekTimeout') {
    return PlaybackFault(
      kind: PlaybackFaultKind.protocol,
      message: _messageOf(e),
      cause: e,
    );
  }

  // 3) dart:io 的网络异常。
  if (e is TimeoutException || e is SocketException) {
    return PlaybackFault(
      kind: PlaybackFaultKind.transient,
      message: _messageOf(e),
      cause: e,
    );
  }

  // 4) HTTP 状态语义（WebdavStatusException 等把状态码写进文本）。
  final text = _messageOf(e).toLowerCase();
  if (text.contains('401') || text.contains('403')) {
    return PlaybackFault(
      kind: PlaybackFaultKind.auth,
      message: _messageOf(e),
      code: code,
      cause: e,
    );
  }
  if (text.contains('404') ||
      text.contains('找不到') ||
      text.contains('不存在') ||
      text.contains('unsupported') ||
      text.contains('不支持')) {
    return PlaybackFault(
      kind: PlaybackFaultKind.gone,
      message: _messageOf(e),
      code: code,
      cause: e,
    );
  }

  // 5) 关键字兜底（无结构化码的平台常见）。
  if (_transientKeywords.any(text.contains)) {
    return PlaybackFault(
      kind: PlaybackFaultKind.transient,
      message: _messageOf(e),
      code: code,
      cause: e,
    );
  }

  // 6) 默认按可恢复处理。
  return PlaybackFault(
    kind: PlaybackFaultKind.transient,
    message: _messageOf(e),
    code: code,
    cause: e,
  );
}

int? _codeOf(Object e) {
  if (e is PlatformException) return int.tryParse(e.code);
  // just_audio 的 PlayerException 带 code。
  try {
    final dynamic d = e;
    final c = d.code;
    if (c is int) return c;
    if (c is String) return int.tryParse(c);
  } catch (_) {}
  return null;
}

String _messageOf(Object e) {
  if (e is PlatformException) return e.message ?? e.code;
  if (e is SourceAuthException) return e.message;
  if (e is MediaProxyUnavailableException) return e.message;
  return e.toString();
}
