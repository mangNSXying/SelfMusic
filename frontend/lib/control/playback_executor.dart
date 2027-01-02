import 'dart:async';

import '../data/local/local_index.dart';
import '../data/sources/music_source.dart';
import '../models/song.dart';
import '../providers/direct_source_manager.dart';
import '../providers/player_provider.dart';
import 'control_models.dart';

PlayMode playModeFromName(String? raw) {
  final name = normalizePlayModeName(raw);
  return PlayMode.values
      .firstWhere((m) => m.name == name, orElse: () => PlayMode.sequence);
}

/// 解析单个计划条目。
///
/// 成功时必须返回 `problem == null`（[ItemResolution.ok] 以此判定）；
/// 失败时 [QueuePlanItemResolution] 携带用户可读原因与原因码。
ItemResolution resolvePlanItem(
  QueuePlanItem item, {
  required Song? Function(String sourceKey, String ref) songByRef,
  required DirectSourceRow? Function(String key) getSource,
  required bool Function(String key) sourceNeedsSecrets,
  required bool Function(String key) sourceNeedsPassword,
  required MusicSource? Function(String key) sourceByKey,
  Song? Function(String sourceKey, String ref)? fallbackSongByRef,
}) {
  final rawKey = item.sourceKey.isEmpty ? 'server' : item.sourceKey;
  final rawRef = item.sourceRef;
  final local = songByRef(rawKey, rawRef) ?? fallbackSongByRef?.call(rawKey, rawRef);
  if (rawKey == 'server') {
    if (local != null) {
      // 历史/同步占位：本地若没有实际播放源仍视为不可解析。
      final row = getSource(local.sourceKey);
      if (row != null && row.kind != 'local') {
        return ItemResolution(null, local);
      }
    }
    return const ItemResolution(
        QueuePlanItemResolution('缺少播放源', 'missing_source', null), null);
  }
  final row = getSource(rawKey);
  if (row == null || !row.enabled) {
    return const ItemResolution(
        QueuePlanItemResolution('缺少播放源', 'missing_source', null), null);
  }
  if (sourceNeedsSecrets(rawKey) || sourceNeedsPassword(rawKey)) {
    return ItemResolution(
        QueuePlanItemResolution(
            '缺少「${row.name}」凭据', 'missing_credentials', row.name),
        null);
  }
  final src = sourceByKey(rawKey);
  if (src == null || !src.supportsDirect) {
    return ItemResolution(
        QueuePlanItemResolution('无法直接播放', 'unsupported_source', row.name),
        null);
  }
  final song = local ?? item.song(local: local);
  // 本地文件夹源只在文件确实存在于本机索引时可用。
  if (row.kind == 'local' && local == null) {
    return ItemResolution(
        QueuePlanItemResolution('音频文件仅在本机', 'local_only', row.name), null);
  }
  return ItemResolution(null, song);
}

/// 将可移植队列解析到本机播放源；只做可播性判断与歌曲对象映射，不触碰音频。
class PlanResolver {
  final DirectSourceManager direct;
  PlanResolver(this.direct);

  /// 跨设备可移植：远程配置源（WebDAV/SMB/SFTP）与（保留的）服务端源；
  /// 本机文件夹源（`local:*`）不参与跨设备迁移。
  bool isPortable(Song s) {
    if (s.sourceKey == 'server') {
      // 与 resolve() 保持同一口径：server 占位歌只有在本地映射到
      // 一个真实可用的非本地播放源时才可移植。
      final local = direct.index.songByRef('server', s.sourceRef);
      if (local == null) return false;
      final row = direct.index.getSource(local.sourceKey);
      return row != null && row.enabled && row.kind != 'local';
    }
    final row = direct.index.getSource(s.sourceKey);
    if (row == null) return false;
    return row.kind != 'local';
  }

  bool isPortablePlan(QueuePlan plan) {
    if (!plan.portable || plan.items.isEmpty) return false;
    return true;
  }

  /// 轻量歌单规格条目可能不在 idx_songs 实时快照里，但歌单条目本身带有
  /// sourceKey/ref 与展示元数据；按歌单 uuid 建一份只读回退索引。
  Map<String, Song> playlistFallbackSongs(String? playlistUuid) {
    if (playlistUuid == null || playlistUuid.isEmpty) return const {};
    final pid = direct.index.playlistIdOfUuid(playlistUuid);
    if (pid == null) return const {};
    final out = <String, Song>{};
    for (final s in direct.index.playlistSongs(pid)) {
      out['${s.sourceKey}|${s.sourceRef}'] = s;
    }
    return out;
  }

