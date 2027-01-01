import 'dart:async';

import 'package:just_audio/just_audio.dart';

import '../data/sources/music_source.dart';
import '../models/song.dart';
import 'playback_route.dart';

/// 准备阶段预载的会话记录。只由播放运行时持有、判定租约并释放。
class PreparedPlaybackStage {
  PreparedPlaybackStage({
    required this.key,
    required this.song,
    required this.source,
    required this.positionMs,
    required this.session,
    required this.leaseGeneration,
    required this.networkFingerprint,
  });

  final String key;
  final Song song;
  final MusicSource source;
  final int positionMs;
  final PlaybackSession session;

  /// 预载租约代次与网络身份：生命周期失效或网络变化后不可再被接管。
  final int leaseGeneration;
  final String? networkFingerprint;
  String state = 'preparing';
  int elapsedMs = 0;
  String? reason;
  Object? error;
  bool cancelled = false;
  bool consumed = false;
}

/// 一个物理原生播放会话。创建、替换、销毁与事件监听只由
/// `PlaybackRuntime` 负责；上层仅通过运行时读取/提交期望状态。
class PlaybackSession {
  PlaybackSession({
    required this.generation,
    required this.player,
    this.standby = false,
  });

  final int generation;
  final AudioPlayer player;
  bool standby;
  bool disposed = false;
  Future<void>? cleanupFuture;

  // 活动会话迁移/备用预热共用的路由与位置锚点。
  PlaybackRoute route = const PlaybackRoute.unknown();
  PlaybackRoute? targetRoute;
  bool liveTranscode = false;
  double transcodeStartSec = 0;

  /// 会话对外绝对时间轴上的最近原生位置（直播转码已叠加 start_sec）。
  Duration lastNativeAbs = Duration.zero;
  String? networkFingerprint;
  Song? song;
  MusicSource? source;

  // 备用会话专用状态。
  bool prepared = false;
  bool ready = false;
  bool failed = false;
  Duration boundaryAt = Duration.zero;
  Duration targetRelativeStart = Duration.zero;
  String? targetFingerprint;

  final List<StreamSubscription<dynamic>> _subscriptions = [];

  void addSubscription(StreamSubscription<dynamic> sub) =>
      _subscriptions.add(sub);

  Future<void> cancelSubscriptions() async {
    for (final s in _subscriptions) {
      try {
        await s.cancel();
      } catch (_) {}
    }
    _subscriptions.clear();
  }
}
