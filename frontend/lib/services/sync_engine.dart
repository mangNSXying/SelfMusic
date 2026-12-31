import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../data/local/app_settings.dart';
import '../data/local/local_index.dart';
import '../data/local/playlist_store.dart';
import '../data/local/sync_entity_key.dart';
import '../data/local/sync_event_types.dart';
import '../data/local/syncable_settings.dart';
import '../data/sources/music_source.dart' show isSyncableKind;
import '../utils/backoff.dart';
import '../utils/log_throttle.dart';
import '../utils/perf_log.dart';
import 'api_client.dart';
import 'sse_parser.dart';
import 'traffic_stats.dart';

/// 阶段5 多设备状态同步引擎·客户端（DEVELOPER.md「播放算法与同步协议」，字段级合并）。
///
/// 循环：push（outbox→`/sync/push`，2s 防抖批量）→ pull（`/sync/pull` 增量）→
/// 落库（权重/歌单/断点镜像）→ 推进 cursor。运行时播放只读本地 SQLite（事实源），
/// 本引擎只负责把远端收敛结果搬进来、把本地变更搬出去。
///
/// 触发：[start] 后 2s tick（有未确认事件立刻推；否则 30s 拉一次）+
/// 启动/回前台/手动 [syncNow]/播放操作 [poke]。冷启动首轮只拉不推（先掌握
/// 远端再上报积压；推由后续全量轮承担），其余轮次先推后拉。无 connectivity
/// 依赖：断网时请求抛错进退避，恢复后下一次 tick 自动追上（退避上限 30s）。
///
/// 本机优先：常规轮先推后拉（冷启动首轮只拉）；pull 快照命中“本地还有未推
/// 事件”的实体时跳过，不覆盖本地脏行（等 push ack 后下一轮收敛）。push
/// 回包的 corrections 是刚推完的仲裁结果，不受此限、照常自纠。
class SyncEngine {
  /// 定时器周期。非常量：测试可临时调小，免得像生产那样真等 2s。
  @visibleForTesting
  static Duration tickFast = const Duration(seconds: 2);
  static const _pullInterval = Duration(seconds: 30);
  static const _maxBackoff = Duration(seconds: 30);
  static const _maxPullPages = 10;

  /// SSE 唤醒通道参数：服务端 15s 心跳，45s 无任何字节即认为连接假死。
  static const _sseIdleTimeout = Duration(seconds: 45);
  static const _sseSignalDebounce = Duration(milliseconds: 250);
  static const _sseFullPullDebounce = Duration(milliseconds: 800);
  static const _sseNormalReconnect = Duration(seconds: 1);

  final ApiClient api;
  final LocalIndex index;
  final AppSettings settings;

  Timer? _tick;
  Future<void>? _inflight;
  Future<void>? _exclusive;
  bool _dirty = false;
  DateTime? _lastPullAt;
  DateTime? _lastFailAt;
  int _failCount = 0;

  /// 服务端声明支持 SSE 唤醒（pull/push/latest 回包里的 push_protocol>=1）。
  bool _pushSupported = false;

  /// 404/405/401 后本会话不再尝试 SSE；重启或 start() 时重置。
  bool _sseUnsupported = false;
  StreamSubscription<SseEvent>? _sseSub;
  bool _sseConnecting = false;
  int _sseConnectingGeneration = -1;
  bool _sseGotReady = false;
  DateTime? _sseOpenedAt;
  int _sseFailCount = 0;

  /// 连接代次：stop()/重连时递增，迟到的响应/回调据此丢弃。
  int _sseGeneration = 0;
  Timer? _sseRetryTimer;
  Timer? _sseIdleTimer;
  Timer? _sseFetchTimer;
  Timer? _sseFullPullTimer;
  final Set<String> _sseSignaledPlaylists = {};
  bool _sseSignalUnknown = false;

  /// 早退类日志（未启用/未配对/退避中）节流：最多每 60s 一条，
  /// 避免 2s tick 反复打同一行（tick 会不断重试）。
  final LogThrottle _idleLog = LogThrottle();

  void _logIdle(String reason) {
    if (_idleLog.shouldLog(reason)) perfLog('sync.idle', reason);
  }

  /// 最近一次同步结果（UI 展示/调试用）。
  String lastError = '';
  int lastPushed = 0;
  int lastPulledSongs = 0;
  int lastPulledPlaylists = 0;

  /// 同步落库后源集合发生变化时的回调（重建内存源列表/刷新 UI）。
  void Function()? onSourcesApplied;
  bool _sourcesDirty = false;

  /// 歌单快照落库后的回调：PlaylistsProvider 缓存了歌单列表，
  /// 需显式 refresh 新同步到的歌单才会显示（对标 onSourcesApplied）。
  /// 仅当本轮真有歌单变更时触发一次，**并携带本轮变更的歌单 uuid 集合**——
  /// 消费方据此做增量刷新（只重查变更歌单的条目计数），避免 N+1 全量重查。
  void Function(Set<String> uuids)? onPlaylistsApplied;
  bool _playlistsDirty = false;
  final Set<String> _dirtyPlaylistUuids = {};

  /// 歌曲权重快照落库后的回调：收藏/权重状态变了但列表数据没版本变化，
  /// 不通知则喜欢页与列表行仍显示旧态（对标 onSourcesApplied）。
  void Function()? onSongStatesApplied;
  bool _songStatesDirty = false;

  /// 设置同步落库后的回调：携带本轮真正变化的键，消费方按需刷新播放器/列表。
  void Function(Set<String> keys)? onSettingsApplied;
  bool _settingsDirty = false;
  final Set<String> _dirtySettingKeys = {};
  Timer? _settingsPokeTimer;
  bool _seedSettingsOnNextPull = false;
  bool _lastSettingsSyncEnabled = false;
  int lastPulledSettings = 0;

  /// 主题同步外部桥（ThemeProvider）：读当前值 / 应用远端值。
  /// 主题存 secure storage，不在 app_settings；未注入时主题类目跳过。
  Future<String?> Function(String key)? readExternalSetting;
  Future<bool> Function(String key, String value)? applyExternalSetting;

  /// 断点镜像落库后的回调：新拉到的远端断点（当前曲/进度/深层列表）需由
  /// 播放器在空闲时套用（启动补切 / 回前台 / 手动「立即同步」）。仅本轮真有
  /// 断点变更时触发一次（对标 onSongStatesApplied）。
  void Function()? onBreakpointsApplied;
  bool _breakpointsDirty = false;

  /// push 返回深层列表合并快照时的回调（快照, 本设备刚推的 deep_list）。
  /// 与 [onBreakpointsApplied] 不同：这里只更新历史，不 seek/不打断播放。
  Future<void> Function(Map<String, dynamic> snapshot, List<dynamic> sent)?
      onBreakpointMerged;

  /// v2 push 回执：按 playlist 返回权威 head+history 快照。
  /// 事件未携带历史且历史版本已对齐时，服务端省略 `deep_list`（sent 为 null）。
  Future<void> Function(Map<String, dynamic> snapshot, List<dynamic>? sent)?
      onBreakpointSnapshot;

  /// 服务端协议声明（v2=true；旧服务端不回调/回调 false）。
  Future<void> Function(bool v2, String? serverEpoch)? onBreakpointProtocol;

  /// 断点事件被服务端死信：值是该事件的 op_id（旧事件可能为空）。播放器只
  /// 清匹配的 pending head，避免误清刚产生的更新操作。
  void Function(Map<String, String> opByPlaylist)? onBreakpointRejected;

  /// 断点事件已被服务端处理（applied/duplicates）：值是该事件的 op_id。
  /// 播放器据此只清「对应的」pending head，不误清新开播的更新操作。
  Future<void> Function(Map<String, String> opByPlaylist)? onBreakpointAcked;

  /// 网络边沿回调（复用同步/SSE 的断网信号，不引入系统网络监听依赖）：
  /// [up]=false 表示检测到同步请求/SSE 网络失败（断网/服务不可达）；
  /// [up]=true 表示从失败状态中恢复（同步成功或 SSE 重连 ready）。
  /// 仅在 通↔断 切换时触发一次。供直播转码流在切网恢复后按当前位置重开，
  /// 规避非 seek 流被原生无感重连后从起点回放（内容回退、进度条照常）。
  void Function(bool up)? onNetworkEdge;
  bool _netDown = false;

  /// 记录一次网络结果并按需触发边沿（只在状态变化时回调）。
  void _noteNetworkResult(bool ok, [Object? error]) {
    if (ok) {
      if (_netDown) {
        _netDown = false;
        onNetworkEdge?.call(true);
      }
      return;
    }
    if (_netDown) return;
    if (!_looksNetworkError(error)) return;
    _netDown = true;
    onNetworkEdge?.call(false);
  }

  /// 粗略判定网络类错误（断网/解析失败/连接超时/被重置）：与播放侧的
  /// [isNetworkFailure] 同口径，避免把 400/鉴权类错误误当断网。
  static bool _looksNetworkError(Object? e) {
    if (e == null) return false;
    final s = e.toString().toLowerCase();
    const keys = [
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
      'failed host lookup',
      'name does not resolve',
    ];
    return keys.any(s.contains);
  }

