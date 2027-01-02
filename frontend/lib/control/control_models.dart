import 'dart:math' as math;

import '../models/song.dart';

/// 多设备播控的协议/状态模型。全部为纯数据对象，便于单测与离线状态回放。

const int kControlProtocolVersion = 1;
const int kControlCommandTtlMs = 5000;
const int kControlLeaseRenewMs = 10000;

enum ExecutionKind {
  localUser,
  localSystem,
  remoteCommand,
  handoff,
  groupTimeline
}

class ExecutionOrigin {
  final ExecutionKind kind;
  final String? actorDeviceId;
  final String? controllerDeviceId;
  final String? sessionId;
  final String? commandId;
  final String? transferId;
  final int leaseEpoch;
  final int timelineVersion;
  final bool userInitiated;
  final int receivedAtMs;

  const ExecutionOrigin({
    required this.kind,
    this.actorDeviceId,
    this.controllerDeviceId,
    this.sessionId,
    this.commandId,
    this.transferId,
    this.leaseEpoch = 0,
    this.timelineVersion = 0,
    this.userInitiated = false,
    int? receivedAtMs,
  }) : receivedAtMs = receivedAtMs ?? 0;

  bool get isLocalUser => kind == ExecutionKind.localUser;
  bool get isRemote => kind == ExecutionKind.remoteCommand;
}

/// 白名单播放动作。统一执行器只认这些动作，不反射调用任意 Dart 方法。
class PlaybackAction {
  final String type;
  final Map<String, dynamic> payload;
  const PlaybackAction(this.type, [this.payload = const {}]);

  factory PlaybackAction.play() => const PlaybackAction('PLAY');
  factory PlaybackAction.pause() => const PlaybackAction('PAUSE');
  factory PlaybackAction.stop() => const PlaybackAction('STOP');
  factory PlaybackAction.next() => const PlaybackAction('NEXT');
  factory PlaybackAction.previous() => const PlaybackAction('PREVIOUS');
  factory PlaybackAction.seek(int positionMs) =>
      PlaybackAction('SEEK', {'positionMs': math.max(0, positionMs)});
  factory PlaybackAction.setPlayMode(String mode) =>
      PlaybackAction('SET_PLAY_MODE', {'playMode': mode});
  factory PlaybackAction.setVolume(int volume) =>
      PlaybackAction('SET_VOLUME', {'volume': volume.clamp(0, 100)});
  factory PlaybackAction.playItem(int index, {bool pushHistory = false}) =>
      PlaybackAction('PLAY_ITEM', {
        'index': index,
        if (pushHistory) 'pushHistory': true,
      });
  factory PlaybackAction.prepareItem(int index) =>
      PlaybackAction('PREPARE_ITEM', {'index': index});
  factory PlaybackAction.startQueue(Map<String, dynamic> payload) =>
      PlaybackAction('START_QUEUE', payload);

  Map<String, dynamic> toJson() => {'type': type, 'payload': payload};
}

String normalizePlayModeName(String? raw) {
  switch (raw) {
    case 'loopList':
    case 'loopOne':
    case 'weighted':
    case 'sequence':
      return raw!;
    default:
      return 'sequence';
  }
}

String playModeLabel(String mode) {
  switch (mode) {
    case 'loopList':
      return '列表循环';
    case 'loopOne':
      return '单曲循环';
    case 'weighted':
      return '随机播放';
    default:
      return '顺序播放';
  }
}

/// 队列条目在服务端的可移植身份：`sourceKey|sourceRef`。
String planItemIdOfSong(Song s) => '${s.sourceKey}|${s.sourceRef}';

/// 可移植歌曲元数据：不携带本机绝对路径、封面缓存路径、源 URL 或任何凭据。
Map<String, dynamic> songToPlanMap(Song s) => {
      'id': s.id,
      'sourceKey': s.sourceKey,
      'title': s.title,
      if (s.artist != null) 'artist': s.artist,
      if (s.albumName != null) 'albumName': s.albumName,
      if (s.albumArtist != null) 'albumArtist': s.albumArtist,
      if (s.trackNo != null) 'trackNo': s.trackNo,
      if (s.year != null) 'year': s.year,
      if (s.genre != null) 'genre': s.genre,
      if (s.duration != null) 'duration': s.duration,
      'source': s.source,
      'sourceRef': s.sourceRef,
      'fileSize': s.fileSize,
      if (s.format != null) 'format': s.format,
    };

