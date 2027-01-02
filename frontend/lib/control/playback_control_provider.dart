import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart'
    show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;

import '../data/sources/meta_enrich.dart';
import '../data/sources/music_source.dart';
import '../models/song.dart';
import '../providers/direct_source_manager.dart';
import '../providers/player_provider.dart';
import '../services/api_client.dart';
import '../services/log_buffer.dart';
import '../services/playback_latency/monotonic_clock.dart';
import '../services/playback_latency/playback_latency_context.dart';
import '../services/playback_latency/playback_latency_logger.dart';
import '../services/playback_latency/playback_latency_probe.dart';
import '../services/sse_parser.dart';
import '../services/server_settings.dart';
import '../utils/lrc_parser.dart';
import '../utils/platform_info.dart';
import '../widgets/app_toast.dart';
import '../widgets/lyrics_view.dart';
import 'control_clock.dart';
import 'control_models.dart';
import 'output_latency_calibration.dart';
import 'playback_executor.dart';
import 'playback_ingress_gate.dart';

/// 当前播放控制归属。
enum PlaybackControlMode { local, remoteController, remoteTarget, group }

/// 齐播连续闭环（PI）控制器：输入「本地位置 - 期望位置」偏差（毫秒）与经过
/// 时间，输出播放倍率（1.0 为标准速率）。
///
/// 与旧的阈值/按偏差折算倍率相比：
/// - 小偏差不再被 60ms 死区整体忽略，也不设 0.2% 最小倍率台阶；
/// - P 项快速收敛、I 项学习设备长期时钟速率差（如某端音频时钟慢 0.04%）；
/// - 6ms 死区与 ±5% 限幅避免持续抖动和明显听感变化；
/// - 输出倍率连续，由负反馈闭环保证不越过目标。
class GroupSyncController {
  GroupSyncController({
    this.deadbandMs = 6,
    this.maxRateDelta = 0.05,
    this.kp = 1.2,
    this.ki = 0.1,
    this.maxIntegral = 0.01,
  });

  final double deadbandMs;
  final double maxRateDelta;
  final double kp;
  final double ki;
  final double maxIntegral;

  double _rate = 1.0;
  double _integral = 0;

  double get rate => _rate;
  double get integral => _integral;

  void reset() {
    _rate = 1.0;
    _integral = 0;
  }

  double update({required double errorMs, required double dtSeconds}) {
    if (dtSeconds <= 0 || !errorMs.isFinite) return _rate;
    final dt = dtSeconds.clamp(0.02, 1.0).toDouble();
    final error = errorMs;
    if (error.abs() > deadbandMs) {
      _integral = (_integral + ki * (error / 1000.0) * dt)
          .clamp(-maxIntegral, maxIntegral)
          .toDouble();
      final control = _integral + kp * (error / 1000.0);
      _rate = (1.0 - control)
          .clamp(1.0 - maxRateDelta, 1.0 + maxRateDelta)
          .toDouble();
    } else {
      // 死区内不再施加 P 踢动，但保留积分学到的长期偏置，避免温度/晶振差
      // 把误差反复推到死区边缘。
      _rate = (1.0 - _integral)
          .clamp(1.0 - maxRateDelta, 1.0 + maxRateDelta)
          .toDouble();
    }
    return _rate;
  }
}