  Future<void> _noteBreakpointProtocol(Object? data) async {
    if (data is! Map) return;
    // 旧服务端完全没有该字段：不能回调 false 把刚识别出的 v2 又降级。
    if (!data.containsKey('breakpoint_protocol')) return;
    final v2 = (data['breakpoint_protocol'] as num?)?.toInt() == 2;
    final epoch = data['server_epoch'];
    final cb = onBreakpointProtocol;
    if (cb != null) await cb(v2, epoch is String ? epoch : null);
  }

  /// 服务端能力协商：只有见到 push_protocol>=1 才建立 SSE。
  /// 字段缺失不降级（旧服务端无该字段，保持 false 即可）。
  void _notePushProtocol(Object? data) {
    if (data is! Map || _sseUnsupported) return;
    final v = (data['push_protocol'] as num?)?.toInt() ?? 0;
    if (v < 1) return;
    _pushSupported = true;
    // 连接可能因服务端重启/解绑后重配而断开：每次看到能力声明都补一次
    // 连接尝试（_maybeStartSse 自带单飞，已连上时是空操作）。
    unawaited(_maybeStartSse());
  }

  /// SSE `ready` 帧入口：协议/epoch/时钟校准与 pull/push 回包同口径。
  void noteServerHello(Object? data) {
    if (data is! Map) return;
    _noteServerTime(data['server_time']);
    unawaited(_noteBreakpointProtocol(data));
    _notePushProtocol(data);
  }

  // ---------- SSE 唤醒通道（仅唤醒，不改变任何仲裁/套用逻辑） ----------

  bool _sseWanted(int generation) =>
      generation == _sseGeneration &&
      _pushSupported &&
      !_sseUnsupported &&
      settings.syncEnabled &&
      !_stopped &&
      api.baseUrl.isNotEmpty &&
      (_appForeground || _playing);

  Future<void> _maybeStartSse() async {
    if (!_sseWanted(_sseGeneration) || _sseConnecting || _sseSub != null) {
      return;
    }
    _sseConnecting = true;
    final generation = _sseGeneration;
    _sseConnectingGeneration = generation;
    final sw = Stopwatch()..start();
    try {
      final clientId = await api.getClientId();
      if (clientId == null || clientId.isEmpty) return;
      if (!_sseWanted(generation)) return;
      final resp = await api.openEventStream('/api/v1/sync/stream');
      if (!_sseWanted(generation)) {
        // 请求期间退后台/同步被关：取消响应流，立刻关闭连接。
        final body = resp.data?.stream;
        if (body != null) {
          unawaited(body.listen((_) {}).cancel());
        }
        return;
      }
      _sseGotReady = false;
      _sseOpenedAt = DateTime.now();
      _sseSub = parseSse(
        TrafficContext.root('sse',
                trigger: TrafficTrigger.automatic, purpose: TrafficPurpose.sync)
            .run(() => countTrafficStream(
                  resp.data!.stream,
                  TrafficScene.sse,
                  sourceKey: 'server',
                )),
      ).listen(
        (event) => _onSseEvent(event, generation),
        onError: (Object e, StackTrace st) => _onSseError(generation, e),
        onDone: () => _onSseDone(generation),
        cancelOnError: true,
      );
      perfLog('sse.connect', '${sw.elapsedMilliseconds}ms');
      _resetSseIdle(generation);
    } catch (e) {
      _onSseError(generation, e);
    } finally {
      // 只清自己这一代的标志：stop()/重连后新一代可能已在飞行中。
      if (_sseConnectingGeneration == generation) {
        _sseConnecting = false;
        _sseConnectingGeneration = -1;
      }
    }
  }

  void _onSseEvent(SseEvent event, int generation) {
    if (generation != _sseGeneration) return;
    _resetSseIdle(generation);
    switch (event.event) {
      case 'ready':
        final data = _decodeSseJson(event.data);
        if (data == null) return;
        noteServerHello(data);
        _sseGotReady = true;
        _sseFailCount = 0;
        _noteNetworkResult(true);
        perfLog('sse.ready',
            'push=${data['push_protocol']} epoch=${data['server_epoch']} cursor=${data['cursor']}');
      case 'playlist':
        final data = _decodeSseJson(event.data);
        if (data != null) _noteServerTime(data['server_time']);
        _scheduleSseFullPull();
        perfLog('sse.event',
            'playlist uuid=${data?['playlist_uuid'] ?? '-'} cursor=${data?['cursor'] ?? '-'}');
      case 'breakpoint':
        final data = _decodeSseJson(event.data);
        if (data == null) return;
        _noteServerTime(data['server_time']);
        final uuid = data['playlist_uuid'];
        final playlist = uuid is String && uuid.isNotEmpty ? uuid : null;
        _onBreakpointSignal(playlist);
        perfLog('sse.event',
            'breakpoint playlist=${playlist ?? '-'} head=${data['head_rev']} history=${data['history_rev']} intent=${data['intent']}');
      default:
        break;
    }
  }

  Map<String, dynamic>? _decodeSseJson(String raw) {
    if (raw.isEmpty) return null;
    try {
      final v = jsonDecode(raw);
      return v is Map ? v.cast<String, dynamic>() : null;
    } catch (_) {
      return null;
    }
  }

  void _onBreakpointSignal(String? uuid) {
    if (uuid == null) {
      _sseSignalUnknown = true;
    } else {
      _sseSignaledPlaylists.add(uuid);
    }
    _sseFetchTimer ??= Timer(_sseSignalDebounce, () {
      _sseFetchTimer = null;
      unawaited(_flushSseSignal());
    });
  }

  /// 断点信号 -> 现有 1 RTT 快路径。若变更歌单不是全局最新（或快路径失败），
  /// 再补一次全量 pull，保证非最新歌单的历史/断点变化也不被漏掉。
  Future<void> _flushSseSignal() async {
    if (!_sseWanted(_sseGeneration)) return;
    if (_sseSignaledPlaylists.isEmpty && !_sseSignalUnknown) return;
    final signaled = Set<String>.of(_sseSignaledPlaylists);
    final unknown = _sseSignalUnknown;
    _sseSignaledPlaylists.clear();
    _sseSignalUnknown = false;

    final latest = await pullLatestBreakpoint();
    if (!_sseWanted(_sseGeneration)) return;
    final covered = !unknown &&
        latest != null &&
        signaled.length == 1 &&
        signaled.contains(latest);
    if (!covered) _scheduleSseFullPull();
  }

  void _scheduleSseFullPull() {
    _sseFullPullTimer ??= Timer(_sseFullPullDebounce, () {
      _sseFullPullTimer = null;
      if (!_sseWanted(_sseGeneration)) return;
      unawaited(syncNow(pullOnly: true));
    });
  }

  void _resetSseIdle(int generation) {
    _sseIdleTimer?.cancel();
    _sseIdleTimer = Timer(_sseIdleTimeout, () {
      if (generation != _sseGeneration) return;
      perfLog('sse.idle', '${_sseIdleTimeout.inSeconds}s 无数据，重连');
      _stopSse();
      _scheduleSseReconnect();
    });
  }

  void _onSseError(int generation, Object error) {
    if (generation != _sseGeneration) return;
    _sseSub = null;
    _sseIdleTimer?.cancel();
    _sseIdleTimer = null;

    final status = error is DioException ? error.response?.statusCode : null;
    if (status == 404 || status == 405) {
      _pushSupported = false;
      _sseUnsupported = true;
      perfLog('sse.stop', '服务端不支持 SSE（$status）');
      return;
    }
    if (status == 401) {
      // 续签失败/设备被吊销：先停推，等下一次 pull 重新声明能力/重新配对。
      // 不标记 _sseUnsupported：重配同一服务端后无需重启即可恢复 SSE。
      _pushSupported = false;
      perfLog('sse.stop', '认证失败（401）');
      return;
    }
    perfLog('sse.error', error.toString());
    _noteNetworkResult(false, error);
    _scheduleSseReconnect();
  }

  void _onSseDone(int generation) {
    if (generation != _sseGeneration) return;
    _sseSub = null;
    _sseIdleTimer?.cancel();
    _sseIdleTimer = null;
    final openedAt = _sseOpenedAt;
    final stable = _sseGotReady &&
        openedAt != null &&
        DateTime.now().difference(openedAt) > const Duration(seconds: 5);
    if (stable) {
      // 服务端 30 分钟到期正常关闭：短暂延迟后重连，不计失败。
      _sseFailCount = 0;
      _sseRetryTimer?.cancel();
      _sseRetryTimer = Timer(_sseNormalReconnect, () {
        _sseRetryTimer = null;
        unawaited(_maybeStartSse());
      });
    } else {
      // 刚建连就被关：当失败退避，避免 1s 一次的重连风暴。
      _scheduleSseReconnect();
    }
  }

  void _scheduleSseReconnect() {
    if (!_sseWanted(_sseGeneration)) return;
    _sseRetryTimer?.cancel();
    final delay = exponentialBackoff(_sseFailCount, cap: _maxBackoff);
    _sseFailCount++;
    _sseRetryTimer = Timer(delay, () {
      _sseRetryTimer = null;
      unawaited(_maybeStartSse());
    });
    perfLog('sse.reconnect', 'in=${delay.inMilliseconds}ms');
  }