  ItemResolution resolve(QueuePlanItem item,
      {Map<String, Song>? fallbackSongs}) {
    return resolvePlanItem(
      item,
      songByRef: direct.index.songByRef,
      getSource: direct.index.getSource,
      sourceNeedsSecrets: direct.sourceNeedsSecrets,
      sourceNeedsPassword: direct.sourceNeedsPassword,
      sourceByKey: direct.sourceByKey,
      fallbackSongByRef: fallbackSongs == null
          ? null
          : (k, ref) => fallbackSongs['$k|$ref'],
    );
  }

  /// 解析整份计划：返回本地可播放歌曲或抛出带原因码的控制异常。
  List<Song> resolveAll(QueuePlan plan) {
    final fallback = plan.isPlaylistSpec
        ? playlistFallbackSongs(plan.playlistUuid)
        : null;
    final out = <Song>[];
    for (final item in plan.items) {
      final r = resolve(item, fallbackSongs: fallback);
      if (!r.ok) {
        throw ControlFailure('unplayable', r.problem?.reason ?? '无法播放',
            detailCode: r.problem?.code, itemId: item.id);
      }
      out.add(r.song!);
    }
    return out;
  }
}

class QueuePlanItemResolution {
  final String? reason;
  final String? code;
  final String? sourceName;
  const QueuePlanItemResolution(this.reason, this.code, this.sourceName);
}

class ItemResolution {
  final QueuePlanItemResolution? problem;
  final Song? song;
  const ItemResolution(this.problem, this.song);
  bool get ok => problem == null && song != null;
}

class ControlFailure implements Exception {
  final String code;
  final String message;
  final String? detailCode;
  final String? itemId;
  const ControlFailure(this.code, this.message, {this.detailCode, this.itemId});
  @override
  String toString() => message;
}

/// 统一执行器：远端/本机/续播/齐播最终都只调用 PlayerProvider 同一套公开功能。
/// 所有调用均经 `runWithoutIngress` 绕过入口门，避免执行结果再次被拦截。
class PlaybackExecutor {
  final PlayerProvider player;
  PlaybackExecutor(this.player);

  Future<void> execute(PlaybackAction action, ExecutionOrigin origin) async {
    switch (action.type) {
      case 'PLAY':
        await player.runWithoutIngress(() async {
          if (!player.playing) await player.toggle();
        });
      case 'PAUSE':
        await player.runWithoutIngress(() async {
          if (player.playing) await player.toggle();
        });
      case 'STOP':
        await player.runWithoutIngress(() async {
          if (player.playing) await player.toggle();
          await player.seek(Duration.zero);
        });
      case 'SEEK':
        final ms = (action.payload['positionMs'] as num?)?.toInt() ?? 0;
        await player.runWithoutIngress(
            () => player.seek(Duration(milliseconds: ms < 0 ? 0 : ms)));
      case 'NEXT':
        await player.runWithoutIngress(player.next);
      case 'PREVIOUS':
        await player.runWithoutIngress(player.prev);
      case 'PLAY_ITEM':
        final idx = (action.payload['index'] as num?)?.toInt() ?? -1;
        if (idx < 0) {
          throw const ControlFailure('invalid_index', '队列条目不存在');
        }
        final pushHistory = action.payload['pushHistory'] == true;
        await player.runWithoutIngress(() => player.playAt(idx,
            fromPlaylist: pushHistory, preloadScope: 'remote'));
      case 'PREPARE_ITEM':
        final idx = (action.payload['index'] as num?)?.toInt() ?? -1;
        final posMs = (action.payload['positionMs'] as num?)?.toInt() ?? 0;
        final preloadScope =
            origin.kind == ExecutionKind.groupTimeline ? 'group' : 'remote';
        await player.runWithoutIngress(() async {
          if (!player.isQueueIndexPlayable(idx)) {
            throw const ControlFailure('unplayable', '预载曲目不可播');
          }
          final result = await player.preloadQueueItem(idx,
              positionMs: posMs < 0 ? 0 : posMs, scope: preloadScope);
          if (result.state == 'failed') {
            throw ControlFailure(
                'preload_failed', result.reason ?? '预载失败');
          }
        });
      case 'SET_VOLUME':
        final volume = (action.payload['volume'] as num?)?.toInt() ?? 0;
        await player.runWithoutIngress(() async {
          player.setAppVolume(volume.clamp(0, 100));
        });
      case 'SET_PLAY_MODE':
        final mode = playModeFromName(action.payload['playMode'] as String?);
        await player.runWithoutIngress(() async {
          player.setMode(mode);
          if (mode == PlayMode.loopOne) {
            final scope =
                origin.kind == ExecutionKind.groupTimeline ? 'group' : 'remote';
            player.cancelPlaybackStages(prefix: '$scope:queue:');
          }
        });
      case 'START_QUEUE':
        await _startQueue(action.payload);
      default:
        throw ControlFailure('unsupported_action', '不支持的播放动作：${action.type}');
    }
  }