Song songFromControlMap(Map<String, dynamic> m, {Song? local}) {
  if (local != null) return local;
  int asInt(Object? v, [int fallback = 0]) {
    if (v is num) return v.toInt();
    return int.tryParse(v?.toString() ?? '') ?? fallback;
  }

  return Song(
    id: asInt(m['id'], m['sourceRef'].hashCode),
    sourceKey: (m['sourceKey'] ?? 'server').toString(),
    title: (m['title'] ?? '未知歌曲').toString(),
    artist: m['artist']?.toString(),
    albumName: m['albumName']?.toString(),
    albumArtist: m['albumArtist']?.toString(),
    trackNo: m['trackNo'] is num ? (m['trackNo'] as num).toInt() : null,
    year: m['year'] is num ? (m['year'] as num).toInt() : null,
    genre: m['genre']?.toString(),
    duration: m['duration'] is num ? (m['duration'] as num).toInt() : null,
    source: (m['source'] ?? 'server').toString(),
    sourceRef: (m['sourceRef'] ?? '').toString(),
    fileSize: asInt(m['fileSize']),
    format: m['format']?.toString(),
    isDirect: (m['sourceKey'] ?? 'server') != 'server',
  );
}

class QueuePlanItem {
  final String id;
  final Map<String, dynamic> songMap;
  final int durationMs;

  const QueuePlanItem({
    required this.id,
    required this.songMap,
    required this.durationMs,
  });

  factory QueuePlanItem.fromSong(Song s) => QueuePlanItem(
        id: planItemIdOfSong(s),
        songMap: songToPlanMap(s),
        durationMs: math.max(0, (s.duration ?? 0) * 1000),
      );

  factory QueuePlanItem.fromJson(Map<String, dynamic> j) {
    final rawSong = j['song'];
    var song = rawSong is Map ? _asMap(rawSong) : <String, dynamic>{};
    final id = (j['id'] ?? '').toString();
    var sk = (j['sourceKey'] ?? song['sourceKey'] ?? '').toString();
    var sr = (j['sourceRef'] ?? song['sourceRef'] ?? '').toString();
    if ((sk.isEmpty || sr.isEmpty) && id.contains('|')) {
      final i = id.indexOf('|');
      if (sk.isEmpty) sk = id.substring(0, i);
      if (sr.isEmpty) sr = id.substring(i + 1);
    }
    if (song.isEmpty) {
      // 轻量 PlaylistPlaybackSpec 的条目不含歌曲元数据，只保留可移植身份；
      // 歌曲标题/封面等由目标端本地索引解析。
      song = <String, dynamic>{
        'sourceKey': sk,
        'sourceRef': sr,
        'source': _sourceFromKey(sk),
      };
    } else {
      song = {...song};
      if (!song.containsKey('sourceKey') && sk.isNotEmpty) {
        song['sourceKey'] = sk;
      }
      if (!song.containsKey('sourceRef') && sr.isNotEmpty) {
        song['sourceRef'] = sr;
      }
      if (!song.containsKey('source')) {
        song['source'] =
            _sourceFromKey((song['sourceKey'] ?? sk).toString());
      }
    }
    int dur = _asInt(j['durationMs']);
    if (dur <= 0) {
      dur = math.max(0, _asInt(song['duration']) * 1000);
    }
    String finalId = id;
    if (finalId.isEmpty) {
      final finalSk = (song['sourceKey'] ?? sk).toString();
      final finalSr = (song['sourceRef'] ?? sr).toString();
      finalId = '$finalSk|$finalSr';
    }
    return QueuePlanItem(
      id: finalId,
      songMap: song,
      durationMs: dur,
    );
  }

  String get sourceKey => (songMap['sourceKey'] ?? '').toString();
  String get sourceRef => (songMap['sourceRef'] ?? '').toString();

  /// 是否携带完整歌曲元数据（旧版完整队列计划 / 非歌单临时队列）。
  bool get hasSongMetadata => songMap.containsKey('title');

  Song song({Song? local}) => songFromControlMap(songMap, local: local);