  void _stopSse() {
    _sseGeneration++;
    _sseRetryTimer?.cancel();
    _sseRetryTimer = null;
    _sseIdleTimer?.cancel();
    _sseIdleTimer = null;
    _sseFetchTimer?.cancel();
    _sseFetchTimer = null;
    _sseFullPullTimer?.cancel();
    _sseFullPullTimer = null;
    _sseSignaledPlaylists.clear();
    _sseSignalUnknown = false;
    _sseGotReady = false;
    _sseOpenedAt = null;
    _sseConnecting = false;
    _sseConnectingGeneration = -1;
    final sub = _sseSub;
    _sseSub = null;
    if (sub != null) unawaited(sub.cancel());
  }

  SyncEngine({required this.api, required this.index, required this.settings});

  /// 本地设置变更（AppSettings 注入口）：按类目过滤后入队并防抖触发同步。
  void onLocalSettingChanged(String key, String value) {
    if (!settings.syncEnabled || !settings.syncSettingsEnabled) return;
    if (!_categoryEnabled(key)) return;
    unawaited(index.enqueueOutbox(SyncEventTypes.settingSet, {
      'key': key,
      'value': value,
    }));
    _settingsPokeTimer?.cancel();
    _settingsPokeTimer = Timer(const Duration(milliseconds: 600), poke);
  }

  /// 首次开启设置同步/新开类目时调用：下一次 pull 后把服务端没有的键用本机值补种。
  void requestSettingsBootstrap() {
    if (!settings.syncSettingsEnabled) return;
    _seedSettingsOnNextPull = true;
    poke();
  }

  bool _categoryEnabled(String key) {
    if (!settings.syncSettingsEnabled) return false;
    if (SyncableSettings.playbackKeys.contains(key)) {
      return settings.syncSettingsPlayback;
    }
    if (SyncableSettings.libraryKeys.contains(key)) {
      return settings.syncSettingsLibrary;
    }
    if (SyncableSettings.interfaceKeys.contains(key)) {
      return settings.syncSettingsInterface;
    }
    if (SyncableSettings.themeKeys.contains(key)) {
      return settings.syncSettingsTheme;
    }
    return false;
  }

  /// 应用是否在前台。false 且未播放时 [start] 的定时器不触发同步，避免
  /// 应用退到后台后仍每 [tickFast]（2s）醒来一次做网络 IO——无前台服务撑着
  /// 时纯烧流量/电，且 Android 后台限制下大概率直接失败重试。
  /// 播放中后台例外：前台服务保活下网络可用，断点/权重继续收敛
  /// （见 [_playing] 门控，四端一致、不做平台判断）。
  bool _appForeground = true;

  /// stop() 后不再自动恢复 SSE；start() 会清掉。防止退出流程里迟到的
  /// pull 回包又把长连接建起来。
  bool _stopped = false;

  /// 是否在发声（PlayerProvider 经 [setPlaying] 注入实际引擎态）。
  bool _playing = false;

  /// 播放态变化（含自动续播/守卫暂停全路径，由播放状态流驱动）。
  void setPlaying(bool playing) {
    if (_playing == playing) return;
    _playing = playing;
    _updatePolling();
    if (_appForeground || _playing) {
      unawaited(_maybeStartSse());
    } else {
      _stopSse();
    }
  }

  /// 关键操作后的即时同步（播放/暂停/切歌）：单飞合并，已在飞行只记待办；
  /// 退避窗口内按既有口径跳过（不断网锤），下个 tick 自动追上。
  void poke() {
    unawaited(syncNow());
  }

  /// 按“前台或播放中”重算定时器启停（pause/resume/setPlaying 共用）。
  void _updatePolling() {
    if (_appForeground || _playing) {
      _tick ??= Timer.periodic(tickFast, (_) => unawaited(_onTick()));
    } else {
      _tick?.cancel();
      _tick = null;
    }
  }

  /// 退到后台：未播放则停表（已在飞行中的一轮不打断，[_inflight] 自会收尾，
  /// 只是不再发起新的）；播放中后台保持同步。
  void pause() {
    if (!_appForeground) return;
    _appForeground = false;
    _settingsPokeTimer?.cancel();
    _settingsPokeTimer = null;
    _updatePolling();
    // 后台未播放：断开 SSE，避免无前台服务时被系统反复掐断后重连烧电。
    // 后台播放中保持连接（与 2s tick 同一门控）。
    if (!_playing) _stopSse();
  }

  /// 回前台：重新起表；快路径先取最新断点；若积压了 outbox 或已过拉取间隔，立刻补一轮。
  void resume() {
    if (_appForeground) return;
    _appForeground = true;
    _updatePolling();
    unawaited(_maybeStartSse());
    unawaited(pullLatestBreakpoint());
    unawaited(_onTick());
  }

  void start() {
    stop();
    // 新会话重新做能力协商：等首个 pull/push/latest 回包里的 push_protocol。
    _stopped = false;
    _pushSupported = false;
    _sseUnsupported = false;
    if (!_appForeground && !_playing) {
      return; // 后台且未播放：等 resume()/setPlaying(true)
    }
    _tick = Timer.periodic(tickFast, (_) => unawaited(_onTick()));
    // 快路径先行：最新断点 1 RTT 到手，不受全量 pull 分页 backlog 拖累
    // （旧服务端 404 → 静默回退，全量 pull 仍是兜底）。
    unawaited(pullLatestBreakpoint());
    // 冷启动首轮只拉不推：先掌握远端最新（其它设备可能已前进），再上报积压。
    // 首轮在飞行时 tick 被单飞挡下，收尾后首个 tick（2s）见积压才发全量轮
    // （先推后拉）——「先拉后推」自然成立，不需要额外闸门。
    unawaited(syncNow(pullOnly: true));
  }

  /// 断点快路径（启动/回前台/SSE 唤醒触发）：`GET /playstates/latest` 直取
  /// 服务端最新断点并落镜像+通知，1 个 RTT，不随 pull cursor backlog 分页。
  /// 失败只记日志、不进退避——它是全量 pull 的加速器而非替代。
  /// 每个静默返回分支都记 skip 日志（排查「断点为什么没同步过来」）。
  ///
  /// 返回快照的 playlist uuid（即使自写回声/镜像未落也返回），供 SSE 判断
  /// “变更歌单是否就是全局最新”；未拿到快照返回 null。
  Future<String?> pullLatestBreakpoint() async {
    if (!settings.syncEnabled) return null;
    if (api.baseUrl.isEmpty) return null;
    final sw = Stopwatch()..start();
    try {
      final clientId = await api.getClientId();
      if (clientId == null || clientId.isEmpty) {
        perfLog('fastPath.skip', '未配对');
        return null;
      }
      final snap = await api.fetchLatestBreakpoint(
          historyRevs: index.mirrorHistoryRevs());
      if (snap == null) {
        perfLog('fastPath.skip', '${sw.elapsedMilliseconds}ms 服务端无断点/端点不可用');
        return null;
      }
      final uuid = snap['client_uuid'];
      if (uuid is! String || uuid.isEmpty) {
        perfLog('fastPath.skip', '快照缺 client_uuid');
        return null;
      }
      await _noteBreakpointProtocol(snap);
      _notePushProtocol(snap);
      final v2 = (snap['breakpoint_protocol'] as num?)?.toInt() == 2;
      // F2 自写回声过滤：本设备推上去的断点再被拉回来时，本机运行时状态必然
      // 不旧于它；落镜像/通知套用只会把旧快照盖回本机（毒化回路的一环）。
      // v2 例外：快照可能含对端历史分支，且 head/history rev 可安全去重。
      final device = snap['device_client_id'];
      if (!v2 && device is String && device == clientId) {
        perfLog('fastPath.skip',
            '${sw.elapsedMilliseconds}ms 自写回声（本设备 device=$device）uuid=$uuid pos=${snap['position_ms']}');
        return uuid;
      }
      await index.applyPlaystateMirror(snap);
      // 歌单未同步/已删时镜像未落（applyPlaystateMirror 会丢弃），无从套用就不通知。
      if (index.breakpointMirrorOf(uuid) == null) {
        perfLog('fastPath.skip',
            '镜像未落（歌单未同步/已删）uuid=$uuid device=${snap['device_client_id']}');
        return uuid;
      }
      _breakpointsDirty = true;
      perfLog('fastPath mirrorApplied',
          '${sw.elapsedMilliseconds}ms uuid=$uuid device=${snap['device_client_id']} pos=${snap['position_ms']} updated=${snap['updated_at']}');
      _flushBreakpoints();
      return uuid;
    } catch (e) {
      debugPrint('SyncEngine 断点快路径失败（回退全量 pull）：$e');
      return null;
    }
  }

  /// 定时器当前是否在跑（供测试断言后台确实停了轮询）。
  @visibleForTesting
  bool get isPolling => _tick != null;

  void stop() {
    _stopped = true;
    _tick?.cancel();
    _tick = null;
    _settingsPokeTimer?.cancel();
    _settingsPokeTimer = null;
    _stopSse();
  }