/// 多设备播控代理：唯一持有控制流、会话、租约与齐播时间线的客户端状态机。
///
/// 它同时实现 [PlaybackIngressGate]：本机 UI 的播放调用可经由它路由到
/// 远端/齐播，最终所有路径都进入 [PlaybackExecutor] 调用同一个 PlayerProvider。
class PlaybackControlProvider extends ChangeNotifier
    with WidgetsBindingObserver
    implements PlaybackIngressGate {
  final ApiClient api;
  final ServerSettings serverSettings;
  final DirectSourceManager direct;
  final PlayerProvider player;

  /// 可选：控制会话/续播开始前触发一次同步（flush+拉取歌单/断点基线）。
  final Future<void> Function()? syncBaseline;

  PlaybackControlProvider({
    required this.api,
    required this.serverSettings,
    required this.direct,
    required this.player,
    this.syncBaseline,
  }) {
    _resolver = PlanResolver(direct);
    _executor = PlaybackExecutor(player);
    _dispatcher = PlaybackDispatcher();
    _lastBaseUrl = serverSettings.baseUrl;
    player.attachIngressGate(this);
    player.attachSystemMediaSuppressed(() => _suppressSystemMedia);
    player.attachPlaybackLatencyContext(
      clockReader: _latencyClockSnapshot,
      groupContextReader: _latencyGroupContext,
    );
    player.attachLatencySnapshotListener(_onLatencyProbeSnapshot);
    final initialCal = _groupOutputCal.current;
    _groupSeenCalRevision = initialCal.revision;
    _groupSeenCalOffsetMs = initialCal.offsetMs;
    player.addListener(_onPlayerChanged);
    serverSettings.addListener(_onServerSettingsChanged);
  }

  late final PlanResolver _resolver;
  late final PlaybackExecutor _executor;
  late final PlaybackDispatcher _dispatcher;

  bool _started = false;
  bool _disposed = false;
  String _lastBaseUrl = '';
  String? _selfId;

  // ---------- 能力 / 在线 ----------
  bool _serverCapable = false;
  bool _connected = false;
  bool _sseConnecting = false;
  bool _paired = false;
  int _sseGen = 0;
  StreamSubscription<SseEvent>? _sseSub;
  Timer? _idleTimer;
  Timer? _reconnectTimer;
  Timer? _lossTimer;
  Timer? _controllerLostTimer;
  int _failCount = 0;
  Future<void> _eventChain = Future.value();
  Future<void> _refreshDevicesChain = Future.value();
  final Map<String, int> _lastErrorLogMs = {};
  String _lastPresenceSummary = '';
  int _lastSseEventAtMs = 0;
  int _lastHeartbeatAtMs = 0;
  int _heartbeatCount = 0;
  int _connectedAtMs = 0;
  int _downSinceMs = 0;
  int _reconnectScheduled = 0;

  void _logInfo(String message) => debugPrint('[control] $message');

  /// 播控失败统一写入日志缓冲区的 ERROR 级别，确保 log.txt 能看到原因，
  /// 不再被空的 catch (_) {} 静默吞掉。
  void _logError(String message) {
    LogBuffer.instance.append('ERROR', '[control] $message');
  }

  void _logErrorThrottled(String key, String message,
      {Duration interval = const Duration(seconds: 10)}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = _lastErrorLogMs[key] ?? 0;
    if (now - last < interval.inMilliseconds) return;
    _lastErrorLogMs[key] = now;
    _logError(message);
  }

  /// 会话/续播前尝试同步一次歌单与断点基线：失败记录 ERROR 但不阻断控制
  /// （离线/同步关闭时仍允许已有本地歌单的续播，退出合并继续由同步收敛）。
  Future<void> _syncControlBaseline(String reason) async {
    final sync = syncBaseline;
    if (sync == null) return;
    final sw = Stopwatch()..start();
    try {
      await sync().timeout(const Duration(seconds: 4));
      _logInfo(
          'baseline sync ok reason=$reason cost=${sw.elapsedMilliseconds}ms');
    } catch (e) {
      _logError('baseline sync failed reason=$reason: $e');
    }
  }

  // ---------- 设备 ----------
  List<ControlDevice> _devices = const [];
  String _devicesUiSignature = '';

  // ---------- 会话 ----------
  ControlSession? _session;
  ControlSession? _groupSetup;

  /// 设备卡片上的齐播候选选择（协同播放面板与已配对设备页共用）。
  final Set<String> _groupSelectionDraft = {};
  String? _groupAutoStartSid;
  Future<void>? _groupAutoStartFuture;

  /// 齐播准备期间胶囊/光晕仍保持进入准备前的状态（例如从遥控发起准备时仍显示
  /// 遥控中，不带齐播光晕），但不参与播放控制路由，实际模式仍按 [_session] 计算。
  PlaybackControlMode? _setupChromeMode;

  ControlSession? get session => _session;
  ControlSession? get groupSetup => _groupSetup;

  Set<String> get groupSelection => Set.unmodifiable(_groupSelectionDraft);
  String get groupSelectionSignature =>
      (_groupSelectionDraft.toList()..sort()).join('\u001e');
  bool isGroupSelected(String? deviceId) =>
      deviceId != null && _groupSelectionDraft.contains(deviceId);

  void toggleGroupSelection(String deviceId) {
    if (_groupSelectionDraft.remove(deviceId)) {
      notifyListeners();
      return;
    }
    if (deviceId == _selfId || _groupSetup != null) return;
    final d = deviceById(deviceId);
    if (d == null ||
        !d.online ||
        !d.allowRemote ||
        !d.supports('groupPlayback')) {
      return;
    }
    _groupSelectionDraft.add(deviceId);
    notifyListeners();
  }

  void clearGroupSelection() {
    if (_groupSelectionDraft.isEmpty) return;
    _groupSelectionDraft.clear();
    notifyListeners();
  }

  // ---------- 时钟 ----------
  // 与 PlayerProvider 延迟日志共用进程级单调时钟，保证 monoMs/serverMs 同源。
  final MonotonicStopwatch _mono = const MonotonicStopwatch();
  late final ServerClock _clock =
      ServerClock(monoMs: () => _mono.elapsedMilliseconds);

  int get serverNowMs => _clock.nowMs();

  PlaybackLatencyClockSnapshot _latencyClockSnapshot() {
    final cal = _clock.calibrated;
    final mono = _mono.elapsedMilliseconds;
    return PlaybackLatencyClockSnapshot(
      monoMs: mono,
      serverMs: _clock.nowMs(monoAt: mono),
      offsetMs: _clock.offsetMs,
      rttMs: _clock.rttMs,
      calibrated: cal,
      source: cal ? 'server' : (_clock.hasFallback ? 'sse' : 'wall'),
    );
  }

  PlaybackLatencyGroupContext? _latencyGroupContext() {
    final s = _session ?? _groupSetup;
    if (s == null) return null;
    final tl = s.timeline;
    final plan = s.queuePlan;
    int? expected;
    if (!tl.isArming) {
      var durationMs = 0;
      if (plan.items.isNotEmpty) {
        final idx = tl.itemIndex.clamp(0, plan.items.length - 1).toInt();
        durationMs = plan.items[idx].durationMs;
      }
      expected = tl.playing
          ? tl.positionAt(serverNowMs, durationMs: durationMs)
          : tl.positionMs;
    }
    final cal = s.kind == 'group'
        ? _groupOutputCal.current
        : ControlOutputLatencySnapshot.unmeasured;
    return PlaybackLatencyGroupContext(
      sessionId: s.sessionId,
      sessionKind: s.kind,
      timelineVersion: tl.version,
      itemId: tl.itemId,
      anchorMs: tl.anchorServerTimeMs,
      expectedPosMs: expected,
      phase: tl.isArming ? 'arming' : (tl.playing ? 'playing' : 'paused'),
      timelinePlaying: tl.playing,
      calMs: cal.offsetMs,
      calSource: cal.source,
      calResolved: cal.resolved,
      calSamples: cal.samples,
      calAgeMs: cal.updatedMonoMs == null || cal.isAssumedZero
          ? null
          : math.max(0, _mono.elapsedMilliseconds - cal.updatedMonoMs!),
    );
  }

  /// 只读消费延迟日志器复用到的探针快照，更新齐播校准状态。
  void _onLatencyProbeSnapshot(
      ProbeSnapshot snapshot, PlaybackLatencySampleState state) {
    if (_disposed) return;
    final s = _session;
    if (s == null || s.kind != 'group' || !s.isGroupActive) return;
    final now = _mono.elapsedMilliseconds;
    final holdOff = _groupCorrectionInFlight ||
        (_lastGroupCorrectionMs > 0 &&
            now - _lastGroupCorrectionMs < groupCorrectionSettleMs);
    final before = _groupOutputCal.current;
    final after = _groupOutputCal.onSnapshot(
      snapshot,
      scopeKey: s.sessionId,
      routeKey: state.routeKind,
      speed: state.speed,
      playing: state.playing,
      holdOff: holdOff,
      monoMs: now,
    );
    if (identical(after, before)) return;
    if (after.revision != before.revision ||
        after.offsetMs != before.offsetMs ||
        after.source != before.source ||
        after.resolved != before.resolved) {
      _logInfo('[timing] ev=group.calibration session=${s.sessionId} '
          'calMs=${after.offsetMs.toStringAsFixed(1)} src=${after.source} '
          'resolved=${after.resolved ? 1 : 0} samples=${after.samples} '
          'method=${after.method ?? '-'}');
    }
  }

  void _resetGroupCalibration({String? scopeKey}) {
    _groupOutputCal.reset(scopeKey: scopeKey);
    final cal = _groupOutputCal.current;
    _groupSeenCalRevision = cal.revision;
    _groupSeenCalOffsetMs = cal.offsetMs;
    _groupCalRealignPending = false;
  }

  /// 齐播 seek 的报告位置目标：期望可听位置 + 校准偏移 L，并钳在 [0, dur]。
  int _groupReportedTargetMs(int expectedAudibleMs, double calMs, int dur) =>
      controlReportedTargetMs(expectedAudibleMs, calMs, maxMs: dur);

  /// 当前校准后的服务端偏移与最优往返时延，用于时间线回执/日志观测。
  int get serverClockOffsetMs => _clock.offsetMs;

  int get serverClockRttMs => _clock.rttMs;

  /// SSE 事件的 serverTime 是单向时间，只作尚未校准时兜底；
  /// 一旦有 REST 往返样本，不再让心跳/事件重置偏移。
  void _syncClock(int? serverTimeMs) {
    _clock.observeSse(serverTimeMs, monoAt: _mono.elapsedMilliseconds);
  }

  void _syncClockFromRest(
      int? serverTimeMs, int monoStartMs, int monoEndMs, String source) {
    final hadSample = _clock.calibrated;
    final before = _clock.offsetMs;
    final accepted = _clock.observeRest(serverTimeMs, monoStartMs, monoEndMs);
    if (!accepted) return;
    final after = _clock.offsetMs;
    if (!hadSample || (after - before).abs() >= 25) {
      _logInfo('clock.sync source=$source offset=$after '
          'rtt=${_clock.rttMs}ms');
    }
  }

  // ---------- 本机状态上报 / 防抖 ----------
  Timer? _reportDebounce;
  Timer? _tickTimer;
  int _localStateVersion = 0;
  int _tickCount = 0;
  int _lastRemoteNonZeroVolume = 100;

  // ---------- 控制端展示歌词（按会话展示歌曲读取本机索引） ----------
  String? _displayLyricsKey;
  List<LyricLine> _displayLyricLines = const [];
  String? _displayPlainLyrics;
  List<String> _displayLyricHeader = const [];
  bool _displayLyricsLoading = false;
  bool _displayLyricHasTranslation = false;
  bool _displayLyricHasRomaji = false;
  LyricsViewSource? _displayLyricsSourceCache;
  final Set<String> _displayLyricsFetching = {};
  int _lastPresenceReportTick = -100;
  int _lastLeaseRenewTick = -100;
  int _lastGroupAckTick = -100;
  int _lastTargetReportTick = -100;
  String? _controlledSessionId;
  int _localBarrier = 0;
  final Set<String> _completedCommands = {};

  // ---------- 续播 ----------
  String? _standbyTransferId;
  String? _standbySessionId;
  String? _standbyTargetDeviceId;
  bool _standbyUncertain = false;
  String? _standbyError;
  final Map<String, _PendingHandoffPrepare> _pendingHandoffs = {};
  bool _handoffApplying = false;
  bool _handoffRequestHandling = false;
  int _handoffPrepareEpoch = 0;
  final Map<String, int> _groupPrepareGeneration = {};

  // ---------- 齐播 ----------
  int _groupLastAcceptedVersion = 0;
  int _groupAppliedVersion = 0;
  String? _groupLoadedItemId;
  String? _groupLoadedPlanSig;
  int _groupApplyToken = 0;
  Timer? _groupStartTimer;
  bool _groupCorrectionInFlight = false;
  bool _groupDriftCheckInFlight = false;
  bool _groupRateUnavailable = false;
  bool _groupStartupAlignPending = false;
  int _groupStartupAlignAttempts = 0;
  int _groupPlayStartedMonoMs = 0;
  int _lastGroupCorrectionMs = 0;
  int _groupControlLastMonoMs = 0;
  double _groupSoftRate = 1.0;
  double _groupSeekLatencyEwmaMs = 0;
  final GroupSyncController _groupSync = GroupSyncController();
  int _lastClockCalibrationTick = -100;
  double _groupDriftMs = 0;
  String _groupHealth = 'unknown';
  String? _groupActiveSessionId;

  /// 齐播闭环输出延迟校准 `L`（只作用于齐播控制计算；鸿蒙恒 0ms）。
  final ControlOutputLatencyCalibrator _groupOutputCal =
      ControlOutputLatencyCalibrator(
    assumedZero: PlatformInfo.platform == 'ohos',
  );
  int _groupSeenCalRevision = 0;
  double _groupSeenCalOffsetMs = 0;
  bool _groupCalRealignPending = false;

  // 持续偏差采样窗口（每 10 秒汇总一次 p50/p90/p95/max，用于验证 10ms 目标）。
  final List<double> _groupDriftSamples = <double>[];
  int _groupDriftWindowMonoMs = 0;

  /// 齐播漂移分级（毫秒）：支持连续倍率的平台稳定闭环到 6ms 死区；可听偏差
  /// 达到 100ms 即硬定位兜底，不支持连续倍率的平台同样回退 100ms 硬定位。
  static const int groupHardDriftMs = 100;
  static const int groupHardDriftOhosMs = 100;
  static const int groupHardCooldownMs = 1500;
  static const int groupSeekLatencyMaxMs = 800;
  static const int groupStartupAlignDelayMs = 150;
  static const int groupStartupAlignThresholdMs = 20;

  /// 非鸿蒙平台起播后等待校准锁定的上限；超时按当前值（0ms/unmeasured）
  /// 继续，避免无限推迟起播对齐。
  static const int groupCalResolveWaitMs = 3000;

  /// 齐播硬定位后探针采样的静默期，避免 seek 过渡样本污染校准。
  static const int groupCorrectionSettleMs = 2000;

  // ---------- 齐播控制端规划器（预载 / 自然下一首由控制端计算） ----------
  String? _groupPlannerSessionId;
  String? _groupPlannerItemId;
  String? _groupPreparedKey;
  final Map<String, int> _groupPreparedIndex = {};
  int _groupFailStreak = 0;
  String? _groupPlanKey;
  bool _groupPlanning = false;

  /// 起播关键窗口内推迟下一首预载：控制器规划与成员收到 group.preload 都等到
  /// 当前曲稳定播放约 2 秒后再执行，避免预载装载/下载与起播抢资源。
  static const int groupPreloadQuietMs = 2000;
  Timer? _groupPreloadDelayTimer;
  String? _groupPreloadDelayKey;
  Timer? _incomingGroupPreloadTimer;
  int _incomingGroupPreloadGen = 0;

  // ---------- 展示用 / 细粒度通知 ----------
  //
  // 通知分层约定：
  // 1. ChangeNotifier 本体只承载结构/可见核心状态（模式、会话、队列、歌曲、
  //    播放态、设备可见摘要等）；keepalive/位置等不改变可见内容的事件不得
  //    触发全局 notifyListeners()。
  // 2. remotePosition 只驱动控制端进度条/时间的高频刷新。
  // 3. groupMemberRevision 只驱动齐播成员状态列表（ack/drift/health），
  //    不驱动播放页、迷你条等整页 UI。
  // 4. UI 消费方用 selectPlaybackControl 订阅最小派生切片。
  final ValueNotifier<Duration> remotePosition =
      ValueNotifier<Duration>(Duration.zero);
  final ValueNotifier<int> _groupMemberRevision = ValueNotifier<int>(0);

  /// 齐播成员 ack/drift/health 更新信号：仅成员状态列表监听。
  ValueListenable<int> get groupMemberRevision => _groupMemberRevision;

  // ======================================================================
  // 生命周期与连接
  // ======================================================================

  void start() {
    if (_started || _disposed) return;
    _started = true;
    _logInfo('start baseUrl=${serverSettings.baseUrl} '
        'allowRemote=${direct.settings.allowRemoteControl} caps=$_capabilitiesCsv');
    WidgetsBinding.instance.addObserver(this);
    _tickTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      _onTick();
    });
    _kickConnection();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _logInfo('lifecycle ${state.name} connected=$_connected mode=${mode.name} '
        'lastEventAgoMs=${_lastSseEventAtMs == 0 ? -1 : nowMs - _lastSseEventAtMs} '
        'lastHeartbeatAgoMs=${_lastHeartbeatAtMs == 0 ? -1 : nowMs - _lastHeartbeatAtMs} '
        'heartbeats=$_heartbeatCount session=${_session?.sessionId}');
    if (state == AppLifecycleState.resumed && _started && !_connected) {
      _kickConnection();
    }
  }

  void _onServerSettingsChanged() {
    final url = serverSettings.baseUrl;
    if (url == _lastBaseUrl) return;
    _lastBaseUrl = url;
    _clock.reset();
    _restartConnection();
  }

  void _restartConnection() {
    _logInfo('server baseUrl changed -> ${serverSettings.baseUrl}');
    _sseGen++;
    _sseSub?.cancel();
    _sseSub = null;
    _sseConnecting = false;
    _connected = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _idleTimer?.cancel();
    _idleTimer = null;
    _cancelLossTimers();
    _failCount = 0;
    _serverCapable = false;
    _paired = false;
    notifyListeners();
    if (_started && !_disposed) _kickConnection();
  }

  void _kickConnection() {
    if (!_started || _disposed) return;
    final gen = _sseGen;
    if (_connected || _sseConnecting) return;
    _sseConnecting = true;
    unawaited(_openControlStream(gen));
  }

  Future<void> _openControlStream(int gen) async {
    try {
      final self = await api.getClientId();
      final token = await api.getAccessToken();
      final base = api.dio.options.baseUrl;
      final paired = base.isNotEmpty &&
          self != null &&
          self.isNotEmpty &&
          token != null &&
          token.isNotEmpty;
      final pairedChanged = _paired != paired;
      final selfChanged = _selfId != self;
      _paired = paired;
      _selfId = self;
      if (pairedChanged || selfChanged) {
        _logInfo('identity baseUrl=${base.isEmpty ? "(empty)" : base} '
            'self=$self paired=$paired token=${token != null && token.isNotEmpty}');
        notifyListeners();
      }
      if (gen != _sseGen) return;
      if (!paired) {
        _sseConnecting = false;
        final reason = base.isEmpty
            ? 'server baseUrl is empty'
            : self == null || self.isEmpty
                ? 'clientId unavailable'
                : 'missing access token (not logged in to server)';
        _logErrorThrottled(
            'not_paired', 'control stream disabled: $reason (baseUrl=$base)',
            interval: const Duration(seconds: 30));
        _scheduleReconnect(gen, const Duration(seconds: 3));
        return;
      }
      if (!await _refreshCapability()) {
        _sseConnecting = false;
        _scheduleReconnect(gen, const Duration(seconds: 12));
        return;
      }
      if (gen != _sseGen) return;
      final allow = direct.settings.allowRemoteControl;
      final caps = _capabilitiesCsv;
      final platform = Uri.encodeQueryComponent(PlatformInfo.platform);
      final path = '/api/v1/control/stream'
          '?allow_remote=$allow&capabilities=$caps&platform=$platform';
      _logInfo('connecting control stream base=$base allowRemote=$allow '
          'caps=$caps platform=$platform');
      final resp = await api.openEventStream(path);
      if (gen != _sseGen) {
        unawaited(resp.data?.stream.drain<void>().catchError((_) {}));
        return;
      }
      final body = resp.data;
      if (body == null) throw StateError('empty control stream');
      _sseConnecting = false;
      _resetIdle(gen);
      _sseSub = parseSse(body.stream).listen(
        (ev) {
          if (gen != _sseGen) return;
          _onSseEvent(ev, gen);
        },
        onError: (Object e, StackTrace st) => _onSseDown(gen, e.toString()),
        onDone: () => _onSseDown(gen, 'done'),
        cancelOnError: true,
      );
    } catch (e, st) {
      if (gen != _sseGen) return;
      _sseConnecting = false;
      _logErrorThrottled('open_stream',
          'open control stream failed: $e (base=${api.dio.options.baseUrl})');
      _logInfo(
          'open stream stack: ${st.toString().split('\n').take(3).join(' | ')}');
      _scheduleReconnect(gen, null);
    }
  }

  Future<bool> _refreshCapability() async {
    final base = api.dio.options.baseUrl;
    if (base.isEmpty) {
      _serverCapable = false;
      _logErrorThrottled(
          'capability', 'playback control unavailable: server baseUrl is empty',
          interval: const Duration(seconds: 30));
      return false;
    }
    try {
      final meta = await api.fetchServerMeta();
      if (meta == null) {
        _logErrorThrottled(
            'capability',
            'playback control unavailable: GET /api/v1/meta/server returned '
                'null/404 at $base (old server?)',
            interval: const Duration(seconds: 30));
        if (_serverCapable) {
          _serverCapable = false;
          notifyListeners();
        }
        return false;
      }
      final pc = meta['playbackControl'];
      final capable = pc is Map
          ? pc['remoteControl'] == true
          : meta['remoteControl'] == true;
      if (!capable) {
        _logErrorThrottled(
            'capability',
            'playback control unavailable: server at $base does not advertise '
                'playbackControl.remoteControl (meta keys=${meta.keys.toList()})',
            interval: const Duration(seconds: 30));
      }
      if (_serverCapable != capable) {
        _serverCapable = capable;
        _logInfo('server capability playbackControl=$capable base=$base');
        notifyListeners();
      }
      return capable;
    } catch (e) {
      _logErrorThrottled('capability', 'fetch server meta failed at $base: $e',
          interval: const Duration(seconds: 10));
      return _serverCapable;
    }
  }

  String get _capabilitiesCsv => 'remoteControl,handoff,groupPlayback';

  void _scheduleReconnect(int gen, Duration? delay) {
    if (gen != _sseGen || !_started || _disposed) return;
    _reconnectTimer?.cancel();
    final wait = delay ??
        Duration(
            milliseconds:
                math.min(10000, 800 * (1 << math.min(_failCount, 4))));
    _failCount++;
    _reconnectScheduled++;
    _logInfo('reconnect scheduled in ${wait.inMilliseconds}ms fail=$_failCount '
        'total=$_reconnectScheduled');
    _reconnectTimer = Timer(wait, () {
      _reconnectTimer = null;
      _kickConnection();
    });
  }

  void _resetIdle(int gen) {
    _idleTimer?.cancel();
    _idleTimer = Timer(const Duration(seconds: 45), () {
      if (gen != _sseGen) return;
      _onSseDown(gen, 'idle_timeout');
    });
  }

  void _onSseDown(int gen, String reason) {
    if (gen != _sseGen) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final lastEventAgoMs =
        _lastSseEventAtMs == 0 ? -1 : nowMs - _lastSseEventAtMs;
    final connectedForMs = _connectedAtMs == 0 ? -1 : nowMs - _connectedAtMs;
    if (_downSinceMs == 0 && _connectedAtMs != 0) _downSinceMs = nowMs;
    _logErrorThrottled(
        'sse_down',
        'control stream down: $reason (self=$_selfId '
            'lastEventAgoMs=$lastEventAgoMs connectedForMs=$connectedForMs '
            'heartbeats=$_heartbeatCount)',
        interval: const Duration(seconds: 15));
    _sseSub?.cancel();
    _sseSub = null;
    _sseConnecting = false;
    _idleTimer?.cancel();
    _idleTimer = null;
    if (_connected) {
      _connected = false;
      notifyListeners();
    }
    _startLossTimers();
    _scheduleReconnect(gen, null);
  }

  void _cancelLossTimers() {
    _lossTimer?.cancel();
    _lossTimer = null;
    _controllerLostTimer?.cancel();
    _controllerLostTimer = null;
  }

  void _startLossTimers() {
    _lossTimer?.cancel();
    _lossTimer = Timer(const Duration(seconds: 6), () {
      _lossTimer = null;
      if (_connected) return;
      final m = mode;
      if (m == PlaybackControlMode.group) {
        _handleGroupConnectionLost();
      } else if (m == PlaybackControlMode.remoteTarget) {
        _logError('control stream lost >6s while target: leaving target mode');
        _exitTargetModeLocally(notifyServer: false);
      } else if (m == PlaybackControlMode.remoteController) {
        notifyListeners(); // 面板内显示「正在重连…」并禁用控件
      }
    });
    if (mode == PlaybackControlMode.remoteController) {
      _controllerLostTimer?.cancel();
      _controllerLostTimer = Timer(const Duration(seconds: 36), () {
        _controllerLostTimer = null;
        if (_connected) return;
        if (mode == PlaybackControlMode.remoteController) {
          _logError(
              'control stream lost >36s while controlling: dropping remote session');
          _clearSessionLocally();
          AppToast.show('遥控连接已超时，已回到本机播放', isError: false);
        }
      });
    }
  }

  void _exitTargetModeLocally({required bool notifyServer, String? toast}) {
    final sid = _controlledSessionId ?? _session?.sessionId;
    final before = mode;
    _session = null;
    _groupSetup = null;
    _setupChromeMode = null;
    _controlledSessionId = null;
    _standbySessionId = null;
    _standbyTransferId = null;
    _standbyTargetDeviceId = null;
    _standbyUncertain = false;
    _standbyError = null;
    player.cancelPlaybackStages(prefix: 'remote:');
    _onModeChanged(before);
    notifyListeners();
    if (notifyServer && sid != null) {
      unawaited(_apiPost('/sessions/$sid/local-takeover', {
        'reason': 'local_user',
      }).catchError((_) => <String, dynamic>{}));
    }
    if (before == PlaybackControlMode.remoteTarget) {
      unawaited(
          _applyTargetDisconnectPolicy('stream_lost', toastOverride: toast));
    } else if (toast != null) {
      AppToast.show(toast, isError: false);
    }
  }

  bool get _stopTargetOnControlLost =>
      direct.settings.controlDisconnectStopTarget;

  bool _isControlLinkLostReason(String reason) => const {
        'controller_lost',
        'lease_expired',
        'target_offline_disconnected',
        'device_revoked',
        'remote_control_disabled',
        'stream_lost',
      }.contains(reason);

  Future<void> _applyTargetDisconnectPolicy(String reason,
      {String? toastOverride}) async {
    final pending = _contextExitFuture;
    if (pending != null) {
      try {
        await pending;
      } catch (_) {}
    }
    if (_stopTargetOnControlLost) {
      _logInfo('control link lost -> stop target playback reason=$reason');
      await _pauseLocalSilently();
      AppToast.show(toastOverride ?? '控制连接已断开，已暂停播放', isError: false);
    } else {
      _logInfo('control link lost -> keep local playback reason=$reason '
          '(controlDisconnectStopTarget=false)');
      AppToast.show(toastOverride ?? '控制连接已断开，已切换本机播放', isError: false);
    }
  }

  Future<void>? _contextExitFuture;

  Future<void> _pauseAfterContextExit() async {
    final pending = _contextExitFuture;
    if (pending != null) {
      try {
        await pending;
      } catch (_) {}
    }
    await _pauseLocalSilently();
  }

  void _scheduleContextExit() {
    if (!player.hasControlSessionContext) return;
    final f = player.endControlSessionContext(
        mergeHistory: true, adoptCurrentAsLocal: true);
    _contextExitFuture = f;
    unawaited(f.then<void>((_) {}, onError: (Object e, StackTrace st) {
      _logError('control session context exit failed: $e');
    }).whenComplete(() {
      if (identical(_contextExitFuture, f)) _contextExitFuture = null;
    }));
  }

  void _handleGroupConnectionLost() {
    if (mode != PlaybackControlMode.group) return;
    _logError(
        'group playback connection lost timeout (session=${_session?.sessionId})');
    final before = mode;
    _groupApplyToken++;
    _groupStartTimer?.cancel();
    _groupStartTimer = null;
    _groupActiveSessionId = null;
    _session = null;
    _groupSetup = null;
    _setupChromeMode = null;
    _onModeChanged(before);
    notifyListeners();
    unawaited(_pauseAfterContextExit());
    AppToast.show('与齐播服务端的连接已断开', isError: true);
  }

  void _onSseEvent(SseEvent ev, int gen) {
    if (gen != _sseGen) return;
    _lastSseEventAtMs = DateTime.now().millisecondsSinceEpoch;
    _resetIdle(gen);
    if (ev.event == 'comment') return;
    _eventChain = _eventChain
        .then((_) => _handleSseEvent(ev, gen))
        .catchError((Object e, StackTrace st) {
      _logError('event ${ev.event} handling failed: $e');
    });
  }

  Future<void> _handleSseEvent(SseEvent ev, int gen) async {
    if (gen != _sseGen || _disposed) return;
    Map<String, dynamic> data;
    try {
      final decoded = jsonDecode(ev.data);
      if (decoded is! Map) return;
      data = decoded.map((k, v) => MapEntry(k.toString(), v));
    } catch (e) {
      _logError('decode event ${ev.event} failed: $e');
      return;
    }
    _syncClock(_intOrNull(data['serverTime']));
    switch (ev.event) {
      case 'ready':
        _connected = true;
        _lastClockCalibrationTick = -100;
        _failCount = 0;
        _cancelLossTimers();
        // 重连/恢复前后设备可能经历休眠：单调时钟与服务器时间的旧偏移不再可信，
        // 先丢弃旧样本并用 ready 时间兜底，随后由 _afterReady 的 REST 往返重新校准。
        _clock.reset();
        _syncClock(_intOrNull(data['serverTime']));
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        final downForMs = _downSinceMs == 0 ? 0 : nowMs - _downSinceMs;
        final reconnects = _reconnectScheduled;
        _connectedAtMs = nowMs;
        _lastSseEventAtMs = nowMs;
        _lastHeartbeatAtMs = 0;
        _heartbeatCount = 0;
        _downSinceMs = 0;
        _reconnectScheduled = 0;
        _logInfo('stream ready self=$_selfId deviceId=${data['deviceId']} '
            'sessions=${data['sessionIds']} reconnects=$reconnects'
            '${downForMs > 0 ? ' reconnectedAfterMs=$downForMs' : ''}');
        notifyListeners();
        unawaited(_afterReady());
      case 'heartbeat':
        _lastHeartbeatAtMs = DateTime.now().millisecondsSinceEpoch;
        _heartbeatCount++;
        _logInfo(
            'heartbeat n=$_heartbeatCount serverTime=${data['serverTime']}');
        break;
      case 'device.presence':
        _applyPresence(data);
      case 'session.snapshot':
        final snap = ControlSession.fromJson(data);
        _logInfo('snapshot session=${snap.sessionId} kind=${snap.kind} '
            'state=${snap.state} controller=${snap.controllerDeviceId} '
            'outputs=${snap.outputs.map((o) => '${o.deviceId}:${o.role}').toList()} '
            'transfer=${snap.transfer?.id}/${snap.transfer?.phase}');
        _applySnapshot(snap);
      case 'session.state':
        _handleSessionState(data);
      case 'session.event':
        _handleSessionEvent(data);
      case 'session.attach':
        _logInfo('session.attach session=${data['sessionId']} '
            'controller=${data['controller']} leaseEpoch=${data['leaseEpoch']}');
        await _handleAttach(data);
      case 'controller.changed':
        _handleControllerChanged(data);
      case 'session.ended':
        _handleSessionEnded(data);
      case 'control.released':
        _handleControlReleased(data);
      case 'command':
        await _handleRemoteCommand(data);
      case 'command.result':
        _handleCommandResult(data);
      case 'handoff.prepare':
        await _handleHandoffPrepare(data);
      case 'handoff.pause':
        await _handleHandoffPause(data);
      case 'handoff.commit':
        await _handleHandoffCommit(data);
      case 'handoff.rollback':
        await _handleHandoffRollback(data);
      case 'handoff.cancel':
        _handleHandoffCancel(data);
      case 'handoff.finalize':
        _handleHandoffFinalize(data);
      case 'handoff.request':
        unawaited(_handleHandoffRequest(data));
      case 'handoff.request.failed':
        _handleHandoffRequestFailed(data);
      case 'group.prepare':
        await _handleGroupPrepare(data);
      case 'group.timeline':
        _handleGroupTimelineEvent(data);
      case 'group.preload':
        _handleGroupPreload(data);
      case 'group.left':
        _handleGroupLeft(data);
      case 'group.ended':
        _handleGroupEnded(data);
      case 'member.sync':
        _handleMemberSync(data);
      default:
        break;
    }
  }

  Future<void> _afterReady() async {
    unawaited(refreshDevices());
    final s = _session;
    if (s != null) {
      try {
        final fresh = await _apiGet('/sessions/${s.sessionId}');
        if (!_disposed) _applySnapshot(ControlSession.fromJson(fresh));
      } on ControlFailure catch (e) {
        if (e.code == '404' ||
            e.code == '40404' ||
            e.code == '40405' ||
            e.code == '40413') {
          // 服务端重启或会话已过期：按断开语义回到本机，不自动重建。
          _logError('session ${s.sessionId} lost on server after reconnect '
              '(code=${e.code}): ${e.message}');
          if (_session?.sessionId == s.sessionId) {
            _handleSessionLostOnServer(s);
          }
        } else {
          _logErrorThrottled('after_ready_session',
              'refresh session ${s.sessionId} failed: code=${e.code} ${e.message}');
        }
      } catch (e) {
        _logErrorThrottled(
            'after_ready_session', 'refresh session ${s.sessionId} failed: $e');
      }
    }
    final setup = _groupSetup;
    if (setup != null && setup.controllerDeviceId == _selfId) {
      // 准备中的齐播在重连后以服务端快照为准（快照随 ready 之后补发）。
    }
    if (_connected) {
      unawaited(_reportPresencePlayback(force: true));
      if (_controlledSessionId != null) {
        unawaited(_reportTargetState(force: true));
      }
    }
  }

  void _handleSessionLostOnServer(ControlSession s) {
    _logError('session ${s.sessionId} lost on server, returning to local mode');
    final before = mode;
    _cancelGroupRuntime(s.sessionId);
    _session = null;
    _groupSetup = null;
    _setupChromeMode = null;
    _controlledSessionId = null;
    _standbySessionId = null;
    _standbyTransferId = null;
    _standbyTargetDeviceId = null;
    _standbyUncertain = false;
    _standbyError = null;
    _clearPendingHandoffsFor(s.sessionId);
    _onModeChanged(before);
    notifyListeners();
    if (before == PlaybackControlMode.group) {
      unawaited(_pauseAfterContextExit());
      AppToast.show('齐播会话已结束', isError: false);
    } else if (before == PlaybackControlMode.remoteController) {
      AppToast.show('遥控会话已结束，已回到本机播放', isError: false);
    } else if (before == PlaybackControlMode.remoteTarget) {
      unawaited(_applyTargetDisconnectPolicy('stream_lost',
          toastOverride: '控制连接已结束，已恢复本机控制'));
    }
  }

  // ======================================================================
  // 状态读取与展示
  // ======================================================================

  bool get supported => _serverCapable;

  bool get paired => _paired;

  bool get connected => _connected;

  bool get showCapsule => _serverCapable && _paired;

  bool get allowRemote => direct.settings.allowRemoteControl;

  List<ControlDevice> get devices => _devices;

  /// 设备列表 UI 可见字段签名；用于按字段订阅而不被摘要心跳触发重建。
  String get devicesUiSignature => '${_selfId ?? ''}\u001e$_devicesUiSignature';

  String? get selfId => _selfId;

  List<ControlDevice> get otherDevices =>
      _devices.where((d) => d.clientId != _selfId).toList();

  ControlDevice? deviceById(String? id) {
    if (id == null) return null;
    for (final d in _devices) {
      if (d.clientId == id) return d;
    }
    return null;
  }

  /// 除本机外是否存在在线、允许遥控且支持播控的设备（内容菜单入口显示条件）。
  bool get hasControllableDevice => otherDevices
      .any((d) => d.online && d.allowRemote && d.supports('remoteControl'));

  bool isSongPortable(Song s) => _resolver.isPortable(s);

  String nameOf(String? id) {
    if (id == null) return '未知设备';
    if (id == _selfId) return '本机';
    return deviceById(id)?.name ?? _session?.controllerName ?? id;
  }

  PlaybackControlMode get mode {
    final s = _session;
    if (s == null) return PlaybackControlMode.local;
    if (s.isGroup) {
      if (s.state != 'preparing' && s.outputOf(_selfId ?? '') != null) {
        return PlaybackControlMode.group;
      }
      if (s.state != 'preparing' && s.controllerDeviceId == _selfId) {
        return PlaybackControlMode.group;
      }
      return PlaybackControlMode.local;
    }
    // 本地发起的续播是“本端停播 + 远端开播”，不进入遥控/被控模式。
    if (s.kind == 'handoff' && s.controllerDeviceId == _selfId) {
      final out = s.outputOf(_selfId ?? '');
      if (out != null && out.isActive) return PlaybackControlMode.local;
    }
    if (s.controllerDeviceId == _selfId)
      return PlaybackControlMode.remoteController;
    if (s.kind == 'remote' &&
        !s.isGroup &&
        _controlledSessionId == s.sessionId &&
        s.controllerDeviceId != _selfId) {
      return PlaybackControlMode.remoteTarget;
    }
    final out = s.outputOf(_selfId ?? '');
    if (out != null) {
      if (s.kind == 'remote' || s.kind == 'handoff') {
        if (out.isActive || out.isStandby)
          return PlaybackControlMode.remoteTarget;
      }
    }
    return PlaybackControlMode.local;
  }

  @override
  bool get breakpointMirrorSuspended => mode != PlaybackControlMode.local;

  bool get isLocal => mode == PlaybackControlMode.local;
  bool get isRemoteController => mode == PlaybackControlMode.remoteController;
  bool get isRemoteTarget => mode == PlaybackControlMode.remoteTarget;
  bool get isGroup => mode == PlaybackControlMode.group;

  PlaybackControlMode get _chromeMode =>
      _groupSetup != null && _setupChromeMode != null
          ? _setupChromeMode!
          : mode;

  /// 非本机状态：用于标题栏胶囊与边界光晕。
  bool get showNonLocalChrome => _chromeMode != PlaybackControlMode.local;

  String get stateLabel => switch (_chromeMode) {
        PlaybackControlMode.remoteController => '遥控中',
        PlaybackControlMode.remoteTarget => '被控中',
        PlaybackControlMode.group => '齐播中',
        _ => '本机播放',
      };

  /// 控制端视图（遥控或齐播成员/控制端）：播放页展示会话内容而不是本地播放器。
  bool get isControllerView => isRemoteController || isGroup;

  bool get isGroupController =>
      isGroup && _session?.controllerDeviceId == _selfId;
  bool get isGroupPreparingView => _groupSetup != null;

  bool get isStandby => _standbySessionId != null;

  bool get standbyUncertain =>
      _standbyUncertain ||
      _session?.transfer?.phase == 'uncertain' ||
      _session?.transfer?.uncertain == true;

  String? get standbyError => _standbyError ?? _session?.transfer?.error;

  String? get standbyTargetDeviceId =>
      _standbyTargetDeviceId ?? _session?.transfer?.targetDeviceId;

  String? get standbyTargetName {
    final id = standbyTargetDeviceId;
    if (id == null || id.isEmpty) return null;
    return deviceById(id)?.name ?? id;
  }

  String get standbyStatusText {
    if (standbyUncertain) return '接续未完成';
    final target = standbyTargetName;
    return target == null ? '正在接续…' : '正在接续到 $target…';
  }

  bool get reconnecting => !_connected && combinedCapable;

  bool get combinedCapable => _serverCapable && _paired;

  bool get _suppressSystemMedia =>
      _chromeMode == PlaybackControlMode.remoteController ||
      _chromeMode == PlaybackControlMode.group;

  ControlTransfer? get transfer => _session?.transfer;

  bool get isBusySwitching =>
      _session?.transfer?.isActive == true ||
      _session?.state == 'starting' ||
      _groupSetup != null;

  String? get activeTargetId {
    final s = _session;
    if (s == null) return null;
    if (s.isGroup) return null;
    for (final o in s.outputs) {
      if (o.isActive) return o.deviceId;
    }
    return null;
  }

  String get activeTargetName {
    final id = activeTargetId;
    if (id == null) return '';
    return deviceById(id)?.name ?? nameOf(id);
  }

  String get controllerName =>
      _session?.controllerName ?? nameOf(_session?.controllerDeviceId);

  // ---------- 展示值（本地/被控用 PlayerProvider，遥控/齐播用会话） ----------

  Song? get displaySong {
    if (!isControllerView) {
      final setup = _groupSetup;
      if (setup != null) {
        final items = setup.queuePlan.items;
        if (items.isEmpty) return player.current;
        final i = setup.timeline.itemIndex.clamp(0, items.length - 1);
        return _resolvePlanSong(items[i]);
      }
      return player.current;
    }
    final s = _session;
    if (s == null) return player.current;
    if (s.isGroup) {
      final items = s.queuePlan.items;
      if (items.isEmpty) return null;
      final i = s.timeline.itemIndex.clamp(0, items.length - 1);
      return _resolvePlanSong(items[i]);
    }
    final raw = s.playback['song'];
    if (raw is Map) {
      final m = raw.map((k, v) => MapEntry(k.toString(), v));
      return _resolveControlSong(m);
    }
    final items = s.queuePlan.items;
    if (items.isEmpty) return null;
    final idx = _soloDisplayIndex.clamp(0, items.length - 1);
    return _resolvePlanSong(items[idx]);
  }

  Song _resolveControlSong(Map<String, dynamic> raw) {
    final sk = (raw['sourceKey'] ?? '').toString();
    final sr = (raw['sourceRef'] ?? '').toString();
    final local = direct.index.songByRef(sk, sr);
    return songFromControlMap(raw, local: local);
  }

  Song _resolvePlanSong(QueuePlanItem item) {
    final sk = (item.songMap['sourceKey'] ?? '').toString();
    final sr = (item.songMap['sourceRef'] ?? '').toString();
    return item.song(local: direct.index.songByRef(sk, sr));
  }

  /// 当前展示歌曲的稳定值签名（Song 无值相等）。用于细粒度订阅比较。
  Object? get displaySongKey {
    final s = displaySong;
    if (s == null) return null;
    return (
      s.sourceKey,
      s.sourceRef,
      s.id,
      s.title,
      s.artist,
      s.albumName,
      s.albumArtist,
      s.duration,
      s.coverPath,
      s.sourceUrl,
    );
  }

  /// 控制端歌词数据源：展示会话当前歌曲的歌词（优先本机索引，缺失时后台
  /// 读取同目录 sidecar 并刷新），位置与高亮由会话时间线驱动。
  LyricsViewSource? get displayLyricsSource {
    if (!isControllerView) return null;
    final song = displaySong;
    if (song == null) return null;
    _syncDisplayLyrics(song);
    final cached = _displayLyricsSourceCache;
    if (cached != null) return cached;
    final source = LyricsViewSource(
      lines: _displayLyricLines,
      plainLyrics: _displayPlainLyrics,
      header: _displayLyricHeader,
      loading: _displayLyricsLoading,
      contentKey: _displayLyricsKey,
      currentPosition: () => displayPosition,
      onSeek: (d) {
        player.seek(d);
      },
      hasTranslation: _displayLyricHasTranslation,
      hasRomaji: _displayLyricHasRomaji,
    );
    _displayLyricsSourceCache = source;
    return source;
  }

  void _resetDisplayLyricsState() {
    _displayLyricsKey = null;
    _displayLyricsSourceCache = null;
    _displayLyricsLoading = false;
    _displayLyricLines = const [];
    _displayPlainLyrics = null;
    _displayLyricHeader = const [];
    _displayLyricHasTranslation = false;
    _displayLyricHasRomaji = false;
  }

  void _syncDisplayLyrics(Song song) {
    final key = '${song.sourceKey}\u0000${song.sourceRef}';
    if (_displayLyricsKey == key) return;
    _displayLyricsKey = key;
    _displayLyricsSourceCache = null;
    final idx = direct.index;
    final content = idx.lyricsOf(song.sourceKey, song.sourceRef);
    final stale = idx.isLyricsStale(song.sourceKey, song.sourceRef);
    _applyDisplayLyricsContent(song, content);
    final needFetch =
        content == null || content.isEmpty || stale;
    if (needFetch) {
      final src = direct.sourceByKey(song.sourceKey);
      if (src != null &&
          src.supportsDirect &&
          !_displayLyricsFetching.contains(key)) {
        if (content == null || content.isEmpty) {
          _displayLyricsLoading = true;
          _displayLyricsSourceCache = null;
        }
        unawaited(_fetchDisplayLyricsSidecar(song, src, key));
      }
    }
  }

  void _applyDisplayLyricsContent(Song song, String? content) {
    final idx = direct.index;
    if (content == null || content.isEmpty) {
      _displayLyricLines = const [];
      _displayPlainLyrics = null;
      _displayLyricHeader = const [];
      _displayLyricHasTranslation = false;
      _displayLyricHasRomaji = false;
      _displayLyricsLoading = false;
      return;
    }
    final parsed = parseLyrics(content);
    var lines = parsed.lines;
    lines = mergeRomaji(lines, idx.romajiOf(song.sourceKey, song.sourceRef));
    lines = mergeEnhancedLrc(lines, idx.tokensOf(song.sourceKey, song.sourceRef));
    var hasTranslation = false;
    var hasRomaji = false;
    for (final line in lines) {
      if (!hasTranslation && line.translation != null) hasTranslation = true;
      if (!hasRomaji && line.romaji != null) hasRomaji = true;
      if (hasTranslation && hasRomaji) break;
    }
    _displayLyricLines = lines;
    _displayPlainLyrics = parsed.plain;
    _displayLyricHeader = parsed.header;
    _displayLyricHasTranslation = hasTranslation;
    _displayLyricHasRomaji = hasRomaji;
    _displayLyricsLoading = false;
  }

  Future<void> _fetchDisplayLyricsSidecar(
      Song song, MusicSource src, String key) async {
    _displayLyricsFetching.add(key);
    try {
      final idx = direct.index;
      final bundle = await readLyricsSidecarBundle(idx, src, song);
      if (_disposed) return;
      if (bundle.lrc != null) {
        if (idx.lyricsOf(song.sourceKey, song.sourceRef) != bundle.lrc) {
          await idx.setLyrics(song.sourceKey, song.sourceRef, bundle.lrc!);
        }
        if (idx.romajiOf(song.sourceKey, song.sourceRef) != bundle.romaji) {
          await idx.setRomaji(song.sourceKey, song.sourceRef, bundle.romaji);
        }
        if (idx.tokensOf(song.sourceKey, song.sourceRef) != bundle.tokens) {
          await idx.setTokens(song.sourceKey, song.sourceRef, bundle.tokens);
        }
        if (idx.isLyricsStale(song.sourceKey, song.sourceRef)) {
          await idx.clearLyricsStale(song.sourceKey, song.sourceRef);
        }
      } else if (idx.lyricsOf(song.sourceKey, song.sourceRef) == null ||
          (idx.lyricsOf(song.sourceKey, song.sourceRef) ?? '').isEmpty) {
        idx.markLyricsMissing(song.sourceKey, song.sourceRef);
      } else if (idx.isLyricsStale(song.sourceKey, song.sourceRef)) {
        await idx.clearLyricsStale(song.sourceKey, song.sourceRef);
      }
    } catch (_) {
      // 歌词补充失败不影响播控，保持索引中已有内容或空态。
    } finally {
      _displayLyricsFetching.remove(key);
    }
    if (_disposed || _displayLyricsKey != key) return;
    final content = direct.index.lyricsOf(song.sourceKey, song.sourceRef);
    _applyDisplayLyricsContent(song, content);
    _displayLyricsSourceCache = null;
    notifyListeners();
  }

  List<Song> get displayQueue {
    if (!isControllerView) return player.queue;
    final s = _session;
    if (s == null) return const [];
    if (!s.queuePlan.readable || s.queuePlan.items.isEmpty) return const [];
    return [for (final item in s.queuePlan.items) _resolvePlanSong(item)];
  }

  bool get displayQueueReadable {
    if (!isControllerView) return true;
    final s = _session;
    if (s == null) return false;
    return s.queuePlan.readable && s.queuePlan.items.isNotEmpty;
  }

  int get _soloDisplayIndex {
    final s = _session;
    if (s == null) return 0;
    final items = s.queuePlan.items;
    if (items.isEmpty) return 0;
    final itemId = (s.playback['itemId'] ?? s.timeline.itemId ?? '').toString();
    if (itemId.isNotEmpty) {
      final i = items.indexWhere((x) => x.id == itemId);
      if (i >= 0) return i;
    }
    final idx = _intOrNull(s.playback['currentIndex']);
    if (idx != null) return idx.clamp(0, items.length - 1);
    return s.timeline.itemIndex.clamp(0, items.length - 1);
  }

  int get displayIndex {
    if (!isControllerView) {
      final setup = _groupSetup;
      if (setup != null && setup.queuePlan.items.isNotEmpty) {
        return setup.timeline.itemIndex
            .clamp(0, setup.queuePlan.items.length - 1);
      }
      return player.currentIndex;
    }
    final s = _session;
    if (s == null) return 0;
    if (s.isGroup) {
      final n = s.queuePlan.items.length;
      return n == 0 ? 0 : s.timeline.itemIndex.clamp(0, n - 1);
    }
    return _soloDisplayIndex;
  }

  bool get displayPlaying {
    if (!isControllerView) return player.playing;
    final s = _session;
    if (s == null) return player.playing;
    if (s.isGroup) {
      return s.timeline.isArming ? s.timeline.startPlaying : s.timeline.playing;
    }
    return s.playback['playing'] == true;
  }

  int get _displayDurationMs {
    if (!isControllerView) {
      return player.duration?.inMilliseconds ??
          (player.current?.duration ?? 0) * 1000;
    }
    final s = _session;
    if (s == null) return 0;
    if (s.isGroup) {
      final items = s.queuePlan.items;
      if (items.isEmpty) return 0;
      return items[s.timeline.itemIndex.clamp(0, items.length - 1)].durationMs;
    }
    final d = _intOrNull(s.playback['durationMs']);
    if (d != null && d > 0) return d;
    final song = displaySong;
    return (song?.duration ?? 0) * 1000;
  }

  Duration get displayPosition {
    if (!isControllerView) {
      final setup = _groupSetup;
      if (setup != null) {
        return Duration(milliseconds: setup.timeline.positionMs);
      }
      return player.position;
    }
    final s = _session;
    if (s == null) return Duration.zero;
    final dur = _displayDurationMs;
    final ms = s.isGroup
        ? s.timeline.positionAt(serverNowMs, durationMs: dur)
        : (s.timeline.playing
            ? s.timeline.positionAt(serverNowMs, durationMs: dur)
            : (_intOrNull(s.playback['positionMs']) ??
                s.timeline.positionAt(serverNowMs, durationMs: dur)));
    return Duration(milliseconds: ms);
  }

  Duration? get displayDuration {
    final ms = _displayDurationMs;
    return ms > 0 ? Duration(milliseconds: ms) : null;
  }

  String get displayPlayModeName {
    if (!isControllerView) return player.mode.name;
    return _session?.queuePlan.playMode ?? 'sequence';
  }

  bool get displayBuffering =>
      isControllerView && _session?.playback['buffering'] == true;

  /// 遥控目标端当前应用音量（0~100）；非遥控控制端或尚未回报时为 null。
  int? get remoteTargetVolume {
    if (!isRemoteController) return null;
    final s = _session;
    if (s == null || s.isGroup) return null;
    final v = _intOrNull(s.playback['appVolume']);
    return v?.clamp(0, 100);
  }

  void _rememberRemoteVolume(Map<String, dynamic> playback) {
    final v = _intOrNull(playback['appVolume']);
    if (v != null && v > 0) _lastRemoteNonZeroVolume = v.clamp(0, 100);
  }

  Future<void> setRemoteVolume(int volume) async {
    if (!isRemoteController) return;
    if (!_connected) {
      AppToast.show('控制连接已断开，正在重连…', isError: true);
      return;
    }
    final v = volume.clamp(0, 100);
    if (v > 0) _lastRemoteNonZeroVolume = v;
    try {
      await _sendRemoteCommand(PlaybackAction.setVolume(v));
    } catch (e) {
      _logError('setRemoteVolume failed: ${_messageOf(e)}');
      AppToast.show(e is ControlFailure ? e.message : '调节音量失败：$e',
          isError: true);
    }
  }

  Future<void> toggleRemoteVolumeMute() async {
    final cur = remoteTargetVolume;
    if (cur != null && cur > 0) {
      _lastRemoteNonZeroVolume = cur;
      await setRemoteVolume(0);
    } else if (cur == 0) {
      await setRemoteVolume(_lastRemoteNonZeroVolume > 0
          ? _lastRemoteNonZeroVolume
          : 100);
    } else {
      await setRemoteVolume(0);
    }
  }

  /// 播放模式动作统一入口：本地/被控直接改本机；遥控/齐播走会话命令。
  Future<void> requestPlayMode(String modeName) async {
    final m = mode;
    if (m == PlaybackControlMode.local) {
      player.setMode(playModeFromName(modeName));
      return;
    }
    if (m == PlaybackControlMode.remoteTarget) {
      await _targetLocalTakeoverForAction();
      player.setMode(playModeFromName(modeName));
      return;
    }
    if (!_connected) {
      AppToast.show('控制连接已断开，正在重连…', isError: true);
      return;
    }
    await _sendTargetCommand(PlaybackAction.setPlayMode(modeName));
  }

  /// 控制端队列条目点播：向当前会话提交 PLAY_ITEM。
  Future<void> playQueueIndex(int index) async {
    if (!isControllerView) {
      await player.playAt(index);
      return;
    }
    if (!_connected) {
      AppToast.show('控制连接已断开，正在重连…', isError: true);
      return;
    }
    await _sendTargetCommand(PlaybackAction.playItem(index));
  }

  bool get displayQueueUnreadable => isControllerView && !displayQueueReadable;

  /// 供进度条/面板一行状态使用。
  String? get transientStatusLine {
    if (reconnecting) return '正在重连…';
    final s = _session;
    if (s == null) return null;
    if (s.transfer != null) {
      return switch (s.transfer!.phase) {
        'preparing' => '正在准备…',
        'pausing_source' || 'committing' => '正在接续…',
        'rolling_back' => '正在回滚…',
        'uncertain' => '接续未完成',
        _ => null,
      };
    }
    if (s.state == 'starting') return '正在切换…';
    if (displayBuffering) return '正在缓冲…';
    return null;
  }

  // ======================================================================
  // 设备在线与授权
  // ======================================================================

  void _applyPresence(Map<String, dynamic> data) {
    final raw = data['devices'];
    if (raw is! List) return;
    final list = <ControlDevice>[];
    for (final e in raw) {
      if (e is Map) {
        list.add(
            ControlDevice.fromJson(e.map((k, v) => MapEntry(k.toString(), v))));
      }
    }
    final uiSignature = [for (final d in list) d.uiSignature].join('\u001e');
    final devicesChanged = uiSignature != _devicesUiSignature;
    _devices = list;
    _devicesUiSignature = uiSignature;
    final controllable = list
        .where((d) =>
            d.clientId != _selfId &&
            d.online &&
            d.allowRemote &&
            d.supports('remoteControl'))
        .length;
    final summary = 'count=${list.length} controllable=$controllable '
        'self=$_selfId';
    if (summary != _lastPresenceSummary) {
      _lastPresenceSummary = summary;
      _logInfo(
          'presence $summary devices=${list.map((d) => '${d.name}:${d.online ? 'on' : 'off'}:allow=${d.allowRemote}').join(',')}');
    }
    // 同步当前控制者/目标显示名。
    final s = _session;
    var sessionNameChanged = false;
    if (s != null && s.controllerDeviceId != null) {
      final c = deviceById(s.controllerDeviceId);
      if (c != null && c.name != s.controllerName) {
        _session = s.copyWith(controllerName: c.name);
        sessionNameChanged = true;
      }
    }
    // 设备摘要里的 positionMs/updatedAt 等仅刷新内部数据，不广播全局 UI 重建。
    if (devicesChanged || sessionNameChanged) notifyListeners();
  }

  Future<void> refreshDevices() {
    _refreshDevicesChain = _refreshDevicesChain.then((_) async {
      if (!_paired) return;
      try {
        final data = await _apiGet('/devices');
        _applyPresence(data);
      } catch (e) {
        _logErrorThrottled('refresh_devices', 'refresh devices failed: $e');
      }
    }).catchError((e) {
      _logErrorThrottled('refresh_devices', 'refresh devices chain failed: $e');
    });
    return _refreshDevicesChain;
  }

  Future<void> setAllowRemote(bool value) async {
    direct.settings.allowRemoteControl = value;
    notifyListeners();
    if (_paired) {
      try {
        await _apiPut('/device', {
          'allowRemote': value,
          'capabilities': _splitCaps,
          'playback': _localSummary(),
        });
        await refreshDevices();
      } catch (e) {
        _logError('setAllowRemote($value) failed: ${_messageOf(e)}');
        AppToast.show('同步授权状态失败：${_messageOf(e)}', isError: true);
      }
    }
  }

  List<String> get _splitCaps =>
      const ['remoteControl', 'handoff', 'groupPlayback'];

  Map<String, dynamic> _localSummary() {
    final s = player.current;
    return {
      'playing': player.playing,
      'positionMs': player.position.inMilliseconds,
      'durationMs':
          player.duration?.inMilliseconds ?? (s?.duration ?? 0) * 1000,
      'appVolume': player.appVolume,
      if (s != null) 'song': songToPlanMap(s),
      'updatedAt': DateTime.now().millisecondsSinceEpoch,
    };
  }

  Map<String, dynamic> _localPlaybackPayload({bool includeQueue = true}) {
    final s = player.current;
    final queue = player.queue;
    final plan = buildLocalQueuePlan(
      songs: queue,
      currentIndex: player.currentIndex,
      playMode: player.mode.name,
      isPortable: _resolver.isPortable,
      playlistUuid: player.syncPlaylistUuid,
    );
    return {
      'stateVersion': ++_localStateVersion,
      'playing': player.playing,
      'positionMs': player.position.inMilliseconds,
      'durationMs':
          player.duration?.inMilliseconds ?? (s?.duration ?? 0) * 1000,
      'appVolume': player.appVolume,
      if (s != null) 'song': songToPlanMap(s),
      'queueReadable': true,
      if (includeQueue) 'queuePlan': plan.toJson(),
      'playMode': player.mode.name,
      'currentIndex': player.currentIndex,
      'itemId': s == null ? '' : planItemIdOfSong(s),
      'buffering': player.reconnecting,
    };
  }

  // ======================================================================
  // 本机 Player 事件与周期任务
  // ======================================================================

  void _onPlayerChanged() {
    if (!_started || _disposed) return;
    _reportDebounce?.cancel();
    _reportDebounce = Timer(const Duration(milliseconds: 180), () {
      _reportDebounce = null;
      if (_disposed) return;
      unawaited(_reportPresencePlayback(force: false));
      if (_controlledSessionId != null &&
          _session?.sessionId == _controlledSessionId) {
        unawaited(_reportTargetState(force: false));
      }
    });
  }

  void _onTick() {
    if (_disposed) return;
    _tickCount++;
    final controllerView = isControllerView;
    if (controllerView) {
      final pos = displayPosition;
      if (remotePosition.value != pos) remotePosition.value = pos;
    }

    // 1) 目标端状态心跳（播放中 1s 一次，暂停时靠事件防抖）。
    if (_controlledSessionId != null &&
        _connected &&
        _tickCount - _lastTargetReportTick >= 4) {
      _lastTargetReportTick = _tickCount;
      if (player.playing) unawaited(_reportTargetState(force: false));
    }

    // 2) 在线摘要上报：让其他设备的面板/设备页看到本机播放与空闲状态。
    if (_connected && _tickCount - _lastPresenceReportTick >= 16) {
      _lastPresenceReportTick = _tickCount;
      unawaited(_reportPresencePlayback(force: true));
    }

    // 2.5) 周期性服务端时钟校准（约 25s 一次；其余 REST 往返也会刷新最小 RTT 样本）。
    if (_connected &&
        _paired &&
        _tickCount - _lastClockCalibrationTick >= 100) {
      _lastClockCalibrationTick = _tickCount;
      unawaited(_calibrateClock());
    }

    // 3) 租约续期（控制端）。
    if (_connected &&
        (isRemoteController || (isGroup && isGroupController)) &&
        _tickCount - _lastLeaseRenewTick >= 40) {
      _lastLeaseRenewTick = _tickCount;
      unawaited(_renewLease());
    }

    // 4) 齐播漂移检测与同步确认：250ms 一拍持续闭环，硬定位仍按冷却时间限频。
    final s = _session;
    if (isGroup && s != null && s.isGroupActive && _connected) {
      if (!_groupDriftCheckInFlight && !_groupCorrectionInFlight) {
        unawaited(_checkGroupDrift(s));
      }
      if (_tickCount - _lastGroupAckTick >= 8) {
        _lastGroupAckTick = _tickCount;
        unawaited(_sendTimelineAck(s));
      }
      _maybeCatchUpGroupPlanner(s);
    }
  }

  Future<void> _calibrateClock() async {
    try {
      await _apiGet('/devices');
      _logInfo('[timing] clock.calibrate offset=$serverClockOffsetMs '
          'rtt=$serverClockRttMs');
    } catch (_) {}
  }

  Future<void> _reportPresencePlayback({required bool force}) async {
    if (!_paired || !_connected) return;
    try {
      await _apiPut('/device', {
        'allowRemote': direct.settings.allowRemoteControl,
        'playback': _localSummary(),
      });
    } catch (_) {}
  }

  Future<void> _reportTargetState({required bool force}) async {
    final sid = _controlledSessionId;
    if (sid == null || _session?.sessionId != sid) return;
    try {
      final payload = _localPlaybackPayload();
      final resp = await _apiPost('/sessions/$sid/state', payload);
      final accepted = resp['accepted'] != false;
      if (!accepted) {
        // 服务端只接受单调 stateVersion：以下一次 payload 继续递增即可。
      }
    } catch (_) {}
  }

  Future<void> _renewLease() async {
    final s = _session;
    if (s == null || !_connected) return;
    if (!(s.controllerDeviceId == _selfId)) return;
    try {
      await _apiPost('/sessions/${s.sessionId}/lease', {
        'action': 'renew',
        'leaseEpoch': s.leaseEpoch,
      });
    } catch (_) {}
  }

  // ======================================================================
  // SSE 事件处理：播控
  // ======================================================================

  bool _involvesSelf(ControlSession s) {
    if (_selfId == null) return false;
    if (s.controllerDeviceId == _selfId) return true;
    return s.outputOf(_selfId!) != null;
  }

  void _applySnapshot(ControlSession s) {
    if (s.isGroup) {
      if (s.state == 'preparing') {
        if (_groupSetup?.sessionId == s.sessionId ||
            s.controllerDeviceId == _selfId) {
          _groupSetup = s;
          notifyListeners();
        }
        return;
      }
      if (_session?.sessionId == s.sessionId ||
          s.outputOf(_selfId ?? '') != null ||
          s.controllerDeviceId == _selfId) {
        final before = mode;
        final existing = _session?.sessionId == s.sessionId ? _session : null;
        if (_groupSetup?.sessionId == s.sessionId) {
          _groupSetup = null;
          _setupChromeMode = null;
        }
        // 保留已接收的更新版本时间线，避免旧快照回退时间线。
        final useIncomingTimeline = existing == null ||
            s.timeline.version >= (existing.timeline.version);
        _session = existing == null
            ? s
            : s.copyWith(
                timeline: useIncomingTimeline ? s.timeline : existing.timeline,
                queuePlan: s.queuePlan.items.isEmpty
                    ? existing.queuePlan
                    : s.queuePlan,
              );
        _groupActiveSessionId = s.sessionId;
        if (existing == null) {
          _groupLastAcceptedVersion = 0;
          _groupAppliedVersion = 0;
          _groupLoadedItemId = null;
          _groupLoadedPlanSig = null;
        }
        _onModeChanged(before);
        notifyListeners();
        if (_groupLastAcceptedVersion < _session!.timeline.version) {
          _acceptGroupTimeline(
              s.sessionId, _session!.timeline, _session!.queuePlan);
        } else {
          unawaited(_scheduleGroupPreload(_session!));
        }
      }
      return;
    }
    if (!_involvesSelf(s)) return;
    final before = mode;
    final wasControlled = _controlledSessionId;
    _session = s;
    _rememberRemoteVolume(s.playback);
    if (s.controllerDeviceId == _selfId) {
      _controlledSessionId = null;
    } else if (s.outputOf(_selfId ?? '') != null && s.kind == 'remote') {
      _controlledSessionId = s.sessionId;
    } else if (s.kind == 'handoff') {
      // 目标端在 prepare/commit 阶段仍算本机，等 attach 或 committed 后切换。
      final out = s.outputOf(_selfId ?? '');
      if (out != null && out.deviceId != _selfId) {
        _controlledSessionId = null;
      }
    }
    if (wasControlled != _controlledSessionId && _controlledSessionId == null) {
      // 从被控目标切走（例如接续到其他设备后，源端不再被控）。
    }
    _onModeChanged(before);
    if (mode == PlaybackControlMode.remoteTarget &&
        _controlledSessionId == s.sessionId) {
      unawaited(_reportTargetState(force: true));
    }
    notifyListeners();
  }

  void _handleSessionState(Map<String, dynamic> data) {
    final sid = (data['sessionId'] ?? '').toString();
    final s = _session;
    if (s == null || s.sessionId != sid) return;
    final playback = data['playback'] is Map
        ? Map<String, dynamic>.from(data['playback'] as Map)
        : s.playback;
    final timeline = data['timeline'] is Map
        ? ControlTimeline.fromJson(
            Map<String, dynamic>.from(data['timeline'] as Map))
        : s.timeline;
    final before = s;
    final oldPlan = s.queuePlan;
    var plan = oldPlan;
    if (data['queuePlan'] is Map) {
      final incoming = QueuePlan.fromJson(
          Map<String, dynamic>.from(data['queuePlan'] as Map));
      final accept = data['queuePlanUpdated'] == true ||
          (data['queuePlanUpdated'] != false &&
              (incoming.readable == false || incoming.items.isNotEmpty));
      if (accept && !_sameQueuePlanUi(oldPlan, incoming)) {
        plan = incoming;
      }
    }
    final next = s.copyWith(
      state: data['state'] is String ? data['state'] as String : s.state,
      playback: playback,
      timeline: timeline,
      queuePlan: plan,
      revision: _intOrNull(data['revision']) ?? s.revision,
      stateVersion: _intOrNull(data['stateVersion']) ?? s.stateVersion,
    );
    _session = next;
    _rememberRemoteVolume(playback);
    _syncClock(_intOrNull(data['serverTime']));
    // 位置/锚点等连续量交给 remotePosition ticker；只有可见内容变化才全局通知。
    if (_sessionVisibleChanged(before, next)) notifyListeners();
    final latest = _session;
    if (latest != null && latest.sessionId == sid) {
      unawaited(_scheduleRemotePreload(latest));
    }
  }

  static bool _sameSongMapUi(Object? a, Object? b) {
    if (identical(a, b)) return true;
    if (a is! Map && b is! Map) return a == null && b == null;
    if (a is! Map || b is! Map) return false;
    const keys = [
      'id',
      'sourceKey',
      'sourceRef',
      'title',
      'artist',
      'albumName',
      'albumArtist',
      'duration',
      'source',
      'coverPath',
      'sourceUrl',
      'trackNo',
      'year',
      'genre',
      'fileSize',
      'format',
    ];
    for (final k in keys) {
      if ('${a[k] ?? ''}' != '${b[k] ?? ''}') return false;
    }
    return true;
  }

  static bool _sameQueuePlanUi(QueuePlan a, QueuePlan b) {
    if (identical(a, b)) return true;
    if (a.portable != b.portable ||
        a.readable != b.readable ||
        a.playMode != b.playMode ||
        a.excludedCount != b.excludedCount ||
        a.playlistUuid != b.playlistUuid ||
        a.items.length != b.items.length) {
      return false;
    }
    for (var i = 0; i < a.items.length; i++) {
      final x = a.items[i];
      final y = b.items[i];
      if (x.id != y.id ||
          x.durationMs != y.durationMs ||
          !_sameSongMapUi(x.songMap, y.songMap)) {
        return false;
      }
    }
    return true;
  }

  static bool _samePlaybackUi(Map<String, dynamic> a, Map<String, dynamic> b) {
    if ((a['playing'] == true) != (b['playing'] == true)) return false;
    if ((a['buffering'] == true) != (b['buffering'] == true)) return false;
    if ('${a['durationMs'] ?? ''}' != '${b['durationMs'] ?? ''}' ||
        '${a['appVolume'] ?? ''}' != '${b['appVolume'] ?? ''}' ||
        '${a['currentIndex'] ?? ''}' != '${b['currentIndex'] ?? ''}' ||
        '${a['itemId'] ?? ''}' != '${b['itemId'] ?? ''}') {
      return false;
    }
    return _sameSongMapUi(a['song'], b['song']);
  }

  static bool _sessionVisibleChanged(ControlSession a, ControlSession b) {
    if (a.state != b.state) return true;
    if (!_sameQueuePlanUi(a.queuePlan, b.queuePlan)) return true;
    if (!_samePlaybackUi(a.playback, b.playback)) return true;
    final at = a.timeline;
    final bt = b.timeline;
    if (at.itemIndex != bt.itemIndex ||
        at.itemId != bt.itemId ||
        at.itemCount != bt.itemCount ||
        at.playing != bt.playing ||
        at.phase != bt.phase ||
        at.startPlaying != bt.startPlaying) {
      return true;
    }
    return false;
  }

  Future<void> _handleAttach(Map<String, dynamic> data) async {
    final sid = (data['sessionId'] ?? '').toString();
    if (sid.isEmpty || _selfId == null) return;
    await _syncControlBaseline('remoteAttach');
    final controller = data['controller'] is Map
        ? Map<String, dynamic>.from(data['controller'] as Map)
        : const <String, dynamic>{};
    final controllerId = controller['deviceId']?.toString();
    final before = mode;
    final existing = _session?.sessionId == sid ? _session! : null;
    _session = ControlSession(
      sessionId: sid,
      kind: 'remote',
      state: 'active',
      revision: existing?.revision ?? 1,
      stateVersion: existing?.stateVersion ?? 0,
      queuePlan: existing?.queuePlan ?? QueuePlan.empty,
      timeline:
          existing?.timeline ?? const ControlTimeline(authority: 'output'),
      playback: existing?.playback ?? const {},
      outputs: existing?.outputs ?? const [],
      controllerDeviceId: controllerId,
      controllerName: controller['name']?.toString(),
      leaseEpoch: _intOrNull(controller['leaseEpoch']) ??
          _intOrNull(data['leaseEpoch']) ??
          existing?.leaseEpoch ??
          0,
      group: existing?.group ?? const {},
    );
    _controlledSessionId = sid;
    _onModeChanged(before);
    notifyListeners();
    unawaited(_reportTargetState(force: true));
  }

  void _handleControllerChanged(Map<String, dynamic> data) {
    final sid = (data['sessionId'] ?? '').toString();
    final ctrl = data['controller'] is Map
        ? Map<String, dynamic>.from(data['controller'] as Map)
        : const <String, dynamic>{};
    final cid = ctrl['deviceId']?.toString();
    final cname = ctrl['name']?.toString();
    final epoch =
        _intOrNull(ctrl['leaseEpoch']) ?? _intOrNull(data['leaseEpoch']);
    var changed = false;
    final cur = _session;
    if (cur?.sessionId == sid) {
      if (cur!.kind != 'group' && cid == _selfId) {
        // 单输出会话把租约交给目标自身：本机既是唯一输出又是控制端，
        // 控制关系等价于本地播放，不应继续显示「遥控中/被控中」。
        final before = mode;
        _session = null;
        _controlledSessionId = null;
        _standbySessionId = null;
        _standbyTransferId = null;
        _standbyTargetDeviceId = null;
        _standbyUncertain = false;
        _standbyError = null;
        _clearPendingHandoffsFor(sid);
        _onModeChanged(before);
        changed = true;
      } else {
        _session = cur!.copyWith(
          controllerDeviceId: cid,
          controllerName: cname,
          clearController: cid == null,
          leaseEpoch: epoch,
        );
        if (cid != null && cid != _selfId && _session!.kind == 'remote') {
          _controlledSessionId = sid;
        }
        changed = true;
      }
    }
    if (_groupSetup?.sessionId == sid) {
      _groupSetup = _groupSetup!.copyWith(
        controllerDeviceId: cid,
        controllerName: cname,
        clearController: cid == null,
        leaseEpoch: epoch,
      );
      changed = true;
    }
    if (changed) {
      notifyListeners();
      final cur = _session;
      if (cur != null &&
          cur.isGroup &&
          cur.sessionId == sid &&
          cur.controllerDeviceId == _selfId) {
        _groupPlanKey = null;
        _groupPlanning = false;
        unawaited(_scheduleGroupPreload(cur));
      }
    }
  }

  void _handleSessionEnded(Map<String, dynamic> data) {
    final sid = (data['sessionId'] ?? '').toString();
    final reason = (data['reason'] ?? '').toString();
    final by = data['byDeviceId']?.toString();
    _logInfo('session.ended session=$sid reason=$reason by=$by');
    _clearPendingHandoffsFor(sid);
    _groupPrepareGeneration.remove(sid);
    if (_groupSetup?.sessionId == sid && _session?.sessionId != sid) {
      player.cancelPlaybackStages(prefix: 'group:');
      _groupSetup = null;
      _setupChromeMode = null;
      notifyListeners();
      if (reason != 'moving_to_group') {
        AppToast.show('齐播准备已取消', isError: false);
      }
      return;
    }
    final s = _session;
    if (s == null || s.sessionId != sid) {
      if (_groupSetup?.sessionId == sid) {
        player.cancelPlaybackStages(prefix: 'group:');
        _groupSetup = null;
        _setupChromeMode = null;
        notifyListeners();
      }
      return;
    }
    final before = mode;
    _session = null;
    if (_groupSetup?.sessionId == sid) {
      _groupSetup = null;
      _setupChromeMode = null;
    }
    _controlledSessionId = null;
    if (_standbySessionId == sid) {
      _standbySessionId = null;
      _standbyTransferId = null;
      _standbyTargetDeviceId = null;
      _standbyUncertain = false;
      _standbyError = null;
    }
    _clearPendingHandoffsFor(sid);
    _cancelGroupRuntime(sid);
    player.cancelPlaybackStages(prefix: 'remote:');
    _onModeChanged(before);
    notifyListeners();
    if (before == PlaybackControlMode.remoteTarget &&
        _isControlLinkLostReason(reason)) {
      unawaited(_applyTargetDisconnectPolicy(reason));
      return;
    }
    _toastSessionEnded(s, reason, by);
  }

  void _toastSessionEnded(ControlSession s, String reason, String? by) {
    final name = by == null ? '其他设备' : nameOf(by);
    switch (reason) {
      case 'lease_taken_over':
        AppToast.show('控制权已被 $name 接管', isError: false);
      case 'local_user':
      case 'local_takeover':
      case 'stop_take_back':
      case 'standby_resume':
        if (by != _selfId) AppToast.show('$name 已在本机拿回控制', isError: false);
      case 'remote_control_disabled':
        AppToast.show('$name 已关闭允许遥控', isError: false);
      case 'target_offline':
        AppToast.show('$name 已离线，遥控已结束', isError: true);
      case 'lease_expired':
        AppToast.show('遥控连接已超时，已回到本机播放', isError: false);
      case 'handoff_failed':
        // handoff.finalize 已提示具体失败原因。
        break;
      case 'moving_to_group':
        break;
      case 'target_offline_disconnected':
        break;
      case 'released':
      case 'handoff_completed':
      default:
        break;
    }
  }

  void _handleControlReleased(Map<String, dynamic> data) {
    final sid = (data['sessionId'] ?? '').toString();
    final reason = (data['reason'] ?? '').toString();
    final by = data['byDeviceId']?.toString();
    _logInfo('control.released session=$sid reason=$reason by=$by');
    _clearPendingHandoffsFor(sid);
    final s = _session;
    if (s == null || s.sessionId != sid) return;
    if (s.isGroup) return;
    final before = mode;
    _session = null;
    _controlledSessionId = null;
    if (_standbySessionId == sid) {
      _standbySessionId = null;
      _standbyTransferId = null;
      _standbyTargetDeviceId = null;
      _standbyUncertain = false;
      _standbyError = null;
    }
    player.cancelPlaybackStages(prefix: 'remote:');
    _onModeChanged(before);
    notifyListeners();
    if (before == PlaybackControlMode.remoteTarget &&
        _isControlLinkLostReason(reason)) {
      unawaited(_applyTargetDisconnectPolicy(reason));
      return;
    }
    if (by == _selfId) return;
    if (reason == 'released' || reason == 'handoff_completed') return;
    if (reason == 'remote_control_disabled') {
      AppToast.show('本机已关闭允许遥控', isError: false);
    } else if (reason == 'device_revoked') {
      AppToast.show('控制连接已断开', isError: false);
    } else if (reason == 'lease_expired') {
      AppToast.show('控制连接已过期，已恢复本机控制', isError: false);
    } else if (reason == 'moving_to_group') {
      // 即将进入齐播准备，不提示。
    } else if (reason == 'replaced' || reason == 'local_takeover') {
      // 控制端主动切换，静默退出。
    } else if (reason == 'local_user' || reason == 'stop_take_back') {
      // 自己本机夺回后的服务端回声，不重复提示。
    }
  }

  Future<void> _handleRemoteCommand(Map<String, dynamic> data) async {
    final sid = (data['sessionId'] ?? '').toString();
    final commandId = (data['commandId'] ?? '').toString();
    final type = (data['type'] ?? '').toString();
    final payload = data['payload'] is Map
        ? Map<String, dynamic>.from(data['payload'] as Map)
        : <String, dynamic>{};
    final expiresAt = _intOrNull(data['expiresAt']) ?? 0;
    final leaseEpoch = _intOrNull(data['leaseEpoch']) ?? 0;
    _syncClock(_intOrNull(data['serverTime']));
    if (commandId.isEmpty) return;
    _logInfo('command received type=$type id=$commandId sid=$sid '
        'expiresAt=$expiresAt leaseEpoch=$leaseEpoch');

    final s = _session;
    if (s == null || s.sessionId != sid) {
      _logError(
          'command $type id=$commandId rejected: session $sid not active locally');
      await _reportCommandResult(sid, commandId, 'rejected', 'no_session');
      return;
    }
    if (s.controllerDeviceId == _selfId) {
      // 自己的命令不会路由回来；忽略以免自回环。
      return;
    }
    if (leaseEpoch > 0 && s.leaseEpoch > 0 && leaseEpoch != s.leaseEpoch) {
      _logInfo(
          'command $type id=$commandId superseded: leaseEpoch $leaseEpoch != ${s.leaseEpoch}');
      await _reportCommandResult(sid, commandId, 'superseded', 'lease_epoch');
      return;
    }
    if (expiresAt > 0 && expiresAt < serverNowMs) {
      _logInfo('command $type id=$commandId expired');
      await _reportCommandResult(sid, commandId, 'expired', 'expired');
      return;
    }
    if (_completedCommands.contains(commandId)) {
      await _reportCommandResult(sid, commandId, 'applied', null);
      return;
    }

    PlaybackAction? action;
    switch (type) {
      case 'PLAY':
        action = PlaybackAction.play();
      case 'PAUSE':
        action = PlaybackAction.pause();
      case 'STOP':
        action = PlaybackAction.stop();
      case 'NEXT':
        action = PlaybackAction.next();
      case 'PREVIOUS':
        action = PlaybackAction.previous();
      case 'SEEK':
        action =
            PlaybackAction.seek((payload['positionMs'] as num?)?.toInt() ?? 0);
      case 'SET_PLAY_MODE':
        action = PlaybackAction.setPlayMode(
            payload['playMode']?.toString() ?? 'sequence');
      case 'SET_VOLUME':
        action =
            PlaybackAction.setVolume((payload['volume'] as num?)?.toInt() ?? 0);
      case 'PLAY_ITEM':
        action =
            PlaybackAction.playItem((payload['index'] as num?)?.toInt() ?? 0);
      case 'START_QUEUE':
        try {
          final plan = QueuePlan.fromJson(payload['queuePlan'] is Map
              ? Map<String, dynamic>.from(payload['queuePlan'] as Map)
              : const {});
          final songs = _resolver.resolveAll(plan);
          final startIndex = (payload['startIndex'] as num?)?.toInt() ?? 0;
          action = PlaybackAction.startQueue({
            ...payload,
            '_songs': songs,
            'startIndex': startIndex,
          });
        } catch (e) {
          _logError('command START_QUEUE id=$commandId plan resolve failed: '
              '${_failureReason(e)}');
          await _reportCommandResult(
              sid, commandId, 'rejected', _failureReason(e));
          return;
        }
      default:
        _logError('command id=$commandId rejected: unsupported type=$type');
        await _reportCommandResult(sid, commandId, 'rejected', 'unsupported');
        return;
    }

    final barrier = _localBarrier;
    var superseded = false;
    final origin = ExecutionOrigin(
      kind: ExecutionKind.remoteCommand,
      actorDeviceId: s.controllerDeviceId,
      controllerDeviceId: s.controllerDeviceId,
      sessionId: sid,
      commandId: commandId,
      leaseEpoch: leaseEpoch,
      userInitiated: false,
      receivedAtMs: serverNowMs,
    );
    try {
      await _dispatcher.submit(action, origin, () async {
        if (_localBarrier != barrier ||
            _session?.sessionId != sid ||
            _session?.controllerDeviceId == _selfId ||
            _session?.controllerDeviceId == null) {
          superseded = true;
          return;
        }
        await _executor.execute(action!, origin);
      });
      // 任务可能被 invalidatePendingRemote 直接丢弃（回调未执行），
      // 因此返回后仍要检查屏障/会话，不能把已失效命令回报成 applied。
      if (superseded ||
          _localBarrier != barrier ||
          _session?.sessionId != sid ||
          _session?.controllerDeviceId == _selfId ||
          _session?.controllerDeviceId == null) {
        await _reportCommandResult(
            sid, commandId, 'superseded', 'local_takeover');
        return;
      }
      _completedCommands.add(commandId);
      if (_completedCommands.length > 256) _completedCommands.clear();
      _logInfo('command applied type=$type id=$commandId sid=$sid');
      await _reportCommandResult(sid, commandId, 'applied', null);
      await _reportTargetState(force: true);
    } catch (e) {
      _logError(
          'command $type id=$commandId execution failed: ${_failureReason(e)}');
      await _reportCommandResult(sid, commandId, 'rejected', _failureReason(e));
    }
  }

  Future<void> _reportCommandResult(
      String sid, String commandId, String status, String? reason) async {
    try {
      await _apiPost('/sessions/$sid/commands/$commandId/result', {
        'status': status,
        if (reason != null) 'reason': reason,
        'stateVersion': ++_localStateVersion,
      });
    } catch (e) {
      _logError('command result report failed sid=$sid id=$commandId '
          'status=$status: ${_failureDetail(e)}');
    }
  }

  void _handleCommandResult(Map<String, dynamic> data) {
    final status = (data['status'] ?? '').toString();
    if (status == 'pending') return;
    final type = (data['type'] ?? '').toString();
    if (status == 'applied' &&
        type == 'START_QUEUE' &&
        _session != null &&
        !_session!.isGroup &&
        _session!.state == 'starting') {
      // 服务端也会补发 state=active 的 session.state；这里先落状态，避免短暂卡在「正在切换…」。
      _session = _session!.copyWith(state: 'active');
      notifyListeners();
    }
    if (status == 'rejected' || status == 'expired' || status == 'superseded') {
      final reason = (data['reason'] ?? '').toString();
      _logError('command result type=$type id=${data['commandId']} '
          'status=$status reason=$reason');
      if (reason != 'local_takeover' && reason != 'lease_epoch') {
        const labels = {
          'PLAY': '播放',
          'PAUSE': '暂停',
          'STOP': '停止',
          'SEEK': '定位',
          'NEXT': '下一首',
          'PREVIOUS': '上一首',
          'PLAY_ITEM': '点播',
          'SET_PLAY_MODE': '切换播放模式',
          'SET_VOLUME': '调节音量',
          'START_QUEUE': '在目标设备开播',
        };
        final label = labels[type] ?? type;
        AppToast.show('$label未完成${reason.isEmpty ? '' : '：$reason'}',
            isError: true);
      }
    }
  }

  // ---------- 远端播放器规划（控制端计算预载/下一首） ----------
  bool _remotePlanning = false;
  String? _remotePreparedKey;
  final Map<String, int> _remotePreparedIndex = {};
  int _remoteFailStreak = 0;
  String? _remotePlannerSessionId;

  void _ensureRemotePlannerSession(String sid) {
    if (_remotePlannerSessionId == sid) return;
    _remotePlannerSessionId = sid;
    _remotePreparedKey = null;
    _remotePreparedIndex.removeWhere((k, _) => k != sid);
    _remoteFailStreak = 0;
  }

  @override
  bool get remoteControlOwnsQueue => mode == PlaybackControlMode.remoteTarget;

  @override
  void onRemoteControlTrackCompleted() {
    _sendTargetEvent('track_completed');
  }

  @override
  void onRemoteControlTrackFailed(Object error) {
    _sendTargetEvent('track_failed', error: error);
  }

  void _sendTargetEvent(String type, {Object? error}) {
    final sid = _controlledSessionId;
    if (sid == null) return;
    final itemId =
        player.current == null ? '' : planItemIdOfSong(player.current!);
    _logInfo('target event sid=$sid type=$type item=$itemId'
        '${error == null ? '' : ' reason=$error'}');
    unawaited(_apiPost('/sessions/$sid/events', {
      'type': type,
      'itemId': itemId,
      if (error != null) 'reason': error.toString(),
    }).catchError((Object e) {
      _logError('target event report failed sid=$sid type=$type: $e');
      return <String, dynamic>{};
    }));
    unawaited(_reportTargetState(force: true));
  }

  int _remoteCurrentIndex(ControlSession s) {
    final len = s.queuePlan.items.length;
    if (len == 0) return 0;
    final fromPlayback = _intOrNull(s.playback['currentIndex']);
    final idx = fromPlayback ?? s.timeline.itemIndex;
    return idx.clamp(0, len - 1);
  }

  int? _computeNextIndex({
    required String sessionId,
    required int length,
    required int cur,
    required String mode,
    required bool failed,
    required Map<String, int> preparedIndex,
  }) {
    if (failed) {
      if (length <= 1 || cur < 0 || cur >= length) return null;
      return (cur + 1) % length;
    }
    if (cur < 0 || cur >= length) return null;
    switch (mode) {
      case 'loopOne':
        return cur;
      case 'sequence':
        if (cur >= length - 1) return null;
        return cur + 1;
      case 'weighted':
        if (length <= 1) return cur;
        final prepared = preparedIndex[sessionId];
        if (prepared != null && prepared >= 0 && prepared < length) {
          return prepared;
        }
        var pick = math.Random().nextInt(length);
        if (pick == cur) pick = (pick + 1) % length;
        return pick;
      case 'loopList':
      default:
        return length <= 1 ? cur : (cur + 1) % length;
    }
  }

  int? _computeRemoteNextIndex(
      ControlSession s, int cur, String mode, bool failed) {
    return _computeNextIndex(
      sessionId: s.sessionId,
      length: s.queuePlan.items.length,
      cur: cur,
      mode: mode,
      failed: failed,
      preparedIndex: _remotePreparedIndex,
    );
  }

  Future<void> _scheduleRemotePreload(ControlSession s) async {
    if (s.kind != 'remote' || s.isGroup || s.transfer != null) return;
    if (s.controllerDeviceId != _selfId) return;
    _ensureRemotePlannerSession(s.sessionId);
    if (s.playback['playing'] != true) return;
    final plan = s.queuePlan;
    if (plan.items.isEmpty) return;
    final cur = _remoteCurrentIndex(s);
    final mode = normalizePlayModeName(plan.playMode);
    if (mode == 'loopOne') return;
    final itemKey = plan.items[cur].id;
    final key = '${s.sessionId}|$itemKey|${plan.items.length}|$mode';
    if (_remotePreparedKey == key) return;
    final next = _computeRemoteNextIndex(s, cur, mode, false);
    if (next == null || next == cur) {
      _remotePreparedIndex.remove(s.sessionId);
      return;
    }
    _remotePreparedKey = key;
    _remotePreparedIndex[s.sessionId] = next;
    _logInfo('remote preload planned sid=${s.sessionId} cur=$cur next=$next');
    try {
      await _sendRemoteCommand(PlaybackAction.prepareItem(next));
    } catch (e) {
      _logErrorThrottled('remote_preload',
          'remote prepare item $next failed sid=${s.sessionId}: ${_failureReason(e)}');
    }
  }

  void _handleSessionEvent(Map<String, dynamic> data) {
    final sid = (data['sessionId'] ?? '').toString();
    final type = (data['type'] ?? '').toString();
    final reason = data['reason']?.toString();
    final itemId = (data['itemId'] ?? '').toString();
    final s = _session;
    if (s == null || s.sessionId != sid) return;
    if (type != 'track_completed' && type != 'track_failed') return;
    if (s.isGroup) {
      if (s.controllerDeviceId != _selfId) return;
      final from = (data['deviceId'] ?? '').toString();
      _logInfo('group member event sid=$sid type=$type item=$itemId '
          'from=$from reason=${reason ?? '-'}');
      _handleGroupTrackEvent(s, type,
          itemId: itemId, reason: reason, source: 'event:$from');
      return;
    }
    if (s.kind != 'remote') return;
    if (s.controllerDeviceId != _selfId || s.transfer != null) return;
    _ensureRemotePlannerSession(sid);
    _logInfo('session event sid=$sid type=$type reason=${reason ?? '-'}');
    unawaited(_planRemoteAfterTrackEvent(s, type == 'track_failed', reason));
  }

  Future<void> _planRemoteAfterTrackEvent(
      ControlSession s, bool failed, String? reason) async {
    if (_remotePlanning) return;
    _remotePlanning = true;
    try {
      final curSession = _session;
      if (curSession == null ||
          curSession.sessionId != s.sessionId ||
          curSession.controllerDeviceId != _selfId ||
          curSession.transfer != null) {
        return;
      }
      final plan = curSession.queuePlan;
      if (plan.items.isEmpty) return;
      if (failed) {
        _remoteFailStreak++;
        _logError('remote track failed sid=${s.sessionId} '
            'streak=$_remoteFailStreak reason=${reason ?? '-'}');
        if (_remoteFailStreak >= 3) {
          _logError(
              'remote track failed 3 times, pause session=${s.sessionId}');
          await _sendRemoteCommand(PlaybackAction.pause());
          return;
        }
      } else {
        _remoteFailStreak = 0;
      }
      final cur = _remoteCurrentIndex(curSession);
      final mode = normalizePlayModeName(plan.playMode);
      final next = _computeRemoteNextIndex(curSession, cur, mode, failed);
      if (next == null) {
        _logInfo('remote sequence finished sid=${s.sessionId}, pause target');
        await _sendRemoteCommand(PlaybackAction.pause());
        return;
      }
      _logInfo('remote planner next sid=${s.sessionId} cur=$cur next=$next '
          'mode=$mode failed=$failed');
      _remotePreparedKey = null;
      _remotePreparedIndex.remove(s.sessionId);
      await _sendRemoteCommand(
          PlaybackAction.playItem(next, pushHistory: !failed));
    } catch (e) {
      _logError(
          'remote planner failed sid=${s.sessionId}: ${_failureReason(e)}');
    } finally {
      _remotePlanning = false;
    }
  }

  // ---------- 齐播控制端规划器：预载与自然下一首 ----------

  void _ensureGroupPlannerSession(ControlSession s) {
    final sid = s.sessionId;
    if (_groupPlannerSessionId != sid) {
      _resetGroupPlanner();
      _groupPlannerSessionId = sid;
    }
    final itemId = _groupTimelineItemId(s);
    if (itemId.isNotEmpty && _groupPlannerItemId != itemId) {
      _groupPlannerItemId = itemId;
      _groupPreparedKey = null;
      _groupPreparedIndex.remove(sid);
    }
  }

  int _groupCurrentIndex(ControlSession s) {
    final items = s.queuePlan.items;
    if (items.isEmpty) return 0;
    final itemId = s.timeline.itemId;
    if (itemId.isNotEmpty) {
      final i = items.indexWhere((x) => x.id == itemId);
      if (i >= 0) return i;
    }
    return s.timeline.itemIndex.clamp(0, items.length - 1);
  }

  String _groupTimelineItemId(ControlSession s) {
    final items = s.queuePlan.items;
    if (items.isEmpty) return '';
    final id = s.timeline.itemId;
    if (id.isNotEmpty && items.any((x) => x.id == id)) return id;
    return items[_groupCurrentIndex(s)].id;
  }

  Future<void> _scheduleGroupPreload(ControlSession s,
      {bool ignoreQuiet = false}) async {
    if (!s.isGroup || s.controllerDeviceId != _selfId) return;
    if (s.state != 'active' ||
        s.timeline.isArming ||
        s.timeline.playing != true) {
      return;
    }
    if (!_connected) return;
    final plan = s.queuePlan;
    final len = plan.items.length;
    if (len == 0) return;
    _ensureGroupPlannerSession(s);
    final cur = _groupCurrentIndex(s);
    final mode = normalizePlayModeName(plan.playMode);
    if (mode == 'loopOne') return;
    final itemKey = plan.items[cur].id;
    final key = '${s.sessionId}|$itemKey|$len|$mode';
    if (_groupPreparedKey == key) return;
    final waitMs = ignoreQuiet ? 0 : _groupPreloadQuietWaitMs(s, cur);
    if (waitMs > 0) {
      _armGroupPreloadDelay(s, cur, itemKey, waitMs);
      return;
    }
    _clearGroupPreloadDelay();
    final next = _computeNextIndex(
      sessionId: s.sessionId,
      length: len,
      cur: cur,
      mode: mode,
      failed: false,
      preparedIndex: _groupPreparedIndex,
    );
    _groupPreparedKey = key;
    if (next == null || next == cur) {
      _groupPreparedIndex.remove(s.sessionId);
      return;
    }
    _groupPreparedIndex[s.sessionId] = next;
    _logInfo('group preload planned sid=${s.sessionId} cur=$cur next=$next '
        'mode=$mode');
    try {
      await _sendGroupCommand(PlaybackAction.prepareItem(next));
    } catch (e) {
      _logErrorThrottled('group_preload',
          'group prepare item $next failed sid=${s.sessionId}: ${_failureReason(e)}');
    }
  }

  /// 当前时间线是否仍处在起播关键窗口；是则返回还需等待的毫秒数。
  /// 歌曲剩余时间不足以覆盖窗口时不再推迟，避免尾段来不及预载下一首。
  int _groupPreloadQuietWaitMs(ControlSession s, int curIndex) {
    final tl = s.timeline;
    final anchor = tl.anchorServerTimeMs;
    if (!tl.playing || anchor <= 0) return 0;
    final elapsed = serverNowMs - anchor;
    if (elapsed >= groupPreloadQuietMs) return 0;
    final items = s.queuePlan.items;
    if (curIndex >= 0 && curIndex < items.length) {
      final dur = items[curIndex].durationMs;
      if (dur > 0) {
        final pos = tl.positionAt(serverNowMs, durationMs: dur);
        if (dur - pos <= groupPreloadQuietMs + 1000) return 0;
      }
    }
    return groupPreloadQuietMs - elapsed;
  }

  void _armGroupPreloadDelay(
      ControlSession s, int curIndex, String itemKey, int waitMs) {
    final key = '${s.sessionId}|${s.timeline.version}|$itemKey';
    if (_groupPreloadDelayKey == key &&
        (_groupPreloadDelayTimer?.isActive ?? false)) {
      return;
    }
    _groupPreloadDelayTimer?.cancel();
    _groupPreloadDelayKey = key;
    _logInfo('group preload deferred sid=${s.sessionId} cur=$curIndex '
        'v=${s.timeline.version} waitMs=$waitMs');
    _groupPreloadDelayTimer = Timer(Duration(milliseconds: waitMs + 20), () {
      _groupPreloadDelayTimer = null;
      _groupPreloadDelayKey = null;
      final cur = _session;
      if (cur == null ||
          cur.sessionId != s.sessionId ||
          cur.timeline.version != s.timeline.version) {
        return;
      }
      // 等待时间已在首次判定时按时钟差算好；到点直接放行，不再按服务端
      // 外推时间二次判定（避免测试假时钟/时钟估计抖动导致重复排期）。
      unawaited(_scheduleGroupPreload(cur, ignoreQuiet: true));
    });
  }

  void _clearGroupPreloadDelay() {
    _groupPreloadDelayTimer?.cancel();
    _groupPreloadDelayTimer = null;
    _groupPreloadDelayKey = null;
  }

  void _clearIncomingGroupPreload() {
    _incomingGroupPreloadGen++;
    _incomingGroupPreloadTimer?.cancel();
    _incomingGroupPreloadTimer = null;
  }

  void _maybeCatchUpGroupPlanner(ControlSession s) {
    if (s.controllerDeviceId != _selfId) return;
    if (!_connected || s.timeline.isArming || s.timeline.playing != true) {
      return;
    }
    final plan = s.queuePlan;
    if (plan.items.isEmpty) return;
    final cur = _groupCurrentIndex(s);
    final dur = plan.items[cur].durationMs;
    if (dur <= 0) return;
    final pos = s.timeline.positionAt(serverNowMs, durationMs: dur);
    if (pos < dur) return;
    _handleGroupTrackEvent(s, 'track_completed',
        itemId: plan.items[cur].id, source: 'deadline');
  }

  void _handleGroupTrackEvent(
    ControlSession s,
    String type, {
    String? itemId,
    String? reason,
    String source = 'member',
  }) {
    final curSession = _session;
    if (curSession == null ||
        curSession.sessionId != s.sessionId ||
        curSession.controllerDeviceId != _selfId ||
        !curSession.isGroup) {
      return;
    }
    if (!curSession.isGroupActive || curSession.timeline.isArming) return;
    if (!_connected) return;
    final plan = curSession.queuePlan;
    if (plan.items.isEmpty) return;
    _ensureGroupPlannerSession(curSession);
    final cur = _groupCurrentIndex(curSession);
    final currentId = plan.items[cur].id;
    if (itemId != null && itemId.isNotEmpty && itemId != currentId) {
      _logInfo('group track event stale sid=${curSession.sessionId} '
          'eventItem=$itemId current=$currentId');
      return;
    }
    if (_groupPlanning) return;
    final failed = type == 'track_failed';
    final key = '${curSession.sessionId}|${curSession.timeline.version}|'
        '$currentId|${failed ? 'fail' : 'end'}';
    if (_groupPlanKey == key) return;
    _groupPlanKey = key;
    _groupPlanning = true;
    unawaited(_planGroupAfterTrackEvent(
      curSession,
      failed,
      reason,
      key,
      source,
    ).whenComplete(() {
      _groupPlanning = false;
    }));
  }

  Future<void> _planGroupAfterTrackEvent(
    ControlSession s,
    bool failed,
    String? reason,
    String key,
    String source,
  ) async {
    try {
      final curSession = _session;
      if (curSession == null ||
          curSession.sessionId != s.sessionId ||
          curSession.controllerDeviceId != _selfId ||
          !curSession.isGroup) {
        _groupPlanKey = null;
        return;
      }
      if (curSession.timeline.isArming) {
        _groupPlanKey = null;
        return;
      }
      final plan = curSession.queuePlan;
      if (plan.items.isEmpty) {
        _groupPlanKey = null;
        return;
      }
      if (failed) {
        _groupFailStreak++;
        _logError('group track failed sid=${s.sessionId} '
            'streak=$_groupFailStreak reason=${reason ?? '-'} source=$source');
        if (_groupFailStreak >= 3) {
          _logError('group track failed 3 times, pause session=${s.sessionId}');
          await _sendGroupCommand(PlaybackAction.pause());
          return;
        }
      } else {
        _groupFailStreak = 0;
      }
      if (_session?.sessionId != curSession.sessionId ||
          _session?.controllerDeviceId != _selfId) {
        _groupPlanKey = null;
        return;
      }
      final cur = _groupCurrentIndex(curSession);
      final mode = normalizePlayModeName(plan.playMode);
      final next = _computeNextIndex(
        sessionId: curSession.sessionId,
        length: plan.items.length,
        cur: cur,
        mode: mode,
        failed: failed,
        preparedIndex: _groupPreparedIndex,
      );
      _groupPreparedIndex.remove(curSession.sessionId);
      _groupPreparedKey = null;
      if (next == null) {
        _logInfo('group sequence finished sid=${s.sessionId}, pause group');
        await _sendGroupCommand(PlaybackAction.pause());
        return;
      }
      _logInfo('group planner next sid=${s.sessionId} cur=$cur next=$next '
          'mode=$mode failed=$failed source=$source');
      await _sendGroupCommand(PlaybackAction.playItem(next));
    } catch (e) {
      _groupPlanKey = null;
      _logErrorThrottled('group_planner',
          'group planner failed sid=${s.sessionId} source=$source: ${_failureReason(e)}');
    }
  }

  void _sendGroupMemberEvent(String sid, String type,
      {String? itemId, String? reason}) {
    _logInfo('group member event sid=$sid type=$type item=${itemId ?? ''}'
        '${reason == null ? '' : ' reason=$reason'}');
    unawaited(_apiPost('/sessions/$sid/events', {
      'type': type,
      if (itemId != null && itemId.isNotEmpty) 'itemId': itemId,
      if (reason != null) 'reason': reason,
    }).catchError((Object e) {
      _logErrorThrottled('group_event_$sid',
          'group member event report failed sid=$sid type=$type: $e');
      return <String, dynamic>{};
    }));
  }

  void _handleGroupPreload(Map<String, dynamic> data) {
    final sid = (data['sessionId'] ?? '').toString();
    final index = _intOrNull(data['index']) ?? -1;
    final s = _session;
    if (sid.isEmpty || s == null || s.sessionId != sid || !s.isGroup) return;
    if (s.outputOf(_selfId ?? '') == null) return;
    final items = s.queuePlan.items;
    if (index < 0 || index >= items.length) {
      _logError(
          'group.preload invalid sid=$sid index=$index items=${items.length}');
      return;
    }
    final curIndex = _groupCurrentIndex(s);
    final waitMs = _groupPreloadQuietWaitMs(s, curIndex);
    if (waitMs > 0) {
      _clearIncomingGroupPreload();
      final gen = _incomingGroupPreloadGen;
      _logInfo('[timing] group.preload deferred sid=$sid index=$index '
          'waitMs=$waitMs');
      _incomingGroupPreloadTimer =
          Timer(Duration(milliseconds: waitMs + 20), () {
        _incomingGroupPreloadTimer = null;
        if (gen != _incomingGroupPreloadGen) return;
        final cur = _session;
        if (cur == null ||
            cur.sessionId != sid ||
            !cur.isGroup ||
            cur.timeline.playing != true) {
          return;
        }
        _submitGroupPreload(sid, index);
      });
      return;
    }
    _clearIncomingGroupPreload();
    _submitGroupPreload(sid, index);
  }

  void _submitGroupPreload(String sid, int index) {
    final s = _session;
    if (s == null || s.sessionId != sid || !s.isGroup) return;
    final origin = ExecutionOrigin(
      kind: ExecutionKind.groupTimeline,
      sessionId: sid,
      receivedAtMs: serverNowMs,
    );
    final action = PlaybackAction.prepareItem(index);
    unawaited(_dispatcher.submit(action, origin, () async {
      if (_session?.sessionId != sid) return;
      await _executor.execute(action, origin);
      _logInfo('[timing] group.preload sid=$sid index=$index '
          'state=${player.preloadStageState('group:queue:$index')} '
          'ms=${player.preloadStageMs('group:queue:$index')}');
    }).then<void>((_) {}, onError: (Object e, StackTrace st) {
      _logErrorThrottled('group_preload_$sid$index',
          'group preload failed sid=$sid index=$index: ${_failureReason(e)}');
    }));
  }

  // ======================================================================
  // 续播事件与动作
  // ======================================================================

  void _clearPendingHandoffsFor(String sid) {
    _handoffPrepareEpoch++;
    final ids = _pendingHandoffs.entries
        .where((e) => e.value.sessionId == sid)
        .map((e) => e.key)
        .toList();
    for (final tid in ids) {
      _pendingHandoffs.remove(tid);
      player.cancelPlaybackStage('handoff:$tid');
    }
  }

  Future<void> _handleHandoffPrepare(Map<String, dynamic> data) async {
    final tid = (data['transferId'] ?? '').toString();
    final sid = (data['sessionId'] ?? '').toString();
    if (tid.isEmpty) return;
    final prepareEpoch = _handoffPrepareEpoch;
    final plan = QueuePlan.fromJson(data['queuePlan'] is Map
        ? Map<String, dynamic>.from(data['queuePlan'] as Map)
        : const {});
    _logInfo('handoff.prepare tid=$tid sid=$sid items=${plan.items.length} '
        'index=${data['currentIndex']} pos=${data['positionMs']}');
    await _syncControlBaseline('handoffPrepare');
    if (_disposed || prepareEpoch != _handoffPrepareEpoch) {
      player.cancelPlaybackStage('handoff:$tid');
      return;
    }
    String? error;
    var preloadState = 'resolvedOnly';
    var preloadMs = 0;
    try {
      final songs = _resolver.resolveAll(plan);
      final idx = (_intOrNull(data['currentIndex']) ?? 0)
          .clamp(0, math.max(0, songs.length - 1))
          .toInt();
      final pos = _intOrNull(data['positionMs']) ?? 0;
      // 在独立播放器里真实预载当前曲，不能动目标端当前本机播放。
      // 鸿蒙 AVPlayer 在 prepared 后连续 seek 两次、且从未进入 playing 时，
      // 后续 play() 会在约 2s 后 resolve 但原生状态仍停留在 prepared（无声）。
      // 这里预载只 prepare 不定位，commit 阶段再按目标时间线做唯一一次 seek。
      final preload = await player.preparePlaybackStage(
        key: 'handoff:$tid',
        song: songs[idx],
        positionMs: 0,
      );
      if (_disposed || prepareEpoch != _handoffPrepareEpoch) {
        player.cancelPlaybackStage('handoff:$tid');
        return;
      }
      preloadState = preload.state;
      preloadMs = preload.elapsedMs;
      _logInfo('[timing] handoff.preload tid=$tid sid=$sid '
          'state=$preloadState ms=$preloadMs reason=${preload.reason ?? '-'}');
      _pendingHandoffs[tid] = _PendingHandoffPrepare(
        transferId: tid,
        sessionId: sid,
        plan: plan,
        songs: songs,
        index: idx,
        positionMs: pos,
        playing: data['playing'] != false,
        playMode: normalizePlayModeName(
            data['playMode']?.toString() ?? plan.playMode),
        expiresAt: _intOrNull(data['expiresAt']) ?? 0,
        preloadState: preloadState,
        preloadMs: preloadMs,
      );
    } catch (e) {
      error = _failureReason(e);
      player.cancelPlaybackStage('handoff:$tid');
      final detailCode = e is ControlFailure ? e.detailCode : null;
      final itemId = e is ControlFailure ? e.itemId : null;
      _logError('handoff.prepare failed tid=$tid sid=$sid'
          '${itemId == null ? '' : ' item=$itemId'}'
          '${detailCode == null ? '' : ' code=$detailCode'}: $error');
    }
    if (_disposed || prepareEpoch != _handoffPrepareEpoch) {
      player.cancelPlaybackStage('handoff:$tid');
      return;
    }
    _logInfo('handoff.ready tid=$tid sid=$sid ok=${error == null} '
        'preloadState=$preloadState preloadMs=$preloadMs ${error ?? ''}');
    await _reportTransferResult(
      tid,
      'ready',
      error == null ? 'ok' : 'failed',
      message: error,
      preloadState: error == null ? preloadState : null,
      preloadMs: error == null ? preloadMs : null,
    );
  }

  Future<void> _handleHandoffPause(Map<String, dynamic> data) async {
    final tid = (data['transferId'] ?? '').toString();
    final sid = (data['sessionId'] ?? '').toString();
    if (tid.isEmpty) return;
    _logInfo('handoff.pause tid=$tid sid=$sid');
    try {
      // HandoffIngress：续播源端使用独立 300ms 淡出（关闭淡出时立即暂停），
      // 暂停后进入待机保护，只有明确回滚或本机用户操作才恢复。
      var fadeMs = 0;
      await _executor.player.runWithoutIngress(() async {
        if (player.playing) {
          fadeMs = await player.pauseForHandoff();
        }
      });
      _standbyTransferId = tid;
      _standbySessionId = sid;
      _standbyTargetDeviceId = _session?.transfer?.id == tid
          ? _session?.transfer?.targetDeviceId
          : _standbyTargetDeviceId;
      _standbyUncertain = false;
      _standbyError = null;
      final pos = player.position.inMilliseconds;
      notifyListeners();
      _logInfo('[timing] handoff.source_paused tid=$tid sid=$sid '
          'pos=$pos fadeMs=$fadeMs');
      await _reportTransferResult(tid, 'source_paused', 'ok',
          positionMs: pos, fadeMs: fadeMs);
    } catch (e) {
      _logError('handoff.pause failed tid=$tid sid=$sid: ${_failureReason(e)}');
      await _reportTransferResult(tid, 'source_paused', 'failed',
          message: _failureReason(e));
    }
  }

  Future<void> _handleHandoffCommit(Map<String, dynamic> data) async {
    final tid = (data['transferId'] ?? '').toString();
    final sid = (data['sessionId'] ?? '').toString();
    final token = (data['commitToken'] ?? '').toString();
    if (tid.isEmpty) return;
    _logInfo('[timing] handoff.commit tid=$tid sid=$sid token=$token '
        'stageState=${player.preloadStageState('handoff:$tid')}');
    final prep = _pendingHandoffs.remove(tid);
    if (prep == null) {
      _logError(
          'handoff.commit failed tid=$tid sid=$sid: pending prepare not found');
      await _reportTransferResult(tid, 'started', 'failed',
          message: '目标端未准备完成', commitToken: token);
      return;
    }
    if (_handoffApplying) {
      _logError(
          'handoff.commit failed tid=$tid sid=$sid: another handoff applying');
      await _reportTransferResult(tid, 'started', 'failed',
          message: '正在处理另一个接续', commitToken: token);
      return;
    }
    _handoffApplying = true;
    final wasController = _session?.controllerDeviceId == _selfId;
    final hadOldSession = _session?.sessionId == sid;
    final plan = QueuePlan.fromJson(data['queuePlan'] is Map
        ? Map<String, dynamic>.from(data['queuePlan'] as Map)
        : prep.plan.toJson());
    final tl = ControlTimeline.fromJson(data['timeline'] is Map
        ? Map<String, dynamic>.from(data['timeline'] as Map)
        : const {});
    final songs =
        plan.items.isEmpty ? prep.songs : _safeResolve(plan, prep.songs);
    final startIndex = (_intOrNull(data['currentIndex']) ?? prep.index)
        .clamp(0, math.max(0, songs.length - 1));
    final startPos = _intOrNull(data['positionMs']) ?? tl.positionMs;
    final play = data['startPlaying'] != false;
    final mode =
        normalizePlayModeName(data['playMode']?.toString() ?? plan.playMode);
    final origin = ExecutionOrigin(
      kind: ExecutionKind.handoff,
      sessionId: sid,
      transferId: tid,
      userInitiated: false,
      receivedAtMs: serverNowMs,
    );
    try {
      if (player.hasControlSessionContext) {
        await player.endControlSessionContext(
            mergeHistory: true, adoptCurrentAsLocal: true);
      }
      // 续播目标端用独立会话上下文承接，不覆盖目标歌单 canonical 深层列表；
      // 起播成功后立即合并回 canonical，并以本机独立播放继续（不进入被控模式）。
      player.beginControlSessionContext(
          sessionId: 'handoff:$tid', playlistUuid: plan.playlistUuid);
      final action = PlaybackAction.startQueue({
        'queuePlan': plan.toJson(),
        'startIndex': startIndex,
        'positionMs': startPos,
        'play': play,
        'playMode': mode,
        '_songs': songs,
      });
      await _dispatcher.submit(action, origin, () async {
        await _executor.execute(action, origin);
      }, localPriority: true);
      player.cancelPlaybackStage('handoff:$tid');
      _standbySessionId = null;
      _standbyTransferId = null;
      _standbyTargetDeviceId = null;
      _standbyUncertain = false;
      _standbyError = null;
      if (wasController || hadOldSession) {
        final before = _session?.controllerDeviceId == _selfId
            ? PlaybackControlMode.remoteController
            : this.mode;
        _session = null;
        _controlledSessionId = null;
        _groupSetup = null;
        _setupChromeMode = null;
        _onModeChanged(before);
        notifyListeners();
      }
      final startedPos = player.position.inMilliseconds;
      _logInfo('handoff.started tid=$tid sid=$sid pos=$startPos play=$play '
          'actualPos=$startedPos songs=${songs.length} index=$startIndex');
      await _reportTransferResult(tid, 'started', 'ok',
          commitToken: token, positionMs: startedPos);
      try {
        await player.endControlSessionContext(
            mergeHistory: true, adoptCurrentAsLocal: true);
      } catch (e) {
        _logError(
            'handoff.commit merge local context failed tid=$tid sid=$sid: ${_failureReason(e)}');
      }
      unawaited(_reportPresencePlayback(force: true));
    } catch (e) {
      player.cancelPlaybackStage('handoff:$tid');
      _logError(
          'handoff.commit failed tid=$tid sid=$sid: ${_failureReason(e)}');
      if (player.hasControlSessionContext) {
        try {
          await player.endControlSessionContext(
              mergeHistory: false, adoptCurrentAsLocal: true);
        } catch (_) {}
      }
      await _reportTransferResult(tid, 'started', 'failed',
          message: _failureReason(e), commitToken: token);
    } finally {
      _handoffApplying = false;
    }
  }

  List<Song> _safeResolve(QueuePlan plan, List<Song> fallback) {
    try {
      return _resolver.resolveAll(plan);
    } catch (e) {
      _logError('handoff commit re-resolve failed, using prepared songs: '
          '${_failureReason(e)}');
      return fallback;
    }
  }

  Future<void> _handleHandoffRollback(Map<String, dynamic> data) async {
    final tid = (data['transferId'] ?? '').toString();
    final sid = (data['sessionId'] ?? '').toString();
    _handoffPrepareEpoch++;
    player.cancelPlaybackStage('handoff:$tid');
    final tl = ControlTimeline.fromJson(data['timeline'] is Map
        ? Map<String, dynamic>.from(data['timeline'] as Map)
        : const {});
    _logInfo(
        'handoff.rollback tid=$tid sid=$sid pos=${tl.positionMs} playing=${tl.playing}');
    try {
      // 只有明确的 rollback 指令才自动恢复源端。
      await _executor.player.runWithoutIngress(() async {
        await player.seek(Duration(milliseconds: tl.positionMs));
        if (tl.playing) {
          if (!player.playing) await player.resumeFromNotifier();
        } else {
          if (player.playing) await player.pauseFromNotifier();
        }
      });
      if (_standbySessionId == sid) {
        _standbySessionId = null;
        _standbyTransferId = null;
        _standbyTargetDeviceId = null;
        _standbyUncertain = false;
        _standbyError = null;
      }
      notifyListeners();
      _logInfo('handoff.rollback done tid=$tid sid=$sid');
      await _reportTransferResult(tid, 'rollback_done', 'ok');
    } catch (e) {
      _logError(
          'handoff.rollback failed tid=$tid sid=$sid: ${_failureReason(e)}');
      await _reportTransferResult(tid, 'rollback_done', 'failed',
          message: _failureReason(e));
    }
  }

  void _handleHandoffCancel(Map<String, dynamic> data) {
    final tid = (data['transferId'] ?? '').toString();
    _logInfo('handoff.cancel tid=$tid reason=${data['reason']}');
    _handoffPrepareEpoch++;
    _pendingHandoffs.remove(tid);
    player.cancelPlaybackStage('handoff:$tid');
    final reason = (data['reason'] ?? '').toString();
    if (reason.isNotEmpty && _session?.transfer?.id == tid) {
      // 取消不等于自动恢复源端；状态由服务端快照/回滚决定。
    }
    notifyListeners();
  }

  void _handleHandoffFinalize(Map<String, dynamic> data) {
    final tid = (data['transferId'] ?? '').toString();
    final sid = (data['sessionId'] ?? '').toString();
    final status = (data['status'] ?? '').toString();
    final reason = data['reason']?.toString();
    final uncertain = data['uncertain'] == true;
    _handoffPrepareEpoch++;
    _pendingHandoffs.remove(tid);
    player.cancelPlaybackStage('handoff:$tid');
    if (status == 'completed') {
      _logInfo('handoff.finalize completed tid=$tid sid=$sid');
      if (_standbyTransferId == tid) {
        _standbyTransferId = null;
        _standbySessionId = null;
        _standbyTargetDeviceId = null;
        _standbyUncertain = false;
        _standbyError = null;
      }
      notifyListeners();
      return;
    }
    if (status == 'failed') {
      _logError(
          'handoff.finalize failed tid=$tid sid=$sid uncertain=$uncertain '
          'reason=$reason');
      if (_standbySessionId == sid && (_standbyTransferId == tid)) {
        // 源端保持待机；不自动恢复，等待面板里的「继续在本机播放」。
        _standbyUncertain = uncertain;
        _standbyError = reason;
        AppToast.show(
          uncertain
              ? '接续结果待确认，本机保持待机'
              : '接续失败${reason == null ? '' : '：$reason'}',
          isError: true,
        );
      } else if (!uncertain && reason != null && _session?.sessionId == sid) {
        AppToast.show('接续失败：$reason', isError: true);
      }
      notifyListeners();
    }
  }

  Future<void> _reportTransferResult(
    String transferId,
    String stage,
    String status, {
    String? message,
    int? positionMs,
    String? commitToken,
    String? preloadState,
    int? preloadMs,
    int? fadeMs,
  }) async {
    try {
      await _apiPost('/transfers/$transferId/result', {
        'stage': stage,
        'status': status,
        if (message != null) 'message': message,
        if (positionMs != null) 'positionMs': positionMs,
        if (commitToken != null) 'commitToken': commitToken,
        if (preloadState != null) 'preloadState': preloadState,
        if (preloadMs != null) 'preloadMs': preloadMs,
        if (fadeMs != null) 'fadeMs': fadeMs,
      });
    } catch (e) {
      _logError('transfer result report failed tid=$transferId stage=$stage '
          'status=$status: ${_failureDetail(e)}');
    }
  }

  // ======================================================================
  // 齐播事件与动作
  // ======================================================================

  Future<void> _handleGroupPrepare(Map<String, dynamic> data) async {
    final sid = (data['sessionId'] ?? '').toString();
    if (sid.isEmpty) return;
    // 同一会话重试/重发 prepare：先清掉旧一代的当前曲预载，避免堆叠。
    player.cancelPlaybackStages(prefix: 'group:$sid:');
    final prepareGen = (_groupPrepareGeneration[sid] ?? 0) + 1;
    _groupPrepareGeneration[sid] = prepareGen;
    final stageKey = 'group:$sid:current:$prepareGen';
    final plan = QueuePlan.fromJson(data['queuePlan'] is Map
        ? Map<String, dynamic>.from(data['queuePlan'] as Map)
        : const {});
    _logInfo('group.prepare session=$sid items=${plan.items.length} '
        'index=${data['currentIndex']} pos=${data['positionMs']}');
    final unplayable = <String>[];
    var playableCount = 0;
    String? error;
    String? firstProblemReason;
    String? firstProblemCode;
    String? firstProblemItemId;
    final fallbackSongs = plan.isPlaylistSpec
        ? _resolver.playlistFallbackSongs(plan.playlistUuid)
        : null;
    for (final item in plan.items) {
      final r = _resolver.resolve(item, fallbackSongs: fallbackSongs);
      if (r.ok) {
        playableCount++;
      } else {
        unplayable.add(item.id);
        firstProblemReason ??= r.problem?.reason ?? '无法播放';
        firstProblemCode ??= r.problem?.code;
        firstProblemItemId ??= item.id;
      }
    }
    if (playableCount == 0) {
      error = plan.items.isEmpty
          ? '队列为空'
          : '没有本机可播放的曲目${firstProblemReason == null ? '' : '：$firstProblemReason'}';
    }
    var preloadState = 'resolvedOnly';
    var preloadMs = 0;
    if (error == null && plan.items.isNotEmpty) {
      final idx = (_intOrNull(data['currentIndex']) ?? 0)
          .clamp(0, plan.items.length - 1)
          .toInt();
      final r =
          _resolver.resolve(plan.items[idx], fallbackSongs: fallbackSongs);
      if (r.ok && r.song != null) {
        // 同 handoff.prepare：预载只 prepare 不 seek，等 group timeline 应用时
        // 按时间线目标做唯一一次 seek，规避鸿蒙 AVPlayer 首次起播前的双 seek 卡死。
        final preload = await player.preparePlaybackStage(
          key: stageKey,
          song: r.song!,
          positionMs: 0,
        );
        if (_disposed || _groupPrepareGeneration[sid] != prepareGen) {
          player.cancelPlaybackStage(stageKey);
          return;
        }
        preloadState = preload.state;
        preloadMs = preload.elapsedMs;
        _logInfo('[timing] group.prepare.preload session=$sid '
            'state=$preloadState ms=$preloadMs '
            'reason=${preload.reason ?? '-'}');
      }
    }
    if (error != null) {
      player.cancelPlaybackStage(stageKey);
      _logError('group.prepare failed session=$sid: $error '
          '(items=${plan.items.length} unplayable=${unplayable.length} '
          'firstItem=${firstProblemItemId ?? ''} code=${firstProblemCode ?? ''})');
    } else {
      _logInfo('group.prepare ready session=$sid playable=$playableCount '
          'unplayable=${unplayable.length} preloadState=$preloadState '
          'preloadMs=$preloadMs');
    }
    try {
      await _apiPost('/sessions/$sid/group/prepare-result', {
        'ready': error == null,
        'unplayableItemIds': unplayable,
        if (error != null) 'error': error,
        if (error == null) 'preloadState': preloadState,
        if (error == null) 'preloadMs': preloadMs,
      });
    } catch (e) {
      _logError('group prepare result report failed session=$sid: $e');
    } finally {
      if (_groupPrepareGeneration[sid] == prepareGen) {
        _groupPrepareGeneration.remove(sid);
      }
    }
  }

  void _handleGroupTimelineEvent(Map<String, dynamic> data) {
    final sid = (data['sessionId'] ?? '').toString();
    if (sid.isEmpty) return;
    final tl = ControlTimeline.fromJson(data['timeline'] is Map
        ? Map<String, dynamic>.from(data['timeline'] as Map)
        : const {});
    final plan = QueuePlan.fromJson(data['queuePlan'] is Map
        ? Map<String, dynamic>.from(data['queuePlan'] as Map)
        : (_session?.queuePlan.toJson() ?? const {}));
    _acceptGroupTimeline(sid, tl, plan);
  }

  void _acceptGroupTimeline(String sid, ControlTimeline tl, QueuePlan plan) {
    if (_selfId == null) return;
    var s = _session;
    if (s?.sessionId != sid) {
      final setup = _groupSetup?.sessionId == sid ? _groupSetup : null;
      if (s != null && s.sessionId != sid && !s.isGroup) {
        // 从遥控直接进入齐播：服务端已结束旧会话，新的齐播时间线为准。
      }
      if (setup == null && s == null) {
        // 非发起成员：可能还没收到快照，先用时间线事件建立组状态。
      }
      final before = mode;
      _session = ControlSession(
        sessionId: sid,
        kind: 'group',
        state: 'active',
        revision: setup?.revision ?? 1,
        queuePlan: plan,
        timeline: tl,
        playback: setup?.playback ?? const {},
        outputs: setup?.outputs ?? const [],
        controllerDeviceId: setup?.controllerDeviceId,
        controllerName: setup?.controllerName,
        leaseEpoch: setup?.leaseEpoch ?? 0,
        group: setup?.group ?? const {'active': true},
      );
      if (_groupSetup?.sessionId == sid) {
        _groupSetup = null;
        _setupChromeMode = null;
      }
      _groupActiveSessionId = sid;
      _groupLastAcceptedVersion = 0;
      _groupAppliedVersion = 0;
      _groupLoadedItemId = null;
      _groupLoadedPlanSig = null;
      _groupRateUnavailable = false;
      _groupSeekLatencyEwmaMs = 0;
      _resetGroupCalibration(scopeKey: sid);
      _onModeChanged(before);
    }
    s = _session!;
    if (tl.version <= _groupLastAcceptedVersion &&
        _groupActiveSessionId == sid) {
      return;
    }
    _groupLastAcceptedVersion = tl.version;
    _logInfo('group.timeline session=$sid v=${tl.version} '
        'index=${tl.itemIndex} pos=${tl.positionMs} playing=${tl.playing} '
        'anchor=${tl.anchorServerTimeMs}');
    _session = s.copyWith(
      kind: 'group',
      state: 'active',
      queuePlan: plan,
      timeline: tl,
      group: {...s.group, 'active': true, 'playMode': plan.playMode},
    );
    // 新时间线（命令/换曲/重新武装）统一复位闭环状态与倍率。
    _groupSoftRate = 1.0;
    _groupControlLastMonoMs = 0;
    _groupStartupAlignPending = false;
    _groupStartupAlignAttempts = 0;
    _groupPlayStartedMonoMs = 0;
    _groupDriftSamples.clear();
    _groupDriftWindowMonoMs = 0;
    _groupSync.reset();
    unawaited(player.resetPlaybackRate());
    _clearGroupPreloadDelay();
    _clearIncomingGroupPreload();
    notifyListeners();
    unawaited(_scheduleGroupPreload(_session!));
    // 必须在接收时同步递增令牌：连续到达的两条时间线若都拿
    // `_groupApplyToken + 1`，旧版本可能和新版本拿到同一个令牌而继续执行。
    final token = ++_groupApplyToken;
    _groupStartTimer?.cancel();
    _groupStartTimer = null;
    unawaited(_applyGroupTimeline(sid, tl, plan, token));
  }

  Future<void> _applyGroupTimeline(
      String sid, ControlTimeline tl, QueuePlan plan, int token) async {
    if (token != _groupApplyToken) return;
    final s = _session;
    if (s == null || s.sessionId != sid || s.outputOf(_selfId ?? '') == null) {
      return;
    }
    if (!tl.isArming &&
        tl.version <= _groupAppliedVersion &&
        _groupActiveSessionId == sid &&
        _groupLoadedItemId != null) {
      return;
    }
    final items = plan.items;
    if (items.isEmpty) return;
    final index = tl.itemIndex.clamp(0, items.length - 1);
    final targetItem = items[index];
    final targetId = targetItem.id;
    final durationMs = targetItem.durationMs;
    final planSig = items.map((e) => e.id).join('\u0001');
    final needLoad = _groupLoadedItemId != targetId ||
        _groupLoadedPlanSig != planSig ||
        player.current == null ||
        planItemIdOfSong(player.current!) != targetId ||
        player.queueLength != items.length;
    final positionMs = tl.positionMs;
    final localSong = _resolvePlanSong(targetItem);

    late List<Song> songs;
    if (needLoad) {
      try {
        songs = _resolver.resolveAll(plan);
      } catch (e) {
        _logError('group timeline resolve failed session=$sid v=${tl.version} '
            'item=$targetId: ${_failureReason(e)}');
        _groupHealth = 'error';
        AppToast.show('齐播无法播放：${_failureReason(e)}', isError: true);
        return;
      }
    } else {
      songs = const [];
    }

    try {
      await _dispatcher.submit(
        PlaybackAction(tl.playing ? 'PLAY' : 'PAUSE'),
        ExecutionOrigin(
          kind: ExecutionKind.groupTimeline,
          sessionId: sid,
          timelineVersion: tl.version,
          receivedAtMs: serverNowMs,
        ),
        () async {
          if (token != _groupApplyToken || _session?.sessionId != sid) return;
          await player.runWithoutIngress(() async {
            if (needLoad) {
              // 先按时间线装载并保持暂停：正式时间线还要等未来锚点统一起播，
              // arming 时间线则等待全员装载完成后再由协调器下发锚点。
              // resetAnchor 强制用齐播共享队列替换旧锚点，避免残留在旧歌单上下文；
              // play:false 避免装载瞬间先出声；trustQueue 保留计划条目与下标对齐。
              await player.playQueue(songs,
                  index: index,
                  resetAnchor: true,
                  play: false,
                  trustQueue: true,
                  playlistUuid: plan.playlistUuid,
                  preloadScope: 'group');
              if (token != _groupApplyToken || _session?.sessionId != sid) {
                return;
              }
              // 本次装载已消费当前曲预载；清掉 prepare 阶段残留会话。
              player.cancelPlaybackStages(prefix: 'group:');
              player.setMode(playModeFromName(plan.playMode));
              if (player.playing) await player.toggle();
              _groupLoadedItemId = targetId;
              _groupLoadedPlanSig = planSig;
              if ((player.syncPosition.inMilliseconds - positionMs).abs() >
                  20) {
                final res = await player
                    .seekForSync(Duration(milliseconds: positionMs));
                if (!res.confirmed) {
                  _logError('group timeline initial seek unconfirmed '
                      'session=$sid v=${tl.version} target=${positionMs}ms '
                      'elapsed=${res.elapsedMs}ms');
                }
              }
            }
            if (token != _groupApplyToken || _session?.sessionId != sid) return;

            if (tl.isArming) {
              // 齐播阶段一：装载/定位到目标曲与起始位置并保持暂停，回执 armed。
              // 此时 playing=false，位置不随服务端时钟推进；协调器收齐所有在线
              // 成员的 armed 回执后才会下发带未来锚点的正式时间线。
              if (player.playing) await player.toggle();
              final desired = Duration(milliseconds: positionMs);
              if ((player.syncPosition - desired).abs() >
                  const Duration(milliseconds: 20)) {
                final res = await player.seekForSync(desired);
                if (!res.confirmed) {
                  _logError('group armed seek unconfirmed '
                      'session=$sid v=${tl.version} target=$positionMs ms '
                      'elapsed=${res.elapsedMs}ms');
                }
              }
              if (token != _groupApplyToken || _session?.sessionId != sid) {
                return;
              }
              _groupAppliedVersion = tl.version;
              _groupDriftMs = 0;
              _groupHealth = 'ok';
              _lastGroupAckTick = -100;
              _logInfo('group timeline armed session=$sid v=${tl.version} '
                  'item=$targetId pos=$positionMs needLoad=$needLoad');
              final latest = _session;
              if (latest != null && latest.sessionId == sid) {
                await _sendTimelineAck(latest,
                    armed: true, preloadHit: player.lastLoadUsedPreload);
              }
              if (token == _groupApplyToken) notifyListeners();
              return;
            }

            final expectedNow =
                tl.positionAt(serverNowMs, durationMs: durationMs);
            final calMs = _groupOutputCal.current.offsetMs;
            final rawActual = player.syncPosition.inMilliseconds;
            final actual = tl.playing
                ? controlAudiblePositionMs(rawActual, calMs).round()
                : rawActual;
            final seekTarget = tl.playing
                ? _groupReportedTargetMs(
                    expectedNow, calMs, durationMs.toInt())
                : expectedNow;
            if (needLoad || !tl.playing || (actual - expectedNow).abs() > 400) {
              final res =
                  await player.seekForSync(Duration(milliseconds: seekTarget));
              if (!res.confirmed) {
                _logError('group timeline apply seek unconfirmed '
                    'session=$sid v=${tl.version} target=$seekTarget ms '
                    'expected=$expectedNow calMs=${calMs.toStringAsFixed(1)} '
                    'elapsed=${res.elapsedMs}ms');
              }
            }
            if (token != _groupApplyToken || _session?.sessionId != sid) return;
            _groupStartTimer?.cancel();
            _groupStartTimer = null;
            if (!tl.playing) {
              if (player.playing) await player.toggle();
            } else {
              final wait = tl.anchorServerTimeMs - serverNowMs;
              if (wait > 40) {
                if (player.playing) await player.toggle();
                _groupStartTimer = Timer(Duration(milliseconds: wait), () {
                  _groupStartTimer = null;
                  if (token != _groupApplyToken || _session?.sessionId != sid) {
                    return;
                  }
                  unawaited(_playGroupAtAnchor(sid, tl, token, durationMs));
                });
              } else {
                final exp = tl.positionAt(serverNowMs, durationMs: durationMs);
                final calNow = _groupOutputCal.current.offsetMs;
                final audible = controlAudiblePositionMs(
                    player.syncPosition.inMilliseconds, calNow);
                if ((audible - exp).abs() > 450) {
                  final target = _groupReportedTargetMs(
                      exp, calNow, durationMs.toInt());
                  final res =
                      await player.seekForSync(Duration(milliseconds: target));
                  if (!res.confirmed) {
                    _logError('group timeline immediate seek unconfirmed '
                        'session=$sid v=${tl.version} target=$target ms '
                        'expected=$exp calMs=${calNow.toStringAsFixed(1)} '
                        'elapsed=${res.elapsedMs}ms');
                  }
                }
                if (!player.playing) await player.toggle();
                _markGroupPlaybackStarted();
              }
            }
          });
          if (!tl.isArming && token == _groupApplyToken) {
            _groupAppliedVersion = tl.version;
            _groupDriftMs = 0;
            _groupHealth = 'ok';
            _lastGroupAckTick = -100;
            _logInfo('group timeline applied session=$sid v=${tl.version} '
                'item=$targetId needLoad=$needLoad');
            final latest = _session;
            if (latest != null && latest.sessionId == sid) {
              await _sendTimelineAck(latest);
            }
            notifyListeners();
          }
        },
      );
    } catch (e) {
      _logError('group timeline apply failed session=$sid v=${tl.version} '
          'item=$targetId: $e');
      _groupHealth = 'error';
      if (token == _groupApplyToken) notifyListeners();
      return;
    }
    if (needLoad && localSong.title.isEmpty) {
      // no-op: 仅确保本地解析线程安全
    }
  }

  void _markGroupPlaybackStarted() {
    _groupStartupAlignPending = true;
    _groupStartupAlignAttempts = 0;
    _groupCalRealignPending = false;
    _groupPlayStartedMonoMs = _mono.elapsedMilliseconds;
    _groupControlLastMonoMs = _groupPlayStartedMonoMs;
  }

  Future<void> _playGroupAtAnchor(
      String sid, ControlTimeline tl, int token, int durationMs) async {
    try {
      await _dispatcher.submit(
        PlaybackAction.play(),
        ExecutionOrigin(
          kind: ExecutionKind.groupTimeline,
          sessionId: sid,
          timelineVersion: tl.version,
          receivedAtMs: serverNowMs,
        ),
        () async {
          if (token != _groupApplyToken || _session?.sessionId != sid) return;
          await player.runWithoutIngress(() async {
            if (token != _groupApplyToken || _session?.sessionId != sid) return;
            final exp = tl.positionAt(serverNowMs, durationMs: durationMs);
            final calMs = _groupOutputCal.current.offsetMs;
            final audible = controlAudiblePositionMs(
                player.syncPosition.inMilliseconds, calMs);
            if ((audible - exp).abs() > 450) {
              final target =
                  _groupReportedTargetMs(exp, calMs, durationMs);
              final res =
                  await player.seekForSync(Duration(milliseconds: target));
              if (!res.confirmed) {
                _logError('group anchor seek unconfirmed '
                    'session=$sid v=${tl.version} target=$target ms '
                    'expected=$exp calMs=${calMs.toStringAsFixed(1)} '
                    'elapsed=${res.elapsedMs}ms');
              }
            }
            if (!player.playing) await player.toggle();
            _markGroupPlaybackStarted();
          });
        },
      );
    } catch (e) {
      _logError('group anchor play failed session=$sid v=${tl.version}: $e');
    }
  }

  void _recordGroupDrift(int signedMs, int diff) {
    final now = _mono.elapsedMilliseconds;
    _groupDriftMs = diff.toDouble();
    _groupDriftSamples.add(diff.toDouble());
    if (_groupDriftWindowMonoMs == 0) _groupDriftWindowMonoMs = now;
    if (now - _groupDriftWindowMonoMs < 10000) return;
    final sorted = List<double>.of(_groupDriftSamples)..sort();
    double pct(double p) {
      final idx = ((sorted.length - 1) * p).round().clamp(0, sorted.length - 1);
      return sorted[idx];
    }

    var sum = 0.0;
    for (final v in sorted) {
      sum += v;
    }
    _logInfo('[timing] group.drift.stats '
        'windowMs=${now - _groupDriftWindowMonoMs} n=${sorted.length} '
        'p50=${pct(0.50).toStringAsFixed(1)} '
        'p90=${pct(0.90).toStringAsFixed(1)} '
        'p95=${pct(0.95).toStringAsFixed(1)} '
        'max=${sorted.last.toStringAsFixed(1)} '
        'avg=${(sum / sorted.length).toStringAsFixed(1)}');
    _groupDriftSamples.clear();
    _groupDriftWindowMonoMs = now;
  }

  Future<void> _checkGroupDrift(ControlSession s) async {
    if (_disposed) return;
    if (!s.isGroupActive ||
        _groupCorrectionInFlight ||
        _groupDriftCheckInFlight ||
        !_connected) {
      return;
    }
    if (_groupApplyToken == 0) return;
    final plan = s.queuePlan;
    if (plan.items.isEmpty) return;
    final tl = s.timeline;
    if (tl.isArming) return;
    final index = tl.itemIndex.clamp(0, plan.items.length - 1);
    final targetId = plan.items[index].id;
    if (_groupLoadedItemId != targetId) return;
    if (_groupStartTimer != null) return;
    final dur = plan.items[index].durationMs;
    final cal = _groupOutputCal.current;
    final calMs = cal.offsetMs;
    if (cal.revision != _groupSeenCalRevision) {
      final offsetChanged = (calMs - _groupSeenCalOffsetMs).abs() > 0.0001;
      _groupSeenCalRevision = cal.revision;
      _groupSeenCalOffsetMs = calMs;
      _groupSync.reset();
      _groupControlLastMonoMs = 0;
      _groupDriftSamples.clear();
      _groupDriftWindowMonoMs = 0;
      if (offsetChanged && tl.playing) _groupCalRealignPending = true;
      _logInfo('[timing] ev=group.cal.apply session=${s.sessionId} '
          'v=${tl.version} calMs=${calMs.toStringAsFixed(1)} src=${cal.source} '
          'resolved=${cal.resolved ? 1 : 0} '
          'offsetChanged=${offsetChanged ? 1 : 0}');
    }
    final expected = tl.positionAt(serverNowMs, durationMs: dur);
    final rawActual = player.syncPosition.inMilliseconds;
    final actual = controlAudiblePositionMs(rawActual, calMs).round();
    final signed = actual - expected;
    final diff = signed.abs();
    final rawSigned = rawActual - expected;
    _recordGroupDrift(signed, diff);
    if (!tl.playing) {
      if (_groupSoftRate != 1.0) await _endGroupSoft();
      _groupSync.reset();
      _groupControlLastMonoMs = 0;
      _groupStartupAlignPending = false;
      _groupCalRealignPending = false;
      _setGroupHealth('ok');
      return;
    }
    final softSupported = player.supportsPlaybackRate && !_groupRateUnavailable;
    final hardThreshold =
        softSupported ? groupHardDriftMs : groupHardDriftOhosMs;
    if (!softSupported) {
      final realign = _groupCalRealignPending;
      _groupCalRealignPending = false;
      if (diff >= hardThreshold) {
        _setGroupHealth('resync');
        await _hardCorrectGroup(s, tl, dur, hardThreshold,
            reason: realign ? 'calibration' : 'drift',
            bypassCooldown: realign);
      } else {
        _setGroupHealth('ok');
      }
      return;
    }
    // 起播/切歌后的第一次对齐：播放首帧延迟通常 100~300ms，纯倍率追平会
    // 超出 1~2 秒收敛目标；用一次“按未来时间点补偿”的确认 seek 拉回，再交给
    // 连续闭环微调。仅触发一次，且偏差在死区附近时不打扰播放。
    if (_groupStartupAlignPending) {
      final sinceStart = _mono.elapsedMilliseconds - _groupPlayStartedMonoMs;
      // 非鸿蒙平台先等探针校准锁定（最多 groupCalResolveWaitMs），避免先用
      // 0ms 对齐一次、几秒后锁定 L 再对齐一次；鸿蒙 assumedZero 立即满足。
      if (!cal.resolved && sinceStart < groupCalResolveWaitMs) {
        return;
      }
      if (diff <= groupStartupAlignThresholdMs) {
        _groupStartupAlignPending = false;
      } else if (sinceStart >= groupStartupAlignDelayMs) {
        _groupStartupAlignAttempts++;
        _groupCalRealignPending = false;
        _setGroupHealth('resync');
        await _hardCorrectGroup(s, tl, dur, hardThreshold,
            reason: 'startup', bypassCooldown: true);
        // 第一次 seek 还没有该设备的延迟样本（鸿蒙约 300~500ms）：首轮按
        // 预测值重定位后若仍超阈值，用刚学到的延迟再校准一次，然后交给闭环。
        if (_groupStartupAlignAttempts >= 2) {
          _groupStartupAlignPending = false;
        }
        return;
      } else {
        return;
      }
    }
    if (_groupCalRealignPending) {
      _groupCalRealignPending = false;
      if (diff >= hardThreshold) {
        _setGroupHealth('resync');
        if (_groupSoftRate != 1.0) await _endGroupSoft();
        await _hardCorrectGroup(s, tl, dur, hardThreshold,
            reason: 'calibration', bypassCooldown: true);
        return;
      }
    }
    if (diff >= hardThreshold) {
      _setGroupHealth('resync');
      if (_groupSoftRate != 1.0) await _endGroupSoft();
      await _hardCorrectGroup(s, tl, dur, hardThreshold, reason: 'drift');
      return;
    }
    _groupDriftCheckInFlight = true;
    try {
      final nowMono = _mono.elapsedMilliseconds;
      final last = _groupControlLastMonoMs;
      final dt = last == 0 ? 0.25 : ((nowMono - last) / 1000.0);
      _groupControlLastMonoMs = nowMono;
      final previousRate = _groupSoftRate;
      final rate = _groupSync.update(errorMs: signed.toDouble(), dtSeconds: dt);
      if ((rate - previousRate).abs() >= 0.00005) {
        final ok = await player.setPlaybackRate(rate);
        if (!ok) {
          _groupRateUnavailable = true;
          _groupSync.reset();
          if (previousRate != 1.0) {
            await player.resetPlaybackRate();
            _groupSoftRate = 1.0;
          }
          _setGroupHealth('ok');
          if (diff >= groupHardDriftOhosMs) {
            await _hardCorrectGroup(s, tl, dur, groupHardDriftOhosMs,
                reason: 'fallback');
          }
          return;
        }
        _groupSoftRate = rate;
        _logInfo('[timing] ev=group.drift.soft '
            'session=${s.sessionId} v=${tl.version} driftMs=$diff '
            'signed=$signed rawSigned=$rawSigned '
            'calMs=${calMs.toStringAsFixed(1)} '
            'rate=${rate.toStringAsFixed(5)} '
            'integral=${_groupSync.integral.toStringAsFixed(5)}');
      }
      _setGroupHealth('ok');
    } finally {
      _groupDriftCheckInFlight = false;
    }
  }

  void _setGroupHealth(String health) {
    if (_disposed || _groupHealth == health) return;
    _groupHealth = health;
    notifyListeners();
  }

  Future<void> _endGroupSoft() async {
    _groupSoftRate = 1.0;
    _groupControlLastMonoMs = 0;
    _groupSync.reset();
    await player.resetPlaybackRate();
  }

  Future<void> _hardCorrectGroup(
      ControlSession s, ControlTimeline tl, int dur, int thresholdMs,
      {String reason = 'drift', bool bypassCooldown = false}) async {
    if (_disposed || _groupCorrectionInFlight) return;
    final monoNow = _mono.elapsedMilliseconds;
    if (!bypassCooldown &&
        monoNow - _lastGroupCorrectionMs < groupHardCooldownMs) {
      return;
    }
    _lastGroupCorrectionMs = monoNow;
    _groupCorrectionInFlight = true;
    final token = _groupApplyToken;
    final predictedMs =
        _groupSeekLatencyEwmaMs.round().clamp(0, groupSeekLatencyMaxMs);
    final calMs = _groupOutputCal.current.offsetMs;
    final expectedHint =
        tl.positionAt(serverNowMs + predictedMs, durationMs: dur);
    final targetHint = _groupReportedTargetMs(expectedHint, calMs, dur);
    _logInfo('[timing] ev=group.drift.hard session=${s.sessionId} '
        'v=${tl.version} expected=$expectedHint targetReported=$targetHint '
        'calMs=${calMs.toStringAsFixed(1)} threshold=$thresholdMs '
        'reason=$reason predictedLatencyMs=$predictedMs');
    try {
      await _dispatcher.submit(
        PlaybackAction.seek(targetHint),
        ExecutionOrigin(
          kind: ExecutionKind.groupTimeline,
          sessionId: s.sessionId,
          timelineVersion: tl.version,
          receivedAtMs: serverNowMs,
        ),
        () async {
          if (_disposed ||
              token != _groupApplyToken ||
              _session?.sessionId != s.sessionId) {
            return;
          }
          await player.runWithoutIngress(() async {
            if (_disposed ||
                token != _groupApplyToken ||
                _session?.sessionId != s.sessionId) {
              return;
            }
            // 目标位置按“执行时刻 + 预计原生 seek 耗时”重算：硬定位在
            // seekDone 完成时正好落在时间线应在的位置，而不是发起时位置。
            // 控制闭环内的目标还要加校准偏移 L，让报告位置领先可听位置 L。
            final expectedTarget =
                tl.positionAt(serverNowMs + predictedMs, durationMs: dur);
            final target = _groupReportedTargetMs(expectedTarget, calMs, dur);
            final res =
                await player.seekForSync(Duration(milliseconds: target));
            if (res.confirmed && res.elapsedMs > 0 && res.elapsedMs < 2000) {
              _groupSeekLatencyEwmaMs = _groupSeekLatencyEwmaMs <= 0
                  ? res.elapsedMs.toDouble()
                  : _groupSeekLatencyEwmaMs * 0.6 + res.elapsedMs * 0.4;
            }
            if (!res.confirmed) {
              _logErrorThrottled(
                'group_seek_confirm',
                'group seek unconfirmed session=${s.sessionId} v=${tl.version} '
                    'target=$target expected=$expectedTarget '
                    'calMs=${calMs.toStringAsFixed(1)} elapsed=${res.elapsedMs}ms',
              );
              return;
            }
            if (token != _groupApplyToken ||
                _session?.sessionId != s.sessionId) {
              return;
            }
            if (!player.playing && tl.playing) await player.toggle();
          });
        },
      );
    } catch (e) {
      _logErrorThrottled('group_drift',
          'group drift correction failed session=${s.sessionId}: $e');
    } finally {
      _groupCorrectionInFlight = false;
      _groupControlLastMonoMs = _mono.elapsedMilliseconds;
    }
  }

  Future<void> _sendTimelineAck(ControlSession s,
      {bool armed = false, bool preloadHit = false}) async {
    if (!_connected) return;
    final tlVersion = _groupAppliedVersion;
    if (tlVersion <= 0) return;
    try {
      await _apiPost('/sessions/${s.sessionId}/timeline/ack', {
        'timelineVersion': tlVersion,
        'driftMs': _groupDriftMs,
        'clockOffsetMs': serverClockOffsetMs,
        'health': _groupHealth,
        if (armed) 'armed': true,
        if (armed) 'preloadHit': preloadHit,
      });
    } catch (e) {
      _logErrorThrottled('timeline_ack',
          'timeline ack failed session=${s.sessionId} v=$tlVersion: ${_failureDetail(e)}');
    }
  }

  void _handleMemberSync(Map<String, dynamic> data) {
    final sid = (data['sessionId'] ?? '').toString();
    final s = _session;
    if (s == null || s.sessionId != sid || !s.isGroup) return;
    final deviceId = (data['deviceId'] ?? '').toString();
    var changed = false;
    final outs = <ControlOutput>[];
    for (final o in s.outputs) {
      if (o.deviceId != deviceId) {
        outs.add(o);
        continue;
      }
      final timelineVersion =
          _intOrNull(data['timelineVersion']) ?? o.appliedTimelineVersion;
      final driftMs = (data['driftMs'] is num)
          ? (data['driftMs'] as num).toDouble()
          : o.driftMs;
      final health = (data['health'] ?? o.health).toString();
      if (timelineVersion == o.appliedTimelineVersion &&
          driftMs == o.driftMs &&
          health == o.health) {
        outs.add(o);
        continue;
      }
      changed = true;
      outs.add(ControlOutput(
        deviceId: o.deviceId,
        role: o.role,
        appliedTimelineVersion: timelineVersion,
        driftMs: driftMs,
        health: health,
        error: o.error,
        unplayableItemIds: o.unplayableItemIds,
        online: o.online,
      ));
    }
    if (!changed) return;
    _session = s.copyWith(outputs: outs);
    // ack/drift/health 只属于齐播成员列表，不走全局 UI 通知。
    _groupMemberRevision.value++;
  }

  void _handleGroupLeft(Map<String, dynamic> data) {
    final sid = (data['sessionId'] ?? '').toString();
    final reason = (data['reason'] ?? '').toString();
    final keepLocal = data['keepLocal'] != false;
    _logInfo('group.left session=$sid reason=$reason keepLocal=$keepLocal');
    _groupPrepareGeneration.remove(sid);
    player.cancelPlaybackStages(prefix: 'group:');
    if (_groupSetup?.sessionId == sid) {
      _groupSetup = null;
      _setupChromeMode = null;
    }
    final s = _session;
    if (s == null || s.sessionId != sid) {
      notifyListeners();
      return;
    }
    final before = mode;
    final wasMember = s.outputOf(_selfId ?? '') != null;
    _session = null;
    _groupActiveSessionId = null;
    _controlledSessionId = null;
    _standbySessionId = null;
    _standbyTransferId = null;
    _standbyTargetDeviceId = null;
    _standbyUncertain = false;
    _standbyError = null;
    _cancelGroupRuntime(sid);
    _onModeChanged(before);
    notifyListeners();
    if (wasMember && !keepLocal) unawaited(_pauseAfterContextExit());
    if (reason == 'removed' ||
        reason == 'offline' ||
        reason == 'device_revoked') {
      AppToast.show('你已退出齐播', isError: false);
    } else if (reason == 'not_selected') {
      AppToast.show('未加入本次齐播', isError: false);
    }
  }

  void _handleGroupEnded(Map<String, dynamic> data) {
    final sid = (data['sessionId'] ?? '').toString();
    final keepLocal = data['keepLocal'] == true;
    final reason = (data['reason'] ?? '').toString();
    _logInfo('group.ended session=$sid reason=$reason keepLocal=$keepLocal');
    _groupPrepareGeneration.remove(sid);
    player.cancelPlaybackStages(prefix: 'group:');
    final matched = _session?.sessionId == sid || _groupSetup?.sessionId == sid;
    if (_groupSetup?.sessionId == sid) {
      _groupSetup = null;
      _setupChromeMode = null;
    }
    if (_session?.sessionId == sid) {
      final before = mode;
      _session = null;
      _groupActiveSessionId = null;
      _controlledSessionId = null;
      _standbySessionId = null;
      _standbyTransferId = null;
      _standbyTargetDeviceId = null;
      _standbyUncertain = false;
      _standbyError = null;
      _cancelGroupRuntime(sid);
      _onModeChanged(before);
      notifyListeners();
      if (!keepLocal) unawaited(_pauseAfterContextExit());
      if (reason == 'dissolved') {
        AppToast.show('齐播已结束，继续本机播放', isError: false);
      } else if (reason == 'ended') {
        AppToast.show('齐播已结束', isError: false);
      }
    } else if (matched) {
      notifyListeners();
    }
  }

  void _cancelGroupRuntime(String sid) {
    _groupPrepareGeneration.remove(sid);
    _groupApplyToken++;
    _groupStartTimer?.cancel();
    _groupStartTimer = null;
    _groupLastAcceptedVersion = 0;
    _groupAppliedVersion = 0;
    _groupLoadedItemId = null;
    _groupLoadedPlanSig = null;
    _groupActiveSessionId = null;
    _groupSoftRate = 1.0;
    _groupControlLastMonoMs = 0;
    _groupStartupAlignPending = false;
    _groupStartupAlignAttempts = 0;
    _groupPlayStartedMonoMs = 0;
    _groupRateUnavailable = false;
    _groupSeekLatencyEwmaMs = 0;
    _groupDriftSamples.clear();
    _groupDriftWindowMonoMs = 0;
    _groupSync.reset();
    _resetGroupCalibration();
    unawaited(player.resetPlaybackRate());
    player.cancelPlaybackStages(prefix: 'group:');
    if (_groupPlannerSessionId == sid) _resetGroupPlanner();
  }

  void _resetGroupPlanner() {
    _groupPlannerSessionId = null;
    _groupPlannerItemId = null;
    _groupPreparedKey = null;
    _groupPreparedIndex.clear();
    _groupFailStreak = 0;
    _groupPlanKey = null;
    _groupPlanning = false;
  }

  // ======================================================================
  // 模式切换与本地副作用
  // ======================================================================

  bool _lastMediaSuppressed = false;

  void _onModeChanged(PlaybackControlMode before) {
    final after = mode;
    if (before != after) {
      _resetDisplayLyricsState();
      _logInfo('mode $before -> $after session=${_session?.sessionId} '
          'controller=${_session?.controllerDeviceId} self=$_selfId '
          'transfer=${_session?.transfer?.phase}');
      if (after == PlaybackControlMode.remoteController) {
        final s = _session;
        final isLocalHandoffSource =
            s?.kind == 'handoff' && s?.controllerDeviceId == _selfId;
        if (!isLocalHandoffSource) {
          // 进入遥控：先停掉本机出声，避免本机与目标双端同时播放。
          unawaited(_pauseLocalForRemoteControl());
        }
      }
      if (after == PlaybackControlMode.group) {
        final s = _session;
        // 发起端未加入输出集时（准备失败/未被选中但仍保留控制权），
        // 本机不能继续放旧的本地队列，否则与齐播输出端重叠出声。
        if (s == null || s.outputOf(_selfId ?? '') == null) {
          unawaited(_pauseLocalSilently());
        }
      }
      if (after == PlaybackControlMode.remoteTarget) {
        final s = _session;
        if (s != null && _controlledSessionId == s.sessionId) {
          player.beginControlSessionContext(
            sessionId: s.sessionId,
            playlistUuid: s.queuePlan.playlistUuid ?? player.syncPlaylistUuid,
          );
        }
      }
      if (after == PlaybackControlMode.group) {
        final s = _session;
        if (s != null && s.outputOf(_selfId ?? '') != null) {
          player.beginControlSessionContext(
            sessionId: s.sessionId,
            playlistUuid: s.queuePlan.playlistUuid ?? player.syncPlaylistUuid,
          );
        }
      }
      if (before == PlaybackControlMode.remoteController &&
          after != PlaybackControlMode.remoteController) {
        // 退出遥控：本机保持暂停（旧队列仍在，可由用户本机继续）。
      }
      if (after != PlaybackControlMode.group &&
          before == PlaybackControlMode.group) {
        _groupApplyToken++;
        _groupStartTimer?.cancel();
        _groupStartTimer = null;
        _scheduleContextExit();
      }
      if (before == PlaybackControlMode.remoteTarget &&
          after != PlaybackControlMode.remoteTarget) {
        _controlledSessionId = null;
        _scheduleContextExit();
      }
      // 模式切换后的展示位置刷新。
      final pos = displayPosition;
      if (remotePosition.value != pos) remotePosition.value = pos;
    }
    final suppress = _suppressSystemMedia;
    if (suppress != _lastMediaSuppressed) {
      _lastMediaSuppressed = suppress;
      // 延后到当前同步栈结束，避免在构建/事件处理中触发系统通道。
      scheduleMicrotask(() {
        if (!_disposed) player.resyncSystemMediaAfterControlModeChange();
      });
    }
  }

  Future<void> _pauseLocalForRemoteControl() async {
    if (!player.playing) return;
    try {
      await _executor.player.runWithoutIngress(() async {
        if (player.playing) await player.pauseFromNotifier();
      });
    } catch (e) {
      _logError('pause local for remote control failed: $e');
    }
  }

  Future<void> _pauseLocalSilently() async {
    if (!player.playing) return;
    try {
      await _executor.player.runWithoutIngress(() async {
        if (player.playing) await player.pauseFromNotifier();
      });
    } catch (e) {
      _logError('pause local silently failed: $e');
    }
  }

  void _clearSessionLocally() {
    final before = mode;
    _session = null;
    _groupSetup = null;
    _setupChromeMode = null;
    _controlledSessionId = null;
    _standbySessionId = null;
    _standbyTransferId = null;
    _standbyTargetDeviceId = null;
    _standbyUncertain = false;
    _standbyError = null;
    player.cancelPlaybackStages(prefix: 'remote:');
    if (_groupActiveSessionId != null)
      _cancelGroupRuntime(_groupActiveSessionId!);
    _onModeChanged(before);
    notifyListeners();
  }

  // ======================================================================
  // 对外操作：播控 / 续播 / 齐播
  // ======================================================================

  Future<void> startRemote(ControlDevice target) async {
    if (target.clientId == _selfId) return;
    _logInfo(
        'startRemote target=${target.name}(${target.clientId}) self=$_selfId');
    await _syncControlBaseline('remoteAttachRequest');
    final data = await _apiPost('/sessions', {
      'intent': 'remote',
      'targetDeviceId': target.clientId,
    });
    final parsed = ControlSession.fromJson(data);
    _logInfo('startRemote ok session=${parsed.sessionId} state=${parsed.state} '
        'outputs=${parsed.outputs.map((o) => '${o.deviceId}:${o.role}').toList()}');
    _applySnapshot(parsed);
  }

  Future<void> startQueueOnDevice(
    ControlDevice target, {
    required QueuePlan plan,
    required int startIndex,
    int positionMs = 0,
    bool play = true,
  }) async {
    _logInfo('startQueueOnDevice target=${target.name}(${target.clientId}) '
        'items=${plan.items.length} startIndex=$startIndex play=$play self=$_selfId');
    final data = await _apiPost('/sessions', {
      'intent': 'start_queue',
      'targetDeviceId': target.clientId,
      'queuePlan': plan.toJson(),
      'startIndex': startIndex,
      'positionMs': positionMs,
      'play': play,
    });
    final parsed = ControlSession.fromJson(data);
    _logInfo(
        'startQueueOnDevice ok session=${parsed.sessionId} state=${parsed.state}');
    _applySnapshot(parsed);
  }

  /// 从内容菜单把歌曲/歌单直接开播到指定设备。
  Future<void> playSongsToDevice(
    ControlDevice target, {
    required List<Song> songs,
    int index = 0,
    int positionMs = 0,
    bool play = true,
    String? playlistUuid,
  }) async {
    if (songs.isEmpty) {
      _logError(
          'playSongsToDevice rejected: empty queue target=${target.name}');
      throw const ControlFailure('empty_queue', '没有可播放的歌曲');
    }
    _logInfo('playSongsToDevice target=${target.name}(${target.clientId}) '
        'songs=${songs.length} index=$index self=$_selfId');
    final plan = buildLocalQueuePlan(
      songs: songs,
      currentIndex: index,
      playMode: player.mode.name,
      isPortable: _resolver.isPortable,
      playlistUuid: playlistUuid,
    );
    await startQueueOnDevice(target,
        plan: plan, startIndex: index, positionMs: positionMs, play: play);
  }

  Future<void> exitRemote() async {
    final s = _session;
    if (s == null) return;
    if (s.isGroup) {
      await leaveGroup();
      return;
    }
    final sid = s.sessionId;
    _logInfo('exitRemote session=$sid');
    final before = mode;
    _session = null;
    _controlledSessionId = null;
    _standbySessionId = null;
    _standbyTransferId = null;
    _standbyTargetDeviceId = null;
    _standbyUncertain = false;
    _standbyError = null;
    _onModeChanged(before);
    notifyListeners();
    try {
      await _apiDelete('/sessions/$sid/lease');
    } catch (_) {
      // 本机退出不等待网络；服务端会在宽限后释放，远端目标继续本机播放。
    }
  }

  Future<void> stopRemotePlayback() async {
    final s = _session;
    if (s == null) return;
    _logInfo('stopRemotePlayback session=${s.sessionId} group=${s.isGroup}');
    if (s.isGroup) {
      await _sendGroupCommand(PlaybackAction.stop());
    } else {
      await _sendRemoteCommand(PlaybackAction.stop());
    }
  }

  Future<void> handoffToDevice(ControlDevice target) async {
    final m = mode;
    _logInfo(
        'handoffToDevice request mode=$m target=${target.name}(${target.clientId}) '
        'self=$_selfId session=${_session?.sessionId}');
    await _syncControlBaseline('handoffRequest');
    if (m == PlaybackControlMode.remoteController) {
      final s = _session;
      if (s == null) return;
      if (!_resolver.isPortablePlan(s.queuePlan)) {
        throw const ControlFailure('not_portable', '队列仅本机可播，无法续播');
      }
      final data = await _apiPost('/sessions/${s.sessionId}/handoff', {
        'targetDeviceId': target.clientId,
        'leaseEpoch': s.leaseEpoch,
      });
      final parsed = ControlSession.fromJson(data);
      _logInfo('handoffToDevice accepted session=${parsed.sessionId} '
          'transfer=${parsed.transfer?.id}/${parsed.transfer?.phase}');
      _applySnapshot(parsed);
      return;
    }
    if (m != PlaybackControlMode.local) {
      throw const ControlFailure('busy', '当前状态不能发起续播');
    }
    if (!player.hasCurrent || player.queue.isEmpty) {
      throw const ControlFailure('no_playing', '没有正在播放的内容');
    }
    final plan = buildLocalQueuePlan(
      songs: player.queue,
      currentIndex: player.currentIndex,
      playMode: player.mode.name,
      isPortable: _resolver.isPortable,
      playlistUuid: player.syncPlaylistUuid,
    );
    if (!plan.portable) {
      throw const ControlFailure('not_portable', '队列仅本机可播，无法续播');
    }
    _logInfo('handoffToDevice local plan items=${plan.items.length} '
        'index=${player.currentIndex} pos=${player.position.inMilliseconds} '
        'playing=${player.playing}');
    final data = await _apiPost('/sessions', {
      'intent': 'handoff_local',
      'targetDeviceId': target.clientId,
      'queuePlan': plan.toJson(),
      'currentIndex': player.currentIndex,
      'positionMs': player.position.inMilliseconds,
      'playing': player.playing,
      'playMode': player.mode.name,
    });
    final parsed = ControlSession.fromJson(data);
    _logInfo('handoffToDevice local accepted session=${parsed.sessionId} '
        'transfer=${parsed.transfer?.id}/${parsed.transfer?.phase}');
    final before = mode;
    _session = parsed;
    _onModeChanged(before);
    notifyListeners();
  }

  /// 控制端「在这里继续」：把当前遥控会话接续回本机。
  Future<void> handoffBackToLocal() async {
    if (!isRemoteController) return;
    if (_selfId == null) {
      throw const ControlFailure('no_device', '缺少本机设备标识，无法接续');
    }
    final first = _session;
    if (first == null) {
      throw const ControlFailure('no_session', '当前没有可接续的遥控会话');
    }
    if (first.transfer?.isActive == true) {
      throw const ControlFailure('busy', '正在接续，请稍候');
    }
    await _syncControlBaseline('handoffRequest');
    final s = _session;
    if (s == null || !isRemoteController) return;
    if (s.transfer?.isActive == true) {
      throw const ControlFailure('busy', '正在接续，请稍候');
    }
    _logInfo('handoffBackToLocal request session=${s.sessionId} self=$_selfId');
    if (!_resolver.isPortablePlan(s.queuePlan)) {
      throw const ControlFailure('not_portable', '队列仅本机可播，无法续播');
    }
    final data = await _apiPost('/sessions/${s.sessionId}/handoff', {
      'targetDeviceId': _selfId,
      'leaseEpoch': s.leaseEpoch,
    });
    final parsed = ControlSession.fromJson(data);
    _logInfo('handoffBackToLocal accepted session=${parsed.sessionId} '
        'transfer=${parsed.transfer?.id}/${parsed.transfer?.phase}');
    _applySnapshot(parsed);
  }

  /// 本机在本地模式下可从哪台正在本地播放的设备“接续到这里”。
  /// 排除已受控/齐播/正在接续的设备，只挑一台最近更新的播放源。
  ControlDevice? get localHandoffPullSource {
    if (!isLocal ||
        _session != null ||
        isStandby ||
        _pendingHandoffs.isNotEmpty ||
        isBusySwitching ||
        reconnecting) {
      return null;
    }
    ControlDevice? best;
    var bestUpdated = -1;
    for (final d in otherDevices) {
      if (!d.online || !d.allowRemote || !d.supports('handoff')) continue;
      if (d.controlledBy != null || d.groupSessionId != null) continue;
      if (!d.playing) continue;
      final updated = _intOrNull(d.playback['updatedAt']) ?? 0;
      if (best == null || updated > bestUpdated) {
        best = d;
        bestUpdated = updated;
      }
    }
    return best;
  }

  /// 请求正在本地播放的源设备把播放接续到本机。
  Future<void> requestHandoffFromDevice(ControlDevice source) async {
    if (!isLocal || _session != null) {
      throw const ControlFailure('busy', '当前状态不能接续');
    }
    if (!_connected) {
      throw const ControlFailure('disconnected', '控制连接已断开，正在重连…');
    }
    if (!direct.settings.allowRemoteControl) {
      throw const ControlFailure('allow_remote_off', '请先开启“允许其他设备控制本机播放”');
    }
    if (!source.online || !source.allowRemote || !source.supports('handoff')) {
      throw const ControlFailure('source_unavailable', '源设备当前不可接续');
    }
    _logInfo('requestHandoffFromDevice source=${source.name}(${source.clientId}) '
        'self=$_selfId');
    final data = await _apiPost('/handoff/request', {
      'sourceDeviceId': source.clientId,
    });
    _logInfo('requestHandoffFromDevice accepted source=${source.clientId} '
        'request=${data['requestId']}');
  }

  /// 本机作为播放源：收到另一台设备的“接续到这里”请求后，按既有本地 handoff
  /// 流程把当前队列接续到请求方；失败时回执原因给对方展示。
  Future<void> _handleHandoffRequest(Map<String, dynamic> data) async {
    final requestId = (data['requestId'] ?? '').toString();
    final targetId =
        (data['targetDeviceId'] ?? data['requesterId'] ?? '').toString();
    if (requestId.isEmpty || targetId.isEmpty) return;
    if (_handoffRequestHandling) {
      _logError('handoff.request busy request=$requestId target=$targetId');
      try {
        await _apiPost('/handoff/request-result', {
          'requestId': requestId,
          'ok': false,
          'message': '源设备正在处理另一个接续请求',
        });
      } catch (_) {}
      return;
    }
    _handoffRequestHandling = true;
    try {
      _logInfo('handoff.request request=$requestId target=$targetId mode=$mode '
          'playing=${player.playing} session=${_session?.sessionId}');
      String? error;
      try {
        if (!isLocal ||
            _session != null ||
            isStandby ||
            _pendingHandoffs.isNotEmpty ||
            isBusySwitching ||
            reconnecting) {
          throw const ControlFailure('source_busy', '源设备当前状态不能接续');
        }
        if (!player.hasCurrent || player.queue.isEmpty) {
          throw const ControlFailure(
              'source_no_playing', '源设备当前没有可接续的歌曲');
        }
        if (!player.playing) {
          throw const ControlFailure('source_not_playing', '源设备当前未在播放');
        }
        final target = deviceById(targetId) ??
            ControlDevice(
              clientId: targetId,
              name: (data['targetName'] ?? '本机').toString(),
              platform: (data['targetPlatform'] ?? '').toString(),
              online: true,
              allowRemote: true,
              capabilities: const {'remoteControl', 'handoff'},
            );
        await handoffToDevice(target);
      } catch (e) {
        error = _failureReason(e);
        _logError(
            'handoff.request failed request=$requestId target=$targetId: $error');
      }
      try {
        await _apiPost('/handoff/request-result', {
          'requestId': requestId,
          'ok': error == null,
          if (error != null) 'message': error,
        });
      } catch (e) {
        _logError('handoff.request result failed request=$requestId: $e');
      }
    } finally {
      _handoffRequestHandling = false;
    }
  }

  void _handleHandoffRequestFailed(Map<String, dynamic> data) {
    final message = (data['message'] ?? '').toString();
    _logError('handoff.request failed: source=${data['sourceDeviceId']} '
        'request=${data['requestId']} message=$message');
    AppToast.show(
        message.isEmpty ? '对方设备无法接续到本机' : '接续失败：$message',
        isError: true);
  }

  /// 待机源端用户手动「继续在本机播放」：不等服务端，先恢复本机并撤销租约。
  Future<void> resumeStandbyLocally() async {
    final sid = _standbySessionId;
    if (sid == null) return;
    _logInfo(
        'resumeStandbyLocally session=$sid pos=${player.position.inMilliseconds}');
    _localBarrier++;
    _dispatcher.invalidatePendingRemote();
    final before = mode;
    final pos = player.position.inMilliseconds;
    _session = null;
    _groupSetup = null;
    _setupChromeMode = null;
    _controlledSessionId = null;
    _standbySessionId = null;
    _standbyTransferId = null;
    _standbyTargetDeviceId = null;
    _standbyUncertain = false;
    _standbyError = null;
    _onModeChanged(before);
    notifyListeners();
    unawaited(_apiPost('/sessions/$sid/local-takeover', {
      'reason': 'standby_resume',
    }).catchError((_) => <String, dynamic>{}));
    try {
      await _executor.player.runWithoutIngress(() async {
        if (pos > 0) await player.seek(Duration(milliseconds: pos));
        if (!player.playing) await player.resumeFromNotifier();
      });
    } catch (e) {
      _logError(
          'resumeStandbyLocally failed session=$sid: ${_failureReason(e)}');
      AppToast.show('继续本机播放失败：${_failureReason(e)}', isError: true);
    }
  }

  /// 被控端「停止播放并拿回控制」：本机立刻暂停并夺回，不等服务器确认。
  Future<void> targetStopAndTakeBack() async {
    final sid = _controlledSessionId ?? _session?.sessionId;
    _logInfo('targetStopAndTakeBack session=$sid self=$_selfId');
    _localBarrier++;
    _dispatcher.invalidatePendingRemote();
    final before = mode;
    _session = null;
    _controlledSessionId = null;
    _standbySessionId = null;
    _standbyTransferId = null;
    _standbyTargetDeviceId = null;
    _standbyUncertain = false;
    _standbyError = null;
    _handoffPrepareEpoch++;
    if (sid != null) _clearPendingHandoffsFor(sid);
    player.cancelPlaybackStages(prefix: 'remote:');
    if (player.hasControlSessionContext) {
      await player.endControlSessionContext(
          mergeHistory: true, adoptCurrentAsLocal: true);
    }
    _onModeChanged(before);
    notifyListeners();
    try {
      await _executor.player.runWithoutIngress(() async {
        if (player.playing) await player.pauseFromNotifier();
      });
    } catch (e) {
      _logError('targetStopAndTakeBack pause failed session=$sid: $e');
    }
    if (sid != null) {
      try {
        await _apiPost('/sessions/$sid/local-takeover', {
          'reason': 'stop_take_back',
          'stopPlayback': true,
        });
      } catch (_) {
        // 离线时本机屏障已经生效；服务端恢复后因控制流重建而自然结束旧关系。
      }
    }
  }

  // ---------- 齐播操作 ----------

  QueuePlan buildPlanForCurrentLocal() {
    return buildLocalQueuePlan(
      songs: player.queue,
      currentIndex: player.currentIndex,
      playMode: player.mode.name,
      isPortable: _resolver.isPortable,
      playlistUuid: player.syncPlaylistUuid,
    );
  }

  bool get canStartGroupFromCurrent {
    if (isGroup) return true;
    if (isRemoteController) {
      final s = _session;
      return s != null &&
          s.kind == 'remote' &&
          s.transfer == null &&
          _resolver.isPortablePlan(s.queuePlan);
    }
    if (isRemoteTarget) return false;
    if (_groupSetup != null) return true;
    if (!player.hasCurrent || player.queue.isEmpty) return false;
    return _resolver.isPortablePlan(buildPlanForCurrentLocal());
  }

  String get groupNotAllowedReason {
    if (canStartGroupFromCurrent) return '';
    if (_groupSetup != null) return '正在准备齐播';
    if (isRemoteTarget) return '被控端不能发起齐播';
    if (isRemoteController) return '队列仅本机可播';
    if (!player.hasCurrent || player.queue.isEmpty) return '没有正在播放的内容';
    return '队列仅本机可播';
  }

  Future<ControlSession> prepareGroup({
    required List<String> memberDeviceIds,
    List<String>? exclude,
  }) async {
    final m = mode;
    _logInfo('prepareGroup request mode=$m members=$memberDeviceIds '
        'self=$_selfId session=${_session?.sessionId}');
    final priorChromeMode = _chromeMode;
    late QueuePlan plan;
    late int index;
    late int positionMs;
    late bool playing;
    late String playMode;
    if (m == PlaybackControlMode.remoteController) {
      final s = _session;
      if (s == null) throw const ControlFailure('no_session', '没有可用的遥控会话');
      plan = s.queuePlan;
      if (!_resolver.isPortablePlan(plan)) {
        throw const ControlFailure('not_portable', '队列仅本机可播，无法齐播');
      }
      index = _soloDisplayIndex;
      positionMs = displayPosition.inMilliseconds;
      playing = displayPlaying;
      playMode = plan.playMode;
    } else {
      if (!player.hasCurrent || player.queue.isEmpty) {
        throw const ControlFailure('no_playing', '没有正在播放的内容');
      }
      plan = buildPlanForCurrentLocal();
      if (!_resolver.isPortablePlan(plan)) {
        throw const ControlFailure('not_portable', '队列仅本机可播，无法齐播');
      }
      index = player.currentIndex;
      positionMs = player.position.inMilliseconds;
      playing = player.playing;
      playMode = player.mode.name;
    }
    final ids = <String>{
      if (_selfId != null) _selfId!,
      for (final id in memberDeviceIds)
        if (id != _selfId && (exclude == null || !exclude.contains(id))) id,
    }.toList();
    final body = {
      'intent': 'group_prepare',
      'memberDeviceIds': ids,
      'queuePlan': {...plan.toJson(), 'playMode': playMode},
      'currentIndex': index,
      'positionMs': positionMs,
      'playing': playing,
    };
    final before = mode;
    final oldSessionId = _session?.sessionId;
    final data = await _apiPost('/sessions', body);
    final parsed = ControlSession.fromJson(data);
    _logInfo(
        'prepareGroup accepted session=${parsed.sessionId} state=${parsed.state} '
        'outputs=${parsed.outputs.map((o) => '${o.deviceId}:${o.role}').toList()}');
    // 服务端若结束了旧的单输出会话，后续 session.ended 不再清掉新的准备态。
    if (oldSessionId != null && oldSessionId != parsed.sessionId) {
      if (_session?.sessionId == oldSessionId) {
        final prev = mode;
        _session = null;
        if (_groupSetup == null) {
          _onModeChanged(prev);
        }
      }
    }
    _groupSetup = parsed;
    _setupChromeMode = priorChromeMode == PlaybackControlMode.remoteController
        ? priorChromeMode
        : null;
    if (before != mode) _onModeChanged(before);
    notifyListeners();
    return parsed;
  }

  Future<void> retryGroupDevice(String deviceId) async {
    final setup = _groupSetup ?? _session;
    if (setup == null) return;
    final data = await _apiPost('/sessions/${setup.sessionId}/group/retry',
        {'deviceId': deviceId, 'leaseEpoch': setup.leaseEpoch});
    _applyGroupSnapshotWithSetup(ControlSession.fromJson(data));
  }

  Future<void> startGroup({List<String>? memberDeviceIds}) async {
    final setup = _groupSetup;
    if (setup == null) return;
    final fromRemote = _setupChromeMode == PlaybackControlMode.remoteController;
    _logInfo('startGroup request session=${setup.sessionId} '
        'members=${memberDeviceIds ?? setup.outputs.where((o) => o.isReady).map((o) => o.deviceId).toList()} '
        'fromRemote=$fromRemote');
    final body = <String, dynamic>{
      'memberDeviceIds': memberDeviceIds ??
          [
            for (final o in setup.outputs)
              if (o.isReady) o.deviceId
          ],
      'leaseEpoch': setup.leaseEpoch,
      // 准备期间本机播放仍在继续：以点击「开始齐播」这一刻的本机进度为准，
      // 不能沿用准备请求时的旧位置。由遥控转入齐播时本机播放器已被停用，
      // 交给服务端按准备时刻与播放态外推（无位置覆盖）。
      if (!fromRemote && player.hasCurrent)
        'positionMs': player.position.inMilliseconds,
      if (!fromRemote) 'playing': player.playing,
    };
    final data =
        await _apiPost('/sessions/${setup.sessionId}/group/start', body);
    final parsed = ControlSession.fromJson(data);
    _logInfo('startGroup ok session=${parsed.sessionId} state=${parsed.state} '
        'outputs=${parsed.outputs.map((o) => '${o.deviceId}:${o.role}').toList()}');
    if (_groupSetup?.sessionId == setup.sessionId) _groupSetup = null;
    _setupChromeMode = null;
    _groupSelectionDraft.clear();
    _applySnapshot(parsed);
  }

  /// 准备并自动进入齐播：所有成员响应后直接 group/start，不再保留手动开始页。
  Future<void> prepareAndStartGroup({required List<String> memberDeviceIds}) async {
    final setup = await prepareGroup(memberDeviceIds: memberDeviceIds);
    await _waitGroupReadyAndStart(setup.sessionId);
  }

  /// 面板重新打开时若仍有进行中的准备会话，继续等待并自动进入齐播。
  Future<void> resumeGroupPreparationStart() async {
    final setup = _groupSetup;
    if (setup == null || setup.controllerDeviceId != _selfId) return;
    await _waitGroupReadyAndStart(setup.sessionId);
  }

  Future<void> _waitGroupReadyAndStart(String sid) {
    final existing = _groupAutoStartFuture;
    if (_groupAutoStartSid == sid && existing != null) return existing;
    final completer = Completer<void>();
    var done = false;
    var starting = false;

    void completeOk() {
      if (done) return;
      done = true;
      if (!completer.isCompleted) completer.complete();
    }

    void completeError(Object error) {
      if (done) return;
      done = true;
      if (!completer.isCompleted) completer.completeError(error);
    }

    late void Function() check;
    check = () {
      if (done || _disposed) return;
      final active = _session;
      if (active != null &&
          active.sessionId == sid &&
          active.isGroup &&
          active.state != 'preparing') {
        completeOk();
        return;
      }
      final setup = _groupSetup;
      if (setup == null || setup.sessionId != sid) {
        completeError(const ControlFailure('cancelled', '齐播准备已取消'));
        return;
      }
      if (starting || !setup.groupPrepared) return;
      final ready = [
        for (final o in setup.outputs)
          if (o.isReady) o
      ];
      if (ready.isEmpty || setup.groupCommonCount <= 0) {
        final msg = ready.isEmpty ? '没有设备准备成功' : '所选设备没有共同可播放的曲目';
        done = true;
        unawaited(cancelGroupSetup());
        if (!completer.isCompleted) {
          completer.completeError(ControlFailure('group_not_ready', msg));
        }
        return;
      }
      starting = true;
      final skipped = [
        for (final o in setup.outputs)
          if (!o.isReady) deviceById(o.deviceId)?.name ?? nameOf(o.deviceId)
      ];
      startGroup().then((_) {
        if (skipped.isNotEmpty) {
          AppToast.show('${skipped.join('、')} 未就绪，已开始其余设备', isError: false);
        }
        completeOk();
      }).catchError((Object e) {
        unawaited(cancelGroupSetup());
        completeError(e);
      });
    };

    final wrapped = completer.future.whenComplete(() {
      done = true;
      removeListener(check);
      if (_groupAutoStartSid == sid) {
        _groupAutoStartSid = null;
        _groupAutoStartFuture = null;
      }
    });
    _groupAutoStartSid = sid;
    _groupAutoStartFuture = wrapped;
    addListener(check);
    check();
    return wrapped;
  }

  void _applyGroupSnapshotWithSetup(ControlSession s) {
    if (s.state == 'preparing') {
      _groupSetup = s;
      notifyListeners();
    } else {
      _applySnapshot(s);
    }
  }

  Future<void> cancelGroupSetup() async {
    final setup = _groupSetup;
    if (setup == null) return;
    _groupSetup = null;
    _setupChromeMode = null;
    notifyListeners();
    if (setup.controllerDeviceId == _selfId) {
      try {
        await _apiPost('/sessions/${setup.sessionId}/group/end', {});
      } catch (_) {}
    }
  }

  /// 退出齐播（仅本机播放）：立即生效，不等服务器；当地播放继续。
  Future<void> leaveGroup() async {
    final s = _session;
    if (s == null || !s.isGroup) return;
    final sid = s.sessionId;
    _logInfo('leaveGroup session=$sid self=$_selfId');
    final before = mode;
    _session = null;
    _controlledSessionId = null;
    _standbySessionId = null;
    _standbyTransferId = null;
    _standbyTargetDeviceId = null;
    _standbyUncertain = false;
    _standbyError = null;
    _cancelGroupRuntime(sid);
    _onModeChanged(before);
    notifyListeners();
    try {
      await _apiPost('/sessions/$sid/group/leave', {});
    } catch (_) {}
  }

  Future<void> removeGroupMember(String deviceId) async {
    final s = _session;
    if (s == null || !s.isGroup) return;
    _logInfo('removeGroupMember session=${s.sessionId} device=$deviceId');
    final data = await _apiPost(
        '/sessions/${s.sessionId}/group/members/$deviceId/remove',
        {'leaseEpoch': s.leaseEpoch});
    if (data['sessionId'] != null) {
      // 服务端广播快照；此处无需额外处理。
    }
  }

  Future<void> endGroup() async {
    final s = _session ?? _groupSetup;
    if (s == null || !s.isGroup) return;
    _logInfo('endGroup session=${s.sessionId} self=$_selfId');
    await _apiPost('/sessions/${s.sessionId}/group/end', {
      'leaseEpoch': s.leaseEpoch,
    });
  }

  // ======================================================================
  // 入口门实现（本地 UI 调用统一路由）
  // ======================================================================

  @override
  bool get groupTimelineOwnsQueue =>
      mode == PlaybackControlMode.group && (_session?.isGroupActive ?? false);

  @override
  void onGroupTimelineTrackCompleted() {
    // 本地自然播完：不本地切歌；控制端由本机 planner 计算下一首，
    // 普通成员上报事件并等待控制端显式命令 / 新时间线。
    final s = _session;
    if (s == null || !s.isGroup) return;
    final itemId =
        player.current == null ? '' : planItemIdOfSong(player.current!);
    unawaited(_sendTimelineAck(s));
    if (s.controllerDeviceId == _selfId) {
      _handleGroupTrackEvent(s, 'track_completed',
          itemId: itemId, source: 'local');
    } else {
      _sendGroupMemberEvent(s.sessionId, 'track_completed', itemId: itemId);
    }
  }

  @override
  void onGroupTimelineTrackFailed(Object error) {
    _groupHealth = 'error';
    notifyListeners();
    final s = _session;
    if (s == null || !s.isGroup) return;
    final itemId =
        player.current == null ? '' : planItemIdOfSong(player.current!);
    unawaited(_sendTimelineAck(s));
    if (s.controllerDeviceId == _selfId) {
      _handleGroupTrackEvent(s, 'track_failed',
          itemId: itemId, reason: error.toString(), source: 'local');
    } else {
      _sendGroupMemberEvent(s.sessionId, 'track_failed',
          itemId: itemId, reason: error.toString());
    }
  }

  @override
  Future<bool> interceptPlaybackCall(
      LocalIngressRequest request, Future<void> Function() runLocal) async {
    final m = mode;
    final method = request.method;

    // 续播源端待机：除退出清理外，所有本机播控都不响应，只能通过显式
    // 「继续在本机播放」恢复（resumeStandbyLocally 走 runWithoutIngress 绕过）。
    if (isStandby && method != 'stop') {
      _logInfo('playback action "$method" blocked: standby');
      AppToast.show('本机正在接续，请先选择「继续在本机播放」', isError: false);
      return true;
    }

    if (m == PlaybackControlMode.local) {
      // 续播准备态（本机作为目标，尚未进入被控）遇到本机操作：视为本机拿回控制，
      // 撤销服务端准备会话，防止稍后 commit 覆盖用户正在进行的本机播放。
      // 即使 prepare 还在异步预载（尚未进入 _pendingHandoffs）也要使本次准备失效。
      _handoffPrepareEpoch++;
      if (_pendingHandoffs.isNotEmpty) {
        final sids = {for (final p in _pendingHandoffs.values) p.sessionId};
        for (final tid in _pendingHandoffs.keys.toList()) {
          player.cancelPlaybackStage('handoff:$tid');
        }
        _pendingHandoffs.clear();
        final before = mode;
        if (_session != null && sids.contains(_session!.sessionId)) {
          _session = null;
          _onModeChanged(before);
        }
        notifyListeners();
        for (final sid in sids) {
          unawaited(_apiPost('/sessions/$sid/local-takeover', {
            'reason': 'local_user',
          }).catchError((_) => <String, dynamic>{}));
        }
      }
      return false;
    }

    if (m == PlaybackControlMode.remoteTarget) {
      // 目标端本机操作永远立即夺回，不等服务器确认。
      await _targetLocalTakeoverForAction();
      await runLocal();
      return true;
    }

    // 控制端（遥控 / 齐播）：全部播放动作路由到当前会话；退出/选歌另算成员操作。
    if (!_connected) {
      _logErrorThrottled(
          'action_disconnected',
          'playback action "$method" ignored: control stream disconnected '
              '(self=$_selfId session=${_session?.sessionId})');
      AppToast.show('控制连接已断开，正在重连…', isError: true);
      return true;
    }
    if (m == PlaybackControlMode.remoteController &&
        _session?.transfer?.isActive == true) {
      _logInfo('playback action "$method" blocked: handoff transfer active');
      AppToast.show('正在接续，暂时不能操作', isError: false);
      return true;
    }
    switch (method) {
      case 'toggle':
        if (m == PlaybackControlMode.group) {
          await _sendGroupCommand(
              displayPlaying ? PlaybackAction.pause() : PlaybackAction.play());
        } else {
          await _sendRemoteCommand(
              displayPlaying ? PlaybackAction.pause() : PlaybackAction.play());
        }
        return true;
      case 'systemResume':
        await _sendPlayPauseRemote(play: true);
        return true;
      case 'systemPause':
        await _sendPlayPauseRemote(play: false);
        return true;
      case 'next':
        await _sendTargetCommand(PlaybackAction.next());
        return true;
      case 'prev':
        await _sendTargetCommand(PlaybackAction.previous());
        return true;
      case 'seek':
        final id = await _wrapSeek(request.args['positionMs'] as int? ?? 0);
        if (id == null) return true;
        await _sendTargetCommand(PlaybackAction.seek(id));
        return true;
      case 'setMode':
        final modeName =
            normalizePlayModeName(request.args['mode']?.toString());
        await _sendTargetCommand(PlaybackAction.setPlayMode(modeName));
        return true;
      case 'stop':
        // 任务划掉/退出清理（clearResume=false）只静默停本机，不应结束远端会话。
        if (request.args['clearResume'] == false) return false;
        await _sendTargetCommand(PlaybackAction.stop());
        return true;
      case 'playQueue':
      case 'playAt':
        // 控制端在本机列表点歌/选歌：这是成员/控制关系操作，先退出当前控制关系，
        // 再由同一个 PlayerProvider 在本机播放所选内容。
        if (m == PlaybackControlMode.group) {
          await leaveGroup();
        } else {
          await exitRemote();
        }
        await runLocal();
        return true;
      default:
        return false;
    }
  }

  Future<int?> _wrapSeek(int ms) async => ms < 0 ? 0 : ms;

  Future<void> _sendPlayPauseRemote({required bool play}) async {
    if (mode == PlaybackControlMode.group) {
      await _sendGroupCommand(
          play ? PlaybackAction.play() : PlaybackAction.pause());
    } else {
      await _sendRemoteCommand(
          play ? PlaybackAction.play() : PlaybackAction.pause());
    }
  }

  Future<void> _sendTargetCommand(PlaybackAction action) async {
    if (mode == PlaybackControlMode.group) {
      await _sendGroupCommand(action);
    } else {
      await _sendRemoteCommand(action);
    }
  }

  Future<void> _targetLocalTakeoverForAction() async {
    final sid = _controlledSessionId ??
        (_session?.outputOf(_selfId ?? '') != null
            ? _session?.sessionId
            : null);
    _logInfo('local takeover on target device session=$sid self=$_selfId');
    _localBarrier++;
    _dispatcher.invalidatePendingRemote();
    final before = mode;
    _session = null;
    _controlledSessionId = null;
    _standbySessionId = null;
    _standbyTransferId = null;
    _standbyTargetDeviceId = null;
    _standbyUncertain = false;
    _standbyError = null;
    player.cancelPlaybackStages(prefix: 'remote:');
    if (player.hasControlSessionContext) {
      await player.endControlSessionContext(
          mergeHistory: true, adoptCurrentAsLocal: true);
    }
    _onModeChanged(before);
    notifyListeners();
    if (sid != null) {
      unawaited(_apiPost('/sessions/$sid/local-takeover', {
        'reason': 'local_user',
      }).catchError((_) => <String, dynamic>{}));
    }
  }

  // ---------- 控制端命令发送 ----------

  Future<Map<String, dynamic>> _sendRemoteCommand(PlaybackAction action) async {
    final s = _session;
    if (s == null) {
      _logError('send remote command ${action.type} failed: no session');
      throw const ControlFailure('no_session', '没有可用的遥控会话');
    }
    final resp = await _apiPost('/sessions/${s.sessionId}/commands', {
      'commandId': _newCommandId(),
      'leaseEpoch': s.leaseEpoch,
      'type': action.type,
      'payload': action.payload,
    });
    _logInfo('remote command ${action.type} accepted session=${s.sessionId}');
    return resp;
  }

  Future<Map<String, dynamic>> _sendGroupCommand(PlaybackAction action) async {
    final s = _session;
    if (s == null || !s.isGroup) {
      _logError('send group command ${action.type} failed: no group session');
      throw const ControlFailure('no_session', '没有可用的齐播会话');
    }
    final resp = await _apiPost('/sessions/${s.sessionId}/commands', {
      'commandId': _newCommandId(),
      'type': action.type,
      'payload': action.payload,
    });
    _logInfo('group command ${action.type} accepted session=${s.sessionId}');
    return resp;
  }

  String _newCommandId() =>
      'c-${DateTime.now().microsecondsSinceEpoch}-${_rand.nextInt(1 << 20)}';

  static final math.Random _rand = math.Random();

  // ======================================================================
  // REST 辅助
  // ======================================================================

  Future<Map<String, dynamic>> _apiGet(String path) async {
    final t0 = _mono.elapsedMilliseconds;
    try {
      final resp = await api.dio.get('/api/v1/control$path');
      final t1 = _mono.elapsedMilliseconds;
      final data = resp.data is Map ? (resp.data as Map)['data'] : null;
      final map = data is Map
          ? data.map((k, v) => MapEntry(k.toString(), v))
          : <String, dynamic>{};
      _syncClockFromRest(_intOrNull(map['serverTime']), t0, t1, 'GET $path');
      return map;
    } on DioException catch (e) {
      final f = _dioFailure(e);
      _logErrorThrottled('api_get',
          'GET $path failed: status=${e.response?.statusCode} code=${f.code} ${f.message}');
      throw f;
    }
  }

  Future<Map<String, dynamic>> _apiPost(String path,
      [Map<String, dynamic>? body]) async {
    final t0 = _mono.elapsedMilliseconds;
    try {
      final resp =
          await api.dio.post('/api/v1/control$path', data: body ?? const {});
      final t1 = _mono.elapsedMilliseconds;
      final data = resp.data is Map ? (resp.data as Map)['data'] : null;
      final map = data is Map
          ? data.map((k, v) => MapEntry(k.toString(), v))
          : <String, dynamic>{};
      _syncClockFromRest(_intOrNull(map['serverTime']), t0, t1, 'POST $path');
      return map;
    } on DioException catch (e) {
      final f = _dioFailure(e);
      _logErrorThrottled('api_post:$path',
          'POST $path failed: status=${e.response?.statusCode} code=${f.code} ${f.message}');
      throw f;
    }
  }

  Future<Map<String, dynamic>> _apiPut(String path,
      [Map<String, dynamic>? body]) async {
    final t0 = _mono.elapsedMilliseconds;
    try {
      final resp =
          await api.dio.put('/api/v1/control$path', data: body ?? const {});
      final t1 = _mono.elapsedMilliseconds;
      final data = resp.data is Map ? (resp.data as Map)['data'] : null;
      final map = data is Map
          ? data.map((k, v) => MapEntry(k.toString(), v))
          : <String, dynamic>{};
      _syncClockFromRest(_intOrNull(map['serverTime']), t0, t1, 'PUT $path');
      return map;
    } on DioException catch (e) {
      final f = _dioFailure(e);
      _logErrorThrottled('api_put',
          'PUT $path failed: status=${e.response?.statusCode} code=${f.code} ${f.message}');
      throw f;
    }
  }

  Future<Map<String, dynamic>> _apiDelete(String path) async {
    final t0 = _mono.elapsedMilliseconds;
    try {
      final resp = await api.dio.delete('/api/v1/control$path');
      final t1 = _mono.elapsedMilliseconds;
      final data = resp.data is Map ? (resp.data as Map)['data'] : null;
      final map = data is Map
          ? data.map((k, v) => MapEntry(k.toString(), v))
          : <String, dynamic>{};
      _syncClockFromRest(_intOrNull(map['serverTime']), t0, t1, 'DELETE $path');
      return map;
    } on DioException catch (e) {
      final f = _dioFailure(e);
      _logErrorThrottled('api_delete:$path',
          'DELETE $path failed: status=${e.response?.statusCode} code=${f.code} ${f.message}');
      throw f;
    }
  }

  ControlFailure _dioFailure(DioException e) {
    final status = e.response?.statusCode;
    final body = e.response?.data;
    String? msg;
    String? code;
    if (body is Map) {
      code = body['code']?.toString();
      msg = body['message']?.toString();
    }
    if (status == 404) code ??= '404';
    final m = msg ??
        switch (e.type) {
          DioExceptionType.connectionTimeout ||
          DioExceptionType.receiveTimeout ||
          DioExceptionType.sendTimeout =>
            '请求超时',
          DioExceptionType.connectionError => '无法连接服务端',
          _ => '请求失败',
        };
    return ControlFailure(code ?? 'http_${status ?? 0}', m);
  }

  // ======================================================================
  // 清理
  // ======================================================================

  @override
  void dispose() {
    _logInfo('dispose');
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _sseGen++;
    _sseSub?.cancel();
    _idleTimer?.cancel();
    _reconnectTimer?.cancel();
    _cancelLossTimers();
    _reportDebounce?.cancel();
    _tickTimer?.cancel();
    _groupStartTimer?.cancel();
    _clearGroupPreloadDelay();
    _clearIncomingGroupPreload();
    serverSettings.removeListener(_onServerSettingsChanged);
    player.removeListener(_onPlayerChanged);
    player.attachLatencySnapshotListener(null);
    player.attachIngressGate(null);
    player.attachSystemMediaSuppressed(null);
    remotePosition.dispose();
    _groupMemberRevision.dispose();
    super.dispose();
  }

  // ======================================================================
  // 小工具
  // ======================================================================

  String _failureReason(Object e) {
    if (e is ControlFailure) return e.message;
    return e.toString();
  }

  String _failureDetail(Object e) {
    if (e is ControlFailure) {
      final extra = <String>[
        if (e.detailCode != null) 'code=${e.detailCode}',
        if (e.itemId != null) 'item=${e.itemId}',
      ];
      return extra.isEmpty ? e.message : '${e.message} (${extra.join(' ')})';
    }
    return e.toString();
  }

  String _messageOf(Object e) => _failureReason(e);

  static int? _intOrNull(Object? v) {
    if (v is num) return v.toInt();
    if (v == null) return null;
    return int.tryParse(v.toString());
  }
}

class _PendingHandoffPrepare {
  final String transferId;
  final String sessionId;
  final QueuePlan plan;
  final List<Song> songs;
  final int index;
  final int positionMs;
  final bool playing;
  final String playMode;
  final int expiresAt;
  final String preloadState;
  final int preloadMs;

  const _PendingHandoffPrepare({
    required this.transferId,
    required this.sessionId,
    required this.plan,
    required this.songs,
    required this.index,
    required this.positionMs,
    required this.playing,
    required this.playMode,
    required this.expiresAt,
    this.preloadState = 'unknown',
    this.preloadMs = 0,
  });
}