  Map<String, dynamic> toJson() =>
      {'id': id, 'song': songMap, 'durationMs': durationMs};
}

String _sourceFromKey(String key) {
  final i = key.indexOf(':');
  if (i > 0) return key.substring(0, i);
  return key.isEmpty ? 'server' : key;
}

/// 轻量歌单播放规格：用于已同步歌单的播控 / 续播 / 齐播。
///
/// 不再随控制协议传输整份歌曲元数据（标题、歌手、专辑、封面、源地址等）；
/// 只保留歌单绑定 `playlistUuid`、播放模式、顺序与每条的 `sourceKey|sourceRef`
/// 身份和时长。各输出端用自己的本地索引与已同步歌单解析真实歌曲。
class PlaylistPlaybackItem {
  final String id;
  final String sourceKey;
  final String sourceRef;
  final int durationMs;

  const PlaylistPlaybackItem({
    required this.id,
    required this.sourceKey,
    required this.sourceRef,
    required this.durationMs,
  });

  factory PlaylistPlaybackItem.fromSong(Song s) => PlaylistPlaybackItem(
        id: planItemIdOfSong(s),
        sourceKey: s.sourceKey,
        sourceRef: s.sourceRef,
        durationMs: math.max(0, (s.duration ?? 0) * 1000),
      );

  factory PlaylistPlaybackItem.fromPlanItem(QueuePlanItem item) =>
      PlaylistPlaybackItem(
        id: item.id,
        sourceKey: item.sourceKey,
        sourceRef: item.sourceRef,
        durationMs: item.durationMs,
      );

  factory PlaylistPlaybackItem.fromJson(Map<String, dynamic> j) {
    var id = (j['id'] ?? '').toString();
    var sk = (j['sourceKey'] ?? '').toString();
    var sr = (j['sourceRef'] ?? '').toString();
    if ((sk.isEmpty || sr.isEmpty) && id.contains('|')) {
      final i = id.indexOf('|');
      if (sk.isEmpty) sk = id.substring(0, i);
      if (sr.isEmpty) sr = id.substring(i + 1);
    }
    if (id.isEmpty) id = '$sk|$sr';
    return PlaylistPlaybackItem(
      id: id,
      sourceKey: sk,
      sourceRef: sr,
      durationMs: math.max(0, _asInt(j['durationMs'])),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'sourceKey': sourceKey,
        'sourceRef': sourceRef,
        'durationMs': durationMs,
      };

  QueuePlanItem toPlanItem() => QueuePlanItem(
        id: id,
        durationMs: durationMs,
        songMap: {
          'sourceKey': sourceKey,
          'sourceRef': sourceRef,
          'source': _sourceFromKey(sourceKey),
        },
      );
}

class PlaylistPlaybackSpec {
  final String playlistUuid;
  final String playMode;
  final List<PlaylistPlaybackItem> items;
  final bool portable;
  final bool readable;
  final int excludedCount;

  const PlaylistPlaybackSpec({
    required this.playlistUuid,
    this.playMode = 'sequence',
    this.items = const [],
    this.portable = true,
    this.readable = true,
    this.excludedCount = 0,
  });

  bool get isEmpty => items.isEmpty;

  factory PlaylistPlaybackSpec.fromSongList({
    required String playlistUuid,
    required List<Song> songs,
    required String playMode,
    required bool portable,
    int excludedCount = 0,
  }) =>
      PlaylistPlaybackSpec(
        playlistUuid: playlistUuid,
        playMode: normalizePlayModeName(playMode),
        items: [for (final s in songs) PlaylistPlaybackItem.fromSong(s)],
        portable: portable && songs.isNotEmpty,
        readable: true,
        excludedCount: excludedCount,
      );

  factory PlaylistPlaybackSpec.fromPlanItems({
    required String playlistUuid,
    required List<QueuePlanItem> items,
    required String playMode,
    required bool portable,
    bool readable = true,
    int excludedCount = 0,
  }) =>
      PlaylistPlaybackSpec(
        playlistUuid: playlistUuid,
        playMode: normalizePlayModeName(playMode),
        items: [for (final i in items) PlaylistPlaybackItem.fromPlanItem(i)],
        portable: portable,
        readable: readable,
        excludedCount: excludedCount,
      );