  /// 外部请求同步（手动按钮/回前台）。[force] 跳过退避；[pushOnly] 只推不拉
  /// （退出收口用：远端快照在 teardown 期间没有意义，只会拖慢退出）。
  Future<void> syncNow(
      {bool pullOnly = false, bool force = false, bool pushOnly = false}) async {
    if (_exiting) return;
    final exclusive = _exclusive;
    if (exclusive != null) {
      await exclusive;
      if (_exiting) return;
    }
    final inflight = _inflight;
    if (inflight != null) {
      _dirty = true;
      return inflight;
    }
    // 合并后的同步轮可能包含多个行为的 outbox，单独计量，避免归到某一首歌。
    final f = TrafficContext.root('sync',
            purpose: TrafficPurpose.sync,
            trigger: force ? TrafficTrigger.unknown : TrafficTrigger.automatic)
        .run(() => _run(pullOnly: pullOnly, force: force, pushOnly: pushOnly));
    _inflight = f;
    return f.whenComplete(() {
      _inflight = null;
      // 收口期间不再补跑：push 轮已由 [syncBeforeExit] 自己按剩余量驱动。
      if (_dirty) {
        _dirty = false;
        if (!_draining) unawaited(syncNow());
      }
    });
  }

  /// 独占执行一个同步相关写操作（强制同步/备份导入）：等待当前轮次结束，
  /// 期间 [syncNow] 会排队等它释放，避免自动 push/pull 与手动权威覆盖交错。
  Future<T> runExclusive<T>(Future<T> Function() action) async {
    while (_exclusive != null) {
      await _exclusive;
    }
    final gate = Completer<void>();
    _exclusive = gate.future;
    try {
      final inflight = _inflight;
      if (inflight != null) {
        try {
          await inflight;
        } catch (_) {}
      }
      return await action();
    } finally {
      _exclusive = null;
      gate.complete();
    }
  }

  /// 手动强制同步：以本机歌单为权威整单覆盖服务端。服务端按同名最早歌单
  /// 选规范 UUID，本机若被重绑则迁移本地行并清掉该歌单所有旧 pending 事件。
  Future<ForcePlaylistResult> forcePlaylist(int playlistId) async {
    if (!settings.syncEnabled) throw StateError('未开启多设备同步');
    if (api.baseUrl.isEmpty) throw StateError('未配置服务端地址');
    return runExclusive(() async {
      await PlaylistMutationGate.waitIdle();
      return PlaylistMutationGate.run(() async {
        PlaylistRow? row;
        for (final p in index.listPlaylists()) {
          if (p.id == playlistId) {
            row = p;
            break;
          }
        }
        if (row == null) throw StateError('歌单不存在');
        final oldUuid = await index.ensurePlaylistUuid(playlistId);
        final items = index.playlistItems(playlistId);
        final payloadItems = <Map<String, dynamic>>[];
        final skippedRows = <Map<String, Object?>>[];
        final unsyncedSources = <String>{};
        var skipped = 0;
        var order = 1;
        for (final it in items) {
          final source = index.getSource(it.sourceKey);
          if (source == null ||
              it.sourceKey == 'server' ||
              !isSyncableKind(source.kind)) {
            skipped++;
            skippedRows.add({
              'sourceKey': it.sourceKey,
              'songRef': it.songRef,
              'title': it.title,
              'artist': it.artist,
              'album': it.album,
              'coverPath': it.coverPath,
              'source': it.source ??
                  (it.sourceKey.contains(':')
                      ? it.sourceKey.substring(0, it.sourceKey.indexOf(':'))
                      : it.sourceKey),
            });
            continue;
          }
          await index.ensureSourceUuid(it.sourceKey);
          final sourceId = index.sourceUuidOf(it.sourceKey);
          if (sourceId == null || sourceId.isEmpty) {
            skipped++;
            continue;
          }
          if (index.sourceSyncedSig(it.sourceKey) == null) {
            unsyncedSources.add(it.sourceKey);
          }
          payloadItems.add({
            'source_id': sourceId,
            'source': source.kind,
            'source_ref': it.songRef,
            'title': it.title,
            'artist': it.artist,
            'album': it.album,
            'sort_order': order++,
          });
        }
        final data = await api.syncForcePlaylist({
          'client_uuid': oldUuid,
          'name': row.name,
          'description': row.description,
          'created_at': row.createdAt,
          'items': payloadItems,
        });
        if (data == null) throw StateError('服务端未响应');
        final rawSnap = data['playlist'];
        if (rawSnap is! Map) throw StateError('服务端返回格式错误');
        final snap = rawSnap.cast<String, dynamic>();
        final canonical = snap['client_uuid'] as String? ?? oldUuid;
        final newId = await index.applyForcedPlaylistSnapshot(
          snap,
          rebindFromUuid: oldUuid,
          skippedRows: skippedRows,
        );
        _playlistsDirty = true;
        _dirtyPlaylistUuids.add(canonical);
        if (canonical != oldUuid) _dirtyPlaylistUuids.add(oldUuid);
        _flushPlaylists();
        settings.lastSyncAt = DateTime.now().toIso8601String();
        lastError = '';
        return ForcePlaylistResult(
          localPlaylistId: newId ?? playlistId,
          canonicalUuid: canonical,
          skippedItems: skipped,
          unsyncedSources: unsyncedSources.length,
          mergedUuids: [
            for (final v in (data['merged_uuids'] as List? ?? const []))
              if (v is String) v
          ],
        );
      });
    });
  }

  /// 已进入退出收口：自动轮（tick/poke）停发，只放行 [syncBeforeExit] 自己
  /// 发起的 push 轮，避免收口期间又冒出新一轮抢在 exit 前重连/拉取。
  bool _draining = false;

  /// 收口已结束：进程即将退出，此后 [syncNow] 一律空操作。
  bool _exiting = false;

  /// 退出前的最后同步：把 outbox 里尚未确认的事件推完再退进程。
  ///
  /// `PlayerProvider.shutdown()` 刚落的最终断点与播放时长只在本机 outbox 里，
  /// 退进程会连同 2s 定时器一起带走——不在这里补推，最后一段进度就只能等下次
  /// 启动才回传。push-only：退出不需要远端快照，pull 只会拖长等退出的时间。
  ///
  /// 整轮封顶 [timeout]：服务端不可达时用户要的是「退出」，不是「等网络」；
  /// 失败静默，本机数据已落库，下次启动照样补推。
  Future<void> syncBeforeExit(
      {Duration timeout = const Duration(seconds: 5)}) async {
    if (_draining || _exiting) return;
    if (!settings.syncEnabled || api.baseUrl.isEmpty) return;
    _draining = true;
    // 先停表断 SSE：收口期间不再起新轮，迟到的 pull 也不会把长连接建回来。
    stop();
    final deadline = DateTime.now().add(timeout);
    var pending = 0;
    try {
      // 在飞的一轮可能是 pullOnly（推不动 outbox）或正卡在拉取：先等它收尾，
      // 否则下面的 syncNow 只会原样复用这一轮，一条也推不出去。
      final inflight = _inflight;
      if (inflight != null) {
        final left = deadline.difference(DateTime.now());
        if (left > Duration.zero) {
          try {
            await inflight.timeout(left);
          } catch (_) {}
        }
      }
      for (var attempt = 0; attempt < 2; attempt++) {
        final left = deadline.difference(DateTime.now());
        if (left <= Duration.zero) break;
        pending = await index.pendingOutboxCount();
        if (pending == 0) break;
        try {
          await syncNow(force: true, pushOnly: true).timeout(left);
        } catch (_) {}
        final after = await index.pendingOutboxCount();
        // 一条都没推掉（断网/服务端不可达）：同口径重试只会拖长退出。
        if (after >= pending) {
          pending = after;
          break;
        }
        pending = after;
      }
    } catch (e) {
      debugPrint('SyncEngine 退出前同步失败（忽略）：$e');
    } finally {
      _exiting = true;
      perfLog('sync.exit', 'pending=$pending');
    }
  }

  /// 启动序（Root boot 用）：等「已发起/在飞行」的首轮 pull 收尾，**不**再强制
  /// 发新一轮——旧 firstPull 在首轮飞行中会置 `_dirty`，完成后又整轮（push+pull）
  /// 重复跑一遍（冷启动徒增 DB/网络负载与回调）。带超时；未配对/网络失败/超时
  /// 按本机断点恢复。
  Future<void> awaitFirstPull(
      {Duration timeout = const Duration(seconds: 2)}) async {
    try {
      final inflight = _inflight;
      if (inflight != null) {
        await inflight.timeout(timeout);
        return;
      }
      // start() 被跳过（后台启动）或首轮已失败且从未成功拉过：补一轮 pullOnly。
      if (_lastPullAt != null) return;
      await syncNow(pullOnly: true, force: true).timeout(timeout);
    } catch (_) {
      // 未配对/网络失败/超时：按本机断点恢复。
    }
  }

