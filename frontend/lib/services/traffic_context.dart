import 'dart:async';

/// 只在本机使用。计数器使同一微秒内的并发任务也有不同的 ID。
final _session = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
int _sequence = 0;
String nextTrafficId() => '$_session-${(++_sequence).toRadixString(36)}';

enum TrafficTrigger { user, automatic, scheduled, system, unknown }

enum TrafficMeasurement { observed, declared, estimated, unknown }

enum TrafficStatus { active, success, failed, cancelled, unknown }

enum TrafficRoute { direct, proxy, transcode, unknown }

enum TrafficPurpose {
  playback,
  preload,
  cache,
  metadata,
  repair,
  sync,
  scan,
  embed,
  update,
  upload,
  auth,
  admin,
  other
}

enum TrafficResource {
  audio,
  cover,
  lyric,
  tags,
  artist,
  directory,
  sync,
  api,
  release,
  unknown
}

enum TrafficOperation { read, write, probe, verify, list, restore, subscribe }

/// 异步调用树中的不可变上下文。跨任务队列/播放器回调要先捕获，再用 run 恢复。
/// 仅传递业务标识，不持有播放器、Song、网络客户端或凭据。
class TrafficContext {
  static final _zoneKey = Object();
  static TrafficContext? get current =>
      Zone.current[_zoneKey] as TrafficContext?;

  final String id = nextTrafficId();
  final int startedAt = DateTime.now().millisecondsSinceEpoch;
  final TrafficContext? parent;
  final String action;
  final TrafficTrigger trigger;
  final String songKey;
  final TrafficPurpose? purpose;
  final TrafficResource? resource;
  TrafficContext.root(this.action,
      {this.trigger = TrafficTrigger.unknown,
      this.songKey = '',
      this.purpose,
      this.resource})
      : parent = null;

  TrafficContext._child(this.parent, this.action, this.trigger, this.songKey,
      this.purpose, this.resource);

  TrafficContext get root => parent?.root ?? this;

  TrafficContext child(String action,
          {String? songKey,
          TrafficTrigger trigger = TrafficTrigger.automatic,
          TrafficPurpose? purpose,
          TrafficResource? resource}) =>
      TrafficContext._child(this, action, trigger, songKey ?? this.songKey,
          purpose ?? this.purpose, resource);

  T run<T>(T Function() body) => runZoned(body, zoneValues: {_zoneKey: this});

  Map<String, Object> toRow() => {
        'action_id': id,
        'parent_id': parent?.id ?? '',
        'root_id': root.id,
        'action': action,
        'trigger_type': trigger.name,
        'song_key': songKey,
        'started_at': startedAt,
      };
}