  factory PlaylistPlaybackSpec.fromJson(Map<String, dynamic> j) {
    final rawItems = j['items'];
    final items = <PlaylistPlaybackItem>[];
    if (rawItems is List) {
      for (final e in rawItems) {
        if (e is Map) {
          items.add(PlaylistPlaybackItem.fromJson(
              e.map((k, v) => MapEntry(k.toString(), v))));
        }
      }
    }
    final rawUuid = (j['playlistUuid'] ?? j['playlist_uuid'])?.toString() ?? '';
    return PlaylistPlaybackSpec(
      playlistUuid: rawUuid,
      playMode: normalizePlayModeName(j['playMode']?.toString()),
      items: items,
      portable: j['portable'] == true && items.isNotEmpty,
      readable: j['readable'] != false,
      excludedCount: math.max(0, _asInt(j['excludedCount'])),
    );
  }

  PlaylistPlaybackSpec copyWith({
    String? playlistUuid,
    String? playMode,
    List<PlaylistPlaybackItem>? items,
    bool? portable,
    bool? readable,
    int? excludedCount,
  }) =>
      PlaylistPlaybackSpec(
        playlistUuid: playlistUuid ?? this.playlistUuid,
        playMode: playMode ?? this.playMode,
        items: items ?? this.items,
        portable: portable ?? this.portable,
        readable: readable ?? this.readable,
        excludedCount: excludedCount ?? this.excludedCount,
      );

  Map<String, dynamic> toJson() => {
        'kind': 'playlist',
        'portable': portable,
        'readable': readable,
        'playMode': normalizePlayModeName(playMode),
        'playlistUuid': playlistUuid,
        if (excludedCount > 0) 'excludedCount': excludedCount,
        'items': [for (final i in items) i.toJson()],
      };

  List<QueuePlanItem> toPlanItems() =>
      [for (final i in items) i.toPlanItem()];
}

class QueuePlan {
  final bool portable;
  final bool readable;
  final String playMode;
  final List<QueuePlanItem> items;
  final int excludedCount;

  /// 队列所属的已同步歌单 uuid（若有）：远端/续播/齐播装载同一份队列时
  /// 必须沿用该绑定，否则目标的断点会因“未绑定已同步歌单”而无法入队上报。
  final String? playlistUuid;

  /// 已同步歌单使用轻量规格序列化：不传输完整歌曲元数据。
  final PlaylistPlaybackSpec? spec;

  const QueuePlan({
    required this.portable,
    this.readable = true,
    this.playMode = 'sequence',
    this.items = const [],
    this.excludedCount = 0,
    this.playlistUuid,
    this.spec,
  });

  static const empty = QueuePlan(portable: false, readable: true, items: []);
  static const unreadable =
      QueuePlan(portable: false, readable: false, items: []);

  bool get isEmpty => items.isEmpty;
  bool get isPlaylistSpec => spec != null;
  bool get isCompact => spec != null;

  QueuePlan copyWith({
    bool? portable,
    bool? readable,
    String? playMode,
    List<QueuePlanItem>? items,
    int? excludedCount,
    String? playlistUuid,
    bool clearPlaylistUuid = false,
  }) {
    final nextPlaylistUuid = clearPlaylistUuid
        ? null
        : (playlistUuid ?? this.playlistUuid);
    final nextItems = items ?? this.items;
    final nextPlayMode = playMode ?? this.playMode;
    final nextPortable = portable ?? this.portable;
    final nextReadable = readable ?? this.readable;
    final nextExcluded = excludedCount ?? this.excludedCount;
    PlaylistPlaybackSpec? nextSpec;
    if (!clearPlaylistUuid &&
        spec != null &&
        nextPlaylistUuid != null &&
        nextPlaylistUuid.isNotEmpty) {
      nextSpec = PlaylistPlaybackSpec.fromPlanItems(
        playlistUuid: nextPlaylistUuid,
        items: nextItems,
        playMode: nextPlayMode,
        portable: nextPortable,
        readable: nextReadable,
        excludedCount: nextExcluded,
      );
    }
    return QueuePlan(
      portable: nextPortable,
      readable: nextReadable,
      playMode: nextPlayMode,
      items: nextItems,
      excludedCount: nextExcluded,
      playlistUuid: nextPlaylistUuid,
      spec: nextSpec,
    );
  }