  Future<void> _onTick() async {
    if (!settings.syncEnabled) {
      if (_sseSub != null || _sseConnecting || _sseRetryTimer != null) {
        _stopSse();
      }
      return;
    }
    if (!_appForeground && !_playing) return;
    if (_inflight != null) return;
    final now = DateTime.now();
    final failAt = _lastFailAt;
    if (failAt != null) {
      final backoff = exponentialBackoff(_failCount, cap: _maxBackoff);
      if (now.difference(failAt) < backoff) return;
    }
    final pulledAt = _lastPullAt;
    final needPull =
        pulledAt == null || now.difference(pulledAt) >= _pullInterval;
    // COUNT 走写隔离（含 acked 索引），主 isolate 不再每 2s 同步扫 outbox 表。
    final pending = await index.pendingOutboxCount();
    if (!_appForeground && !_playing) return; // 等待期间可能已退后台（未播放才停）
    if (pending > 0 || needPull) {
      unawaited(syncNow());
    }
  }

  Future<void> _run(
      {required bool pullOnly,
      required bool force,
      bool pushOnly = false}) async {
    if (!settings.syncEnabled) {
      _logIdle('同步开关关闭');
      return;
    }
    if (api.baseUrl.isEmpty) {
      _logIdle('未配置服务器地址');
      return;
    }
    // 设置同步从关到开（含备份导入/重启后恢复）：下一轮 pull 后补种服务端缺失键。
    final settingsSyncOn = settings.syncSettingsEnabled;
    if (settingsSyncOn && !_lastSettingsSyncEnabled) {
      _seedSettingsOnNextPull = true;
    }
    _lastSettingsSyncEnabled = settingsSyncOn;
    if (!force) {
      final failAt = _lastFailAt;
      if (failAt != null) {
        final backoff = exponentialBackoff(_failCount, cap: _maxBackoff);
        if (DateTime.now().difference(failAt) < backoff) {
          _logIdle('退避中（还剩 ${backoff.inSeconds}s）');
          return;
        }
      }
    }
    final sw = Stopwatch()..start();
    final clientId = await api.getClientId();
    perfLog('sync.run clientId', '${sw.elapsedMilliseconds}ms');
    if (clientId == null || clientId.isEmpty) {
      _logIdle('未配对（无 clientId）');
      return;
    }
    try {
      lastPushed = 0;
      final swPush = Stopwatch()..start();
      if (!pullOnly) await _push(clientId);
      perfLog('sync.run push',
          '${swPush.elapsedMilliseconds}ms pushed=$lastPushed');
      if (pushOnly) {
        // 退出收口：只到 push 为止。pull 的快照落库 + 回调会把已 teardown 的
        // 播放器（队列/历史/断点镜像）再动一遍，退出路径上纯属浪费与风险。
        settings.lastSyncAt = DateTime.now().toIso8601String();
        _failCount = 0;
        _lastFailAt = null;
        lastError = '';
        _noteNetworkResult(true);
        perfLog('sync.run total',
            '${sw.elapsedMilliseconds}ms pushOnly=true pushed=$lastPushed');
        return;
      }
      final swPull = Stopwatch()..start();
      await _pull(clientId);
      perfLog('sync.run pull',
          '${swPull.elapsedMilliseconds}ms songs=$lastPulledSongs playlists=$lastPulledPlaylists settings=$lastPulledSettings');
      final swFlush = Stopwatch()..start();
      _flushPlaylists();
      _flushSongStates();
      _flushBreakpoints();
      _flushSettings();
      perfLog('sync.run flushTotal', '${swFlush.elapsedMilliseconds}ms');
      settings.lastSyncAt = DateTime.now().toIso8601String();
      _lastPullAt = DateTime.now();
      _failCount = 0;
      _lastFailAt = null;
      lastError = '';
      _noteNetworkResult(true);
      perfLog(
          'sync.run total', '${sw.elapsedMilliseconds}ms pullOnly=$pullOnly');
    } catch (e) {
      _lastFailAt = DateTime.now();
      _failCount++;
      lastError = e.toString();
      _noteNetworkResult(false, e);
      perfLog('sync.run FAILED', '${sw.elapsedMilliseconds}ms $e');
      debugPrint('SyncEngine 同步失败（退避重试）：$e');
    } finally {
      await TrafficStats.instance.flush(reason: 'sync');
    }
  }