  Future<void> _startQueue(Map<String, dynamic> payload) async {
    final songs = payload['_songs'];
    if (songs is! List || songs.isEmpty) {
      throw const ControlFailure('empty_queue', '没有可播放的歌曲');
    }
    final list = songs.whereType<Song>().toList();
    if (list.isEmpty) {
      throw const ControlFailure('empty_queue', '没有可播放的歌曲');
    }
    var index = (payload['startIndex'] as num?)?.toInt() ?? 0;
    index = index.clamp(0, list.length - 1);
    final play = payload['play'] != false;
    final positionMs = (payload['positionMs'] as num?)?.toInt() ?? 0;
    final mode = playModeFromName(payload['playMode'] as String?);
    String? playlistUuid;
    final rawPlan = payload['queuePlan'];
    if (rawPlan is Map) {
      playlistUuid =
          QueuePlan.fromJson(Map<String, dynamic>.from(rawPlan)).playlistUuid;
    }
    await player.runWithoutIngress(() async {
      // 远端开播/续播接管本机队列：显式重锚，避免沿用控制端旧的歌单锚点
      // 只替换“外点”单曲而保留旧队列。计划已经由 PlanResolver 校验，
      // trustQueue 防止本机索引过滤条目导致下标与共享时间线错位。
      // 关键时序：始终先以暂停态装载并 seek 到目标进度，最后才起播；
      // 若 playQueue(play:true) 后再 seek，会先从 0 播出一小段再跳回目标位置。
      await player.playQueue(list,
          index: index,
          resetAnchor: true,
          play: false,
          trustQueue: true,
          playlistUuid: playlistUuid,
          preloadScope: 'start');
      player.setMode(mode);
      if ((player.position.inMilliseconds - positionMs).abs() > 20) {
        await player.seek(Duration(milliseconds: positionMs));
      }
      if (player.playing) {
        await player.toggle();
      }
      if (play && !player.playing) {
        await player.toggle();
      }
    });
  }
}

class _DispatchTask {
  final bool localPriority;
  final ExecutionOrigin origin;
  final Future<void> Function() run;
  final Completer<void> done;
  final int remoteEpoch;

  _DispatchTask({
    required this.localPriority,
    required this.origin,
    required this.run,
    required this.done,
    required this.remoteEpoch,
  });
}

/// 单队列串行调度器：本机操作优先于尚未执行的远端命令；
/// `invalidateRemote()` 丢弃之前排队的远端任务（本机夺回屏障）。
class PlaybackDispatcher {
  final List<_DispatchTask> _local = [];
  final List<_DispatchTask> _remote = [];
  bool _draining = false;
  int _remoteEpoch = 0;

  int get remoteEpoch => _remoteEpoch;

  void invalidatePendingRemote() {
    _remoteEpoch++;
    final stale = List<_DispatchTask>.of(_remote);
    _remote.clear();
    for (final t in stale) {
      if (t.origin.kind == ExecutionKind.remoteCommand && !t.done.isCompleted) {
        t.done.complete();
      }
    }
  }

  Future<void> submit(PlaybackAction action, ExecutionOrigin origin,
      Future<void> Function() run,
      {bool localPriority = false}) {
    final done = Completer<void>();
    final task = _DispatchTask(
      localPriority: localPriority ||
          origin.kind == ExecutionKind.localUser ||
          origin.kind == ExecutionKind.localSystem ||
          // 齐播时间线应用（装载/锚点起播/纠偏）必须紧跟最新版本执行，
          // 不能被排队中的远端命令拖到锚点之后。
          origin.kind == ExecutionKind.groupTimeline,
      origin: origin,
      run: run,
      done: done,
      remoteEpoch: _remoteEpoch,
    );
    if (task.localPriority) {
      _local.add(task);
    } else {
      _remote.add(task);
    }
    unawaited(_drain());
    return done.future;
  }

  Future<void> _drain() async {
    if (_draining) return;
    _draining = true;
    try {
      while (_local.isNotEmpty || _remote.isNotEmpty) {
        _DispatchTask? next;
        while (_local.isNotEmpty) {
          next = _local.removeAt(0);
          break;
        }
        if (next == null) {
          final t = _remote.removeAt(0);
          if (t.origin.kind == ExecutionKind.remoteCommand &&
              t.remoteEpoch != _remoteEpoch) {
            if (!t.done.isCompleted) t.done.complete();
            continue;
          }
          next = t;
        }
        try {
          await next.run();
          if (!next.done.isCompleted) next.done.complete();
        } catch (e, st) {
          if (!next.done.isCompleted) next.done.completeError(e, st);
        }
      }
    } finally {
      _draining = false;
      if (_local.isNotEmpty || _remote.isNotEmpty) unawaited(_drain());
    }
  }
}