  factory QueuePlan.fromJson(Map<String, dynamic>? j) {
    if (j == null || j.isEmpty) return QueuePlan.empty;
    final rawItems = j['items'];
    final items = <QueuePlanItem>[];
    if (rawItems is List) {
      for (final e in rawItems) {
        if (e is Map) {
          items.add(QueuePlanItem.fromJson(
              e.map((k, v) => MapEntry(k.toString(), v))));
        }
      }
    }
    final rawUuid = (j['playlistUuid'] ?? j['playlist_uuid'])?.toString();
    final uuid = rawUuid == null || rawUuid.isEmpty ? null : rawUuid;
    final portable = j['portable'] == true;
    final readable = j['readable'] != false;
    final mode = normalizePlayModeName(j['playMode']?.toString());
    final excluded = _asInt(j['excludedCount']);
    PlaylistPlaybackSpec? spec;
    if (_isPlaylistSpecJson(j) && uuid != null) {
      spec = PlaylistPlaybackSpec(
        playlistUuid: uuid,
        playMode: mode,
        items: [for (final i in items) PlaylistPlaybackItem.fromPlanItem(i)],
        portable: portable,
        readable: readable,
        excludedCount: excluded,
      );
    }
    return QueuePlan(
      portable: portable,
      readable: readable,
      playMode: mode,
      items: items,
      excludedCount: excluded,
      playlistUuid: uuid,
      spec: spec,
    );
  }

  Map<String, dynamic> toJson() {
    final sp = spec;
    if (sp != null && sp.playlistUuid.isNotEmpty) {
      return sp
          .copyWith(
            playMode: playMode,
            portable: portable,
            readable: readable,
            excludedCount: excludedCount,
          )
          .toJson();
    }
    return {
      'portable': portable,
      'readable': readable,
      'playMode': playMode,
      'items': [for (final i in items) i.toJson()],
      if (excludedCount > 0) 'excludedCount': excludedCount,
      if (playlistUuid != null && playlistUuid!.isNotEmpty)
        'playlistUuid': playlistUuid,
    };
  }
}

bool _isPlaylistSpecJson(Map<String, dynamic> j) {
  final kind = j['kind']?.toString();
  if (kind == 'playlist') return true;
  if (kind != null && kind.isNotEmpty) return false;
  final rawUuid = (j['playlistUuid'] ?? j['playlist_uuid'])?.toString();
  if (rawUuid == null || rawUuid.isEmpty) return false;
  final rawItems = j['items'];
  if (rawItems is! List || rawItems.isEmpty) return false;
  for (final e in rawItems) {
    if (e is! Map) return false;
    final song = e['song'];
    if (song is Map && song.isNotEmpty) return false;
  }
  return true;
}

class ControlTimeline {
  final int anchorServerTimeMs;
  final int positionMs;
  final bool playing;
  final double rate;
  final int version;
  final String authority;
  final int itemIndex;
  final String itemId;
  final int itemCount;

  /// 空字符串 = 正式时间线；`arming` = 齐播成员正在装载/定位，等待全员就绪后
  /// 由协调器另发带未来起播锚点的正式时间线（此时 playing=false，位置保持不动）。
  final String phase;

  /// `arming` 阶段期望的最终播放态，供控制端在装载窗口内仍显示正确的播放/暂停按钮。
  final bool startPlaying;

  const ControlTimeline({
    this.anchorServerTimeMs = 0,
    this.positionMs = 0,
    this.playing = false,
    this.rate = 1.0,
    this.version = 0,
    this.authority = 'output',
    this.itemIndex = 0,
    this.itemId = '',
    this.itemCount = 0,
    this.phase = '',
    this.startPlaying = false,
  });

  bool get isArming => phase == 'arming';

  factory ControlTimeline.fromJson(Map<String, dynamic>? j) {
    if (j == null) return const ControlTimeline();
    final playing = j['playing'] == true;
    return ControlTimeline(
      anchorServerTimeMs: _asInt(j['anchorServerTimeMs']),
      positionMs: _asInt(j['positionMs']),
      playing: playing,
      rate: (j['rate'] is num) ? (j['rate'] as num).toDouble() : 1.0,
      version: _asInt(j['version']),
      authority: (j['authority'] ?? 'output').toString(),
      itemIndex: _asInt(j['itemIndex']),
      itemId: (j['itemId'] ?? '').toString(),
      itemCount: _asInt(j['itemCount']),
      phase: (j['phase'] ?? '').toString(),
      startPlaying:
          j.containsKey('startPlaying') ? j['startPlaying'] == true : playing,
    );
  }