  Future<void> _push(String clientId) async {
    // 读写与 payload 解码都在写隔离（OutboxRow.payload 已是 Map）。
    final pending = await index.pendingOutbox();
    if (pending.isEmpty) return;

    // 同歌单断点事件的合并规则：
    // - 旧协议（无 intent）：只推最新一条（无 head/pending 语义，合并安全）；
    // - v2：真实操作（play_track/pause/resume/seek）**绝不丢弃**，只合并
    //   progress 心跳。真实操作被一条更晚的 progress 顶掉时，它的 op_id
    //   永远不会被服务端 ack，客户端 pending head 会卡死（远端 head 被
    //   永久 defer，重启也恢复）；progress 本身没有这个约束。
    final bpGroups = <String, List<OutboxRow>>{};
    for (final e in pending) {
      if (e.type != SyncEventTypes.breakpointSet) continue;
      final uuid = e.payload['playlist_uuid'];
      if (uuid is! String || uuid.isEmpty) continue;
      bpGroups.putIfAbsent(uuid, () => []).add(e);
    }
    final superseded = <String, List<String>>{};
    final coalesced = <String>{};
    for (final group in bpGroups.values) {
      if (group.length <= 1) continue;
      final hasV2 = group.any((e) => e.payload['intent'] != null);
      if (!hasV2) {
        final keep = group.last.eventUuid;
        superseded[keep] = [
          for (final e in group.take(group.length - 1)) e.eventUuid
        ];
        coalesced.addAll(superseded[keep]!);
        continue;
      }
      final kept = <OutboxRow>[
        for (final e in group)
          if (e.payload['intent'] != 'progress') e,
      ];
      // 只保留组末尾的那条 progress；更早的 progress 已被其后的真实操作
      // （或更新的心跳）覆盖。
      final tail = group.last;
      if (tail.payload['intent'] == 'progress') kept.add(tail);
      final keepIds = {for (final e in kept) e.eventUuid};
      final dropped = [
        for (final e in group)
          if (!keepIds.contains(e.eventUuid)) e.eventUuid,
      ];
      if (dropped.isEmpty) continue;
      superseded.putIfAbsent(kept.last.eventUuid, () => []).addAll(dropped);
      coalesced.addAll(dropped);
    }
    // 设置事件：同一键只推最后一条（滑条连续写只保留终值）。
    final settingGroups = <String, List<OutboxRow>>{};
    for (final e in pending) {
      if (e.type != SyncEventTypes.settingSet) continue;
      final key = e.payload['key'];
      if (key is String && key.isNotEmpty) {
        settingGroups.putIfAbsent(key, () => []).add(e);
      }
    }
    for (final group in settingGroups.values) {
      if (group.length <= 1) continue;
      final keep = group.last.eventUuid;
      final dropped = [
        for (final e in group.take(group.length - 1)) e.eventUuid
      ];
      superseded[keep] = dropped;
      coalesced.addAll(dropped);
    }
    final sendRows = [
      for (final e in pending)
        if (!coalesced.contains(e.eventUuid)) e,
    ];
    final sendByUuid = {for (final e in sendRows) e.eventUuid: e};
    // v2 回执按 playlist 键控；记录每个歌单本批的断点事件（merged 回调的
    // sent 基准）。同一歌单本批有多条断点事件时，历史只由最后一条携带：
    // 断网积压期间每条事件都按同一个未前进的已确认 base 算 deep_added
    // （后缀层层叠加 1/2/3），服务端 append 时没有 base 判重，逐条追加就会
    // 把旧歌重复写进历史。前面的条仍照常发（head 仲裁 / pending op 确认），
    // 只剥掉历史字段。
    final sentBpByPlaylist = <String, OutboxRow>{};
    final carrierByPlaylist = <String, OutboxRow>{};
    for (final e in sendRows) {
      if (e.type != SyncEventTypes.breakpointSet) continue;
      final uuid = e.payload['playlist_uuid'];
      if (uuid is! String || uuid.isEmpty) continue;
      sentBpByPlaylist[uuid] = e;
      if (_bpPayloadHasHistory(e.payload)) {
        carrierByPlaylist[uuid] = e;
      }
    }
    for (final entry in carrierByPlaylist.entries) {
      sentBpByPlaylist[entry.key] = entry.value;
    }
    // 发给服务端的断点载荷：非 carrier 剥掉历史字段（不改 outbox 原值，失败
    // 重试会重新计算）。
    Map<String, dynamic> sendPayload(OutboxRow e) {
      if (e.type != SyncEventTypes.breakpointSet) return e.payload;
      final uuid = e.payload['playlist_uuid'];
      if (uuid is! String || uuid.isEmpty) return e.payload;
      final carrier = carrierByPlaylist[uuid];
      if (carrier == null || carrier.eventUuid == e.eventUuid) {
        return e.payload;
      }
      return Map<String, dynamic>.of(e.payload)
        ..remove('deep_list')
        ..remove('deep_added')
        ..remove('base_deep_list');
    }

    // 排查「旧数据覆盖服务端新数据」：先记录本批要推什么、时间戳是多少。
    final byType = <String, int>{};
    for (final e in sendRows) {
      byType[e.type] = (byType[e.type] ?? 0) + 1;
    }
    perfLog('push.batch',
        'n=${pending.length} send=${sendRows.length} coalesced=${coalesced.length} $byType');
    for (final e in sendRows) {
      if (e.type != SyncEventTypes.breakpointSet) continue;
      final p = sendPayload(e);
      perfLog('push.breakpoint',
          'uuid=${e.eventUuid} playlist=${p['playlist_uuid']} ref=${p['source_ref']} pos=${p['position_ms']}ms base=${p['base_deep_list'] is List ? (p['base_deep_list'] as List).length : -1} added=${p['deep_added'] is List ? (p['deep_added'] as List).length : -1} occurred=${e.occurredAt}');
    }
    final data = await api.syncPush(clientId, [
      for (final e in sendRows)
        {
          'event_uuid': e.eventUuid,
          'device_client_id': clientId,
          'type': e.type,
          'occurred_at': e.occurredAt,
          'payload': sendPayload(e),
        }
    ]);
    if (data == null) throw Exception('push 无响应');
    _noteServerTime(data['server_time']);
    await _noteBreakpointProtocol(data);
    _notePushProtocol(data);
    final breakpointProtocol =
        (data['breakpoint_protocol'] as num?)?.toInt() == 2;
    final applied = _strList(data['applied']);
    final duplicates = _strList(data['duplicates']);
    final acked = {...applied, ...duplicates};
    final remove = <String>{...acked};
    for (final entry in superseded.entries) {
      if (acked.contains(entry.key)) remove.addAll(entry.value);
    }
    await index.deleteOutbox(remove);
    lastPushed = acked.length;
    perfLog('push.ack',
        'applied=${applied.length} duplicates=${duplicates.length} removed=${remove.length} cursor=${data['cursor']}');
    final rejected = data['rejected'];
    if (rejected is List) {
      final uuids = [
        for (final r in rejected)
          if (r is Map && r['event_uuid'] is String) r['event_uuid'] as String
      ];
      await index.deadLetterOutbox(uuids);
      if (uuids.isNotEmpty) {
        // 拒绝是终态：事件已从 outbox 删除，不会重发（见
        // LocalIndex.deadLetterOutbox）。这里只留诊断日志与断点回调。
        debugPrint('SyncEngine 服务端拒绝并丢弃事件：$uuids');
        perfLog(
            'push.rejected',
            [
              for (final r in rejected)
                if (r is Map) '${r['event_uuid']}=${r['reason']}'
            ].join(' | '));
        final rejectedOps = <String, String>{};
        for (final uuid in uuids) {
          final row = sendByUuid[uuid];
          if (row?.type != SyncEventTypes.breakpointSet) continue;
          final playlist = row!.payload['playlist_uuid'];
          if (playlist is String && playlist.isNotEmpty) {
            final op = row.payload['op_id'];
            rejectedOps[playlist] = op is String ? op : '';
          }
        }
        if (rejectedOps.isNotEmpty && !_draining) {
          onBreakpointRejected?.call(rejectedOps);
        }
      }
    }
    final corrections = data['corrections'];
    if (corrections is Map && corrections.isNotEmpty) {
      perfLog('push.corrections', 'n=${corrections.length}');
      for (final v in corrections.values) {
        if (v is Map<String, dynamic>) await _applySnapshot(v, clientId);
      }
    }

    // v2 回执：按 playlist 返回权威 head+history。无条件落镜像（含本设备
    // 自己的 op，快照可能已并入对端历史），再交给播放器按版本应用。
    final v2Breakpoints = data['breakpoints'];
    final v2Handled = <String>{};
    if (breakpointProtocol &&
        v2Breakpoints is Map &&
        v2Breakpoints.isNotEmpty) {
      perfLog('push.breakpointsV2', 'n=${v2Breakpoints.length}');
      for (final entry in v2Breakpoints.entries) {
        final uuid = entry.key;
        final raw = entry.value;
        if (uuid is! String || raw is! Map) continue;
        final snap = raw.cast<String, dynamic>();
        v2Handled.add(uuid);
        try {
          await index.applyPlaystateMirror(snap, force: true);
        } catch (e) {
          debugPrint('SyncEngine v2 断点镜像落库失败：$e');
        }
        final sentRow = sentBpByPlaylist[uuid];
        final sent = sentRow?.payload['deep_list'];
        // 收口路径上播放器已 teardown：镜像已落库，回执交给下次启动自行收敛。
        final cb = _draining ? null : onBreakpointSnapshot;
        if (cb != null) {
          try {
            await cb(snap, sent is List ? sent : null);
          } catch (e) {
            debugPrint('SyncEngine v2 断点快照应用失败：$e');
          }
        }
        perfLog('push.breakpointsV2.apply',
            'playlist=$uuid head=${snap['head_rev']} history=${snap['history_rev']} headOp=${snap['head_op_id']} historyIncluded=${snap['history_included']}');
      }
      // v2 的快照含权威历史分支，不再走下面的旧 base 盲推进；base 由播放器
      // 在合并历史/采用快照后按服务端分支显式对齐。
    }
    // 已处理的断点事件要回报 op_id：只清匹配的 pending，避免快照里出现
    // 别家 head 时误清新开播（更晚）的本地操作。必须在快照回调之后调用。
    if (breakpointProtocol && acked.isNotEmpty) {
      final ackedOps = <String, String>{};
      for (final uuid in acked) {
        final row = sendByUuid[uuid];
        if (row?.type != SyncEventTypes.breakpointSet) continue;
        final playlist = row!.payload['playlist_uuid'];
        final opId = row.payload['op_id'];
        if (playlist is String && playlist.isNotEmpty && opId is String) {
          ackedOps[playlist] = opId;
        }
      }
      if (ackedOps.isNotEmpty) {
        final cb = _draining ? null : onBreakpointAcked;
        if (cb != null) {
          try {
            await cb(ackedOps);
          } catch (e) {
            debugPrint('SyncEngine v2 断点 ack 回报失败：$e');
          }
        }
      }
    }

    // 深层列表合并回执：与 corrections 分开、无条件强制落镜像，并回调播放器
    // 合并历史。即使 device_client_id 是本设备也不能走自写回声过滤——快照里含
    // 对端分支；base 由播放器采用后推进，避免把未采用的远端分支写进 base。
    final merged = data['merged'];
    final mergedUuids = <String>{};
    if (merged is Map && merged.isNotEmpty) {
      perfLog('push.merged', 'n=${merged.length}');
      for (final entry in merged.entries) {
        final eventUuid = entry.key;
        final raw = entry.value;
        if (eventUuid is! String || raw is! Map) continue;
        final snap = raw.cast<String, dynamic>();
        try {
          await index.applyPlaystateMirror(snap, force: true);
        } catch (e) {
          // 快照落库失败也要继续回调合并历史，避免一条坏回执拖垮整轮 ack。
          debugPrint('SyncEngine merged 镜像落库失败：$e');
        }
        mergedUuids.add(eventUuid);
        // 不置 _breakpointsDirty：merged 只补历史，不能触发
        // applyNewerMirrorIfAny 切歌/seek（尤其非当前歌单的回执）。
        final sent = sendByUuid[eventUuid]?.payload['deep_list'];
        final cb = _draining ? null : onBreakpointMerged;
        if (cb != null) {
          try {
            await cb(snap, sent is List ? sent : const []);
          } catch (e) {
            // 回执已落镜像；运行时历史合并失败不应让整轮 push 失败
            //（事件已删除，重试也不会再收到同一条 merged）。base 保持旧值，
            // 下一轮按全量/前缀重新收敛。
            debugPrint('SyncEngine merged 历史应用失败：$e');
          }
        }
        perfLog('push.merged.apply',
            'uuid=$eventUuid playlist=${snap['client_uuid']} deep=${(snap['deep_list'] as List?)?.length ?? 0}');
      }
    }
    // 已推断点：base 对齐本设备刚推的全量分支（不跟服务端 merged，避免
    // 本机尚未采用的远端分支让旧列表被误判为非追加）。merged 用回调里
    // 实际采用后的本地列表更新 base。
    for (final row in sendRows) {
      if (row.type != SyncEventTypes.breakpointSet ||
          !acked.contains(row.eventUuid) ||
          mergedUuids.contains(row.eventUuid)) {
        continue;
      }
      final uuid = row.payload['playlist_uuid'];
      final deep = row.payload['deep_list'];
      if (uuid is String &&
          uuid.isNotEmpty &&
          deep is List &&
          !v2Handled.contains(uuid)) {
        try {
          await index.setBreakpointBaseDeepList(uuid, jsonEncode(deep));
        } catch (e) {
          debugPrint('SyncEngine 断点 base 更新失败：$e');
        }
      }
    }
    _flushSources();
    _flushBreakpoints();
  }

  void _flushSources() {
    if (!_sourcesDirty) return;
    _sourcesDirty = false;
    final sw = Stopwatch()..start();
    onSourcesApplied?.call();
    perfLog('flush.sources', '${sw.elapsedMilliseconds}ms');
  }

