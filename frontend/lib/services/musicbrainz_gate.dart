import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:dio/dio.dart';

import '../utils/backoff.dart';

/// MusicBrainz Web Service 的全局请求闸门。
///
/// 所有 MB 请求（歌手解析 [ArtistResolver] 与封面检索
/// [MusicBrainzCoverProvider]）共用同一实例，口径统一：
/// - 任意两次请求间隔至少 [minGap]（默认 1010ms，给 MB 1 req/s 硬限流留余量）；
/// - 收到 429/503 时全局暂停后续 MB 请求，按连续失败次数指数冷却；
/// - 响应带 `Retry-After` 时优先使用该值（解析口径见 [parseRetryAfter]）；
/// - 任意一次成功响应清零连续失败计数。
///
/// 注意：Cover Art Archive（coverartarchive.org）不属于 MB Web Service，
/// 不经过此闸门。
class MusicBrainzGate {
  MusicBrainzGate({
    this.minGap = const Duration(milliseconds: 1010),
    this.cooldownBase = const Duration(seconds: 2),
    this.cooldownCap = const Duration(seconds: 60),
    DateTime Function()? clock,
    Future<void> Function(Duration)? sleep,
  })  : _clock = clock ?? DateTime.now,
        _sleep = sleep ?? ((d) => Future<void>.delayed(d));

  /// 生产共享实例：ArtistResolver 与 MB 封面检索默认都注入它。
  static final MusicBrainzGate shared = MusicBrainzGate();

  final Duration minGap;
  final Duration cooldownBase;
  final Duration cooldownCap;
  final DateTime Function() _clock;
  final Future<void> Function(Duration) _sleep;

  int _nextAllowedAtMs = 0;
  int _blockedUntilMs = 0;
  int _consecutiveThrottles = 0;
  Future<void> _tail = Future<void>.value();

  int get _nowMs => _clock().millisecondsSinceEpoch;

  /// 连续 429/503 次数（成功响应清零，供测试与诊断）。
  int get consecutiveThrottles => _consecutiveThrottles;

  /// 当前全局冷却截止时间；未在冷却中返回 null。
  DateTime? get blockedUntil {
    final until = _blockedUntilMs;
    if (until <= _nowMs) return null;
    return DateTime.fromMillisecondsSinceEpoch(until);
  }

  /// 清空状态（测试用）。
  void reset() {
    _nextAllowedAtMs = 0;
    _blockedUntilMs = 0;
    _consecutiveThrottles = 0;
    _tail = Future<void>.value();
  }

  /// 申请一个请求槽位：按顺序等待限流间隔与全局冷却。
  ///
  /// 通过尾部队列保证并发调用不会同时越闸；每个等待者在真正放行时才占用
  /// 下一个间隔槽，避免冷却结束后一堆请求同时涌出。
  Future<void> acquire() {
    final prev = _tail;
    final done = Completer<void>();
    _tail = done.future;
    return prev.then((_) async {
      try {
        while (true) {
          final now = _nowMs;
          final until = math.max(_nextAllowedAtMs, _blockedUntilMs);
          if (now >= until) {
            _nextAllowedAtMs = now + minGap.inMilliseconds;
            return;
          }
          await _sleep(Duration(milliseconds: until - now));
        }
      } finally {
        if (!done.isCompleted) done.complete();
      }
    });
  }

  /// 成功响应：清零连续限流计数。
  void noteSuccess() {
    _consecutiveThrottles = 0;
  }

  /// 失败响应：429/503 进入全局冷却并返回本次冷却时长；其余错误返回 null。
  Duration? noteFailure(DioException e) {
    final code = e.response?.statusCode;
    if (code != 429 && code != 503) return null;
    _consecutiveThrottles++;
    final retryAfter =
        parseRetryAfter(e.response?.headers.value('retry-after'));
    final delay = retryAfter != null && retryAfter > Duration.zero
        ? retryAfter
        : exponentialBackoff(
            _consecutiveThrottles - 1,
            base: cooldownBase,
            cap: cooldownCap,
          );
    final until = _nowMs + delay.inMilliseconds;
    if (until > _blockedUntilMs) _blockedUntilMs = until;
    return delay;
  }

  /// 包住一次 MB 请求：过闸、失败记全局冷却、成功清零计数。
  Future<T> run<T>(Future<T> Function() request) async {
    await acquire();
    try {
      final result = await request();
      noteSuccess();
      return result;
    } on DioException catch (e) {
      noteFailure(e);
      rethrow;
    }
  }

  /// 是否为“网络不可达”类错误（区别于 429/503/4xx 等服务端响应）。
  static bool isNetworkError(DioException e) {
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.transformTimeout:
      case DioExceptionType.connectionError:
        return true;
      case DioExceptionType.unknown:
        final inner = e.error;
        return inner is SocketException ||
            inner is TimeoutException ||
            inner is HttpException;
      case DioExceptionType.badResponse:
      case DioExceptionType.badCertificate:
      case DioExceptionType.cancel:
        return false;
    }
  }

  /// 把 DioException 压成一行日志摘要：含状态码与 Retry-After（有则带上），
  /// 去掉 Dio 自带多行说明，避免日志被刷屏。
  static String formatDioError(DioException e) {
    final code = e.response?.statusCode;
    final retryAfterRaw = e.response?.headers.value('retry-after');
    final retryAfter =
        retryAfterRaw == null ? null : _oneLine(retryAfterRaw);
    final parts = <String>[];
    if (code != null) parts.add('status=$code');
    if (retryAfter != null && retryAfter.isNotEmpty) {
      parts.add('retry-after=$retryAfter');
    }
    if (code == null) {
      parts.add('type=${e.type.name}');
      final detail = _oneLine(e.error?.toString() ?? e.message ?? '');
      if (detail.isNotEmpty) {
        parts.add(detail.length > 180 ? '${detail.substring(0, 180)}…' : detail);
      }
    }
    return parts.join(' ');
  }

  /// 任意错误文本压成单行（供日志使用）。
  static String oneLine(String text) => _oneLine(text);

  static String _oneLine(String text) =>
      text.replaceAll(RegExp(r'\s+'), ' ').trim();
}