  Map<String, dynamic> toJson() => {
        'anchorServerTimeMs': anchorServerTimeMs,
        'positionMs': positionMs,
        'playing': playing,
        'rate': rate,
        'version': version,
        'authority': authority,
        'itemIndex': itemIndex,
        'itemId': itemId,
        'itemCount': itemCount,
        if (phase.isNotEmpty) 'phase': phase,
        if (phase.isNotEmpty) 'startPlaying': startPlaying,
      };

  /// 按服务端时钟外推当前位置；rate 只用于显示，不改变时间线语义。
  int positionAt(int serverNowMs, {int durationMs = 0}) {
    var p = positionMs;
    if (playing) {
      final elapsed = math.max(0, serverNowMs - anchorServerTimeMs);
      p += (elapsed * (rate <= 0 ? 1.0 : rate)).round();
    }
    if (durationMs > 0) p = math.min(p, durationMs);
    return math.max(0, p);
  }
}

class ControlTransfer {
  final String id;
  final String sessionId;
  final String sourceDeviceId;
  final String targetDeviceId;
  final String phase;
  final String? error;
  final int expiresAt;
  final bool uncertain;

  const ControlTransfer({
    required this.id,
    required this.sessionId,
    required this.sourceDeviceId,
    required this.targetDeviceId,
    required this.phase,
    this.error,
    this.expiresAt = 0,
    this.uncertain = false,
  });

  factory ControlTransfer.fromJson(Map<String, dynamic> j) => ControlTransfer(
        id: (j['transferId'] ?? '').toString(),
        sessionId: (j['sessionId'] ?? '').toString(),
        sourceDeviceId: (j['sourceDeviceId'] ?? '').toString(),
        targetDeviceId: (j['targetDeviceId'] ?? '').toString(),
        phase: (j['phase'] ?? '').toString(),
        error: j['error']?.toString(),
        expiresAt: _asInt(j['expiresAt']),
        uncertain: j['uncertain'] == true || (j['phase'] ?? '') == 'uncertain',
      );

  bool get isActive => const [
        'preparing',
        'pausing_source',
        'committing',
        'rolling_back',
        'uncertain'
      ].contains(phase);
}

class ControlOutput {
  final String deviceId;
  final String role;
  final int appliedTimelineVersion;
  final double driftMs;
  final String health;
  final String? error;
  final List<String> unplayableItemIds;
  final bool online;

  const ControlOutput({
    required this.deviceId,
    required this.role,
    this.appliedTimelineVersion = 0,
    this.driftMs = 0,
    this.health = 'unknown',
    this.error,
    this.unplayableItemIds = const [],
    this.online = true,
  });

  factory ControlOutput.fromJson(Map<String, dynamic> j) => ControlOutput(
        deviceId: (j['deviceId'] ?? '').toString(),
        role: (j['role'] ?? '').toString(),
        appliedTimelineVersion: _asInt(j['appliedTimelineVersion']),
        driftMs: (j['driftMs'] is num) ? (j['driftMs'] as num).toDouble() : 0,
        health: (j['health'] ?? 'unknown').toString(),
        error: j['error']?.toString(),
        unplayableItemIds: [
          if (j['unplayableItemIds'] is List)
            for (final e in j['unplayableItemIds'] as List) e.toString()
        ],
        online: j['online'] != false,
      );

  bool get isActive => role == 'active';
  bool get isReady => role == 'ready';
  bool get isFailed => role == 'failed';
  bool get isStandby => role == 'standby';