  /// 断点变更统一出口（pull 批量与 push corrections 共用）。
  void _flushBreakpoints() {
    if (!_breakpointsDirty) return;
    _breakpointsDirty = false;
    final sw = Stopwatch()..start();
    onBreakpointsApplied?.call();
    perfLog('flush.breakpoints', '${sw.elapsedMilliseconds}ms');
  }

  /// 歌单变更统一出口：pull 与 push 回包 corrections 共用，
  /// 本轮结束时最多触发一次回调（携带本轮变更的 uuid 集合）。
  void _flushPlaylists() {
    if (!_playlistsDirty) return;
    _playlistsDirty = false;
    final uuids = Set<String>.of(_dirtyPlaylistUuids);
    _dirtyPlaylistUuids.clear();
    final sw = Stopwatch()..start();
    onPlaylistsApplied?.call(uuids);
    perfLog('flush.playlists', '${sw.elapsedMilliseconds}ms n=${uuids.length}');
  }

  /// 歌曲权重变更统一出口（pull 批量与 push corrections 共用）。
  void _flushSongStates() {
    if (!_songStatesDirty) return;
    _songStatesDirty = false;
    final sw = Stopwatch()..start();
    onSongStatesApplied?.call();
    perfLog('flush.songStates', '${sw.elapsedMilliseconds}ms');
  }

  /// 设置变更落库后的 UI/播放器刷新（按变化键分派）。
  void _flushSettings() {
    if (!_settingsDirty) return;
    _settingsDirty = false;
    final keys = Set<String>.from(_dirtySettingKeys);
    _dirtySettingKeys.clear();
    if (keys.isEmpty) return;
    final sw = Stopwatch()..start();
    onSettingsApplied?.call(keys);
    perfLog('flush.settings',
        '${sw.elapsedMilliseconds}ms n=${keys.length} ${keys.join(",")}');
  }

  Future<void> _pull(String clientId) async {
    final swAll = Stopwatch()..start();
    var cursor = settings.syncCursor;
    var pages = 0;
    lastPulledSongs = 0;
    lastPulledPlaylists = 0;
    lastPulledSettings = 0;
    // 跨页实体去重：服务端只在**单页内**按实体去重（页内 LinkedHashSet），
    // 同一实体的事件横跨多页时会重复回包同一快照。这里按实体身份去重，
    // 重复的只计数不重复落库（省写事务与 UI 线程的映射/等待）。
    final seenSongs = <String>{};
    final seenPlaylists = <String>{};
    final seenSources = <String>{};
    final seenStates = <String>{};
    final seenSettings = <String>{};
    final serverSettingKeys = <String>{};
    // 本机优先 guard：本轮 push 已先执行，其 ack 的实体不在此集内；
    // 仍有未推事件的实体跳过 pull 快照（等下一轮收敛）。
    final knownHistoryRevs = index.mirrorHistoryRevs();
    var settingsFullSeen = false;
    final guard = await _pendingGuardKeys();
    var guardedSongs = 0;
    var guardedPlaylists = 0;
    var guardedSources = 0;
    var guardedStates = 0;
    var guardedSettings = 0;
    var appliedSettings = 0;
    var selfStates = 0;
    while (true) {
      final swFetch = Stopwatch()..start();
      // 首轮（cursor=0）或设置补种轮请求全量设置；后续页走增量（事件里的变更键）。
      final requestSettingsFull =
          pages == 0 && (_seedSettingsOnNextPull || cursor == 0);
      final data = await api.syncPull(
        cursor,
        historyRevs: knownHistoryRevs,
        settingsDelta: true,
        settingsFull: requestSettingsFull,
      );
      final fetchMs = swFetch.elapsedMilliseconds;
      if (data == null) throw Exception('pull 无响应');
      _noteServerTime(data['server_time']);
      await _noteBreakpointProtocol(data);
      _notePushProtocol(data);
      final pullV2 = (data['breakpoint_protocol'] as num?)?.toInt() == 2;
      final settingsProtocol =
          (data['settings_protocol'] as num?)?.toInt() ?? 0;
      final settingsRespFull =
          settingsProtocol < 2 || data['settings_full'] == true;
      if (settingsRespFull) settingsFullSeen = true;
      final rawSongs =
          data['songs'] is List ? (data['songs'] as List).length : 0;
      final rawSources =
          data['sources'] is List ? (data['sources'] as List).length : 0;
      final rawPlaylists =
          data['playlists'] is List ? (data['playlists'] as List).length : 0;
      final rawStates =
          data['playstates'] is List ? (data['playstates'] as List).length : 0;
      perfLog('pull.page fetch',
          'page=$pages cursor=$cursor ${fetchMs}ms songs=$rawSongs sources=$rawSources playlists=$rawPlaylists states=$rawStates');
      // 歌曲权重：整页收集为一批，单事务落库（一次 fsync 取代逐行 autocommit）；
      // 字段映射与落库在写隔离内（applySongSnapshotsRaw）。
      final swSongs = Stopwatch()..start();
      final songs = data['songs'];
      if (songs is List) {
        final batch = <Map<String, dynamic>>[];
        for (final s in songs) {
          if (s is! Map) continue;
          final m = s.cast<String, dynamic>();
          final ref = m['source_ref'];
          if (ref is! String || ref.isEmpty) continue;
          if (!seenSongs.add('${m['source_id'] ?? ''}|$ref')) continue;
          // 本机优先：本地有未推权重事件的歌，旧快照不覆盖本地脏行。
          final songKey = syncEntityKey('song.state', m);
          if (songKey != null && guard.songs.contains(songKey)) {
            guardedSongs++;
            continue;
          }
          batch.add(m);
        }
        if (batch.isNotEmpty) {
          await index.applySongSnapshotsRaw(batch);
          lastPulledSongs += batch.length;
          _songStatesDirty = true;
        }
        perfLog('pull.page songs',
            '${swSongs.elapsedMilliseconds}ms applied=${batch.length}');
      }
      final swSources = Stopwatch()..start();
      final sources = data['sources'];
      if (sources is List) {
        var applied = 0;
        for (final s in sources) {
          if (s is! Map) continue;
          final m = s.cast<String, dynamic>();
          final uuid = m['client_uuid'] as String?;
          if (uuid == null || uuid.isEmpty || !seenSources.add(uuid)) continue;
          if (guard.sources.contains(uuid)) {
            guardedSources++;
            continue;
          }
          await _applySource(m);
          applied++;
        }
        perfLog('pull.page sources',
            '${swSources.elapsedMilliseconds}ms applied=$applied');
      }
      final swPlaylists = Stopwatch()..start();
      final playlists = data['playlists'];
      if (playlists is List) {
        final batch = <Map<String, dynamic>>[];
        for (final p in playlists) {
          if (p is! Map) continue;
          final m = p.cast<String, dynamic>();
          final uuid = m['client_uuid'] as String?;
          if (uuid == null || uuid.isEmpty || !seenPlaylists.add(uuid)) {
            continue;
          }
          // 不再因本机有 pending 而跳过整单快照（那会推进 cursor 后永久丢失远端变更）；
          // 落库层会把未确认的本地条目操作重放到服务端状态上，并在合并时保留本地独占项。
          batch.add(m);
          _dirtyPlaylistUuids.add(uuid);
        }
        if (batch.isNotEmpty) {
          // 等本地歌单「写库 + outbox 入队」整段完成，避免快照恰好插在两步之间。
          await PlaylistMutationGate.waitIdle();
          await index.applyPlaylistSnapshots(batch);
          lastPulledPlaylists += batch.length;
          _playlistsDirty = true;
        }
        perfLog('pull.page playlists',
            '${swPlaylists.elapsedMilliseconds}ms applied=${batch.length}');
      }
      final swStates = Stopwatch()..start();
      final states = data['playstates'];
      if (states is List) {
        var applied = 0;
        for (final st in states) {
          if (st is! Map) continue;
          final m = st.cast<String, dynamic>();
          final uuid = m['client_uuid'] as String?;
          if (uuid == null || uuid.isEmpty || !seenStates.add(uuid)) continue;
          if (guard.states.contains(uuid)) {
            guardedStates++;
            continue;
          }
          // F2 自写回声过滤：快照来源是本设备则不入镜像（本机运行时/断点
          // 必然不旧于它；入镜像只会招来“自己套用自己的旧快照”）。
          // v2 例外：同一 head 的快照可能已合并对端历史，且 rev 可安全去重。
          final device = m['device_client_id'];
          if (!pullV2 && device is String && device == clientId) {
            selfStates++;
            continue;
          }
          await index.applyPlaystateMirror(m);
          _breakpointsDirty = true;
          applied++;
        }
        perfLog('pull.page states',
            '${swStates.elapsedMilliseconds}ms applied=$applied');
      }
      final swSettings = Stopwatch()..start();
      final settingRows = data['settings'];
      if (settingRows is List) {
        for (final raw in settingRows) {
          if (raw is! Map) continue;
          final m = raw.cast<String, dynamic>();
          final key = m['setting_key'];
          final value = m['setting_value'];
          if (key is! String || value is! String || key.isEmpty) continue;
          // 记录回包出现的服务端键（全量=全部键；增量=本页变更键）：补种时只认
          // 服务端已有键，避免本机值覆盖远端（含跨页期间新增的键）。
          serverSettingKeys.add(key);
          if (!seenSettings.add(key)) continue;
          if (!SyncableSettings.isSyncable(key)) continue;
          if (!_categoryEnabled(key)) continue;
          if (guard.settings.contains(key)) {
            guardedSettings++;
            continue;
          }
          final changed = SyncableSettings.themeKeys.contains(key)
              ? await (applyExternalSetting?.call(key, value) ??
                  Future<bool>.value(false))
              : settings.applyRemoteSetting(key, value);
          if (changed) {
            _dirtySettingKeys.add(key);
            _settingsDirty = true;
            lastPulledSettings++;
            appliedSettings++;
          }
        }
        perfLog('pull.page settings',
            '${swSettings.elapsedMilliseconds}ms applied=$appliedSettings');
      }
      cursor = (data['cursor'] as num?)?.toInt() ?? cursor;
      settings.syncCursor = cursor;
      pages++;
      if (data['has_more'] != true || pages >= _maxPullPages) break;
    }
    if (_seedSettingsOnNextPull && settingsFullSeen) {
      final seeded =
          await _seedMissingSettings(serverSettingKeys, guard.settings);
      _seedSettingsOnNextPull = false;
      if (seeded > 0) poke();
    }
    _flushSources();
    perfLog('pull.total',
        '${swAll.elapsedMilliseconds}ms pages=$pages cursor=$cursor guardedSongs=$guardedSongs playlists=$guardedPlaylists sources=$guardedSources states=$guardedStates settings=$lastPulledSettings guardedSettings=$guardedSettings appliedSettings=$appliedSettings selfStates=$selfStates');
  }