  /// 低频可见结构签名：只包含成员身份/角色/错误等变化，不含 ack 高频字段。
  String get structureSignature => [
        deviceId,
        role,
        online ? '1' : '0',
        error ?? '',
        unplayableItemIds.join(','),
      ].join('\u001f');
}

class ControlSession {
  final String sessionId;
  final String kind; // remote / handoff / group
  final String state; // attached / starting / handoff / preparing / active
  final int revision;
  final int stateVersion;
  final QueuePlan queuePlan;
  final ControlTimeline timeline;
  final Map<String, dynamic> playback;
  final List<ControlOutput> outputs;
  final String? controllerDeviceId;
  final String? controllerName;
  final int leaseEpoch;
  final ControlTransfer? transfer;
  final Map<String, dynamic> group;

  const ControlSession({
    required this.sessionId,
    required this.kind,
    required this.state,
    this.revision = 1,
    this.stateVersion = 0,
    this.queuePlan = QueuePlan.empty,
    this.timeline = const ControlTimeline(),
    this.playback = const {},
    this.outputs = const [],
    this.controllerDeviceId,
    this.controllerName,
    this.leaseEpoch = 0,
    this.transfer,
    this.group = const {},
  });

  bool get isGroup => kind == 'group';
  bool get isGroupPreparing => isGroup && state == 'preparing';
  bool get isGroupActive => isGroup && state == 'active';
  bool get isHandoff => transfer != null;

  bool get groupPrepared =>
      group['prepared'] == true ||
      (isGroup && state == 'preparing' && !groupPreparing);
  bool get groupPreparing =>
      isGroup && state == 'preparing' && group['preparing'] != false;
  int get groupCommonCount => _asInt(group['commonCount']);
  int get groupExcludedCount => _asInt(group['excludedCount']);

  ControlOutput? outputOf(String id) {
    for (final o in outputs) {
      if (o.deviceId == id) return o;
    }
    return null;
  }

  factory ControlSession.fromJson(Map<String, dynamic> j) {
    final controller = j['controller'];
    final transferRaw = j['transfer'];
    final outputs = <ControlOutput>[];
    if (j['outputs'] is List) {
      for (final e in j['outputs'] as List) {
        if (e is Map) {
          outputs.add(ControlOutput.fromJson(
              e.map((k, v) => MapEntry(k.toString(), v))));
        }
      }
    }
    return ControlSession(
      sessionId: (j['sessionId'] ?? '').toString(),
      kind: (j['kind'] ?? 'remote').toString(),
      state: (j['state'] ?? 'attached').toString(),
      revision: _asInt(j['revision'], 1),
      stateVersion: _asInt(j['stateVersion']),
      queuePlan: QueuePlan.fromJson(_asMapOrNull(j['queuePlan'])),
      timeline: ControlTimeline.fromJson(_asMapOrNull(j['timeline'])),
      playback: j['playback'] is Map ? _asMap(j['playback']) : const {},
      outputs: outputs,
      controllerDeviceId:
          controller is Map ? controller['deviceId']?.toString() : null,
      controllerName: controller is Map ? controller['name']?.toString() : null,
      leaseEpoch: controller is Map ? _asInt(controller['leaseEpoch']) : 0,
      transfer: transferRaw is Map
          ? ControlTransfer.fromJson(_asMap(transferRaw))
          : null,
      group: j['group'] is Map ? _asMap(j['group']) : const {},
    );
  }

  ControlSession copyWith({
    String? kind,
    String? state,
    int? revision,
    int? stateVersion,
    QueuePlan? queuePlan,
    ControlTimeline? timeline,
    Map<String, dynamic>? playback,
    List<ControlOutput>? outputs,
    String? controllerDeviceId,
    String? controllerName,
    bool clearController = false,
    int? leaseEpoch,
    ControlTransfer? transfer,
    bool clearTransfer = false,
    Map<String, dynamic>? group,
  }) =>
      ControlSession(
        sessionId: sessionId,
        kind: kind ?? this.kind,
        state: state ?? this.state,
        revision: revision ?? this.revision,
        stateVersion: stateVersion ?? this.stateVersion,
        queuePlan: queuePlan ?? this.queuePlan,
        timeline: timeline ?? this.timeline,
        playback: playback ?? this.playback,
        outputs: outputs ?? this.outputs,
        controllerDeviceId: clearController
            ? null
            : (controllerDeviceId ?? this.controllerDeviceId),
        controllerName:
            clearController ? null : (controllerName ?? this.controllerName),
        leaseEpoch: leaseEpoch ?? this.leaseEpoch,
        transfer: clearTransfer ? null : (transfer ?? this.transfer),
        group: group ?? this.group,
      );
}

class ControlDevice {
  final String clientId;
  final String name;
  final String platform;
  final bool online;
  final bool allowRemote;
  final Set<String> capabilities;
  final Map<String, dynamic> playback;
  final String? controlledBy;
  final String? groupSessionId;
  final String? groupRole;

  const ControlDevice({
    required this.clientId,
    required this.name,
    this.platform = '',
    this.online = false,
    this.allowRemote = false,
    this.capabilities = const {},
    this.playback = const {},
    this.controlledBy,
    this.groupSessionId,
    this.groupRole,
  });

  bool supports(String cap) => capabilities.contains(cap);
  bool get playing => playback['playing'] == true;
  Song? get playingSong {
    final raw = playback['song'];
    if (raw is Map) return songFromControlMap(_asMap(raw));
    return null;
  }

  String get playingTitle => playingSong?.title ?? '';

  /// UI 可见字段的稳定签名；忽略 positionMs/updatedAt 等仅用于摘要的易变字段。
  String get uiSignature => [
        clientId,
        name,
        platform,
        online ? '1' : '0',
        allowRemote ? '1' : '0',
        (capabilities.toList()..sort()).join(','),
        playing ? '1' : '0',
        playing ? playingTitle : '',
        controlledBy ?? '',
        groupSessionId ?? '',
        groupRole ?? '',
      ].join('\u001f');

  factory ControlDevice.fromJson(Map<String, dynamic> j) {
    final caps = <String>{};
    if (j['capabilities'] is List) {
      for (final e in j['capabilities'] as List) {
        if (e != null) caps.add(e.toString());
      }
    }
    return ControlDevice(
      clientId: (j['clientId'] ?? '').toString(),
      name: (j['name'] ?? j['clientId'] ?? '未知设备').toString(),
      platform: (j['platform'] ?? '').toString(),
      online: j['online'] == true,
      allowRemote: j['allowRemote'] == true,
      capabilities: caps,
      playback: j['playback'] is Map ? _asMap(j['playback']) : const {},
      controlledBy: j['controlledBy']?.toString(),
      groupSessionId: j['groupSessionId']?.toString(),
      groupRole: j['groupRole']?.toString(),
    );
  }
}

int _asInt(Object? v, [int fallback = 0]) {
  if (v is num) return v.toInt();
  if (v == null) return fallback;
  return int.tryParse(v.toString()) ?? fallback;
}

Map<String, dynamic> _asMap(Object? v) {
  if (v is Map) {
    return v.map((key, value) => MapEntry(key.toString(), value));
  }
  return <String, dynamic>{};
}

Map<String, dynamic>? _asMapOrNull(Object? v) {
  if (v is Map) return _asMap(v);
  return null;
}

/// 生成当前本地播放队列的可移植计划。
///
/// 已绑定已同步歌单时生成轻量 [PlaylistPlaybackSpec]，不再随协议传输整份
/// 歌曲元数据；未绑定歌单（临时队列/兼容路径）仍保留完整 QueuePlan。
QueuePlan buildLocalQueuePlan({
  required List<Song> songs,
  required int currentIndex,
  required String playMode,
  required bool Function(Song song) isPortable,
  String? playlistUuid,
}) {
  var portable = songs.isNotEmpty;
  final mode = normalizePlayModeName(playMode);
  if (playlistUuid != null && playlistUuid.isNotEmpty) {
    for (final s in songs) {
      if (!isPortable(s)) portable = false;
    }
    final spec = PlaylistPlaybackSpec.fromSongList(
      playlistUuid: playlistUuid,
      songs: songs,
      playMode: mode,
      portable: portable,
    );
    return QueuePlan(
      portable: portable,
      readable: true,
      playMode: mode,
      items: spec.toPlanItems(),
      playlistUuid: playlistUuid,
      spec: spec,
    );
  }
  final items = <QueuePlanItem>[];
  for (final s in songs) {
    if (!isPortable(s)) portable = false;
    items.add(QueuePlanItem.fromSong(s));
  }
  return QueuePlan(
    portable: portable,
    readable: true,
    playMode: mode,
    items: items,
    playlistUuid: playlistUuid,
  );
}