  /// 首次开启设置同步/新开类目：服务端没有的键用本机当前值补种，
  /// 已有键不动（避免新设备把旧设备已同步的偏好覆盖掉）。
  Future<int> _seedMissingSettings(
      Set<String> serverKeys, Set<String> pendingKeys) async {
    if (!settings.syncSettingsEnabled) return 0;
    var seeded = 0;
    for (final key in SyncableSettings.keys) {
      if (!_categoryEnabled(key)) continue;
      if (serverKeys.contains(key) || pendingKeys.contains(key)) continue;
      final value = SyncableSettings.themeKeys.contains(key)
          ? await readExternalSetting?.call(key)
          : index.settingsGet(key);
      if (value == null) continue;
      await index.enqueueOutbox(SyncEventTypes.settingSet, {
        'key': key,
        'value': value,
      });
      seeded++;
    }
    return seeded;
  }

  /// 服务端时钟校准：push/pull 回包的 `server_time` 与本地钟的差值即偏移，
  /// 交给 outbox 入队口修正后续事件时间戳（旧服务端无该字段则忽略，
  /// 退化为本地钟）。解析失败同样忽略，不阻塞同步。
  /// 每次校准打一条日志：排查客户端钟偏移导致 LWW 误判（旧数据覆盖新数据）用。
  void _noteServerTime(Object? v) {
    if (v is! String || v.isEmpty) return;
    final serverNow = DateTime.tryParse(v);
    if (serverNow == null) return;
    final skew = serverNow.difference(DateTime.now());
    index.setClockSkew(skew);
    perfLog('sync.clockSkew', '${skew.inMilliseconds}ms server_time=$v');
  }

  /// 待推实体 guard（本机优先）：从 outbox 按服务端同规则算实体键。
  /// 读失败不阻塞同步——退化为既有无条件应用，下轮收敛。
  Future<
      ({
        Set<String> songs,
        Set<String> sources,
        Set<String> playlists,
        Set<String> states,
        Set<String> settings
      })> _pendingGuardKeys() async {
    final songs = <String>{};
    final sources = <String>{};
    final playlists = <String>{};
    final states = <String>{};
    final settings = <String>{};
    try {
      final pending = await index.pendingOutbox();
      for (final e in pending) {
        final k = syncEntityKey(e.type, e.payload);
        if (k == null) continue;
        if (k.startsWith('song|')) {
          songs.add(k);
        } else if (k.startsWith('playlist|')) {
          playlists.add(k.substring('playlist|'.length));
        } else if (k.startsWith('breakpoint|')) {
          states.add(k.substring('breakpoint|'.length));
        } else if (k.startsWith('source|')) {
          sources.add(k.substring('source|'.length));
        } else if (k.startsWith('setting|')) {
          settings.add(k.substring('setting|'.length));
        }
      }
    } catch (_) {
      // guard 是保护性跳过，读不到就按全量应用处理。
    }
    return (
      songs: songs,
      sources: sources,
      playlists: playlists,
      states: states,
      settings: settings
    );
  }

  /// push correction 回执的快照落库（形状判分）：
  /// 含 kind+address=播放源，含 items=歌单，含 position_ms=断点，含 like_streak=歌曲权重。
  /// 落库一律走服务端原始形态直通写隔离（与 pull 同一路径）。
  /// 每条 correction 都是「服务端判我方事件输」的证据，记录关键字段供时间线对齐。
  /// [clientId] 本设备号（F2 自写回声过滤用；未知则不过滤）。
  Future<void> _applySnapshot(Map<String, dynamic> s,
      [String? clientId]) async {
    if (s.containsKey('kind') && s.containsKey('address')) {
      perfLog('push.correction',
          'source uuid=${s['client_uuid']} kind=${s['kind']} address=${s['address']} deleted=${s['deleted']}');
      await _applySource(s);
    } else if (s.containsKey('items')) {
      final uuid = s['client_uuid'] as String?;
      if (uuid == null || uuid.isEmpty) return;
      perfLog('push.correction',
          'playlist uuid=$uuid name=${s['name']} sync_ver=${s['sync_ver']} items=${(s['items'] as List?)?.length}');
      await PlaylistMutationGate.waitIdle();
      await index.applyPlaylistSnapshots([s]);
      _playlistsDirty = true;
      _dirtyPlaylistUuids.add(uuid);
    } else if (s.containsKey('position_ms')) {
      perfLog('push.correction',
          'breakpoint playlist=${s['client_uuid']} device=${s['device_client_id']} pos=${s['position_ms']} updated=${s['updated_at']} lastEvent=${s['last_event_at']}');
      // F2 自写回声过滤：correction 回的是当前赢家行；赢家是本设备时本机状态
      // 必然不旧于它，无需入镜像（否则可能触发套用自己的旧快照）。
      final device = s['device_client_id'];
      if (clientId != null && device is String && device == clientId) {
        perfLog('push.correction.skipSelf',
            'breakpoint playlist=${s['client_uuid']} device=$device');
        return;
      }
      await index.applyPlaystateMirror(s);
      _breakpointsDirty = true;
    } else if (s.containsKey('like_streak')) {
      final ref = s['source_ref'];
      if (ref is! String || ref.isEmpty) return;
      perfLog('push.correction',
          'song ref=$ref weight=${s['weight']} fav=${s['is_favorite']} frozen=${s['frozen']}');
      await index.applySongSnapshotRaw(s);
      _songStatesDirty = true;
    } else if (s.containsKey('setting_key')) {
      final key = s['setting_key'];
      final value = s['setting_value'];
      if (key is String &&
          value is String &&
          SyncableSettings.isSyncable(key) &&
          _categoryEnabled(key)) {
        final changed = SyncableSettings.themeKeys.contains(key)
            ? await (applyExternalSetting?.call(key, value) ??
                Future<bool>.value(false))
            : settings.applyRemoteSetting(key, value);
        if (changed) {
          perfLog('push.correction', 'setting key=$key');
          _dirtySettingKeys.add(key);
          _settingsDirty = true;
        }
      }
    }
  }

  Future<void> _applySource(Map<String, dynamic> s) async {
    final uuid = s['client_uuid'] as String?;
    final kind = s['kind'] as String?;
    final address = s['address'] as String?;
    if (uuid == null || uuid.isEmpty || kind == null || address == null) return;
    final config = s['config'];
    final changed = await index.applySourceSnapshot(
      uuid: uuid,
      kind: kind,
      name: s['name'] as String?,
      address: address,
      config: config is Map ? config.cast<String, dynamic>() : null,
      enabled: s['enabled'] != false,
      deleted: s['deleted'] == true,
    );
    if (changed) _sourcesDirty = true;
  }

  static List<String> _strList(Object? v) => [
        for (final e in (v is List ? v : const []))
          if (e is String) e
      ];

  /// 断点载荷是否携带历史字段（决定同歌单里由哪条事件当历史 carrier）。
  static bool _bpPayloadHasHistory(Map<String, dynamic> p) =>
      p['deep_list'] is List ||
      p['deep_added'] is List ||
      p['base_deep_list'] is List;
}

/// 手动强制同步结果（UI toast 展示用）。
class ForcePlaylistResult {
  final int localPlaylistId;
  final String canonicalUuid;
  final int skippedItems;
  final int unsyncedSources;
  final List<String> mergedUuids;
  const ForcePlaylistResult({
    required this.localPlaylistId,
    required this.canonicalUuid,
    required this.skippedItems,
    required this.unsyncedSources,
    required this.mergedUuids,
  });
}
