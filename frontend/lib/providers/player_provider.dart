import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter/widgets.dart';
import 'package:audio_service/audio_service.dart';
import 'package:just_audio/just_audio.dart';
import '../models/song.dart';
import '../control/playback_ingress_gate.dart';
import '../control/control_clock.dart';
import '../data/sources/music_source.dart';
import '../data/sources/transcode_variant.dart';
import '../data/sources/direct_audio_source.dart';
import '../data/sources/media_proxy.dart';
import '../data/sources/meta_enrich.dart';
import '../data/sources/webdav_url.dart';
import '../playback/playback_route.dart';
import '../playback/playback_runtime.dart';
import '../playback/playback_session.dart';
import '../data/local/local_index.dart';
import '../data/local/app_settings.dart';
import '../data/local/song_weight_store.dart';
import '../data/deep_list.dart';
import '../data/local/sync_event_types.dart';
import '../data/deep_list_sync.dart';
import '../platform/app_background.dart';
import '../platform/harmonyos/ohos_bootstrap.dart' show isOhos;
import '../services/audio_focus_monitor.dart';
import '../services/equalizer/equalizer_service.dart';
import '../services/equalizer/equalizer_types.dart';
import '../services/playback_guard.dart';
import 'playback_fault.dart';
import 'playback_recovery.dart';
import 'line_probe.dart';
import '../services/selfmusic_audio_handler.dart';
import '../services/traffic_stats.dart';
import '../utils/duration_format.dart';
import '../utils/enum_parse.dart';
import '../utils/log_throttle.dart';
import '../utils/lyric_position_stream.dart';
import '../utils/lrc_parser.dart';
import '../utils/network_info.dart';
import '../utils/song_key.dart';
import '../utils/cover_thumb.dart';
import '../utils/source_ref.dart';
import '../utils/perf_log.dart';
import '../utils/play_progress.dart';
import '../utils/weight_feedback.dart';
import '../utils/play_stats.dart';
import '../utils/player_info_fields.dart';
import '../utils/song_title_format.dart';
import '../utils/weight_curve.dart';
import '../utils/zh_variant.dart';
import '../widgets/app_toast.dart';

// 转码门控定义见 `data/sources/transcode_variant.dart`（播放装载与预载变体
// 共用同一口径）；经本文件 re-export，单测 import 本文件即可。
export '../data/sources/transcode_variant.dart' show shouldUseTranscode;

/// 启动预载专用：该源最终只能落到 just_audio 的回环字节流（桌面 SMB/SFTP），
/// 预载必须中止而不是装载——否则整首音频会经 UI isolate 转发，重新引入卡死。
class PreloadUnsafeSourceException implements Exception {
  const PreloadUnsafeSourceException([this.message = '预载禁止回落到自建字节流']);

  final String message;

  @override
  String toString() => 'PreloadUnsafeSourceException: $message';
}

/// 准备阶段预载结果。`resolvedOnly` 表示源可解析但当前源类型/路由不适合
/// 提前装载，commit/arm 时回退普通装载；`failed` 表示预载会话未能建立。
class PlaybackPreloadResult {
  final String state;
  final int elapsedMs;
  final String? reason;

  const PlaybackPreloadResult({
    required this.state,
    this.elapsedMs = 0,
    this.reason,
  });

  const PlaybackPreloadResult.resolvedOnly({this.reason, this.elapsedMs = 0})
      : state = 'resolvedOnly';

  const PlaybackPreloadResult.failed({this.reason, this.elapsedMs = 0})
      : state = 'failed';

  bool get ready => state == 'ready';

  Map<String, Object?> toJson() => {
        'state': state,
        'elapsedMs': elapsedMs,
        if (reason != null) 'reason': reason,
      };
}

/// 装载前直连探针超时：实现 [TimeoutException] 以保持失败分类口径，
/// 同时让 [_playDirect] 能据此关闭后续重试轮次的探针（替代可变字段侧信道）。
class _DirectProbeTimeoutException implements TimeoutException {
  const _DirectProbeTimeoutException(this.duration);

  @override
  final Duration? duration;

  @override
  String? get message => '装载前探针超时';

  @override
  String toString() => 'TimeoutException after $duration: $message';
}

/// 单个线路装载失败后的下一步动作（纯策略，由 [_decideLineFailureAction] 判定）。
enum _LineFailureAction { retry, nextLine, abort }

/// 判定线路装载失败后的动作：
/// - 令牌/退出打断由调用方单独处理；
/// - 预载遇到自建字节流：不再重试，换下一线路；
/// - 鉴权失败/源永久不可用：重试同线路无意义，末线路终止，否则换下一线路；
/// - 其他瞬时错误：留在当前线路按退避重试。
_LineFailureAction _decideLineFailureAction(
  Object error, {
  required bool isLastLine,
}) {
  if (error is PreloadUnsafeSourceException) {
    return _LineFailureAction.nextLine;
  }
  if (error is SourceAuthException || error is MediaProxyUnavailableException) {
    return isLastLine ? _LineFailureAction.abort : _LineFailureAction.nextLine;
  }
  return _LineFailureAction.retry;
}

/// 按源 key 解析播放源的函数：`server` → 服务器代理源；`webdav:<name>` → 对应直连源。
typedef SourceResolver = MusicSource? Function(String sourceKey);

/// 按源 key 返回播放候选（主 + 备用，按线路偏好排序）：
/// 每项为 `(source, lineIndex)`，lineIndex: 0=主用, 1=备用1, 2=备用2。
typedef LineCandidatesResolver = List<(MusicSource, int)> Function(
    String sourceKey);

/// 一次装载的实际结果：实际使用的源、线路槽位、是否发生故障转移
/// （主源失败后落到备用），以及本次候选链是否为自动线路。
///
/// `auto == false` 表示用户锁定了某条线路——此时落到备用是用户自选结果，
/// 不是故障转移，也不该再弹线路提示（锁定动作本身已有 toast）。
typedef LineLoadResult = ({
  MusicSource source,
  int line,
  bool failover,
  bool auto,
});

/// 播放模式（stage2.md §3）。
enum PlayMode { sequence, loopList, loopOne, weighted }

/// 同步 seek 结果状态。与普通用户 seek/恢复 seek 不同，同步 seek 不允许隐式
/// 触发切网重载或播放故障恢复。
enum SyncSeekStatus {
  confirmed,
  notReady,
  timeout,
  superseded,
  failed,
  notPerformed,
}

/// 睡眠定时模式（播放页「睡眠」弹窗）。
enum SleepTimerKind { time, duration, count, endOfList }

extension PlayModeParse on PlayMode {
  /// 从存储值（settings.md §3.2 `play_mode_default`）解析；未知值回退 sequence。
  static PlayMode fromStored(String? v) =>
      enumByNameOr(PlayMode.values, v, PlayMode.sequence);
}

/// 全局播放状态：统一持有 AudioPlayer 与播放队列，供播放页与队列面板共享。
///
/// 阶段 2（stage2.md §2/§3/§7）：
/// - 四种播放模式（顺序/列表循环/单曲循环/随机播放）。
/// - 随机播放：加权开启时每步从队列全量（排除上一首）按 factor 权重采样；
///   加权关闭时按完整基座 - 深层列表已播身份做普通随机（不放回）。
/// - 事件采集：本轮进度 >95% 记完播、<30% 记跳过、30%~95% 不记 → SongWeightStore 调权。
/// - 断点：节流持久化 play_state，启动恢复为暂停态。
class PlayerProvider extends ChangeNotifier with WidgetsBindingObserver {
  /// 物理播放运行时唯一持有活动/备用/预载会话。这里只读当前活动会话，
  /// 所有创建、替换、释放与事件订阅均由 [PlaybackRuntime] 完成。
  late final PlaybackRuntime _runtime;
  PlaybackSession? get _activeSession => _runtime.active;
  PlaybackSession? get _standbySession => _runtime.standby;

  /// 软对齐变速后的当前倍率；1.0 表示未变速。
  double _playbackRate = 1.0;

  void _cancelSyncSeekRecovery() {
    _syncSeekRecoverySeq++;
    _syncSeekRecoveryTimer?.cancel();
    _syncSeekRecoveryTimer = null;
  }

  void _scheduleSyncSeekStuckRecovery({
    required PlaybackSession session,
    required int epoch,
    required Duration target,
  }) {
    _cancelSyncSeekRecovery();
    final seq = _syncSeekRecoverySeq;
    _syncSeekRecoveryTimer = Timer(const Duration(milliseconds: 300), () {
      _syncSeekRecoveryTimer = null;
      if (_shuttingDown || _disposed) return;
      if (seq != _syncSeekRecoverySeq) return;
      if (_playbackEpoch != epoch || !identical(_activeSession, session)) {
        return;
      }
      if (_runtime.nativeAdvancing) return;
      if (!session.player.playing) return;
      if (_recovery.inFlight) return;
      final cur = _current;
      if (cur == null) return;
      debugPrint('[play] 同步 seek 超时且原生未推进→协调恢复 '
          'target=${target.inMilliseconds}ms epoch=$epoch');
      _sourceInvalid = true;
      unawaited(_handleFailure(
        song: cur,
        error: PlatformException(
          code: 'seekTimeout',
          message: '同步 seek 超时后原生未恢复播放',
        ),
        at: target > Duration.zero ? target : _recoverAnchor(cur),
        allowSkip: !_startedManual,
        skipCheapSteps: true,
        notifyError: false,
      ));
    });
  }

  /// 播放生命周期代次：装载、预载接管、恢复重建、切网重载、交接、停止时递增。
  /// 外部控制只对发起时 epoch 仍有效的目标执行 seek/倍率；epoch 变化即视为
  /// 旧意图作废，等待新会话就绪后按最新时间线重新提交。
  int _playbackEpoch = 0;

  /// 原生实例/连接代次：实例被重建、网络失效或停止时递增。与播放 epoch 分开，
  /// 便于控制层只在真正需要重建/换网的场景下清空 seek 延迟学习样本。
  int _playbackInstanceEpoch = 0;

  /// 齐播闭环控制使用的本地播放时钟：单调时钟外推 + 原生位置低通校正。
  /// 与展示用 `position` getter 分开：展示保留断点恢复/未确认 seek 的乐观值，
  /// 控制环只信经过确认的播放位置。
  final PlaybackSyncClock _syncClock = PlaybackSyncClock();

  /// 正在执行原生 seek（挂起期间的乐观位置事件不能把控制时钟拉走）。
  bool _syncSeekInFlight = false;

  /// 专门标记 `seekForSync` 发起的同步控制 seek：其超时/取代仅返回给控制层，
  /// 不进入普通播放故障恢复。
  bool _controlSeekInFlight = false;

  /// 同步 seek 超时/被取代时短暂压制平台错误流里的同源错误，避免被当成
  /// 普通播放故障送入 `_handleFailure` 恢复阶梯。
  DateTime? _syncSeekErrorGuardUntil;

  /// 真正下发到原生播放器的 seek 次数（供齐播 seek 确认判断是否实际执行）。
  int _nativeSeekSeq = 0;

  /// 原生播放确认：play() 是乐观状态（just_audio 立即置 playing=true），
  /// 鸿蒙 AVPlayer 在真正进入 playing 前被 seek 会卡死无回调。这里只在收到
  /// 真实原生位置推进后才置位，控制层据此才允许启动对齐/闭环/hard seek。
  int get predictedActiveSeekLatencyMs => _runtime.predictedActiveSeekLatencyMs;

  bool get nativePlaybackAdvancing => _runtime.nativeAdvancing;

  void _resetNativePlaybackProgress({int? anchorMs}) {
    _runtime.resetNativePlaybackProgress(anchorMs: anchorMs);
  }

  void _noteNativePlaybackProgress(Duration nativePos) {
    if (_runtime.nativeAdvancing) return;
    if (_syncSeekInFlight || _pendingSeekTarget != null) return;
    _runtime.noteNativePlaybackProgress(nativePos);
  }

  /// 同步 seek 超时后，若原生仍不推进则延迟做一次协调恢复（只一次）。
  Timer? _syncSeekRecoveryTimer;
  int _syncSeekRecoverySeq = 0;

  /// 起播看门狗由运行时内部计时；这里只转发当前会话/代次，超时后由
  /// 运行时回调 [_onRuntimePlayStuck] 触发一次协调恢复。
  void _cancelPlayStartWatchdog() => _runtime.cancelPlayStuckWatchdog();

  void _armPlayStartWatchdog(PlaybackSession session) {
    if (_shuttingDown || _disposed) return;
    _runtime.armPlayStuckWatchdog(session, _playbackEpoch, _lastPlatformPos);
  }

  /// 预载租约代次：恢复重建/切网/停止会递增并使旧预载全部失效。
  int _preloadLifecycleGeneration = 0;

  /// 最近一次 _loadTrack 是否命中准备阶段预载（用于齐播 armed 回执）。
  String? _lastPreloadHitKey;

  AudioPlayer? get _player => _activeSession?.player;

  List<Song> _queue = [];
  int _idx = 0;
  Song? _current;
  MusicSource? _curSource;

  /// 当前曲实际走的线路（0=主用, 1=备用1, 2=备用2；供播放页线路菜单高亮）。
  int _curLine = 0;
  int get curLine => _curLine;
  SourceResolver? _resolver;

  /// 备用候选解析（main 经 direct.lineCandidates 注入；为空则单线路）。
  LineCandidatesResolver? _candidates;
  void attachLineCandidates(LineCandidatesResolver r) => _candidates = r;
  LocalIndex? _index;
  SongWeightStore? _weight;
  AppSettings? _appSettings;
  void Function(MusicSource src, Song s)? _onTrackStarted;
  TrafficContext? _playTraffic;
  void Function(Song s)? _onSongMetaRefreshed;
  SelfMusicAudioHandler? _audioHandler;

  /// 播放保护（焦点/静音/断连）的唯一自动暂停入口（settings.md §3.2）：
  /// 由 [attachPlaybackGuard] 装配，设置开关变动后经 [refreshPlaybackGuard] 同步。
  PlaybackGuard? _playbackGuard;

  /// 系统焦点中断已经把播放器暂停，等待焦点恢复后按开关自动续播。
  bool _audioFocusPaused = false;

  /// 焦点暂停的 playing=false 收口还没到，用于只落一次最终断点。
  bool _audioFocusSavePending = false;

  /// 上一次 playerStateStream 的 playing：只在「实际播放态变化」时通知 UI。
  bool _lastPlayerStatePlaying = false;

  /// 起播稳定后清理远端元数据/歌词探测的延时器与代次。
  ///
  /// 远端曲目的 `enrichSongMeta`（多段 Range 读取、封面落盘、6 个 lyrics sidecar
  /// 候选探测）可能耗秒级，且会与齐播起播/预载抢同一条网络与主线程；改为等
  /// 实际播放稳定后再做。本地源仍走原即时路径（读本地文件，无网络等待）。
  Timer? _postStartMediaTimer;
  int _postStartMediaEpoch = 0;
  String? _postStartMediaDoneKey;

  /// 实际播放开始后等待多久再做远端元数据/歌词探测。
  static const Duration postStartMediaDelay = Duration(seconds: 2);

  /// 随机抽样（加权 / 普通）的随机源：种子取构造时刻的时间戳（同其他语言
  /// `Random(seed)` 的因子），整实例复用同一条 PRNG 流；构造参数 [rng] 可注入
  /// 固定种子的实例，用于确定性单测复现序列。
  final Random _rng;

  /// 当前播放器构造时套用的音频焦点开关（供 [_applyAudioConfigIfNeeded] 比对）。
  bool _builtAudioFocus = true;

  /// 阶段5：当前队列归属的已同步歌单 uuid（播歌单时由调用方传入，其它队列为 null）。
  /// 断点事件仅在此非空且当前歌曲有身份时进 outbox。
  String? _syncPlaylistUuid;

  /// 当前队列绑定的歌单 uuid（歌单页展示用）：从已同步歌单播全部/点歌时非空，
  /// 其它来源播放（全部歌曲/喜欢/专辑/歌手/播放源）为 null —— 此时歌单页兜底
  /// 展示运行时播放队列。
  String? get syncPlaylistUuid => _syncPlaylistUuid;

  /// 当前队列是否锚定在该歌单（歌单页「播放」据此区分继续当前现场 / 切歌单）。
  bool isAnchoredToPlaylist(String uuid) =>
      _anchorKey == PlayerProvider.anchorForPlaylist(uuid);

  /// 该歌单是否有本机现场缓存（本次运行内切走过；切回时直接恢复，不再按模式选曲）。
  bool hasPlaylistContext(String uuid) =>
      _anchorContexts.containsKey(PlayerProvider.anchorForPlaylist(uuid));

  /// 深层列表（隐藏历史栈）：绑定当前锚定列表（anchorKey）时启用；未锚定为 null。
  /// anchorKey 值域：playlist:<uuid>/liked/songs/album:<id>/artist:<name>/source:<key>。
  String? _anchorKey;
  DeepListController? _deepList;

  /// 控制会话独立播放上下文：遥控被控端/齐播成员在会话期间使用独立深层列表，
  /// 不读写歌单 canonical 的 `deep_lists` / 断点；退出时按三向合并写回。
  _ControlPlaybackSession? _controlSession;
  bool get hasControlSessionContext => _controlSession != null;
  String? get controlSessionPlaylistUuid => _controlSession?.playlistUuid;

  /// 每个歌单锚定的本机播放现场（当前曲/进度/「下一首播放」槽）。
  /// 深层历史本身已按锚定键持久化在 `deep_lists`，这里不重复保存；只有歌单
  /// 锚定有切换入口（歌单页「播放」），所以只缓存 `playlist:*`。
  final Map<String, _AnchorContext> _anchorContexts = {};

  /// 融合基座：当前锚定列表的歌曲快照。
  /// 融合语义「固定首位接续」：队列 = 深层列表（前 N 位）+ 基座第 N+1 位起（后 M-N 位），
  /// 不按内容去重（重播历史中间的歌可出现两处）。仅锚定时非空。
  List<Song>? _fusedBase;

  /// 「下一首播放」预载槽：占用融合队列中深层历史之后的那一位（见 [_nextUpOffset]）。
  /// 锚定上下文下 [_queue] 是深层+基座的融合投影且总长恒等于基座长度，直接 `_queue.insert`
  /// 会被下次 [_rebuildFusedQueue] 整段重算冲掉，故由本字段承载并参与拼接。
  ///
  /// 语义是「替换」而非「插入」：只有一格，排新的会顶掉原先排的那首，队列长度不变
  /// （原 [_nextUpOffset] 位上的基座歌曲被挤掉，基座整体左移一位）。播完即出队；
  /// 未播放任何内容时不用（退化为「立即播放」）。
  Song? _nextUp;

  /// 满轮场景（深层长度 == 基座长度）下选择的「下一首播放」。
  /// 此时没有可替换的剩余歌单槽位，不参与当前队列投影；到推进边界时开启新一轮：
  /// 旧深层丢弃，新深层以它为唯一首位（[X] + 基座[1..M)，长度仍为 M）。
  /// 仅内存保存；若待切换期间按上一首/歌单变长使深层不再满，则转成普通 `_nextUp`。
  Song? _pendingNewRoundNext;

  /// 锚定键构造（调用方传入上下文用）。
  static String anchorForPlaylist(String uuid) => 'playlist:$uuid';
  static String anchorForLiked() => 'liked';
  static String anchorForSongs() => 'songs';
  static String anchorForAlbum(int id) => 'album:$id';
  static String anchorForArtist(String name) => 'artist:$name';
  static String anchorForSource(String key) => 'source:$key';

  /// 融合队列：队列 = 深层列表（前 N 位）+ [_nextUp]（可选，占第 N 位）+ 歌单第 N+1 位起（后 M-N-1 位）。
  /// [_nextUp] 为空时与旧的「深层 ‖ 基座」完全等价，总长=歌单长 M；
  /// 非空时「替换」掉基座第 N+1 首，总长仍是 M（预载语义：换人、不加位）。
  List<Song> _fusedQueue(List<Song> base) {
    // 控制会话必须严格使用共享队列/歌单子集本身，不把本地深层历史拼进队列。
    if (_controlSession != null) return List.of(base);
    final dl = _deepList;
    if (_fusedBase == null || dl == null) return List.of(base);
    _normalizePendingNewRound();
    return fusedQueueOf(dl.entries, base, nextUp: _nextUp);
  }

  /// 维护待开启新一轮种子的形状：深层不再满时转普通 `_nextUp`；曲目已变成
  /// 当前曲时清掉；深层超容量时先收缩。只改待切换状态，不改当前队列拼接。
  void _normalizePendingNewRound() {
    final pending = _pendingNewRoundNext;
    if (pending == null) return;
    final base = _fusedBase;
    final dl = _deepList;
    if (base == null || dl == null) {
      _pendingNewRoundNext = null;
      return;
    }
    if (dl.length > base.length) dl.trimOldestTo(base.length);
    if (_current != null && _same(pending, _current!)) {
      _pendingNewRoundNext = null;
      return;
    }
    if (dl.length < base.length) {
      _nextUp ??= pending;
      _pendingNewRoundNext = null;
    }
  }

  /// [_nextUp] 在融合队列中占的位：深层历史长度（即当前曲之后第一位）。
  /// 深层为空（锚定后尚未播任何曲）时退化为队首。
  int get _nextUpOffset => _deepList?.length ?? 0;

  /// 融合队列纯组装（供测试）：不按内容去重；深层过长时余部为空。
  /// [nextUp] 为「下一首播放」预载项，**替换**掉基座第 N+1 首（总长守恒 = base.length）；
  /// 为 null 时退化为「深层 ‖ 基座」。
  @visibleForTesting
  static List<Song> fusedQueueOf(List<Song> deep, List<Song> base,
      {Song? nextUp}) {
    final n = deep.length;
    final at = n.clamp(0, deep.length);
    if (nextUp == null) {
      if (n == 0) return List.of(base);
      final rest = base.length > n ? base.sublist(n) : const <Song>[];
      return [...deep, ...rest];
    }
    // 预载换人：基座从 n+1 接续（被顶掉的是原第 n+1 首），总长 = deep + 1 + (base-n-1) = base。
    final rest = base.length > n + 1 ? base.sublist(n + 1) : const <Song>[];
    return [...deep.sublist(0, at), nextUp, ...deep.sublist(at), ...rest];
  }

  /// 歌单行 [start] 在融合队列中的位置：深层头部被播放历史占据，
  /// 尾区位置即自身；历史中已有同曲则取同曲（可两处）；否则退回历史末尾。
  int _fusedIndexOf(int start, List<Song> base) {
    if (_controlSession != null) return start.clamp(0, _queue.length - 1);
    final dl = _deepList;
    final n = dl?.length ?? 0;
    if (_fusedBase == null || n == 0) return start.clamp(0, _queue.length - 1);
    if (start >= n) return start.clamp(0, _queue.length - 1);
    final i = _queue.indexWhere((s) => _same(s, base[start]));
    return i >= 0 ? i : (n - 1).clamp(0, _queue.length - 1);
  }

  /// 歌单行 [start] 在融合队列中的位置（纯函数，供测试）。
  @visibleForTesting
  static int fusedIndexFor(int start, int deepLen, List<Song> fused,
      List<Song> base, bool Function(Song a, Song b) same) {
    if (deepLen == 0) return start.clamp(0, fused.length - 1);
    if (start >= deepLen) return start.clamp(0, fused.length - 1);
    final i = fused.indexWhere((s) => same(s, base[start]));
    return i >= 0 ? i : (deepLen - 1).clamp(0, fused.length - 1);
  }

  /// 顺序推进的接缝复本跳过（纯函数，供测试）：
  /// 融合队列 `深层(n) ‖ 续播段` 中，若落点 [landed] 恰为续播段首位（== n，
  /// 且 [anchored] 为真、无预载），而该歌与 [prev]（推进前当前曲）同一首——
  /// 它是深层尾的复本而非真正的下一首（手动点播换尾后常见，如深层 [s1,s3]
  /// 时续播段首位仍是 s3），推进/预取应越过它，否则下一首原地打转。
  /// 非锚定普通队列不用（没有融合接缝；歌单内本就重复的歌也不在此处理）。
  /// 返回实际落点；越过队尾（>= 队列长）时原样返回，由调用方收尾/回绕。
  @visibleForTesting
  static int skipSeamDupIndex(int landed, int deepLen, List<Song> queue,
      Song prev, bool Function(Song a, Song b) same,
      {required bool anchored}) {
    if (!anchored) return landed;
    if (landed == deepLen &&
        landed < queue.length &&
        same(queue[landed], prev)) {
      return landed + 1;
    }
    return landed;
  }

  /// 在融合队列中定位当前曲（纯函数，供测试）：深层尾与目标同首时取尾下标
  /// （刚播完的歌恒为深层尾；旧复本排在前面），否则取首个匹配；找不到返回 -1。
  /// [deepLen] 为深层长度（尾下标 = deepLen-1）。
  @visibleForTesting
  static int locateCurrentIndex(List<Song> queue, int deepLen, Song target,
      bool Function(Song a, Song b) same) {
    if (deepLen > 0 &&
        deepLen - 1 < queue.length &&
        same(queue[deepLen - 1], target)) {
      return deepLen - 1;
    }
    return queue.indexWhere((s) => same(s, target));
  }

  /// 阶段5：服务器可达性门控（main 经 [attachServerAvailable] 注入）。
  bool Function()? _serverAvailable;

  /// 阶段6：无状态转码 API（main 经 [attachApi] 注入；为空则转码关闭）。
  /// import 经上方案例避免循环：ApiClient 仅作动态调用（baseUrl/getAccessToken/
  /// transcodeStreamUrl），此处用 dynamic 持有以避开 provider→service 的导入环。
  dynamic _transcodeApi;

  /// 关联转码 API（阶段6）。
  void attachApi(dynamic api) {
    _transcodeApi = api;
    // 预热设备号：深层列表的 local 条目在恢复（同步前缀）阶段就要按设备过滤，
    // 那时 await 不了，只能读这个缓存值。
    //
    // `main` 已在 runApp 前 await 过 getClientId（ApiClient 内存缓存同步可读），
    // 这里先同步取一次：恢复在 Root.initState 的同一帧同步前缀执行，等
    // `_primeClientId` 的微任务来不及，冷启动会把 local 条目误判为「设备号未就绪」。
    try {
      final v = api.cachedClientId as String?;
      if (v != null && v.isNotEmpty) _cachedClientId = v;
    } catch (_) {}
    unawaited(_primeClientId());
  }

  Future<void> _primeClientId() async {
    final api = _transcodeApi;
    if (api == null) return;
    try {
      final v = await api.getClientId() as String?;
      if (v != null && v.isNotEmpty) _cachedClientId = v;
    } catch (_) {}
  }

  /// 断点事件节流：同歌 25s 内不重复入队（切歌立即入队）。
  String? _lastBpKey;
  int _lastBpAtMs = 0;

  /// 断点节流键：所属同步歌单 + 歌曲身份。同一首在不同歌单各有一条断点，
  /// 键必须带歌单，否则会互相顶掉节流窗口。
  String _bpKeyOf(Song s) => '$_syncPlaylistUuid|${s.source}|${s.sourceRef}';

  /// 上次入队（或恢复/采用）的断点位置：`occurred_at` 语义=「最后操作时间」，
  /// 暂停态原样补写（生命周期/退出落盘）不刷新时钟不重推（[-1]=从未上报）。
  int _lastBpPosMs = -1;

  /// 上次入队（或恢复/采用）的本轮实播秒数：位置没前进但本轮增长时仍要上报。
  int _lastBpRoundSec = -1;

  /// 断点跳过原因去重（诊断日志）：同因连续出现只打一条，
  /// 原因变化或成功入队即重置（本方法约每 10s 被调一次，逐次打会刷屏）。
  final LogThrottle _bpSkipLog = LogThrottle(sameReasonOnly: true);

  // ---------- 协议 v2：head/history 分离 ----------

  /// 服务端是否已声明支持 v2。首轮响应前保持 false（走旧协议保护）；
  /// 收到 `breakpoint_protocol>=2` 后切到 v2。v2 事件仍携带全部旧字段，
  /// 因此升级过程中旧服务端也能按旧协议消费。
  bool _breakpointV2 = false;

  /// 当前播放会话 id：play_track 换新，pause/resume/seek/progress 复用。
  String? _v2SessionId;

  /// 本机已发出、尚未确认的 head 操作 id（防远端旧 head 抢先应用）。
  String? _pendingHeadOpId;

  /// 已应用的 head/history 版本；v2 快照只在版本更高时套用。
  int _appliedHeadRev = 0;
  int _appliedHistoryRev = 0;

  /// 上面这组 v2 内存状态（已应用版本 + pending head + 会话）所属的歌单。
  ///
  /// revision 按歌单各自递增，内存只保存「当前歌单」的一份；切换歌单时必须
  /// 同步改这里并从库重装（见 [_bindV2State]）。否则会拿上一个歌单的版本去
  /// 比较：从高版本歌单切到低版本歌单后，远端断点因 `headRev > appliedHeadRev`
  /// 恒不成立而被永久跳过（版本号还会经 MAX upsert 写进库，重启也不恢复）。
  String? _v2StatePlaylistUuid;

  String? _v2ServerEpoch;

  /// 协议 v2 能力切换（SyncEngine 收到服务端声明后调用）。
  ///
  /// [serverEpoch] 变化意味着服务端 revision 空间重建：清本地已应用版本，
  /// 让首轮快照重新落地；本机断点/镜像内容保留。
  Future<void> setBreakpointProtocolV2(bool v2, {String? serverEpoch}) async {
    if (_breakpointV2 != v2) {
      _breakpointV2 = v2;
      perfLog('bp.protocol', v2 ? 'v2' : 'legacy');
    }
    if (serverEpoch != null && serverEpoch.isNotEmpty) {
      final idx = _index;
      // 启动顺序可能是「网络先回、本机断点后恢复」：内存还没有 epoch 时，
      // 用本地已记录过的 epoch 判断是否变化。
      final previous = _v2ServerEpoch ?? idx?.breakpointStoredServerEpoch();
      final changed = previous != null && previous != serverEpoch;
      _v2ServerEpoch = serverEpoch;
      if (changed) {
        _appliedHeadRev = 0;
        _appliedHistoryRev = 0;
        _pendingHeadOpId = null;
        if (idx != null) {
          // 必须等重置完成再让调用方落快照，否则旧的高 rev 会把新快照拒掉。
          await idx.resetBreakpointSyncRevs(serverEpoch);
        }
        // 库里的状态行已全清：内存绑定同步作废，下次使用时按当前歌单重装。
        _v2StatePlaylistUuid = null;
        perfLog('bp.epoch', 'server epoch changed -> reset revisions');
      }
    }
  }

  bool get breakpointProtocolV2 => _breakpointV2;

  /// F1 启动收敛闸门：进程启动恢复出本机断点后、首个 [applyNewerMirrorIfAny]
  /// 跑完（或兜底超时）前，断点一律不入队——本机恢复态可能已被远端更新，
  /// 此时用 now 盖上 occurred_at 推上去正是「旧数据覆盖新数据」的毒源
  /// （服务端 LWW 按时间戳收下它），随后本机又把自己的回声拉回来（回退旧曲
  /// 的完整回路）。默认已开：无恢复路径（未开断点续播/测试）不受影响。
  bool _bootConverged = true;
  Timer? _bootGateTimer;

  /// 闸门关闭期间被挡下的「暂停/停止强制断点」：开闸后补跑一次。
  bool _bootForcedPending = false;

  /// 播放时懒补全元数据：正在补全的歌（sourceKey|sourceRef）去重集合。
  final Set<String> _enriching = {};

  /// 切歌令牌（P0 连按 guard）：每次 [_play] 递增，过期者静默丢弃。
  int _playToken = 0;

  /// 正在装载的音源令牌（[_playDirect] 执行期间非空）：播放错误/完成事件
  /// 到达时若仍在装载，说明是旧音源的迟到事件，不得再触发恢复或推进——
  /// 否则两次装载并发，旧缓存文件可能在最后落地，出现「UI 新歌、声音旧歌」。
  int? _loadingToken;

  /// 用户切歌（[next]/[prev]）单飞：正在推进时再收到请求只记一次待办，
  /// 当前这次收尾后再推进一格。连按快捷键（Windows 全局热键未带
  /// MOD_NOREPEAT，按住会以 ~30 次/秒投递）不会在共享播放器上叠发
  /// `setUrl`——just_audio 不会中断并发 load，桌面 media_kit 适配层的
  /// `_mediaOpened`/`_loadCompleter` 是跨 load 共享字段，旧曲的迟到事件
  /// 会把新曲的装载提前判成功，最终表现为「界面切了、声音还在旧曲」。
  Future<void>? _switchInFlight;
  Future<void> Function()? _pendingSwitch;

  /// 关联 audio_service 通知栏处理器（settings.md §3.6）：状态变化时回推媒体信息。
  void attachAudioHandler(SelfMusicAudioHandler handler) {
    _audioHandler = handler;
    handler.attach(this);
  }

  /// 与 [main] 中可选的 audio_service 处理器接线（未启用通知栏控制时为空）。
  void attachAudioHandlerIfAny(SelfMusicAudioHandler? handler) {
    if (handler != null) attachAudioHandler(handler);
  }

  /// 鸿蒙 AVSession 桥的回推挂钩（ohos_media_session.dart）：状态变化时与
  /// audio_handler 一起被 [_syncSystemMedia] 调用（非鸿蒙/开关关闭时为空）。
  void Function({bool force})? _systemMediaSync;

  void attachSystemMediaSync(void Function({bool force})? sync) {
    _systemMediaSync = sync;
  }

  // ---------- 多设备播控入口门与时间线钩子 ----------
  //
  // 播放器内部不实现任何遥控逻辑，只暴露两个钩子：
  // - 入口门把本机公开方法（toggle/next/seek/playQueue...）交给统一调度器；
  // - 齐播时间线钩子在自然播完/装载失败时压住本地自动切歌。
  PlaybackIngressGate? _ingressGate;
  static final Object _ingressBypassZoneKey = Object();

  /// 绕过标记放在 Zone 上：执行器 await 装载期间，本机用户的新点击仍会
  /// 进入入口门/夺回流程，不会被别的异步链误放行。
  bool get _isIngressBypassed => Zone.current[_ingressBypassZoneKey] == true;

  void attachIngressGate(PlaybackIngressGate? gate) {
    _ingressGate = gate;
  }

  /// 仅供统一执行器/本机夺回后的真实执行使用：绕过入口门直接调用底层方法。
  Future<T> runWithoutIngress<T>(Future<T> Function() body) {
    return runZoned(body, zoneValues: {_ingressBypassZoneKey: true});
  }

  /// 系统媒体会话在控制端遥控/齐播时暂停本地同步；由播控代理注入。
  bool Function()? _systemMediaSuppressed;
  void Function(bool suppressed)? _systemMediaSuppressionSink;
  void attachSystemMediaSuppressed(bool Function()? fn) {
    _systemMediaSuppressed = fn;
  }

  /// 平台系统媒体桥（如鸿蒙 AVSession）的抑制/恢复回调。
  void attachSystemMediaSuppressionSink(void Function(bool)? fn) {
    _systemMediaSuppressionSink = fn;
  }

  /// [force]：跳过两端 handler 的去重，强制重推当前曲 mediaItem 元数据。
  /// 用于「同路径封面被原地重写」——artUri/路径字符串不变，去重Layer看不出来。
  void _syncSystemMedia({bool force = false}) {
    if (_systemMediaSuppressed?.call() == true) return;
    _audioHandler?.sync(force: force);
    _systemMediaSync?.call(force: force);
  }

  /// 控制端进入/退出遥控时主动刷新一次系统媒体会话：遥控/齐播时清空通知栏
  /// 与媒体按钮（避免误控本地播放器）；退出后恢复真实本地状态。
  void resyncSystemMediaAfterControlModeChange() {
    final suppressed = _systemMediaSuppressed?.call() == true;
    _audioHandler?.setSuppressedForControl(suppressed);
    _systemMediaSuppressionSink?.call(suppressed);
    if (!suppressed) {
      // _syncSystemMedia 内部已同时调用 audioHandler.sync 与 systemMediaSync；
      // 不能再次显式调用，否则鸿蒙桥/通知栏会收到重复的 force 推送。
      _syncSystemMedia(force: true);
    }
  }

  /// 影响媒体文案的设置变更后调用（如简繁显示）：立即回推通知栏/鸿蒙播控卡，
  /// 不必等下一次播放状态变化。
  void refreshSystemMedia() => _syncSystemMedia();

  PlayMode _mode = PlayMode.sequence;
  DateTime? _lastStateSave;
  bool _restored = false;

  /// 断点落库周期（真机取证 2026-10-15）：旧值 2s 太密——每次都要
  /// `jsonEncode` 整个队列并重写 `play_state` 整行（队列 1207 首时实测
  /// 序列化 28~61ms + 当时 ohos 内联写库 9~24ms，均在 UI 线程），表现为
  /// 每两秒一次的掉帧。写层现已默认后台隔离，但队列序列化仍在 UI；故保留
  /// 10s 周期。暂停/切歌/退后台/退出仍强制落库（见 [_saveForcedAndPoke]
  /// 与 [onPause] 链路），崩溃最多丢 10s 位置。
  static const Duration _stateSaveInterval = Duration(seconds: 10);

  /// 上次落库的曲目身份：切歌立即落一次（不等 [_stateSaveInterval]），
  /// 避免崩溃后回到上一首。
  String? _lastSavedSongKey;

  /// 队列 JSON 缓存（含缓存键）。
  ///
  /// 键取 `Object.hashAll(_queue)`：`Song` 字段全 `final` 且无自定义
  /// `hashCode`/`==`，即对象身份哈希——队列内任何元素替换（元数据回填
  /// `refreshSongMeta` 就是整对象替换）、增删、重排都会改哈希；代价仅 O(n)
  /// 次指针读取（1207 首约数十微秒），远低于重编码的 28~61ms。
  Object? _queueJsonKey;
  String? _queueJsonCache;

  /// 取队列 JSON（队列未变化则复用缓存，避免每 2s 周期性重编码大队列）。
  String _encodedQueue() {
    final key = Object.hashAll(_queue);
    final cached = _queueJsonCache;
    if (cached != null && key == _queueJsonKey) return cached;
    final encoded = jsonEncode(_queue.map((s) => s.toJson()).toList());
    _queueJsonKey = key;
    _queueJsonCache = encoded;
    return encoded;
  }

  /// 用户在启动恢复后是否主动接管过播放（播放/暂停/切歌/seek/改队列）：
  /// 首轮同步晚到的远端断点此时不再回切，避免打断用户操作。
  bool _userTookOver = false;

  /// 当前会话所依据的断点时间（本机恢复或远端镜像 adopted 时的 `updated_at`）。
  ///
  /// 与 `play_state.updated_at` **分离**：后者每次 `_saveState`（含 `_play` 起播、
  /// 周期节流写入）都会被刷新为客户端 `now`，不能用作「远端断点是否更新」的基准
  /// （否则启动恢复 `_play` 覆盖本地时间后，远端镜像恒判更旧，跨设备续播永不生效）。
  DateTime? _breakpointBaselineAt;

  /// 已收到 merged 回执、但本机运行时未采用的歌单：禁止
  /// [applyNewerMirrorIfAny] 自动切过去（回执只补历史，不 seek/不打断）。
  /// 用户显式打开该歌单时解除；重启后该集合为空，启动恢复仍可正常套用。
  final Set<String> _suppressAutoMirror = <String>{};

  /// 启动恢复的飞行中 Future：远端断点套用前先等它收尾。恢复的同步前缀已经在
  /// 首帧前完成，但音频装载/seek 的异步尾在跑；两者并发会双重装载、状态抖动
  /// （main.dart 的「先恢复、后拉取、再补切」约束）。
  Future<void>? _restoreFuture;

  /// 桌面启动预载的飞行中 Future（首帧后启动，不阻塞 [_restoreFuture]；
  /// 镜像套用前先等它收尾）。
  Future<void>? _restorePreloadFuture;

  /// SMB/SFTP 的 MediaProxy 控制端（独立 isolate 回环 HTTP）；懒启动。
  MediaProxyClient? _mediaProxyClient;

  /// 启动恢复期间用户连点播放/暂停的待应用目标态。
  ///
  /// 非 null 时表示恢复尚未收尾：true=恢复完播放，false=恢复完保持暂停。
  /// 连点只翻转这里，恢复尾统一执行一次，避免多次 `play()`/淡入叠加；
  /// [playing] 在等待期直接返回它，按钮目标态仍能即时响应。
  bool? _restoreResumeTarget;

  /// 等启动恢复收尾后统一应用待办目标态的 single-flight。
  Future<void>? _restoreResumeFuture;

  /// 断点套用 single-flight：恢复/套用进行中再触发只记一次待办，结束后用最新
  /// 镜像补跑一次，避免并发 `_play` 与多页 pull 期间的连续换曲（冷启动卡顿根因）。
  bool _applyingMirror = false;
  bool _mirrorApplyQueued = false;
  bool _mirrorApplyViaSync = false;

  /// 启动恢复的同步前缀（Root.initState 的 build 期内）抑制通知：此时
  /// markNeedsBuild 会被 framework 断言 "setState during build"。同步前缀由
  /// 首个 await 结束，微任务里解除；首帧直接读同步前缀已置好的状态，不依赖通知。
  bool _suppressSyncNotify = false;

  /// 断点恢复的乐观位置（毫秒）：`_restoreLocal/_restoreFromMirror` 在装载音频前
  /// 的同步前缀即设置，供首帧进度显示；真实 `seek` 完成后（或用户接管/失败）
  /// 清空。[position] 在非空**且归属仍是当前曲**时优先返回它，音频尚未装载
  /// 即有正确进度；中途切到别的歌自动失效（见 [_restorePositionKey]）。
  int? _restorePositionMs;

  /// 乐观位置归属的歌曲（`sourceKey\0sourceRef`，与 [_completedKey] 同口径）：
  /// 用户在恢复装载完成前切歌时，[position] 不再返回旧曲的乐观值。
  String? _restorePositionKey;

  bool _deferredRestoreLoad = false;
  String? _deferredRestoreKey;

  bool get _hasDeferredRestore =>
      _deferredRestoreLoad &&
      _current != null &&
      _deferredRestoreKey == _positionKeyOf(_current!) &&
      _restorePositionMs != null;

  void _deferRestoreLoad(Song s, int posMs) {
    _deferredRestoreLoad = true;
    _deferredRestoreKey = _positionKeyOf(s);
    _restorePositionMs = posMs;
    _restorePositionKey = _deferredRestoreKey;
  }

  /// 恢复装载完成/接管/失败时收口乐观位置。
  void _clearRestorePosition() {
    _restorePositionMs = null;
    _restorePositionKey = null;
    _deferredRestoreLoad = false;
    _deferredRestoreKey = null;
  }

  /// 测试用：覆盖启动预载判定（null = 按平台/源类型自动判定）。
  @visibleForTesting
  static bool? debugForceRestorePreload;

  /// 测试用：跳过「首帧后再启动桌面预载」的等待（测试环境无真实帧）。
  @visibleForTesting
  static bool debugRunRestorePreloadImmediately = false;

  static bool get _isDesktop =>
      !kIsWeb && (Platform.isWindows || Platform.isLinux);

  /// 冷启动恢复是否可以预载媒体。
  ///
  /// 移动端保持历史行为：全源预载。
  /// 桌面只预载「播放器能原生打开」的源：直连 URL/本地文件、本地原文件缓存、
  /// 已缓存的转码变体、以及后端代理/转码 HTTP（mpv 原生请求头）。SMB/SFTP
  /// 最终只能落到 StreamAudioSource/Dart 回环代理的，返回 false 继续延迟。
  Future<bool> _canPreloadRestore(Song s, MusicSource? src) async {
    final forced = debugForceRestorePreload;
    if (forced != null) return forced;
    if (kIsWeb || src == null) return false;
    if (!_isDesktop) return true;
    if (src.directStream(s) != null) return true;

    try {
      final cached = await src.cachedFilePath(s);
      if (cached != null && await File(cached).exists()) return true;
    } catch (_) {}

    // MediaProxy 可用时，SMB/SFTP 原始流也能安全预载（字节在代理 isolate）。
    if (kMediaProxyEnabled) {
      try {
        if (_mediaProxyConfigFor(src, s) != null) return true;
      } catch (_) {}
    }

    // 转码开时：变体缓存是本地的；没有变体则 _loadRouteCandidatesOnce 会先试后端 HTTP，
    // 失败也只会走到 preloadOnly 的安全中止，不会回落 Dart 字节流。
    if (!await _transcodeUsableFor(src)) return false;
    try {
      final variant = await _resolveTranscodeCache?.call(src, s);
      if (variant != null && await File(variant).exists()) return true;
    } catch (_) {}
    return true;
  }

  /// 只有真实的 SMB/SFTP 源走 MediaProxy；其它源保持原路径。
  Map<String, Object?>? _mediaProxyConfigFor(MusicSource src, Song s) {
    if (src is MediaProxySource) {
      final cfg = (src as MediaProxySource).mediaProxyConfigFor(s);
      if (cfg == null) return null;
      return {
        ...cfg,
        'songKey': songKeyOf(s.sourceKey, s.sourceRef),
      };
    }
    return null;
  }

  /// 启动 MediaProxy 并拿 loopback URL；瞬时失败重启 isolate 重试一次。
  /// [permanent] 为 true 表示源侧永久不可用（文件不存在/鉴权失败），调用方
  /// 不得再回退 DirectAudioSource 或退避重试。
  Future<({Uri? url, bool permanent, String? error})> _startMediaProxy(
      Map<String, Object?> cfg, Song s, bool Function() alive) async {
    final client = _mediaProxyClient ??= MediaProxyClient();
    final base = s.sourceRef
        .split('/')
        .lastWhere((e) => e.isNotEmpty, orElse: () => 'audio.bin');
    var res = await client.start(cfg, basename: base);
    if (res.url == null && !res.permanent) {
      // 旧 token 已被新切歌/退出接管时不要再重启共享 isolate——
      // 新 token 的 stop/start 已经在队列里，乱停会误杀新 session。
      if (!alive() || _shuttingDown || _disposed) {
        return (url: null, permanent: false, error: res.error);
      }
      perfLog(
          'mediaProxy.retry', 'kind=${cfg['kind']} key=${cfg['sourceKey']}');
      await client.restart();
      if (!alive() || _shuttingDown || _disposed) {
        return (url: null, permanent: false, error: res.error);
      }
      res = await client.start(cfg, basename: base);
    }
    if (res.url != null && (!alive() || _shuttingDown || _disposed)) {
      return (url: null, permanent: false, error: '启动后已被更新的切歌接管');
    }
    return (url: res.url, permanent: res.permanent, error: res.error);
  }

  /// 后端代理/转码链路是否可用：实际媒体地址是 HTTP，走 mpv 原生请求头。
  Future<bool> _transcodeUsableFor(MusicSource src) async {
    final settings = _appSettings;
    final api = _transcodeApi;
    return settings != null &&
        api != null &&
        shouldUseTranscode(
          enabled: await settings.resolveTranscodeEnabled(),
          apiBaseUrl: (api.baseUrl as String?) ?? '',
          src: src,
        );
  }

  /// 暂停态预载当前恢复曲到断点：成功后续上真实位置，失败静默保留乐观断点
  /// （用户点播放时按正常链路重试并提示）。
  Future<void> _preloadRestored(Song s, int posMs) async {
    if (_shuttingDown || _disposed) return;
    final src = _curSource;
    if (!await _canPreloadRestore(s, src)) {
      perfLog('restorePreload skip', 'ref=${s.sourceRef} kind=${src?.kind}');
      unawaited(_loadLyrics(s, src));
      return;
    }
    final before = _current;
    if (before == null || !_same(before, s)) return;
    final ok = await _play(
      s,
      source: src,
      play: false,
      fromPlaylist: false,
      emitBreakpoint: false,
      silentErrorToast: true,
      // 桌面禁止回落到 just_audio 的 Dart 字节流：缓存索引脏了或后端转码
      // 失败时，宁可预载失败保持延迟，也不能重新引入 UI 卡死。
      preloadOnly: _isDesktop,
      startAt: Duration(milliseconds: posMs),
    );
    final cur = _current;
    if (cur == null || !_same(cur, s)) return;
    if (!ok) {
      // 预载失败：_play 的 catch 已重新置回延迟装载态，这里只补歌词。
      perfLog('restorePreload failed', 'ref=${s.sourceRef} pos=$posMs');
      unawaited(_loadLyrics(s, _curSource));
      return;
    }
    _lastBpPosMs = position.inMilliseconds;
    perfLog('restorePreload done',
        'ref=${s.sourceRef} pos=${position.inMilliseconds}ms');
  }

  /// 桌面启动预载：首帧后再开始，且不阻塞 restoreFuture（后端 HTTP 预载在
  /// 坏网下可能等超时，不能拖住首轮同步）。[applyNewerMirrorIfAny] 会等它收尾。
  void _scheduleRestorePreload(Song s, int posMs) {
    final f = _afterFirstFrame().then((_) async {
      if (_shuttingDown || _disposed) return;
      // 等待首帧期间用户已接管（播放/切歌/seek）：让用户操作优先，不能再补
      // 一次预载把用户的 _play 令牌顶掉。
      if (_userTookOver ||
          _loadingToken != null ||
          _restoreResumeTarget != null) {
        perfLog('restorePreload abandon', 'userTookOver=$_userTookOver');
        return;
      }
      final cur = _current;
      if (cur == null || !_same(cur, s)) return;
      await _preloadRestored(s, posMs);
    }).catchError((Object e) {
      debugPrint('[play] 启动预载异常（忽略）: $e');
    });
    _restorePreloadFuture = f;
    unawaited(f.whenComplete(() {
      if (identical(_restorePreloadFuture, f)) _restorePreloadFuture = null;
    }));
  }

  Future<void> _afterFirstFrame() async {
    if (debugRunRestorePreloadImmediately) return;
    try {
      final waits = <Future<void>>[
        WidgetsBinding.instance.waitUntilFirstFrameRasterized,
      ];
      // 测试/调试环境可能永远没有帧：加短兜底，避免镜像套用永久等待。
      // release 严格等首帧完成后再启动预载。
      if (kDebugMode) {
        waits.add(Future<void>.delayed(const Duration(milliseconds: 250)));
      }
      await Future.any<void>(waits);
    } catch (_) {}
  }

  /// 等排队/进行中的启动预载收尾（镜像套用前避免并发装载）。
  Future<void> _awaitRestorePreload() async {
    while (true) {
      final f = _restorePreloadFuture;
      if (f == null) return;
      await f;
      if (identical(f, _restorePreloadFuture)) return;
    }
  }

  @visibleForTesting
  Future<void> debugAwaitRestorePreload() => _awaitRestorePreload();

  /// 退出/释放时用于落库的位置：延迟装载态优先乐观断点，绝不为了取值构造播放器。
  Duration get _positionForPersist {
    final r = _restorePositionMs;
    final c = _current;
    if (r != null && c != null && _restorePositionKey == _positionKeyOf(c)) {
      return Duration(milliseconds: r);
    }
    final p = _player;
    // 播放器停在 idle（装载失败/网络挂起）时 position 恒为 0，会覆盖已有断点：
    // 回退到最后已知位置，退出后仍能接回原处。
    if (p != null && p.position > Duration.zero) return p.position;
    if (_lastKnownPos > Duration.zero) return _lastKnownPos;
    return p?.position ?? Duration.zero;
  }

  /// 音量梯度引擎：16ms 周期单定时器（淡入/淡出共用一条梯度，cancel 即打断）。
  Timer? _fadeTimer;

  /// 应用内音量（0~100）：独立于系统音量的软件增益。初始值在
  /// [attachAppSettings] 时从设置同步，默认 100（与系统音量一致）。
  int _appVolume = 100;

  /// 最近一次非零音量：静音切换恢复用（内存记忆，不落库）。
  int _lastNonZeroVolume = 100;

  /// pending-pause 意图位：true = 已请求暂停、实际 pause() 尚未执行（淡出进行中）。
  /// 对外经 [playing] getter 表达为目标态「已暂停」；provider 内部对**实际**播放
  /// 状态的判断（睡眠定时/断点保存/切歌复位/toggle 分支等）一律直引
  /// `player.playing`，不经此位。
  bool _fadingPause = false;

  /// 挂起中的 [_fadeOutThenPause] 的收口器：实际暂停完成**或渐变被取消**
  /// （切歌/停止/重建/反向打断）时 complete，保证 await 方不悬挂。
  Completer<void>? _fadeOutCompleter;

  /// 均衡器服务（跟播放器实例同生命周期；设置变化不再重建播放器）。
  EqualizerService? _equalizer;

  /// 平台能力/回退状态，供设置页展示。稳定实例，播放器重建时只更新值。
  final ValueNotifier<EqualizerCapabilities?> equalizerCapabilities =
      ValueNotifier(null);

  // ---------- 睡眠定时（播放页「睡眠」） ----------

  Timer? _sleepTick;
  SleepTimerKind? _sleepKind;
  DateTime? _sleepUntil; // 指定时间：目标时刻（可含次日）
  DateTime? _sleepDeadline; // 指定时长：倒计时截止时刻
  int _sleepCountLeft = 0; // 指定曲数：剩余曲目数
  bool _sleepPlayThrough = false; // 播放完最后的曲目（到点不中断当前曲）
  bool _sleepPendingStop = false; // play-through 已触发，等当前曲放完暂停
  bool _sleepExitApp = false; // 到时退出软件（落盘断点后结束进程，不驻留后台）

  bool get sleepTimerActive => _sleepKind != null;

  SleepTimerKind? get sleepMode => _sleepKind;

  /// 指定时间模式下目标时刻（null 表示未设置）。
  DateTime? get sleepUntilTime => _sleepUntil;

  /// 指定曲数模式下剩余曲数。
  int get sleepCountLeft => _sleepCountLeft;

  /// 是否「播放完最后的曲目」。
  bool get sleepPlayThrough => _sleepPlayThrough;

  /// 是否「播放结束退出软件」。
  bool get sleepExitApp => _sleepExitApp;

  /// 倒计时剩余分钟（指定时长模式，随秒跳变取整）。
  int get sleepMinutes {
    if (_sleepKind == SleepTimerKind.duration && _sleepDeadline != null) {
      final rem = _sleepDeadline!.difference(DateTime.now()).inMilliseconds;
      return rem <= 0 ? 0 : (rem / 60000).ceil();
    }
    return 0;
  }

  /// 当前定时的可读摘要（用于按钮 tooltip / 弹窗标识）。
  String? get sleepSummaryText {
    final exitAppSuffix = _sleepExitApp ? '，到时退出软件' : '';
    return switch (_sleepKind) {
      SleepTimerKind.time => _sleepUntil == null
          ? null
          : '到 ${_fmtTime(_sleepUntil!)} 停止'
              '${_sleepPlayThrough ? '（播完当前曲）' : ''}$exitAppSuffix',
      SleepTimerKind.duration => '$sleepMinutes 分钟后停止'
          '${_sleepPlayThrough ? '（播完当前曲）' : ''}$exitAppSuffix',
      SleepTimerKind.count => '播放 $_sleepCountLeft 首后停止'
          '${_sleepPlayThrough ? '（播完当前曲）' : ''}$exitAppSuffix',
      SleepTimerKind.endOfList => '列表结尾停止$exitAppSuffix',
      null => null,
    };
  }

  static String _fmtTime(DateTime t) => formatClockTime(t);

  /// 指定时间：到 [target] 时刻停止（早于当前时间视为次日）。
  void setSleepTime(DateTime target,
      {bool playThrough = false, bool exitApp = false}) {
    var when = target;
    if (!when.isAfter(DateTime.now())) when = when.add(const Duration(days: 1));
    _setSleepStart();
    _sleepKind = SleepTimerKind.time;
    _sleepUntil = when;
    _sleepPlayThrough = playThrough;
    _sleepExitApp = exitApp;
    _startSleepTick();
    notifyListeners();
  }

  /// 指定时长：倒计时 [duration] 后停止。
  void setSleepDuration(Duration duration,
      {bool playThrough = false, bool exitApp = false}) {
    if (duration.inSeconds <= 0) {
      cancelSleepTimer();
      return;
    }
    _setSleepStart();
    _sleepKind = SleepTimerKind.duration;
    _sleepDeadline = DateTime.now().add(duration);
    _sleepPlayThrough = playThrough;
    _sleepExitApp = exitApp;
    _startSleepTick();
    notifyListeners();
  }

  /// 指定曲数：再播放 [count] 首后停止。
  void setSleepCount(int count,
      {bool playThrough = false, bool exitApp = false}) {
    _setSleepStart();
    _sleepKind = SleepTimerKind.count;
    _sleepCountLeft = count > 0 ? count : 0;
    _sleepPlayThrough = playThrough;
    _sleepExitApp = exitApp;
    notifyListeners();
  }

  /// 列表结尾：播完队列最后一首即停止（天然播完）。
  void setSleepEndOfList({bool exitApp = false}) {
    _setSleepStart();
    _sleepKind = SleepTimerKind.endOfList;
    _sleepPlayThrough = true;
    _sleepExitApp = exitApp;
    notifyListeners();
  }

  void cancelSleepTimer() {
    _clearSleep();
    notifyListeners();
  }

  void _setSleepStart() {
    _sleepTick?.cancel();
    _sleepPendingStop = false;
    _sleepUntil = null;
    _sleepDeadline = null;
    _sleepCountLeft = 0;
    _sleepExitApp = false;
  }

  void _clearSleep() {
    _sleepTick?.cancel();
    _sleepTick = null;
    _sleepKind = null;
    _sleepUntil = null;
    _sleepDeadline = null;
    _sleepCountLeft = 0;
    _sleepPlayThrough = false;
    _sleepPendingStop = false;
    _sleepExitApp = false;
  }

  /// 时间/时长模式：每秒检查到期；时长模式剩余分钟变化时刷新 UI。
  void _startSleepTick() {
    _sleepTick?.cancel();
    var shown = sleepMinutes;
    _sleepTick = Timer.periodic(const Duration(seconds: 1), (t) {
      if (_sleepPendingStop) {
        t.cancel();
        return;
      }
      final kind = _sleepKind;
      if (kind == SleepTimerKind.time) {
        final until = _sleepUntil;
        if (until != null && !DateTime.now().isBefore(until)) {
          t.cancel();
          unawaited(_stopForSleep(atBoundary: false));
        }
      } else if (kind == SleepTimerKind.duration) {
        final dl = _sleepDeadline;
        if (dl != null && !DateTime.now().isBefore(dl)) {
          t.cancel();
          unawaited(_stopForSleep(atBoundary: false));
        } else {
          final m = sleepMinutes;
          if (m != shown) {
            shown = m;
            notifyListeners();
          }
        }
      }
    });
  }

  /// 到期执行：play-through 时等当前曲放完；否则立即停止（按开关退出/暂停）。
  Future<void> _stopForSleep({required bool atBoundary}) async {
    final gate = _ingressGate;
    if (gate != null && gate.groupTimelineOwnsQueue) {
      // 睡眠定时不参与齐播时间线（不能只暂停某一台导致漂移）。
      _clearSleep();
      notifyListeners();
      return;
    }
    if (player.playing &&
        _sleepPlayThrough &&
        !atBoundary &&
        !_sleepPendingStop) {
      _sleepPendingStop = true;
      _sleepTick?.cancel();
      notifyListeners();
      return;
    }
    _sleepStop();
  }

  /// 睡眠定时最终收口：先读退出开关再清定时（清空会复位该位）。
  /// [advance] 为 true 表示停止恰好落在曲末：按当前播放模式预切到下一首并暂停
  /// （无下一首则原地暂停）；否则在当前进度原地暂停。
  /// 「播放结束退出软件」为开则先落库断点再退进程。
  void _sleepStop({bool advance = false}) {
    final exitApp = _sleepExitApp;
    _clearSleep();
    if (exitApp) {
      unawaited(advance ? _advancePausedThenQuit() : _quitAfterSleep());
    } else if (advance) {
      unawaited(_advancePausedForSleep());
    } else {
      unawaited(_pauseNowForSleep());
    }
  }

  /// 「播放结束退出软件」：先走正常停机（落库断点/停播放器），再走退出
  /// 收口（鸿蒙侧销毁播控卡/停长时任务，见 app_background）后退进程。
  Future<void> _quitAfterSleep() async {
    await shutdown();
    await exitAppGracefully();
  }

  Future<void> _pauseNowForSleep() async {
    if (player.playing) await _fadeOutThenPause();
    notifyListeners();
    _syncSystemMedia();
  }

  /// 曲末预切：装载下一首后立即暂停（位置 0，不发声）。
  /// 无下一首时 [_advance] 自行走 [_finishQueue] 原地暂停；坏歌仍按自动链路
  /// 跳过（透传 play=false，跳歌同样不发声）。
  Future<void> _advancePausedForSleep() async {
    await _advance(play: false, autoAdvanceOnFailure: true);
    notifyListeners();
    _syncSystemMedia();
  }

  /// 曲末预切后退软件：断点落在下一首 0 处，再走正常停机，最后经退出
  /// 收口（鸿蒙侧销毁播控卡/停长时任务）退进程。
  Future<void> _advancePausedThenQuit() async {
    await _advance(play: false, autoAdvanceOnFailure: true);
    await shutdown();
    await exitAppGracefully();
  }

  /// 曲目自然播放结束时被调用：返回 true 表示由睡眠定时接管（不再自动切歌）。
  bool _handleTrackCompletedSleep() {
    if (_sleepPendingStop) {
      _sleepStop(advance: true);
      return true;
    }
    final kind = _sleepKind;
    if (kind == SleepTimerKind.count) {
      if (_sleepCountLeft > 0) _sleepCountLeft--;
      if (_sleepCountLeft <= 0) {
        _sleepStop(advance: true);
        return true;
      }
      notifyListeners();
      return false;
    }
    if (kind == SleepTimerKind.endOfList &&
        _idx == _queue.length - 1 &&
        _current != null) {
      // 列表结尾：语义即「播到列表末尾停」，没有下一首，原地暂停。
      _sleepStop();
      return true;
    }
    return false;
  }

  /// 播放器延迟到首次使用才构造（见 [player]），构造后把物理会话所有权
  /// 交给播放运行时。
  PlayerProvider({Random? rng})
      : _rng = rng ?? Random(DateTime.now().microsecondsSinceEpoch) {
    _runtime = PlaybackRuntime(PlaybackRuntimeHooks(
      buildPlayer: ({required bool standby}) => _buildPlayer(standby: standby),
      onActiveState: _onActivePlayerState,
      onActivePosition: _onActivePosition,
      onActivePlaybackEvent: _onActivePlaybackEvent,
      onActiveError: (session, e) => _onPlaybackError(e),
      onStandbyState: _onStandbyPlayerState,
      onStandbyProgress: _onStandbyProgress,
      onStandbyPlaybackEvent: _onStandbyPlaybackEvent,
      onStandbyError: _onStandbyError,
      onStageState: (stage, st) => _onPreparedStageState(stage, st),
      onStagePlaybackEvent: (stage, e) =>
          _onPreparedStagePlaybackEvent(stage, e),
      onStageError: _onPreparedStageError,
      onPlayStuck: _onRuntimePlayStuck,
    ));
    _runtime.updateLifecycleEpochs(_playbackEpoch, _playbackInstanceEpoch);
    if (!kIsWeb) WidgetsBinding.instance.addObserver(this);
  }

  /// 运行时起播看门狗触发：只协调恢复一次，随后由恢复链递增 epoch。
  void _onRuntimePlayStuck(
      PlaybackSession session, Duration anchor, int epoch) {
    if (_shuttingDown || _disposed) return;
    if (_playbackEpoch != epoch || !identical(_activeSession, session)) return;
    if (_syncSeekInFlight ||
        _controlSeekInFlight ||
        _recovery.inFlight ||
        _loadingToken != null) {
      return;
    }
    final cur = _current;
    if (cur == null) return;
    final at = anchor > Duration.zero ? anchor : _recoverAnchor(cur);
    debugPrint('[play] 起播看门狗：请求播放后原生未推进→协调恢复 '
        'pos=${at.inMilliseconds}ms epoch=$epoch');
    _sourceInvalid = true;
    unawaited(_handleFailure(
      song: cur,
      error: PlatformException(
        code: 'playStuck',
        message: '请求播放后原生迟迟未开始推进',
      ),
      at: at,
      allowSkip: !_startedManual,
      skipCheapSteps: true,
      notifyError: false,
    ));
  }

  /// 期望状态提交入口：控制层只描述“何时应处于何位置、是否播放、倍率”，
  /// 由运行时按状态机顺序执行并校验 epoch。返回本修订被协调处理完的 Future。
  Future<void> submitPlaybackDesired(PlaybackDesiredState desired) {
    _runtime.submitDesiredState(
      desired,
      seekSync: (target) async {
        final res = await seekForSync(target);
        return (
          confirmed: res.confirmed,
          elapsedMs: res.elapsedMs,
          epoch: res.epoch,
          timeout: res.status == SyncSeekStatus.timeout,
        );
      },
      applyRate: (rate) => setPlaybackRate(rate),
      startPlayback: () async {
        if (!playing) {
          await runWithoutIngress(() => toggle());
        }
      },
      pausePlayback: () async {
        if (playing) {
          await runWithoutIngress(() async {
            await _pauseSafe();
          });
        }
      },
      recoverStuck: (target) async {
        final cur = _current;
        if (cur == null || _recovery.inFlight) return;
        _sourceInvalid = true;
        await _handleFailure(
          song: cur,
          error: PlatformException(
            code: 'playStuck',
            message: '期望状态起播超时，原生未推进',
          ),
          at: target,
          allowSkip: !_startedManual,
          skipCheapSteps: true,
          notifyError: false,
        );
      },
    );
    return _runtime.waitForDesired(desired.revision);
  }

  /// 按用户设置构造播放器：音频焦点在构造时注入（settings.md §3.6），
  /// 设置变动时经 [applyAudioConfig] 重建；均衡器由 [EqualizerService]
  /// 挂在 audio session/播放器上，不再触发播放器重建。
  AudioPlayer _buildPlayer({bool standby = false}) {
    final s = _appSettings;
    final focus = s?.audioFocusEnabled ?? true;
    // 记录本次构造实际套用的配置：供 [_applyAudioConfigIfNeeded] 判断是否过期。
    if (!standby) _builtAudioFocus = focus;
    return AudioPlayer(
      // 音频焦点只在 play() 时激活；备用会话预热阶段只 setUrl/seek（保持
      // paused），不会抢焦点/出声，提升为活动会话后仍按正常配置响应焦点中断。
      handleInterruptions: focus,
      handleAudioSessionActivation: true,
      // 让各平台原生播放器自己发请求头，绕开 just_audio 的 Dart 回环代理。
      // 该代理用自己的 HttpClient，不认我们的「允许自签」开关，且会把整首
      // 音频逐块经 UI isolate 转发——桌面 mpv 启动预载高速灌缓冲时，这条
      // 代理正是 Windows 与移动端的平台差异点（e202168 因此改为延迟装载）。
      // 原生 Range/seek 也更稳。
      // Android=ExoPlayer setDefaultRequestProperties；鸿蒙=AVPlayer
      // setMediaSource(headers)；Windows/Linux=just_audio_media_kit 的
      // Media(httpHeaders) → mpv http-header-fields（Linux 已实测带鉴权头到达源）。
      // 自建字节流（SMB/SFTP 的 StreamAudioSource）仍由 just_audio 代理转发，
      // 不受本开关控制；启动预载会按源类型继续规避（见 [_preloadRestored]）。
      useProxyForRequestHeaders: !_nativeRequestHeadersSupported,
    );
  }

  /// 当前平台能否由原生播放器直接发送请求头（不经过 just_audio 的 Dart 代理）。
  /// 本仓库支持的全部平台（Android/鸿蒙/Windows/Linux）都支持。
  static bool get _nativeRequestHeadersSupported =>
      !kIsWeb &&
      (Platform.isAndroid || isOhos || Platform.isWindows || Platform.isLinux);

  /// 播放器已存在、但构造时读到的音频焦点与当前设置不一致时重建。
  /// 正常路径下 [player] 延迟构造已保证一致，这里兜住「设置晚于首次使用注入」
  /// 与热重排等边界；无当前曲目时只换实例，不打断播放。
  ///
  /// 均衡器不参与此判断：开关/频段由 [EqualizerService] 实时下发，不再
  /// 为了 EQ 重建播放器。
  void _applyAudioConfigIfNeeded() {
    if (_player == null || _shuttingDown) return;
    final s = _appSettings;
    if (s == null) return;
    final focus = s.audioFocusEnabled;
    if (focus == _builtAudioFocus) return;
    if (_current == null) {
      // 清理路径：取消渐变的同时收口挂起的淡出 Future（不暂停）+ 复位意图位。
      _cancelFadeAndComplete();
      _fadingPause = false;
      final old = _activeSession;
      _runtime.takeActive();
      _syncClock.clear();
      _notePlaybackInstanceInvalidated('audioConfigClear');
      unawaited(_disposeEqualizer());
      unawaited(_disposeSession(old));
      _buildAndWire();
      notifyListeners();
      return;
    }
    unawaited(applyAudioConfig());
  }

  void _onActivePlayerState(PlaybackSession session, PlayerState st) {
    final p = session.player;
    // 播放门控同步引擎：后台播放中仍同步，暂停/停止回落到前台门控。
    _onPlayingChanged?.call(st.playing);
    final playingChanged = st.playing != _lastPlayerStatePlaying;
    _lastPlayerStatePlaying = st.playing;
    if (st.playing) {
      _startNetworkFingerprintWatch();
      if (playingChanged) {
        // play() 是乐观状态：等下一拍真实原生位置推进后才允许同步控制下手。
        _resetNativePlaybackProgress(anchorMs: _lastPlatformPos.inMilliseconds);
      }
      if (!_runtime.nativeAdvancing &&
          st.processingState == ProcessingState.ready) {
        _armPlayStartWatchdog(session);
      } else if (st.processingState != ProcessingState.ready) {
        _cancelPlayStartWatchdog();
      }
    } else {
      _stopNetworkFingerprintWatch();
      _cancelSyncSeekRecovery();
      _resetNativePlaybackProgress();
    }
    // 暂停/停止：结清当前挂钟窗口（positionStream 停止跳动，不再有 tick）。
    if (!st.playing) {
      _handoverStartTimer?.cancel();
      _handoverStartTimer = null;
      _cancelPlayStartWatchdog();
      _disarmStallWatchdog();
      _resetRecoveryHealthyWindow();
      _lyricPositionStream?.cancelBoundary();
      unawaited(_playSecStop());
      // 鸿蒙焦点抢占的最终断点：正常用户暂停由 toggle/notifier 自己落，
      // 这里只收口焦点路径，避免在 _play 换曲时的“先 pause 再 load”
      // 用旧曲位置写新曲断点。
      if (_audioFocusSavePending) {
        _audioFocusSavePending = false;
        if (st.processingState == ProcessingState.ready) {
          _saveForcedAndPoke();
        }
      }
    } else {
      _armStallWatchdog();
      // 先静音再按播放不会产生音量变化事件：每次真正起播补判一次。
      if (playingChanged) {
        _playbackGuard?.onPlaybackStarted();
        // 恢复播放后按当前进度重排下一句的主动补发定时器。
        _lyricPositionStream?.refreshBoundary();
        // 远端曲目：实际起播且稳定 2s 后再补读元数据/歌词（暂停/缓冲阶段不跑）。
        final cur = _current;
        final src = _curSource;
        if (cur != null && _isRemoteSource(src)) {
          _schedulePostStartMediaWork(cur, src);
        }
      }
    }
    if (playingChanged && !_disposed) {
      // Android just_audio 因音频焦点自动 pause 时 playing 会变，但此前
      // 没有 notifyListeners，按钮图标/播放态文案滞留在“播放中”。
      notifyListeners();
      _syncSystemMedia();
    }
    if (!_syncSeekInFlight && identical(_activeSession, session)) {
      final clockPlaying =
          st.playing && st.processingState == ProcessingState.ready;
      if (_syncClock.anchored) {
        _syncClock.setPlaying(clockPlaying);
      } else if (st.processingState == ProcessingState.ready) {
        _syncClock.observeNative(
          p.position,
          playing: clockPlaying,
          rate: _playbackRate,
        );
      }
    }
    if (st.processingState != ProcessingState.completed) return;
    // 到点暂停会把 playing 置 false 并再发一次 completed：
    // 这种「已暂停」的完成事件不再处理，否则暂停后又被自动切歌。
    if (!st.playing) return;
    // 正在切换音源：旧音源的迟到 completed 不能当成本曲播完去推进下一首，
    // 否则会在新曲装载期间又起一次 _play，两次装载并发。
    if (_loadingToken != null) {
      debugPrint('[play] 装载中，忽略迟到的 completed');
      return;
    }
    final finished = _current;
    if (finished == null) return;
    // 同一首歌的 completed 事件兜底去重。
    final key = _positionKeyOf(finished);
    if (_completedKey == key) return;
    _completedKey = key;
    debugPrint('[play] 播放完成《${finished.title}》'
        'pos=${p.position.inMilliseconds}ms '
        'dur=${p.duration?.inMilliseconds ?? -1}ms mode=${_mode.name}');
    _emitWeight(finished);
    final gate = _ingressGate;
    // 齐播成员必须先交给协调器时间线处理，不能被本机睡眠定时/自动切歌接管。
    if (gate != null && !_isIngressBypassed && gate.groupTimelineOwnsQueue) {
      // 齐播成员：由协调器统一推进共享队列，本地绝不自行切歌。
      gate.onGroupTimelineTrackCompleted();
      return;
    }
    if (gate != null && !_isIngressBypassed && gate.remoteControlOwnsQueue) {
      // 被控目标：切歌由控制端按普通逻辑计算后下发，本地只上报完成。
      gate.onRemoteControlTrackCompleted();
      return;
    }
    if (_handleTrackCompletedSleep()) return;
    _advance(autoAdvanceOnFailure: true);
  }

  void _onActivePosition(PlaybackSession session, Duration pos) {
    final p = session.player;
    // 直播转码态：流内位置叠加服务端偏移才是绝对位置（断点/权重同口径）。
    final offsetMs = session.liveTranscode && session.transcodeStartSec > 0
        ? (session.transcodeStartSec * 1000).round()
        : 0;
    final abs = offsetMs > 0 ? pos + Duration(milliseconds: offsetMs) : pos;
    // 断网等待重开期间：原生可能已无感重连同一条转码流、位置回退到起点，
    // 这条回退的绝对位置不可信——不得覆盖断网落点或把断点写回 0。
    // 恢复时 [_onSyncNetworkRecovered] 会按续播点重开流并重新落库。
    final holdingOutage = _netOutageResumePos != null &&
        session.liveTranscode &&
        abs + const Duration(seconds: 1) < _netOutageResumePos!;
    if (holdingOutage) {
      if (p.playing) _armStallWatchdog();
      _playSecReconcile(playing: p.playing);
      return;
    }
    // 只在“确有音源”的态记录：装载失败会切到 idle 平台并上报 position=0，
    // 若照单全收会把最后真实位置清零，恢复/挂起就接不回原处。
    if (p.processingState == ProcessingState.ready ||
        p.processingState == ProcessingState.buffering) {
      // 恢复/重载期间的位置回退是重载噪声，不是真实进度：重载瞬间原生会先报
      // 0（新实例还没 seek），旧实现照单全收 → _lastKnownPos=0 → 断点被推成
      // 0ms（真机日志 07:05:54 `bp.enqueue pos=0ms`，服务端时间线被污染成
      // 204186 → 0 → 226400）。这里把「明显低于已确认位置」的值挡在门外。
      final recovering = _networkStale ||
          _recovery.freezesBreakpointWrites ||
          _waiting != null ||
          _pendingSeekTarget != null;
      final isRollback = _verifiedPos > Duration.zero &&
          abs + const Duration(seconds: 1) < _verifiedPos;
      if (!(recovering && isRollback)) {
        _lastKnownPos = abs;
        _verifiedPos = abs;
        _recovery.onProgress(abs);
        _noteRecoveryHealthyProgress(
          abs,
          playing: p.playing,
          state: p.processingState,
        );
      }
    }
    // 缓存/本地路由没有网络断流语义；是否布防由实际路由决定。
    if (p.playing) _armStallWatchdog();
    // 恢复期间的短暂位置不值得写进断点：等阶梯验证成功后再落；
    // 切网后旧实例在重建前的位置同样不落库（可能已回退/失真）。
    if (!_networkStale &&
        !_recovery.freezesBreakpointWrites &&
        _waiting == null) {
      _maybeSaveState(abs);
    }
    _playSecReconcile(playing: p.playing);
    if (_bufferProtected || _standbySession != null) {
      _tickBufferProtectionGuard();
    }
  }

  void _onActivePlaybackEvent(PlaybackSession session, PlaybackEvent e) {
    final p = session.player;
    if (identical(_activeSession, session) &&
        p.playing &&
        e.processingState == ProcessingState.ready) {
      _noteNativePlaybackProgress(e.updatePosition);
    }
    if (e.updatePosition > Duration.zero) {
      // 原生上报位置回退：声音「回到开头」而 UI 仍正常时，这里是关键证据。
      if (_lastPlatformPos > Duration.zero &&
          e.updatePosition + const Duration(seconds: 1) < _lastPlatformPos) {
        debugPrint('[play] 原生位置回退 '
            'prev=${_lastPlatformPos.inMilliseconds}ms '
            'next=${e.updatePosition.inMilliseconds}ms '
            'playing=${p.playing} state=${p.processingState.name}');
        // 位置基准被改写（用户回拨/原生 seek）：看门狗锚点必须重建，
        // 否则锚点停在旧高位，回拨后 12s 会被误判为卡死并按旧位置重载。
        _resetStallAnchor();
      }
      _lastPlatformPos = e.updatePosition;
      session.lastNativeAbs =
          _sessionAbsolutePosition(session, e.updatePosition);
      _observeBufferProtectionProgress();
    } else if (e.updatePosition == Duration.zero) {
      _observeBufferProtectionProgress();
    }
    if (!_syncSeekInFlight && identical(_activeSession, session)) {
      final clockPlaying =
          p.playing && e.processingState == ProcessingState.ready;
      _syncClock.observeNative(
        e.updatePosition,
        playing: clockPlaying,
        rate: _playbackRate,
      );
    }
    if (_bufferProtected || _standbySession != null) {
      _tickBufferProtectionGuard();
    }
  }

  /// 同步控制 seek 自身的超时/被取代错误：不按平台播放故障分类。
  bool _isSyncSeekControlError(Object e) {
    String? code;
    try {
      final dynamic d = e;
      final c = d.code;
      if (c is String) code = c;
    } catch (_) {}
    if (code == 'seekTimeout' || code == 'seekSuperseded') return true;
    final text = e.toString();
    return text.contains('seekTimeout') ||
        text.contains('seekSuperseded') ||
        text.contains('seek 被新的请求取代');
  }

  void _armSyncSeekErrorGuard() {
    _syncSeekErrorGuardUntil =
        DateTime.now().add(const Duration(milliseconds: 800));
  }

  /// 播放错误（ExoPlayer 源错误/网络中断）统一入口。
  ///
  /// 只做三件事：归类故障、过滤迟到的旧音源错误、交给统一失败处置。
  /// 探测分诊、换线、缓存、挂起、跳歌都在 [_handleFailure] 决策。
  void _onPlaybackError(dynamic e) {
    if (_shuttingDown || _disposed) return;
    // 同步控制 seek 的超时/取代是控制命令自身的结果，不进入普通播放故障链；
    // 超时后若原生确实未推进，由 seekForSync 的延迟协调恢复兜底（只恢复一次），
    // 避免这里与齐播控制互相打断。
    final guardUntil = _syncSeekErrorGuardUntil;
    if (_isSyncSeekControlError(e) &&
        (_controlSeekInFlight ||
            (guardUntil != null && DateTime.now().isBefore(guardUntil)))) {
      debugPrint('[play] 同步 seek 超时/取代不进入播放故障恢复');
      return;
    }
    final fault = classifyFault(e);
    debugPrint('[play] 播放错误: ${fault.kind.name} ${fault.message}');
    final cur = _current;
    if (cur == null) return;
    // 音源正在切换：这是旧音源的迟到错误，不能在这里再发起一次恢复装载，
    // 否则恢复链与新切歌链都会调用播放器，最后落地的可能是旧曲缓存。
    if (_loadingToken != null) {
      debugPrint('[play] 装载中，忽略迟到的播放错误');
      return;
    }
    // 切歌接管导致的打断不是故障：静默丢弃。
    if (fault.kind == PlaybackFaultKind.aborted) return;
    // 基础层缓冲保护：瞬时/网络类错误若旧播放器仍有缓冲余量，先不进入
    // _handleFailure（不 pause/dispose/重建），设短确认窗口观察原生位置是否
    // 仍推进；耗尽/停滞时再交给现有失败处置。
    final session = _activeSession;
    final p = session?.player;
    if (fault.kind == PlaybackFaultKind.transient &&
        session != null &&
        p != null &&
        _tracksNetworkSource &&
        !_cacheFallbackPlaying &&
        p.playing &&
        !_fadingPause &&
        _hasPlayableBuffer()) {
      _markNetworkStale('playbackError');
      final now = DateTime.now();
      _bufferProtection.deferError(
        e,
        position: _activeNativeAbsolute(),
        now: now,
      );
      _sourceInvalid = false;
      _ensureBufferGuardTimer();
      debugPrint('[play] 网络类错误延后：旧缓冲仍可播放 '
          'pos=${_bufferProtection.deferredErrorAnchor.inMilliseconds}ms');
      unawaited(_scheduleBufferProtectionEvaluation('playbackError'));
      return;
    }
    // 播中错误意味着当前音源已失效：点播放要走重新装载，而不是对空源 play()。
    _sourceInvalid = true;
    final at = _recoverAnchor(cur);
    unawaited(_handleFailure(
      song: cur,
      error: e,
      at: at,
      allowSkip: !_startedManual,
      skipCheapSteps: false,
    ));
  }

  /// 恢复落点：优先显式 seek 目标，其次最后确认位置，最后已知位置。
  ///
  /// 刻意不用 `player.position`：重载瞬间它是插值/归零值，直接拿来当落点正是
  /// 「恢复回到开头」的来源。
  Duration _recoverAnchor(Song cur) {
    final pending = _pendingSeekTarget;
    if (pending != null && pending > Duration.zero) return pending;
    if (_verifiedPos > Duration.zero) return _verifiedPos;
    if (_lastKnownPos > Duration.zero) return _lastKnownPos;
    return position;
  }

  // ---------- 停滞看门狗（远端网络流持续 buffering 且无缓冲进展 = 卡死） ----------

  /// 布防（幂等）：仅远端网络路由且实际在播时启动周期检查。
  /// 本地源、本地缓存文件都没有“网络断流”语义，不布防。
  void _armStallWatchdog() {
    if (_stallTimer != null || _disposed || _shuttingDown) return;
    final src = _curSource;
    if (_current == null || src == null || src.kind == SourceKind.local) return;
    final kind = _activeSession?.route.kind;
    if (kind != PlaybackRouteKind.direct &&
        kind != PlaybackRouteKind.transcode) {
      return;
    }
    _stallTimer = Timer.periodic(stallCheckInterval, (_) => _checkStall());
  }

  /// 撤防（暂停/停止/释放/挂起时）：清定时器与锚点。
  void _disarmStallWatchdog() {
    _stallTimer?.cancel();
    _stallTimer = null;
    _resetStallDetection();
  }

  /// 清空当前停滞观察，不触碰其他连续播放状态。
  void _resetStallDetection() {
    _stallDetector.reset();
    _stallResumeAt = null;
    _stallBufferedAnchor = Duration.zero;
  }

  /// 位置基准被改写（拖动进度/原生回退）：锚点作废，下一拍在新位置重建。
  /// 锚点只在「位置超过锚点」时推进，回拨后旧高位锚点永远追不上——若不重建，
  /// 一个 [stallTimeout] 后必然误判卡死并重载回旧位置（回拨后播放又跳回原处）。
  void _resetStallAnchor() {
    _resetStallDetection();
    _resetRecoveryHealthyWindow();
  }

  /// 稳定播放窗口：只有确认位置真实前进且经过一个停滞阈值，才结束本次
  /// 故障周期（重置恢复预算与已试线路）。恢复刚返回成功不算。
  void _noteRecoveryHealthyProgress(
    Duration abs, {
    required bool playing,
    required ProcessingState state,
  }) {
    final healthy = playing &&
        state == ProcessingState.ready &&
        !_recovery.inFlight &&
        _waiting == null &&
        !_networkStale &&
        _pendingSeekTarget == null &&
        !_sourceInvalid;
    if (!healthy) {
      _resetRecoveryHealthyWindow();
      return;
    }
    final now = DateTime.now();
    final since = _recoveryHealthySince;
    if (since == null ||
        abs + const Duration(seconds: 1) < _recoveryHealthyAnchor) {
      _recoveryHealthySince = now;
      _recoveryHealthyAnchor = abs;
      return;
    }
    if (now.difference(since) < stallTimeout ||
        abs < _recoveryHealthyAnchor + const Duration(seconds: 1)) {
      return;
    }
    _recovery.resetEpisodeBudget();
    _recoveryEpisodeKey = null;
    _recoveryTriedLines.clear();
    _recoveryHealthySince = now;
    _recoveryHealthyAnchor = abs;
  }

  void _resetRecoveryHealthyWindow() {
    _recoveryHealthySince = null;
    _recoveryHealthyAnchor = Duration.zero;
  }

  void _checkStall() {
    if (_shuttingDown || _disposed) return;
    final p = _player;
    final cur = _current;
    if (p == null || cur == null) {
      _resetStallDetection();
      return;
    }
    // 装载/恢复/淡出暂停期间本就不动，不算卡死。
    if (!p.playing ||
        _fadingPause ||
        _loadingToken != null ||
        _hasDeferredRestore ||
        _recovery.inFlight ||
        _waiting != null) {
      _resetStallDetection();
      return;
    }
    // 只对真正的远端网络路由做停滞判断：缓存文件已在本机，不存在断流；
    // src.kind 仍是 webdav 不代表当前走的是网络。
    final routeKind = _activeSession?.route.kind;
    final networkRoute = _tracksNetworkSource &&
        (routeKind == PlaybackRouteKind.direct ||
            routeKind == PlaybackRouteKind.transcode);
    if (!networkRoute) {
      _resetStallDetection();
      return;
    }
    // 判据只看明确的“没数据”证据：processingState 持续 buffering 且缓冲
    // 不再前进。playbackEventStream 只在平台状态变化时发事件，事件静默
    // 不等于卡死（本地文件/稀疏上报平台上会长期停在初始 updatePosition）。
    final buffering = p.processingState == ProcessingState.buffering;
    if (!buffering) {
      _resetStallDetection();
      return;
    }
    final buffered = p.bufferedPosition;
    final dur = p.duration;
    final fullyBuffered = dur != null &&
        dur > Duration.zero &&
        buffered >= dur - const Duration(seconds: 2);
    // 整曲已缓冲：不可能因网络断流卡死，交给平台错误/其他机制。
    if (fullyBuffered) {
      _resetStallDetection();
      return;
    }
    final now = DateTime.now();
    // 进入 buffering 或缓冲仍有推进：本次不算停滞。恢复落点在开始怀疑时
    // 立即冻结，避免等待期间用墙钟插值多跳 12s，也避免重载后 0/2ms 噪声。
    if (_stallResumeAt == null || buffered > _stallBufferedAnchor) {
      _stallBufferedAnchor = buffered;
      _stallResumeAt = _recoverAnchor(cur);
      _stallDetector.mark(buffered, now);
      return;
    }
    if (!_stallDetector.isStalled(now, stallTimeout)) return;
    final at = _stallResumeAt ?? _recoverAnchor(cur);
    debugPrint('[play] 检测到播放停滞（${at.inMilliseconds}ms），交给统一失败处置');
    // 清掉本次观察，避免恢复飞行期间反复触发。
    _resetStallDetection();
    unawaited(_handleFailure(
      song: cur,
      // 停滞没有结构化错误码：按 transient 处理，探测决定后续动作。
      error: const PlaybackFault(
        kind: PlaybackFaultKind.transient,
        message: '位置停滞（平台未上报错误）',
      ),
      at: at,
      allowSkip: !_startedManual,
      skipCheapSteps: true,
    ));
  }

  // ---------- 恢复原语（RecoveryHost 的实际执行体） ----------

  /// 只下发 play()。返回是否成功发出（不代表真的开始出声，由位置验证判定）。
  Future<bool> _nudgePlay() async {
    final p = _player;
    if (p == null) return false;
    try {
      if (p.playing) return true;
      // just_audio 的 play() Future 要到暂停/播完才 complete，不能 await。
      unawaited(p.play().catchError((Object e) {
        debugPrint('[rec] nudge play 异常: $e');
      }));
      return true;
    } catch (e) {
      debugPrint('[rec] nudge 失败: $e');
      return false;
    }
  }

  /// seek 到 [at] 并等待平台确认（或位置真到）。
  ///
  /// 关键在于「确认」：just_audio 的 seek Future 只表示消息送达通道，
  /// 原生是否定位成功要看 seekDone 或原生位置。真机曾出现 seek 永不回调，
  /// 旧实现因此把「卡住」误判成「已恢复」。这里改由共享的 [_pendingSeekTarget]
  /// 加截止期判定。
  ///
  /// 判据是「越过目标」而非「等于目标」：seekDone 只说明定位完成，音频是否
  /// 真的在流动要看位置是否继续前进——网络断了也能 seek 到位，随后冻住。
  Future<bool> _seekAndConfirm(Duration at, Duration deadline) async {
    final p = _player;
    if (p == null) return false;
    final token = _playToken;
    final epoch = _playbackEpoch;
    final session = _activeSession;
    _pendingSeekTarget = at;
    try {
      await p.seek(at);
      _setActiveNativeAbs(at);
    } catch (e) {
      debugPrint('[rec] seek 异常: $e');
      _pendingSeekTarget = null;
      return false;
    }
    final until = DateTime.now().add(deadline);
    while (DateTime.now().isBefore(until)) {
      if (_shuttingDown || _disposed) return false;
      // 恢复期间被新的装载/重建接管：旧恢复不得继续确认或等待。
      if (_playToken != token ||
          _playbackEpoch != epoch ||
          !identical(_activeSession, session)) {
        _pendingSeekTarget = null;
        return false;
      }
      // 位置越过目标才算恢复（seek 到位后仍在推进 = 音频真的在流动）。
      final now = _lastPlatformPos;
      if (now > at + const Duration(milliseconds: 300)) {
        _pendingSeekTarget = null;
        _verifiedPos = now;
        return true;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    debugPrint('[rec] seek 未在 ${deadline.inMilliseconds}ms 内确认 '
        'target=${at.inMilliseconds}ms last=${_lastPlatformPos.inMilliseconds}ms');
    _pendingSeekTarget = null;
    return false;
  }

  /// 重建原生实例并重新装载，落到 [at]。
  ///
  /// [forceRecreate] 为真时先 dispose 播放器实例：错误的连接/原生状态只有换实例
  /// 才能清掉（本次事故就是第一次 seek 挂在旧连接上，reset 后秒好）。
  Future<bool> _reopenAt(Duration at, {required bool forceRecreate}) async {
    if (_shuttingDown || _disposed) return false;
    final tokenAtStart = _playToken;
    final s = _current;
    final src = _curSource;
    if (s == null || src == null) return false;
    final dur = duration;
    // 临近结尾：重载会立刻 completed 再跳歌，直接推进更自然。
    if (dur != null &&
        dur > Duration.zero &&
        at >= dur - const Duration(seconds: 3)) {
      await _advance(autoAdvanceOnFailure: true);
      return true;
    }
    if (forceRecreate) {
      try {
        await _recreatePlayer();
      } catch (e) {
        debugPrint('[rec] 重建播放器失败: $e');
      }
    }
    if (_shuttingDown || _disposed) return false;
    // 重建等待期间若已有更新的切歌/齐播装载接管（_playToken 已递增），
    // 旧恢复不得再调用 _play 把新装载顶掉。
    if (_playToken != tokenAtStart) return false;
    // 恢复重开默认留在当前线路；显式换线方已提前写入 _preferredLine，
    // 此处不可覆盖。否则候选表首项（主源）会把当前备源又切回主源。
    _preferredLine ??= _curLine;
    return _play(
      s,
      source: src,
      fromPlaylist: false,
      emitBreakpoint: false,
      startAt: at,
      autoAdvanceOnFailure: false,
      silentErrorToast: true,
      fromRecovery: true,
      preserveManual: true,
    );
  }

  Future<void>? _recreateInFlight;

  /// 丢弃当前原生播放器实例并重建（含重新挂流监听）。
  ///
  /// 并发调用（例如同步恢复与用户恢复同时到达）共享同一次重建，避免两个
  /// 调用各自 dispose/构造导致互相覆盖 `_player`、泄漏旧实例。
  Future<void> _recreatePlayer() {
    final existing = _recreateInFlight;
    if (existing != null) return existing;
    final f = _recreatePlayerNow();
    _recreateInFlight = f;
    return f.whenComplete(() {
      if (identical(_recreateInFlight, f)) _recreateInFlight = null;
    });
  }

  Future<void> _recreatePlayerNow() async {
    if (_disposed || _shuttingDown) return;
    _notePlaybackInstanceInvalidated('recreate');
    _cancelBufferHandover(reason: 'recreate');
    final old = _activeSession;
    _runtime.takeActive();
    _pendingSeekTarget = null;
    _disarmStallWatchdog();
    if (old != null) {
      await _disposeSession(old);
    }
    if (_disposed || _shuttingDown) return;
    // 重建等待 dispose 期间若有代码已经拿到了新实例，直接沿用，不能再覆盖。
    if (_activeSession != null) return;
    // _buildAndWire 只负责构造并把流挂上，不写回字段。重建路径必须显式赋值，
    // 否则下一次 `player` 访问会 lazy 再建一个实例（旧实例已 dispose，
    // 新实例重复创建 = 双重监听 + 重复 init 原生播放器）。
    _buildAndWire();
    debugPrint('[rec] 播放器实例已重建');
  }

  // ---------- 失败处置：探测分诊 → 重连 / 换线 / 缓存 / 等待 / 跳歌 ----------

  /// 线路候选单一入口：优先用 main 注入的 lineCandidates（auto: 主→备，
  /// 锁定: 该路），缺失时回落到给定源/当前源单线路。
  /// [applyPreferredLine] 仅实际装载时消费一次故障恢复选出的优先线路，
  /// 诊断探测不改写该状态。
  List<(MusicSource, int)> _resolveLineCandidates(
    Song s, {
    MusicSource? fallbackSource,
    int fallbackLine = 0,
    bool applyPreferredLine = false,
  }) {
    List<(MusicSource, int)> cands;
    try {
      cands = _candidates?.call(s.sourceKey) ?? const [];
    } catch (_) {
      cands = const [];
    }
    if (cands.isEmpty) {
      final src = fallbackSource ?? _curSource;
      if (src != null) {
        return [(src, fallbackSource != null ? fallbackLine : _curLine)];
      }
      return const [];
    }
    if (applyPreferredLine) {
      // 探测选出的可达线路优先（避免重开时又先撞一遍已确认不可达的线路）。
      final prefLine = _preferredLine;
      _preferredLine = null;
      if (prefLine != null) {
        final idx = cands.indexWhere((c) => c.$2 == prefLine);
        if (idx > 0) {
          final chosen = cands.removeAt(idx);
          cands.insert(0, chosen);
        }
      }
    }
    return cands;
  }

  /// 并行探测全部候选线路，结果按候选优先级排序（auto 下主源在前）。
  Future<List<LineProbeResult>> _diagnoseLines(Song s) {
    final cands = _resolveLineCandidates(
      s,
      fallbackSource: _curSource,
      fallbackLine: _curLine,
    );
    if (cands.isEmpty) return Future.value(const []);
    return probeCandidates(cands, s, timeout: netProbeTimeout);
  }

  /// 统一失败处置入口（唯一策略决策点）。
  ///
  /// 流程：探测全部候选 → decideFailureScope → 分派：
  /// - mechanism：可达线路恢复阶梯 / 直接切到其它可达线路；耗尽后缓存→跳过
  /// - credentials：缓存兜底；无缓存 → 暂停 + 提示改凭据（不跳歌）
  /// - missing：缓存兜底；无缓存 → 跳过此歌（仅 allowSkip）
  /// - environment：缓存兜底；无缓存 → 挂起等待 + 周期探测
  Future<void> _handleFailure({
    required Song song,
    required Object error,
    required Duration at,
    bool allowSkip = false,
    bool skipCheapSteps = false,
    bool notifyError = true,
  }) async {
    if (_shuttingDown || _disposed) return;
    _handoverStartTimer?.cancel();
    _handoverStartTimer = null;
    _cancelBufferHandover(reason: 'handleFailure');
    if (_recovery.inFlight) return;
    final cur = resolveLiveSong(song);
    final fault = classifyFault(error);
    if (fault.kind == PlaybackFaultKind.aborted) return;
    _sourceInvalid = true;
    _resetRecoveryHealthyWindow();

    final probes = await _diagnoseLines(cur);
    if (_shuttingDown || _disposed) return;
    final now = _current;
    if (now == null || _positionKeyOf(now) != _positionKeyOf(cur)) return;

    // 同一首的一次故障周期共享“已试线路”集合；只有稳定播放后才重新开启。
    final episodeKey = _positionKeyOf(cur);
    if (_recoveryEpisodeKey != episodeKey) {
      _recoveryEpisodeKey = episodeKey;
      _recoveryTriedLines.clear();
      _recovery.resetEpisodeBudget();
    }
    final scope = decideFailureScope(fault: fault, probes: probes);
    debugPrint('[play:failure] 《${cur.title}》 scope=${scope.name} '
        'fault=${fault.kind.name} '
        'probes=[${probes.map((p) => '$p').join(', ')}]');

    switch (scope) {
      case FailureScope.aborted:
        return;
      case FailureScope.mechanism:
        await _recoverMechanism(cur, probes, at,
            allowSkip: allowSkip,
            skipCheapSteps: skipCheapSteps,
            notifyError: notifyError);
      case FailureScope.credentials:
        await _recoverCredentials(cur, error, at, allowSkip: allowSkip);
      case FailureScope.missing:
        await _recoverMissing(cur, error, at,
            allowSkip: allowSkip, notifyError: notifyError);
      case FailureScope.environment:
        await _recoverEnvironment(cur, error, at, allowSkip: allowSkip);
    }
  }

  /// mechanism：线路可达，播放器/流本身出问题。
  Future<void> _recoverMechanism(
    Song song,
    List<LineProbeResult> probes,
    Duration at, {
    required bool allowSkip,
    required bool skipCheapSteps,
    required bool notifyError,
  }) async {
    final ok = probes.where((p) => p.status == LineProbeStatus.ok).toList();
    if (ok.isEmpty) {
      await _recoverEnvironment(song, StateError('无可达线路'), at,
          allowSkip: allowSkip);
      return;
    }
    final currentReachable = ok.any((p) => p.line == _curLine);
    if (currentReachable) {
      // 当前线路可达就留在当前线路做机制阶梯；不能因为候选表首项是主源
      // 就在备源上直接切回主源。
      _recoveryTriedLines.add(_curLine);
      _recovery.resetTrackBudget('${_positionKeyOf(song)}#$_curLine');
      final outcome = await _recovery.runLadder(
        at: at,
        skipCheapSteps: skipCheapSteps,
      );
      if (_shuttingDown || _disposed) return;
      if (outcome.success) {
        _onRecoverySuccess(song);
        return;
      }
      // 被中止（切歌接管/退出）不是失败，不得触发后备或跳歌。
      if (outcome.stage != RecoveryStage.exhausted) return;
      final switched = await _trySwitchToUntriedLine(song, ok, at);
      if (_shuttingDown || _disposed) return;
      if (switched) return;
      await _fallbackOrSkip(song, StateError('恢复阶梯耗尽'), at,
          allowSkip: allowSkip, notifyError: notifyError);
      return;
    }

    // 当前线路不可达：直接切到尚未试过的可达线路，不在坏线路上做阶梯。
    _recoveryTriedLines.add(_curLine);
    final switched = await _trySwitchToUntriedLine(song, ok, at);
    if (_shuttingDown || _disposed) return;
    if (switched) return;
    await _fallbackOrSkip(song, _lastPlayError ?? StateError('线路重开失败'), at,
        allowSkip: allowSkip, notifyError: notifyError);
  }

  /// 在本次故障周期内切到一条尚未试过的可达线路；全部试完返回 false。
  Future<bool> _trySwitchToUntriedLine(
    Song song,
    List<LineProbeResult> ok,
    Duration at,
  ) async {
    for (final alt in ok) {
      if (alt.line == _curLine || _recoveryTriedLines.contains(alt.line)) {
        continue;
      }
      if (_shuttingDown || _disposed) return false;
      _recoveryTriedLines.add(alt.line);
      _preferredLine = alt.line;
      final switched = await _reopenAt(at, forceRecreate: true);
      if (_shuttingDown || _disposed) return false;
      if (switched) {
        _onRecoverySuccess(song);
        return true;
      }
    }
    return false;
  }

  void _onRecoverySuccess(Song song) {
    if (_shuttingDown || _disposed) return;
    _sourceInvalid = false;
    _resetRecoveryHealthyWindow();
    _armStallWatchdog();
    _announceAfterRecovery(song);
    notifyListeners();
    _syncSystemMedia();
  }

  /// 恢复成功后的线路变化提示（恢复装载本身不弹，这里补上）。
  void _announceAfterRecovery(Song s) {
    final src = _curSource;
    if (src == null) return;
    final cands = _resolveLineCandidates(
      s,
      fallbackSource: src,
      fallbackLine: _curLine,
    );
    final auto = cands.length > 1;
    _announceLineChange(s, (
      source: src,
      line: _curLine,
      failover: auto && _curLine != 0,
      auto: auto,
    ));
  }

  /// credentials：源级凭据失效 —— 冻结在当前曲并明确提示，绝不跳歌。
  Future<void> _recoverCredentials(Song song, Object error, Duration at,
      {required bool allowSkip}) async {
    if (_shuttingDown || _disposed) return;
    if ((await _enterCacheFallbackIfAvailable(song, at, reason: '源凭据失效'))
        .entered) {
      return;
    }
    await _pauseSafe();
    if (_shuttingDown || _disposed) return;
    _sourceInvalid = true;
    debugPrint('[play:failure] 源凭据失效，暂停等待用户处理《${song.title}》');
    AppToast.error(error, '源鉴权失败，请在「源管理」更新');
    notifyListeners();
    _syncSystemMedia();
  }

  /// missing：歌曲级缺失（所有候选都确认不存在）。
  Future<void> _recoverMissing(Song song, Object error, Duration at,
      {required bool allowSkip, required bool notifyError}) async {
    if (_shuttingDown || _disposed) return;
    if ((await _enterCacheFallbackIfAvailable(song, at, reason: '源文件不存在'))
        .entered) {
      return;
    }
    if (_shuttingDown || _disposed) return;
    if (allowSkip) {
      await _skipSong(error);
      return;
    }
    await _pauseSafe();
    if (_shuttingDown || _disposed) return;
    _sourceInvalid = true;
    if (notifyError) AppToast.error(error, '播放失败');
    notifyListeners();
    _syncSystemMedia();
  }

  /// environment：网络不可达/服务端临时故障 —— 缓存兜底或挂起等待，不跳歌。
  Future<void> _recoverEnvironment(Song song, Object error, Duration at,
      {required bool allowSkip}) async {
    if (_shuttingDown || _disposed) return;
    if ((await _enterCacheFallbackIfAvailable(song, at, reason: '网络不可用'))
        .entered) {
      return;
    }
    if (_shuttingDown || _disposed) return;
    await _enterWaiting(_WaitingState(
      song: song,
      position: at,
      reason: '网络不可达',
      allowSkip: allowSkip,
    ));
  }

  Future<void> _fallbackOrSkip(Song song, Object error, Duration at,
      {required bool allowSkip, required bool notifyError}) async {
    if (_shuttingDown || _disposed) return;
    if ((await _enterCacheFallbackIfAvailable(song, at, reason: '恢复失败'))
        .entered) {
      return;
    }
    if (_shuttingDown || _disposed) return;
    if (allowSkip) {
      await _skipSong(error);
      return;
    }
    await _pauseSafe();
    if (_shuttingDown || _disposed) return;
    _sourceInvalid = true;
    if (notifyError) AppToast.error(error, '播放失败');
    notifyListeners();
    _syncSystemMedia();
  }

  /// 唯一的跳歌实现：只统计歌曲级失败（缺歌 / 机制耗尽且无缓存）。
  Future<void> _skipSong(Object? reason, {bool play = true}) async {
    if (_shuttingDown || _disposed) return;
    final gate = _ingressGate;
    if (gate != null && !_isIngressBypassed && gate.groupTimelineOwnsQueue) {
      // 齐播成员失败也不得本地跳歌或触发 _finishQueue，统一交给协调器。
      gate.onGroupTimelineTrackFailed(reason ?? 'load_failed');
      return;
    }
    if (gate != null && !_isIngressBypassed && gate.remoteControlOwnsQueue) {
      // 被控目标失败不本地跳歌，上报控制端重新规划。
      gate.onRemoteControlTrackFailed(reason ?? 'load_failed');
      return;
    }
    _loadFailStreak++;
    debugPrint('[play] 歌曲级失败 $_loadFailStreak 次: $reason');
    if (_loadFailStreak >= _loadFailSkipLimit) {
      _loadFailStreak = 0;
      await _finishQueue();
      AppToast.show('连续 $_loadFailSkipLimit 首无法加载，已停止播放');
      return;
    }
    if (_loadFailStreak == 1) {
      final hint = reason is TimeoutException ? '（网络超时）' : '';
      AppToast.show('无法加载，正在尝试下一首$hint');
    }
    await _advance(autoAdvanceOnFailure: true, play: play);
  }

  // ---------- 等待态（无缓存挂起 / 缓存兜底）与周期探测 ----------

  Future<void> _enterWaiting(_WaitingState st) async {
    if (_shuttingDown || _disposed) return;
    _cancelBufferHandover(reason: 'enterWaiting');
    final song = resolveLiveSong(st.song);
    final at = st.position > Duration.zero ? st.position : _lastKnownPos;
    final already = _waiting != null &&
        _positionKeyOf(_waiting!.song) == _positionKeyOf(song) &&
        _waiting!.cachePlaying == st.cachePlaying;
    _clearWaitTimer();
    _waiting = _WaitingState(
      song: song,
      position: at,
      reason: st.reason,
      cachePlaying: st.cachePlaying,
      allowSkip: st.allowSkip,
    );
    _lastKnownPos = at;
    _sourceInvalid = !st.cachePlaying;
    _disarmStallWatchdog();
    if (!st.cachePlaying) {
      final p = _player;
      if (p != null) {
        try {
          await p.pause();
        } catch (_) {}
      }
      if (!already) AppToast.show('网络已断开，恢复后将自动继续播放');
      _startWaitProbe();
    }
    debugPrint('[play] 进入等待态《${song.title}》'
        ' pos=${at.inMilliseconds}ms cache=${st.cachePlaying} reason=${st.reason}');
    notifyListeners();
    _syncSystemMedia();
  }

  void _startWaitProbe({bool immediate = true}) {
    _waitTimer?.cancel();
    _waitTimer = Timer.periodic(netProbeInterval, (_) => _probeWhileWaiting());
    if (immediate) unawaited(_probeWhileWaiting());
  }

  void _clearWaitTimer() {
    _waitTimer?.cancel();
    _waitTimer = null;
    _waitProbeInFlight = false;
  }

  void _clearWaiting() {
    _clearWaitTimer();
    _waiting = null;
  }

  /// 等待态周期探测：探到任一候选可达就保位置重开并切回线路。
  Future<void> _probeWhileWaiting() async {
    if (_waitProbeInFlight || _waiting == null || _shuttingDown || _disposed) {
      return;
    }
    final st = _waiting!;
    // 缓存兜底态：不曲中切回（按约定「下次装载再切回」）。
    if (st.cachePlaying) return;
    _waitProbeInFlight = true;
    List<LineProbeResult> probes;
    try {
      probes = await _diagnoseLines(st.song);
    } finally {
      _waitProbeInFlight = false;
    }
    if (_waiting == null || _shuttingDown || _disposed) return;
    final ok = probes.where((p) => p.status == LineProbeStatus.ok).toList();
    if (ok.isEmpty) return;
    final chosen = ok.first;
    final cur = _current;
    if (cur == null || _positionKeyOf(cur) != _positionKeyOf(st.song)) return;
    debugPrint('[play] 探测到线路可达，退出等待并重开: $chosen');
    _preferredLine = chosen.line;
    final pos = st.position;
    _clearWaiting();
    _sourceInvalid = true;
    notifyListeners();
    _syncSystemMedia();
    final okLoad = await _reopenAt(pos, forceRecreate: true);
    if (!okLoad) {
      if (_shuttingDown || _disposed || _waiting != null) return;
      await _handleFailure(
        song: cur,
        error: _lastPlayError ?? StateError('等待恢复重开失败'),
        at: pos,
        allowSkip: st.allowSkip,
        skipCheapSteps: true,
      );
      return;
    }
    _onRecoverySuccess(cur);
  }

  /// 网络不可用时尝试切到本地缓存兜底播放（降级态）。
  ///
  /// 返回显式结果，调用方据此决定暂停/跳过/等待；缓存态不启动周期探测：
  /// 按约定「下次装载再切回」——播放期间不中途打断，下次装载时先探一次网络
  /// 再决定（见 [_loadRouteCandidatesOnce]）。
  Future<_CacheFallbackResult> _enterCacheFallbackIfAvailable(
      Song s, Duration at,
      {String? reason}) async {
    if (_shuttingDown || _disposed) {
      return const _CacheFallbackResult.skipped('shuttingDown');
    }
    _cancelBufferHandover(reason: 'cacheFallback');
    final src = _curSource;
    if (src == null || src.kind == SourceKind.local) {
      return const _CacheFallbackResult.skipped('noRemoteSource');
    }
    final song = resolveLiveSong(s);
    if (_waiting != null &&
        _waiting!.cachePlaying &&
        _positionKeyOf(_waiting!.song) == _positionKeyOf(song)) {
      return const _CacheFallbackResult.entered();
    }
    String? path;
    try {
      path =
          await src.userCachedFilePath(song) ?? await src.cachedFilePath(song);
    } catch (_) {}
    if (path == null) return const _CacheFallbackResult.skipped('noCacheFile');
    try {
      if (!await File(path).exists()) {
        return const _CacheFallbackResult.skipped('cacheFileMissing');
      }
    } catch (_) {
      return const _CacheFallbackResult.skipped('cacheFileUnreadable');
    }
    try {
      final tag = mediaItemOf(song, title: displayTitle(song));
      await player.setFilePath(path, tag: tag);
      _recordActiveSessionRoute(PlaybackRoute.cached(path));
      final active = _activeSession;
      if (active != null) active.lastNativeAbs = at;
      if (at > Duration.zero) {
        try {
          await player.seek(at);
        } catch (_) {}
      }
      unawaited(player.play().catchError((Object e) {
        debugPrint('[play] 缓存兜底 play 异常: $e');
      }));
      _recordStartIfNeeded(song);
    } catch (e) {
      debugPrint('[play] 缓存兜底装载失败: $e');
      return const _CacheFallbackResult.skipped('cacheLoadFailed');
    }
    _cacheFallbackKey = _positionKeyOf(song);
    _loadFailStreak = 0;
    debugPrint('[play] 已切本地缓存兜底《${song.title}》 '
        'pos=${at.inMilliseconds}ms reason=${reason ?? '-'}');
    AppToast.show('网络不可用，已切换本地缓存播放');
    await _enterWaiting(_WaitingState(
      song: song,
      position: at,
      reason: reason ?? '网络不可用',
      cachePlaying: true,
    ));
    return const _CacheFallbackResult.entered();
  }

  // ---------- 网络变化（切网/断网恢复）→ 远端播放实例失效与重载 ----------

  /// 断网时直播转码流的续播点（绝对位置）与归属曲目。
  /// 直播转码流不可 seek，原生在切网后会用同一条 URL 无感重连，后端按该 URL
  /// 的 `start_sec`（首播多为 0）重新起 ffmpeg，导致「内容回到开头、进度条
  /// 照常」。同步层探测到断网时记下当前位置，恢复时据此重开带 start_sec 的流。
  Duration? _netOutageResumePos;
  String? _netOutageKey;

  /// 当前远端播放实例所绑定网络的稳定指纹（装载时记录）；本地源为 null。
  String? _loadedNetworkFingerprint;

  /// 切网/断网后旧原生连接已不可信：不能继续在其上 seek/play，必须重建重载。
  /// 与 [_sourceInvalid] 分开：暂停态按住/点暂停仍按正常播放态处理，
  /// 避免 `toggle()` 在 `player.playing == true` 时误走重载分支。
  bool _networkStale = false;

  // ---------- 缓冲保护 / 双会话预热交接 ----------

  /// 播放期低频网络指纹巡检间隔（0 依赖 NetworkInfo 快照，不引入系统监听）。
  @visibleForTesting
  static Duration networkWatchInterval = const Duration(seconds: 2);

  /// 缓冲边界安全余量：交接点 S = 已缓冲绝对位置 - 该余量。
  @visibleForTesting
  static Duration bufferHandoverReserve = const Duration(seconds: 2);

  /// 认为旧播放器仍有“可继续播放的缓冲”的最小余量。
  @visibleForTesting
  static Duration bufferMinRunway = const Duration(seconds: 1);

  /// 交接点必须领先当前位置的最小距离。
  @visibleForTesting
  static Duration bufferMinLead = const Duration(milliseconds: 400);

  /// 距离结尾不足该阈值不再曲中切链路（交给自然播完）。
  @visibleForTesting
  static Duration bufferEndThreshold = const Duration(seconds: 5);

  /// 缓冲区耗尽/停滞短检测窗口（仅过渡态启用，不改全局 stallTimeout）。
  @visibleForTesting
  static Duration bufferStallWindow = const Duration(seconds: 1);

  /// 网络类播放错误延后确认窗口：确认窗口内原生位置前进才继续保护。
  @visibleForTesting
  static Duration bufferErrorConfirmWindow = const Duration(seconds: 1);

  /// 缓冲保护/交接检查周期。
  @visibleForTesting
  static Duration bufferGuardInterval = const Duration(milliseconds: 100);

  /// 交接短淡出/淡入时长（独立于用户设置里的长淡出暂停）。
  @visibleForTesting
  static Duration handoverFadeDuration = const Duration(milliseconds: 120);

  /// 备用会话 ready 后要求的最低缓冲余量（用于估算/记录，不阻塞平台 ready）。
  @visibleForTesting
  static Duration standbyMinBuffer = const Duration(seconds: 1);

  Timer? _networkWatchTimer;
  bool _networkWatchInFlight = false;

  Timer? _bufferGuardTimer;
  Timer? _handoverStartTimer;
  Duration _handoverStartAnchor = Duration.zero;
  bool _handoverFadeInActive = false;
  final _BufferProtectionState _bufferProtection = _BufferProtectionState();
  bool get _bufferProtected => _bufferProtection.active;
  bool _handoverSwitching = false;
  int _handoverOpId = 0;
  Future<void>? _bufferEvalFuture;
  bool _bufferEvalRerun = false;
  String _bufferEvalTrigger = '';

  bool _isRemoteSource(MusicSource? src) =>
      src != null && src.kind != SourceKind.local;

  bool get _cacheFallbackPlaying => _waiting?.cachePlaying == true;

  /// 当前装载是否受网络切变影响（本地源、本地缓存/缓存兜底播放不受影响）。
  bool get _tracksNetworkSource =>
      _isRemoteSource(_curSource) &&
      !_cacheFallbackPlaying &&
      _activeSession?.route.kind != PlaybackRouteKind.cached;

  Future<String?> _readNetworkFingerprint({bool bypassCache = false}) async {
    try {
      final snap = await NetworkInfo.snapshot(bypassCache: bypassCache);
      return snap.fingerprint;
    } catch (_) {
      return null;
    }
  }

  /// 标记旧连接失效：首次进入失效态时递增实例代次并作废旧预载租约。
  void _markNetworkStale(String reason) {
    final wasStale = _networkStale;
    _networkStale = true;
    if (wasStale) return;
    _playbackEpoch++;
    _playbackInstanceEpoch++;
    _runtime.updateLifecycleEpochs(_playbackEpoch, _playbackInstanceEpoch);
    _invalidatePreparedStages(reason);
    debugPrint('[play] lifecycle network stale epoch=$_playbackEpoch '
        'instance=$_playbackInstanceEpoch reason=$reason');
  }

  /// 比对当前网络指纹与装载基线；变化则标记旧实例失效。
  ///
  /// [bypassCache] 为真时强制枚举接口（用于网络边沿/暂停后恢复/seek 前）。
  Future<bool> _refreshNetworkStale({bool bypassCache = false}) async {
    if (!_tracksNetworkSource) return false;
    // 没有基线时只记录基线，不虚构一次切网。
    final snap = await NetworkInfo.snapshot(bypassCache: bypassCache);
    final baseline = _loadedNetworkFingerprint;
    if (baseline == null) {
      _loadedNetworkFingerprint = snap.fingerprint;
    } else if (snap.fingerprint != baseline) {
      _loadedNetworkFingerprint = snap.fingerprint;
      _markNetworkStale('fingerprintRefresh');
      debugPrint('[play] 网络指纹变化→旧播放实例失效 '
          'base=$baseline now=${snap.fingerprint}');
    }
    return _networkStale;
  }

  /// 重建播放器实例并重载当前曲到 [at]（切网/断网恢复统一入口）。
  ///
  /// 必须先换实例：旧原生连接/解码状态在切网后可能永不回调，仅在旧实例上
  /// 重新 setUrl/seek 仍可能卡死（见日志场景的 12s 停滞看门狗）。
  Future<bool> _reloadForNetworkSwitch({
    required Duration at,
    required bool play,
  }) async {
    if (_shuttingDown || _disposed) return false;
    final cur = _current;
    final src = _curSource;
    if (cur == null || src == null) return false;
    _cancelBufferHandover(reason: 'reloadNetwork');
    debugPrint('[play] 切网重载：重建实例并重新装载《${cur.title}》 '
        'at=${at.inMilliseconds}ms play=$play');
    final token = ++_playToken;
    _loadingToken = null;
    _recovery.abort();
    _clearNetOutageHold();
    // 旧渐变仍在跑时直接重建播放器，周期 tick 会访问到新实例并串音；先收口。
    _cancelFadeAndComplete();
    _fadingPause = false;
    try {
      await _recreatePlayer();
    } catch (e) {
      debugPrint('[play] 切网重载重建播放器失败: $e');
    }
    if (_shuttingDown || _disposed || token != _playToken) return false;
    final now = _current;
    if (now == null || _positionKeyOf(now) != _positionKeyOf(cur)) {
      return false;
    }
    final ok = await _play(
      now,
      source: _curSource ?? src,
      play: play,
      fromPlaylist: false,
      emitBreakpoint: false,
      startAt: at,
      autoAdvanceOnFailure: true,
      preserveManual: true,
    );
    if (ok) {
      // 重载成功后的落点就是本次请求位置（原生位置事件可能因 stale 守卫
      // 被过滤，显式对齐，避免下一次切网续播锚点仍停在旧位置）。
      final settled = at.isNegative ? Duration.zero : at;
      _verifiedPos = settled;
      _lastKnownPos = settled;
      _lastPlatformPos = settled;
      _activeSession?.lastNativeAbs = settled;
      _resetStallAnchor();
    }
    return ok;
  }

  /// 切网恢复时的续播落点：乐观断点/显式 seek 目标/已确认位置优先；
  /// 原曲停在 completed 时回到开头（与 [_resumePlaybackNow] 原行为一致）。
  Duration _networkResumeAnchor() {
    final cur = _current;
    if (cur == null) return Duration.zero;
    final restore = _restorePositionMs;
    if (restore != null && _restorePositionKey == _positionKeyOf(cur)) {
      return Duration(milliseconds: restore);
    }
    final p = _player;
    if (p != null && p.processingState == ProcessingState.completed) {
      return Duration.zero;
    }
    final pending = _pendingSeekTarget;
    if (pending != null && pending > Duration.zero) return pending;
    if (_verifiedPos > Duration.zero) return _verifiedPos;
    if (_lastKnownPos > Duration.zero) return _lastKnownPos;
    if (p != null && p.position > Duration.zero) {
      return absolutePositionForStream(
        p.position,
        liveTranscode: _liveTranscode,
        transcodeStartSec: _transcodeStartSec,
      );
    }
    return Duration.zero;
  }

  /// 同步/SSE 探测到网络断开：所有远端源都把旧原生实例标记为失效；直播转码流
  /// 播放中额外记录续播点并立即落盘断点（其它链路由恢复边沿/恢复前检查重建）。
  void onSyncNetworkLost() {
    if (_shuttingDown || _disposed) return;
    if (!_tracksNetworkSource) return;
    _markNetworkStale('syncNetworkLost');
    final cur = _current;
    final src = _curSource;
    if (cur == null || src == null) return;
    // 淡出暂停中目标态已是暂停，不能当播放中记录续播点/落最终断点。
    final playing = (_player?.playing ?? false) && !_fadingPause;
    debugPrint('[play] 网络断开：标记远端旧实例失效 '
        'kind=${src.kind.name} playing=$playing live=$_liveTranscode');
    if (!playing) return;
    // 网络再次断开：撤销之前“已恢复”标记和基于旧网络启动的备用预热/切换，
    // 防止稍后耗尽时误把“已恢复”当成立即重载依据；旧缓冲保护本身保留。
    _bufferProtection.routeAvailable = false;
    if (_handoverSwitching || _standbySession != null) {
      _cancelBufferHandover(reason: 'networkLost', keepProtected: true);
    }
    if (!_isFullyBufferedActive() && _hasPlayableBuffer()) {
      _bufferProtection.markProgress(
        _activeNativeAbsolute(),
        DateTime.now(),
        active: true,
      );
      _ensureBufferGuardTimer();
      debugPrint('[play] 网络断开但旧缓冲仍可播放→先不打断');
    }
    if (_liveTranscode) {
      final resume = position;
      if (resume <= Duration.zero) return;
      _netOutageResumePos = resume;
      _netOutageKey = _positionKeyOf(cur);
      _lastKnownPos = resume;
      debugPrint('[play] 网络断开（转码流）记录续播点 '
          '${resume.inMilliseconds}ms');
    } else {
      final resume = _recoverAnchor(cur);
      if (resume > Duration.zero) {
        _lastKnownPos = resume;
        _verifiedPos = resume;
      }
      debugPrint('[play] 网络断开（远端源）记录续播点 '
          '${resume.inMilliseconds}ms');
    }
    // 立即落盘本地断点（服务端推送会在网络恢复后退避重试）。
    _saveForcedAndPoke();
  }

  /// 同步/SSE 探测到网络恢复：
  /// - 直播转码播放中沿用既有行为：按断网绝对位置重开带 `start_sec` 的流；
  /// - 其它远端源播放中：重建原生实例并按当前位置重载，不再等 12s 停滞看门狗；
  /// - 暂停态：只保持 [_networkStale]，等用户恢复播放/seek 前再重载，
  ///   避免在旧连接上 seek/play，也不会在暂停态擅自出声。
  Future<void> onSyncNetworkRecovered() async {
    if (_shuttingDown || _disposed) {
      _clearNetOutageHold();
      return;
    }
    final cur = _current;
    final src = _curSource;
    if (cur == null ||
        src == null ||
        src.kind == SourceKind.local ||
        _cacheFallbackPlaying ||
        _activeSession?.route.kind == PlaybackRouteKind.cached) {
      _clearNetOutageHold();
      return;
    }
    final key = _positionKeyOf(cur);
    // 网络恢复边沿强制取新快照：既合并“同步层未报断网”的换网（指纹变化），
    // 也确保重载后的装载基线落在新网络上。
    await _refreshNetworkStale(bypassCache: true);
    if (_shuttingDown || _disposed) {
      _clearNetOutageHold();
      return;
    }
    final curNow = _current;
    final srcNow = _curSource;
    if (curNow == null ||
        srcNow == null ||
        srcNow.kind == SourceKind.local ||
        _positionKeyOf(curNow) != key) {
      _clearNetOutageHold();
      return;
    }
    // 淡出暂停中的实际引擎可能仍为 playing，但目标态已是暂停：不能当播放态
    // 自动重载起播（会取消用户的暂停意图），保持失效标记等恢复/seek 前重载。
    final playing = (_player?.playing ?? false) && !_fadingPause;

    // 基础层/双会话：仍在从旧缓冲推进时，不立即重建；先进入保护并按目标
    // 路由尝试预热，在边界或耗尽时再切换/降级。无缓冲余量时保持原有立即重载。
    if (playing) {
      final handled = await _handleNetworkChangeWithBufferGuard(
          trigger: 'syncRecovered', fromRecovered: true);
      if (handled) return;
    }

    // 直播转码流既有路径：断网播放中记录过落点 → 带 start_sec 重开。
    final resume = _netOutageResumePos;
    if (_liveTranscode && resume != null && _netOutageKey == key) {
      if (!playing) {
        _clearNetOutageHold();
        return;
      }
      // 断网期间位置若仍在正常推进（原生时间轴未回退），用当前显示位置更贴近
      // 听众预期；若已回退到起点（原生无感重连），则退回断网时刻的落点。
      var target = resume;
      final now = position;
      if (now > target) target = now;
      final dur = duration;
      if (dur != null && dur > Duration.zero && target > dur) target = dur;
      if (target <= Duration.zero) {
        _clearNetOutageHold();
        return;
      }
      debugPrint('[play] 网络恢复（转码流）按 ${target.inMilliseconds}ms 重开流');
      try {
        final ok = await _seekLiveTranscode(target);
        if (ok) {
          _networkStale = false;
          final fp = await _readNetworkFingerprint(bypassCache: true);
          if (fp != null) {
            _loadedNetworkFingerprint = fp;
            final active = _activeSession;
            if (active != null) active.networkFingerprint = fp;
          }
        }
      } finally {
        // 重开完成后才解除守卫：新流的 offset 已生效，回退位置不会再漏库。
        _clearNetOutageHold();
      }
      return;
    }
    _clearNetOutageHold();

    if (!_networkStale) return;
    if (!playing) {
      debugPrint('[play] 网络恢复（暂停态）：保持失效标记，恢复/seek 前重载');
      return;
    }
    if (_shuttingDown || _disposed) return;
    final target = _networkResumeAnchor();
    final ok = await _reloadForNetworkSwitch(at: target, play: true);
    if (ok) {
      debugPrint('[play] 网络恢复重载完成《${curNow.title}》 '
          'at=${target.inMilliseconds}ms');
    }
  }

  void _clearNetOutageHold() {
    _netOutageResumePos = null;
    _netOutageKey = null;
  }

  // ---------- 缓冲保护：路由规划、巡检、备用预热与边界交接 ----------

  /// 把会话原生位置换算成对外绝对位置（直播转码叠加 start_sec）。
  Duration _sessionAbsolutePosition(PlaybackSession s, Duration raw) {
    return absolutePositionForStream(
      raw,
      liveTranscode: s.liveTranscode,
      transcodeStartSec: s.transcodeStartSec,
    );
  }

  Duration _activeNativeAbsolute() {
    final s = _activeSession;
    if (s == null) return Duration.zero;
    return s.lastNativeAbs;
  }

  void _setActiveNativeAbs(Duration abs) {
    final s = _activeSession;
    if (s != null) s.lastNativeAbs = abs.isNegative ? Duration.zero : abs;
  }

  Duration? _sessionTotalDuration(PlaybackSession s) {
    final loaded = s.player.duration;
    final song = s.song ?? _current;
    final meta = (song?.duration != null && song!.duration! > 0)
        ? Duration(seconds: song.duration!)
        : null;
    if (s.liveTranscode) {
      // 带偏移的转码流 duration 可能只是剩余时长，不能当整首总时长，
      // 否则会把“剩余缓冲已满”误判成整首已缓冲；有元数据时优先元数据。
      if (s.transcodeStartSec > 0) return meta;
      return meta ?? loaded;
    }
    return loaded ?? meta;
  }

  bool _isFullyBufferedActive() {
    final s = _activeSession;
    if (s == null) return false;
    final total = _sessionTotalDuration(s);
    if (total == null || total <= Duration.zero) return false;
    final bufAbs = _sessionAbsolutePosition(s, s.player.bufferedPosition);
    if (bufAbs <= Duration.zero) return false;
    const tolerance = Duration(seconds: 2);
    final threshold = total > tolerance ? total - tolerance : total;
    return bufAbs >= threshold;
  }

  /// 旧播放器是否仍有可实际播放的缓冲（整首已缓冲也算）。只看平台缓
  /// 冲余量，不看 `playing` 标志；空缓冲/缓冲信息为 0 时不启用延迟重载，
  /// 保持既有“切网即重建”的回归语义。
  bool _hasPlayableBuffer() {
    final s = _activeSession;
    if (s == null) return false;
    if (_isFullyBufferedActive()) return true;
    final p = s.player;
    return p.bufferedPosition > p.position + bufferMinRunway;
  }

  Duration? _computeHandoverBoundary(PlaybackSession s) {
    if (_isFullyBufferedActive()) return null;
    final p = s.player;
    if (p.bufferedPosition <= p.position + bufferMinRunway) return null;
    final posAbs = _sessionAbsolutePosition(s, p.position);
    final bufAbs = _sessionAbsolutePosition(s, p.bufferedPosition);
    var boundary = bufAbs - bufferHandoverReserve;
    if (boundary <= posAbs + bufferMinLead) return null;
    final total = _sessionTotalDuration(s);
    if (total != null && total > Duration.zero) {
      if (boundary >= total - bufferEndThreshold) return null;
      if (boundary > total) boundary = total;
    }
    return boundary;
  }

  bool _bufferSessionAlive(PlaybackSession s) =>
      !_disposed &&
      !_shuttingDown &&
      !s.disposed &&
      identical(_standbySession, s);

  void _ensureBufferGuardTimer() {
    if (_bufferGuardTimer != null || _disposed || _shuttingDown) return;
    _bufferGuardTimer = Timer.periodic(bufferGuardInterval, (_) {
      if (_bufferProtected || _standbySession != null) {
        _tickBufferProtectionGuard();
      } else {
        _stopBufferGuardIfIdle();
      }
    });
  }

  void _stopBufferGuardIfIdle() {
    if (_bufferProtected || _standbySession != null || _handoverSwitching) {
      return;
    }
    _bufferGuardTimer?.cancel();
    _bufferGuardTimer = null;
  }

  void _startNetworkFingerprintWatch() {
    if (_disposed || _shuttingDown) return;
    if (!_tracksNetworkSource || _cacheFallbackPlaying) {
      _stopNetworkFingerprintWatch();
      return;
    }
    if (_networkWatchTimer != null) return;
    if (_activeSession == null) return;
    _networkWatchTimer =
        Timer.periodic(networkWatchInterval, (_) => _pollNetworkFingerprint());
  }

  void _stopNetworkFingerprintWatch() {
    _networkWatchTimer?.cancel();
    _networkWatchTimer = null;
  }

  Future<void> _pollNetworkFingerprint() async {
    if (_networkWatchInFlight || _shuttingDown || _disposed) return;
    if (!_tracksNetworkSource || _cacheFallbackPlaying) {
      _stopNetworkFingerprintWatch();
      return;
    }
    final s = _activeSession;
    if (s == null) return;
    final p = s.player;
    if (!p.playing) {
      _stopNetworkFingerprintWatch();
      return;
    }
    if (_fadingPause || _handoverSwitching || _loadingToken != null) return;
    final guard = _PlaybackAsyncGuard(
      playToken: _playToken,
      handoverOpId: _handoverOpId,
      activeGeneration: s.generation,
      standbyGeneration: _standbySession?.generation,
      standbyIdentity: _standbySession,
      songKey: _current == null ? null : _positionKeyOf(_current!),
    );
    _networkWatchInFlight = true;
    try {
      final snap = await NetworkInfo.snapshot(bypassCache: true);
      if (!guard.isCurrent(this)) return;
      final base = _loadedNetworkFingerprint ?? s.networkFingerprint;
      if (base == null) {
        _loadedNetworkFingerprint = snap.fingerprint;
        s.networkFingerprint = snap.fingerprint;
        return;
      }
      if (snap.fingerprint == base) return;
      _loadedNetworkFingerprint = snap.fingerprint;
      _markNetworkStale('poll');
      final lost = snap.probeFailed || snap.interfaces.isEmpty;
      debugPrint('[play] 巡检测得网络指纹变化 '
          'base=$base now=${snap.fingerprint} lost=$lost');
      final protectedNow = await _handleNetworkChangeWithBufferGuard(
          trigger: 'poll', fromRecovered: !lost);
      if (!protectedNow && !_shuttingDown && !_disposed) {
        if (!identical(_activeSession, s) || _current == null) return;
        if (!p.playing || _fadingPause || _loadingToken != null) return;
        final at = _networkResumeAnchor();
        await _reloadForNetworkSwitch(at: at, play: true);
      }
    } catch (_) {
      // 巡检失败静默，等下一次/其它边沿。
    } finally {
      _networkWatchInFlight = false;
    }
  }

  /// 检测到网络/路由变化后的统一缓冲判定入口。返回 true 表示已由缓冲保护
  /// /双会话接管（调用方不要立刻重建）；false 表示应按既有路径立即重载。
  Future<bool> _handleNetworkChangeWithBufferGuard({
    required String trigger,
    required bool fromRecovered,
  }) async {
    if (_shuttingDown || _disposed) return false;
    final cur = _current;
    final src = _curSource;
    final s = _activeSession;
    if (cur == null ||
        src == null ||
        s == null ||
        !_tracksNetworkSource ||
        _cacheFallbackPlaying) {
      return false;
    }
    final p = s.player;
    final playing = p.playing && !_fadingPause && _loadingToken == null;
    if (!playing) return false;

    final baseline = _loadedNetworkFingerprint ?? s.networkFingerprint;
    final sessionFp = s.networkFingerprint;
    final networkChanged = _networkStale ||
        (sessionFp != null && baseline != null && sessionFp != baseline);
    if (!networkChanged) return false;

    // 整首已缓冲：按产品决策让它自然播完，下一首再按新网络策略装载。
    if (_isFullyBufferedActive()) {
      _cancelBufferHandover(reason: 'fullyBuffered');
      _clearNetOutageHold();
      final fp = _loadedNetworkFingerprint ?? s.networkFingerprint;
      if (fp != null) {
        s.networkFingerprint = fp;
        _loadedNetworkFingerprint = fp;
      }
      _networkStale = false;
      debugPrint('[play] 整首已缓冲→跳过曲中切链路，等待自然播完');
      return true;
    }

    if (!_hasPlayableBuffer()) return false;

    final now = DateTime.now();
    _bufferProtection.activate(
      position: _activeNativeAbsolute(),
      now: now,
      routeAvailable: fromRecovered,
    );
    _ensureBufferGuardTimer();
    debugPrint('[play] 进入缓冲保护 trigger=$trigger '
        'pos=${_activeNativeAbsolute().inMilliseconds}ms '
        'buf=${p.bufferedPosition.inMilliseconds}ms');
    await _scheduleBufferProtectionEvaluation(trigger);
    return true;
  }

  Future<void> _scheduleBufferProtectionEvaluation(String trigger) async {
    _bufferEvalTrigger = trigger;
    final existing = _bufferEvalFuture;
    if (existing != null) {
      _bufferEvalRerun = true;
      return existing;
    }
    final completer = Completer<void>();
    _bufferEvalFuture = completer.future;
    unawaited(() async {
      try {
        do {
          _bufferEvalRerun = false;
          final trig = _bufferEvalTrigger;
          await _evaluateBufferHandover(trig);
        } while (_bufferEvalRerun && !_shuttingDown && !_disposed);
      } catch (e) {
        debugPrint('[play] 缓冲路由评估异常（忽略）: $e');
      } finally {
        if (identical(_bufferEvalFuture, completer.future)) {
          _bufferEvalFuture = null;
        }
        if (!completer.isCompleted) completer.complete();
      }
    }());
    return completer.future;
  }

  Future<void> _evaluateBufferHandover(String trigger) async {
    if (_shuttingDown || _disposed) return;
    final s = _activeSession;
    final cur = _current;
    final src = _curSource;
    if (s == null || cur == null || src == null) return;
    if (!_tracksNetworkSource || _cacheFallbackPlaying) return;
    final p = s.player;
    if (!p.playing || _fadingPause || _loadingToken != null) return;
    if (!_bufferProtected && _standbySession == null) return;
    if (_isFullyBufferedActive()) {
      if (_bufferProtection.deferredError != null) {
        // 整首缓冲下的瞬时错误：不切链路，但保留短停顿兜底，真卡死再失败处置。
        _cancelStandbySession('fullyBufferedEval');
        return;
      }
      _cancelBufferHandover(reason: 'fullyBufferedEval');
      return;
    }
    final boundary = _computeHandoverBoundary(s);
    if (boundary == null) {
      _cancelStandbySession('noBoundary');
      return;
    }
    final guard = _PlaybackAsyncGuard(
      playToken: _playToken,
      handoverOpId: _handoverOpId,
      activeGeneration: s.generation,
      standbyGeneration: _standbySession?.generation,
      standbyIdentity: _standbySession,
      songKey: _positionKeyOf(cur),
    );
    final route = await _planStandbyRoute(cur, src, startPosition: boundary);
    if (!guard.isCurrent(this)) return;
    if (!_bufferProtected && _standbySession == null) return;
    if (_fadingPause || _loadingToken != null || !p.playing) return;
    if (route == null) {
      _cancelStandbySession('unsupportedRoute');
      return;
    }
    if (route.kind == PlaybackRouteKind.cached && s.route.sameRoute(route)) {
      _cancelStandbySession('alreadyCached');
      return;
    }
    final targetFp = _loadedNetworkFingerprint ?? s.networkFingerprint;
    final fingerprintChanged = s.networkFingerprint != null &&
        targetFp != null &&
        s.networkFingerprint != targetFp;
    final routeChanged = !s.route.sameRoute(route);
    if (!routeChanged && !fingerprintChanged && !_networkStale) {
      _cancelStandbySession('sameRouteFresh');
      return;
    }
    final existing = _standbySession;
    if (existing != null &&
        !existing.failed &&
        existing.song != null &&
        _same(existing.song!, cur) &&
        existing.targetRoute != null &&
        existing.targetRoute!.sameRoute(route) &&
        existing.targetFingerprint == targetFp) {
      return;
    }
    _cancelStandbySession('retarget');
    final standby = _spawnSession(standby: true);
    standby.song = cur;
    standby.source = src;
    standby.targetRoute = route;
    standby.boundaryAt = boundary;
    standby.targetFingerprint = targetFp;
    standby.networkFingerprint = targetFp;
    standby.liveTranscode = route.kind == PlaybackRouteKind.transcode;
    standby.transcodeStartSec =
        route.kind == PlaybackRouteKind.transcode ? route.startSec : 0;
    _runtime.setStandby(standby);
    // 预热期保持静音，避免任何平台差异导致备用会话漏音。
    _setVolumeOn(standby.player, 0.0);
    _ensureBufferGuardTimer();
    debugPrint('[play] 启动备用会话预热 route=${route.kind.name} '
        'S=${boundary.inMilliseconds}ms trigger=$trigger');
    unawaited(_prepareStandbySession(standby));
  }

  Future<void> _prepareStandbySession(PlaybackSession session) async {
    final p = session.player;
    final route = session.targetRoute;
    final song = session.song;
    final src = session.source;
    if (route == null || song == null || src == null) {
      _onStandbyError(session, StateError('备用会话缺少目标路由'));
      return;
    }
    final guard = _PlaybackAsyncGuard(
      playToken: _playToken,
      handoverOpId: _handoverOpId,
      activeGeneration: _activeSession?.generation,
      standbyGeneration: session.generation,
      standbyIdentity: session,
      songKey: _positionKeyOf(song),
    );
    bool alive() => guard.isCurrent(this);
    try {
      final tag = mediaItemOf(song, title: displayTitle(song));
      final isTranscode = route.kind == PlaybackRouteKind.transcode;
      await _applyPlaybackRoute(
        p,
        route,
        song: song,
        src: src,
        tag: tag,
        alive: alive,
        recordTraffic: false,
        seekTo: isTranscode ? null : session.boundaryAt,
        fileLoadTimeout: _loadUrlTimeout,
      );
      if (!alive()) return;
      session.targetRelativeStart =
          isTranscode ? Duration.zero : session.boundaryAt;
      session.prepared = true;
      _maybeMarkStandbyReady(session);
    } catch (e) {
      if (!alive()) return;
      _onStandbyError(session, e);
    }
  }

  void _maybeMarkStandbyReady(PlaybackSession session) {
    if (!_bufferSessionAlive(session) ||
        session.failed ||
        session.ready ||
        !session.prepared) {
      return;
    }
    final p = session.player;
    if (p.processingState != ProcessingState.ready) return;
    session.ready = true;
    debugPrint('[play] 备用会话已就绪 '
        'S=${session.boundaryAt.inMilliseconds}ms '
        'buf=${p.bufferedPosition.inMilliseconds}ms');
    _ensureBufferGuardTimer();
    _tickBufferProtectionGuard();
  }

  void _onStandbyPlayerState(PlaybackSession session, PlayerState st) {
    if (session.disposed || !identical(_standbySession, session)) return;
    if (st.processingState == ProcessingState.completed) {
      _onStandbyError(session, StateError('备用会话提前结束'));
      return;
    }
    _maybeMarkStandbyReady(session);
  }

  void _onStandbyProgress(PlaybackSession session) {
    if (session.disposed || !identical(_standbySession, session)) return;
    _maybeMarkStandbyReady(session);
  }

  void _onStandbyPlaybackEvent(PlaybackSession session, PlaybackEvent e) {
    if (session.disposed || !identical(_standbySession, session)) return;
    _maybeMarkStandbyReady(session);
  }

  void _onStandbyError(PlaybackSession session, Object e) {
    if (session.disposed || !identical(_standbySession, session)) return;
    session.failed = true;
    debugPrint('[play] 备用会话预热失败/取消: $e');
    _cancelStandbySession('standbyError');
  }

  void _cancelStandbySession(String reason) {
    final st = _standbySession;
    if (st == null) return;
    _runtime.takeStandby();
    st.disposed = true;
    debugPrint('[play] 取消备用会话 reason=$reason');
    unawaited(_disposeSession(st));
    _stopBufferGuardIfIdle();
  }

  // ----------------------------------------------------------------------
  // 播放生命周期：epoch / 预载租约 / 状态查询
  // ----------------------------------------------------------------------

  void _bumpPlaybackEpoch(String reason) {
    final next = ++_playbackEpoch;
    _runtime.updateLifecycleEpochs(_playbackEpoch, _playbackInstanceEpoch);
    debugPrint('[play] lifecycle epoch=$next reason=$reason');
  }

  /// 原生实例或网络连接被判定失效：递增 epoch、记录实例代次并让所有预载
  /// 租约立即失效，避免恢复/切网后仍消费旧连接上的预载播放器。
  void _notePlaybackInstanceInvalidated(String reason) {
    _playbackEpoch++;
    _playbackInstanceEpoch++;
    _runtime.updateLifecycleEpochs(_playbackEpoch, _playbackInstanceEpoch);
    _cancelSyncSeekRecovery();
    _resetNativePlaybackProgress(anchorMs: 0);
    final stages = _runtime.stageCount;
    _invalidatePreparedStages(reason);
    debugPrint('[play] lifecycle invalidated epoch=$_playbackEpoch '
        'instance=$_playbackInstanceEpoch reason=$reason stages=$stages');
  }

  void _invalidatePreparedStages(String reason) {
    _preloadLifecycleGeneration++;
    final stages = _runtime.stages.toList();
    for (final stage in stages) {
      _disposePreparedStage(stage, reason);
    }
  }

  // ----------------------------------------------------------------------
  // 准备阶段预载会话（续播 / 齐播 / 齐播下一首共用）
  // ----------------------------------------------------------------------

  bool _stageAlive(PreparedPlaybackStage stage) =>
      !_disposed &&
      !_shuttingDown &&
      stage.leaseGeneration == _preloadLifecycleGeneration &&
      _runtime.stageAlive(stage);

  void _onPreparedStageState(PreparedPlaybackStage stage, PlayerState st) {
    if (!_stageAlive(stage)) return;
    if (st.processingState == ProcessingState.completed) {
      _onPreparedStageError(stage, StateError('预载会话提前结束'));
    }
  }

  void _onPreparedStagePlaybackEvent(
      PreparedPlaybackStage stage, PlaybackEvent event) {
    if (!_stageAlive(stage)) return;
  }

  void _onPreparedStageError(PreparedPlaybackStage stage, Object error) {
    if (!_stageAlive(stage)) return;
    stage.error = error;
    stage.state = 'resolvedOnly';
    stage.reason = 'stage_error';
    // 已预载好的会话在等待 commit/arm 期间失效：立即丢弃，commit 时回退普通装载。
    _disposePreparedStage(stage, 'stageError');
  }

  Future<void> _waitPreparedStageReady(PreparedPlaybackStage stage) async {
    final p = stage.session.player;
    if (p.processingState == ProcessingState.ready) return;
    if (stage.error != null) throw stage.error!;
    await p.playerStateStream
        .firstWhere((st) => st.processingState == ProcessingState.ready)
        .timeout(const Duration(seconds: 4));
  }

  void _disposePreparedStage(PreparedPlaybackStage stage, String reason) {
    stage.cancelled = true;
    _runtime.removeStage(stage.key, only: stage);
    stage.session.disposed = true;
    debugPrint('[play] 丢弃预载会话 key=${stage.key} reason=$reason');
    unawaited(_disposeSession(stage.session));
  }

  /// 为续播/齐播准备一个独立预载会话：保持暂停与静音，不影响当前本机播放。
  ///
  /// 仅本地文件/缓存/直连 URL 等可原生装载的路由会真正装载；直播转码、
  /// 无代理字节流等返回 `resolvedOnly`，由 commit/arm 回退普通装载。
  Future<PlaybackPreloadResult> preparePlaybackStage({
    required String key,
    required Song song,
    int positionMs = 0,
  }) async {
    if (_disposed || _shuttingDown) {
      return const PlaybackPreloadResult.resolvedOnly(
          reason: 'player_disposed');
    }
    final sw = Stopwatch()..start();
    // 同一控制域/作用域的“下一首”预载只保留最新一个，避免模式切换后堆积旧会话。
    if (key.contains(':queue:')) {
      final scopePrefix = key.substring(0, key.indexOf(':queue:') + ':'.length);
      final staleKeys = _runtime.stageKeys
          .where((k) =>
              k != key && k.contains(':queue:') && k.startsWith(scopePrefix))
          .toList();
      for (final k in staleKeys) {
        final old = _runtime.stage(k);
        if (old != null) _disposePreparedStage(old, 'queueStale');
      }
    }
    final previous = _runtime.removeStage(key);
    if (previous != null) _disposePreparedStage(previous, 'replace');
    final src = _resolver?.call(song.sourceKey) ?? _curSource;
    if (src == null || !src.supportsDirect) {
      final r = PlaybackPreloadResult.resolvedOnly(
          reason: 'missing_source', elapsedMs: sw.elapsedMilliseconds);
      debugPrint('[stage] preload key=$key state=${r.state} '
          'ms=${r.elapsedMs} reason=${r.reason}');
      return r;
    }
    // 预载租约：记下发起时的生命周期代次与网络身份；若期间发生恢复重建、
    // 切网或停止，代次/指纹不再匹配，消费时直接丢弃而不是复用旧会话。
    final leaseGeneration = _preloadLifecycleGeneration;
    String? leaseFp;
    if (_isRemoteSource(src)) {
      leaseFp = await _readNetworkFingerprint();
      if (_disposed ||
          _shuttingDown ||
          leaseGeneration != _preloadLifecycleGeneration) {
        return PlaybackPreloadResult.resolvedOnly(
            reason: 'lease_invalidated', elapsedMs: sw.elapsedMilliseconds);
      }
    }
    final session = _spawnSession(standby: true);
    session.song = song;
    session.source = src;
    final stage = PreparedPlaybackStage(
      key: key,
      song: song,
      source: src,
      positionMs: positionMs,
      session: session,
      leaseGeneration: leaseGeneration,
      networkFingerprint: leaseFp,
    );
    _runtime.putStage(stage);
    _setVolumeOn(session.player, 0.0);
    try {
      final injected = loadOverride;
      if (injected != null) {
        await injected(song, src);
        if (!_stageAlive(stage)) {
          return PlaybackPreloadResult.resolvedOnly(
              reason: 'cancelled', elapsedMs: sw.elapsedMilliseconds);
        }
        session.prepared = true;
        session.ready = true;
        stage.state = 'ready';
      } else {
        final route = await _planStandbyRoute(
          song,
          src,
          startPosition: Duration(milliseconds: positionMs),
        );
        if (!_stageAlive(stage)) {
          return PlaybackPreloadResult.resolvedOnly(
              reason: 'cancelled', elapsedMs: sw.elapsedMilliseconds);
        }
        if (route == null) {
          stage.state = 'resolvedOnly';
          stage.reason = 'no_preload_route';
        } else if (route.kind == PlaybackRouteKind.transcode) {
          // 直播转码流随时间推进，预载位置不保值，留给 commit 时重开。
          stage.state = 'resolvedOnly';
          stage.reason = 'live_transcode';
        } else {
          await _applyPlaybackRoute(
            session.player,
            route,
            song: song,
            src: src,
            tag: mediaItemOf(song, title: displayTitle(song)),
            alive: () => _stageAlive(stage),
            recordTraffic: false,
            seekTo: positionMs > 0 ? Duration(milliseconds: positionMs) : null,
            fileLoadTimeout: _loadUrlTimeout,
          );
          if (!_stageAlive(stage)) {
            return PlaybackPreloadResult.resolvedOnly(
                reason: 'cancelled', elapsedMs: sw.elapsedMilliseconds);
          }
          await _waitPreparedStageReady(stage);
          if (!_stageAlive(stage)) {
            return PlaybackPreloadResult.resolvedOnly(
                reason: 'cancelled', elapsedMs: sw.elapsedMilliseconds);
          }
          if (session.player.playing) await session.player.pause();
          session.route = route;
          session.boundaryAt = Duration(milliseconds: positionMs);
          session.targetRelativeStart = Duration(milliseconds: positionMs);
          session.prepared = true;
          session.ready = true;
          stage.state = 'ready';
        }
      }
    } catch (e) {
      stage.state = 'resolvedOnly';
      stage.reason =
          e is PreloadUnsafeSourceException ? 'unsafe_source' : e.toString();
      stage.error = e;
    }
    stage.elapsedMs = sw.elapsedMilliseconds;
    final result = PlaybackPreloadResult(
      state: stage.state,
      elapsedMs: stage.elapsedMs,
      reason: stage.reason,
    );
    debugPrint('[stage] preload key=$key song=${song.sourceRef} '
        'state=${result.state} ms=${result.elapsedMs} '
        'reason=${result.reason ?? '-'}');
    if (result.state != 'ready') {
      // 未真正就绪的会话没有复用价值，立刻释放，避免占用播放器实例。
      _disposePreparedStage(stage, result.reason ?? 'notReady');
    }
    return result;
  }

  /// 按当前共享队列下标预载（齐播/遥控 PREPARE_ITEM 的下一首）。
  /// [scope] 区分 group / remote，避免离开会话后旧预载被另一控制域误用。
  Future<PlaybackPreloadResult> preloadQueueItem(int index,
      {int positionMs = 0, String scope = 'remote'}) async {
    if (index < 0 || index >= _queue.length) {
      return const PlaybackPreloadResult.failed(reason: 'invalid_index');
    }
    final song = _queue[index];
    if (isForeignLocalSong(song)) {
      return const PlaybackPreloadResult.failed(reason: 'foreign_local');
    }
    if (!isQueueIndexPlayable(index)) {
      return const PlaybackPreloadResult.failed(reason: 'unplayable');
    }
    return preparePlaybackStage(
      key: '$scope:queue:$index',
      song: song,
      positionMs: positionMs,
    );
  }

  /// 当前预载会话状态（调试/时机日志用）。
  String preloadStageState(String key) => _runtime.stage(key)?.state ?? 'none';

  int preloadStageMs(String key) => _runtime.stage(key)?.elapsedMs ?? 0;

  bool get lastLoadUsedPreload =>
      _lastPreloadHitKey != null && _lastPreloadHitKey!.isNotEmpty;

  bool hasReadyPreload(String key) => _runtime.stage(key)?.state == 'ready';

  void cancelPlaybackStage(String key) {
    final stage = _runtime.stage(key);
    if (stage == null) return;
    _disposePreparedStage(stage, 'cancel');
  }

  void cancelPlaybackStages({String? prefix}) {
    final keys = _runtime.stageKeys
        .where((k) => prefix == null || k.startsWith(prefix))
        .toList();
    for (final k in keys) {
      final stage = _runtime.stage(k);
      if (stage != null) _disposePreparedStage(stage, 'cancelAll');
    }
  }

  PreparedPlaybackStage? _takeMatchingPreparedStage(Song song,
      {String? scope, String? networkFingerprint}) {
    bool inScope(String key) {
      switch (scope) {
        case 'handoff':
          return key.startsWith('handoff:');
        case 'group':
          return key.startsWith('group:');
        case 'remote':
          return key.startsWith('remote:');
        case 'start':
          return key.startsWith('handoff:') ||
              key.startsWith('group:') ||
              key.startsWith('remote:');
        default:
          return false;
      }
    }

    PreparedPlaybackStage? found;
    final stale = <PreparedPlaybackStage>[];
    for (final stage in _runtime.stages) {
      if (stage.state != 'ready' ||
          stage.cancelled ||
          stage.consumed ||
          !inScope(stage.key) ||
          !_same(stage.song, song)) {
        continue;
      }
      if (stage.leaseGeneration != _preloadLifecycleGeneration) {
        stale.add(stage);
        continue;
      }
      final leaseFp = stage.networkFingerprint;
      if (leaseFp != null &&
          networkFingerprint != null &&
          leaseFp != networkFingerprint) {
        stale.add(stage);
        continue;
      }
      found = stage;
      break;
    }
    for (final stage in stale) {
      _disposePreparedStage(stage, 'leaseStale');
    }
    if (found == null) return null;
    final consumed = _runtime.stageSession(found);
    if (consumed == null) return null;
    found.consumed = true;
    return found;
  }

  // ----------------------------------------------------------------------
  // 续播专用暂停与齐播软对齐
  // ----------------------------------------------------------------------

  /// 平台是否支持通过 setSpeed 做齐播连续倍率对齐。
  ///
  /// Windows/Linux(media_kit)、Android(ExoPlayer) 一直具备；鸿蒙由 AVPlayer
  /// 桥的 `setPlaybackRate` 提供（API < 20 时调用失败，由控制层自动回退硬定位）。
  bool get supportsPlaybackRate =>
      !kIsWeb &&
      (Platform.isWindows || Platform.isLinux || Platform.isAndroid || isOhos);

  double get playbackRate => _playbackRate;

  /// 设置当前活动播放器倍率（仅用于齐播漂移连续对齐）。失败返回 false。
  Future<bool> setPlaybackRate(double rate) async {
    if (!supportsPlaybackRate) return false;
    final session = _activeSession;
    if (session == null || session.disposed) return false;
    final r = rate.clamp(0.88, 1.12).toDouble();
    try {
      await _runtime.setSpeed(session, r);
      _playbackRate = r;
      _syncClock.setRate(r);
      return true;
    } catch (e) {
      debugPrint('[play] setPlaybackRate 失败 rate=$r: $e');
      return false;
    }
  }

  Future<void> resetPlaybackRate() async {
    final session = _activeSession;
    _playbackRate = 1.0;
    _syncClock.setRate(1.0);
    if (session == null || session.disposed) return;
    try {
      await _runtime.setSpeed(session, 1.0);
    } catch (_) {}
  }

  /// 续播源端专用暂停：固定 300ms 淡出（与用户播放淡出设置无关；用户关闭
  /// 淡出时立即暂停）。返回实际耗时，便于上报时序日志。
  static const int handoffFadeMs = 300;

  Future<int> pauseForHandoff() async {
    final session = _activeSession;
    final p = session?.player;
    if (session == null || p == null || session.disposed) return 0;
    if (!p.playing) {
      _setVolumeOn(p, _baseVolume);
      return 0;
    }
    final sw = Stopwatch()..start();
    _cancelBufferHandover(reason: 'handoffPause');
    _cancelFadeAndComplete();
    _fadingPause = false;
    final fadeOn = _appSettings?.fadeEnabled ?? false;
    final fadeMs = fadeOn ? handoffFadeMs : 0;
    if (fadeMs > 0) {
      while (identical(_activeSession, session) && p.playing) {
        final t = (sw.elapsedMilliseconds / fadeMs).clamp(0.0, 1.0);
        _setVolumeOn(p, _baseVolume * (1.0 - t));
        if (t >= 1.0) break;
        await Future<void>.delayed(const Duration(milliseconds: 16));
      }
    }
    try {
      await p.pause();
    } catch (_) {}
    if (identical(_activeSession, session)) {
      _setVolumeOn(p, _baseVolume);
    }
    _lastPlayerStatePlaying = p.playing;
    return sw.elapsedMilliseconds;
  }

  void _cancelBufferHandover({
    required String reason,
    bool keepProtected = false,
  }) {
    final wasSwitching = _handoverSwitching;
    final wasFadeIn = _handoverFadeInActive;
    _handoverOpId++;
    _handoverSwitching = false;
    _handoverFadeInActive = false;
    _handoverStartTimer?.cancel();
    _handoverStartTimer = null;
    _cancelStandbySession(reason);
    if (keepProtected) {
      _bufferProtection.routeAvailable = false;
    } else {
      _bufferProtection.clear();
    }
    // 交接淡出/淡入被非暂停类操作打断时恢复活动会话基准音量，避免静音残留；
    // 用户暂停类交给 _fadeOutThenPause 从当前音量继续收尾。
    final leaveToPause = reason == 'toggle' ||
        reason == 'pauseNotifier' ||
        reason == 'autoPause' ||
        reason == 'stopNotifier' ||
        reason == 'stop' ||
        reason == 'shutdown' ||
        reason == 'dispose';
    final active = _activeSession;
    if ((wasSwitching || wasFadeIn) &&
        !leaveToPause &&
        active != null &&
        !active.disposed &&
        !_fadingPause) {
      _setVolumeOn(active.player, _baseVolume);
    }
    if (!_bufferProtected) _stopBufferGuardIfIdle();
  }

  void _observeBufferProtectionProgress() {
    if (!_bufferProtected) return;
    final s = _activeSession;
    if (s == null) return;
    _bufferProtection.observeProgress(s.lastNativeAbs, DateTime.now());
  }

  Duration _bufferFallbackAnchor(Song cur) {
    final native = _activeNativeAbsolute();
    final last = _bufferProtection.lastProgressPos;
    if (last > Duration.zero) {
      return last > native ? last : native;
    }
    final base = _recoverAnchor(cur);
    return base > native ? base : native;
  }

  void _tickBufferProtectionGuard() {
    if (_disposed || _shuttingDown || _handoverSwitching) return;
    final s = _activeSession;
    if (s == null) return;
    final p = s.player;
    if (!p.playing) {
      // 过渡态里活动会话意外停下（平台把断流置成 paused/ended 而非报错）：
      // 同样结束保护并按恢复/缓存兜底降级；用户主动暂停已先取消保护。
      if (_bufferProtected &&
          !_fadingPause &&
          _loadingToken == null &&
          _waiting == null) {
        final cur = _current;
        if (cur != null) {
          debugPrint('[play] 缓冲保护期间引擎停止→结束保护并降级');
          _finishBufferProtectionAndDegrade(_bufferFallbackAnchor(cur));
        }
      }
      return;
    }
    if (_fadingPause || _loadingToken != null || _waiting != null) {
      return;
    }
    final now = DateTime.now();
    final nativeAbs = _activeNativeAbsolute();
    _bufferProtection.observeProgress(nativeAbs, now);

    final st = _standbySession;
    if (st != null && identical(_standbySession, st)) {
      if (nativeAbs >= st.boundaryAt) {
        if (st.ready) {
          _startStandbyHandover(st);
          return;
        }
        // 到边界仍未就绪：放弃双会话，旧会话继续播到耗尽走降级。
        debugPrint('[play] 到达交接边界 S 但备用未就绪→放弃双会话');
        _cancelStandbySession('boundaryMissed');
      }
    }

    if (_bufferProtected) {
      final expiry = _bufferProtection.expiryReason(now);
      if (expiry != null) {
        debugPrint('[play] 缓冲保护到期（$expiry）→结束保护并降级');
        final cur = _current;
        if (cur == null) {
          _cancelBufferHandover(reason: 'noCurrent');
          return;
        }
        _finishBufferProtectionAndDegrade(_bufferFallbackAnchor(cur));
      }
    }
  }

  Future<void> _finishBufferProtectionAndDegrade(Duration at) async {
    if (_disposed || _shuttingDown) return;
    final s = _activeSession;
    final cur = _current;
    if (s == null || cur == null) {
      _cancelBufferHandover(reason: 'stallNoCurrent');
      return;
    }
    final deferred = _bufferProtection.deferredError;
    final recovered = _bufferProtection.routeAvailable;
    final wasStale = _networkStale;
    final wasLive = _liveTranscode;
    _cancelBufferHandover(reason: 'stall', keepProtected: false);
    if (_disposed || _shuttingDown) return;
    final curNow = _current;
    if (curNow == null || _positionKeyOf(curNow) != _positionKeyOf(cur)) return;
    _stopBufferGuardIfIdle();

    if (recovered) {
      debugPrint('[play] 缓冲耗尽且网络已恢复→从 ${at.inMilliseconds}ms 重载');
      if (wasLive && _netOutageResumePos != null) {
        try {
          final ok = await _seekLiveTranscode(at);
          if (ok && !_disposed && !_shuttingDown) {
            _networkStale = false;
            final fp = await _readNetworkFingerprint(bypassCache: true);
            if (fp != null) {
              _loadedNetworkFingerprint = fp;
              _activeSession?.networkFingerprint = fp;
            }
            _clearNetOutageHold();
            return;
          }
        } catch (_) {}
        _clearNetOutageHold();
      }
      if (_disposed || _shuttingDown) return;
      await _reloadForNetworkSwitch(at: at, play: true);
      return;
    }
    if (deferred != null || wasStale) {
      _sourceInvalid = true;
      final error = deferred ??
          const PlaybackFault(
            kind: PlaybackFaultKind.transient,
            message: '缓冲耗尽（旧连接不可用）',
          );
      await _handleFailure(
        song: curNow,
        error: error,
        at: at,
        allowSkip: !_startedManual,
        skipCheapSteps: deferred == null,
      );
      return;
    }
    _sourceInvalid = true;
    await _handleFailure(
      song: curNow,
      error: const PlaybackFault(
        kind: PlaybackFaultKind.transient,
        message: '缓冲耗尽',
      ),
      at: at,
      allowSkip: !_startedManual,
    );
  }

  void _startStandbyHandover(PlaybackSession standby) {
    if (_handoverSwitching || _disposed || _shuttingDown) return;
    final old = _activeSession;
    if (old == null || !identical(_standbySession, standby)) return;
    final opId = ++_handoverOpId;
    _handoverSwitching = true;
    // 取消可能仍在进行的用户淡入梯度，避免与交接短淡出互相覆盖音量。
    _cancelFade();
    debugPrint('[play] 到达交接边界→短淡出切换活动会话 '
        'S=${standby.boundaryAt.inMilliseconds}ms');
    unawaited(_performStandbyHandover(old, standby, opId));
  }

  Future<void> _performStandbyHandover(
      PlaybackSession old, PlaybackSession standby, int opId) async {
    final switchGuard = _PlaybackAsyncGuard(
      playToken: _playToken,
      handoverOpId: opId,
      activeGeneration: old.generation,
      standbyGeneration: standby.generation,
      standbyIdentity: standby,
      songKey: _current == null ? null : _positionKeyOf(_current!),
    );
    bool valid() =>
        switchGuard.isCurrent(this) && !standby.disposed && !old.disposed;
    try {
      final faded = await _fadePlayerVolume(
        old.player,
        to: 0.0,
        duration: handoverFadeDuration,
        valid: valid,
      );
      if (!faded || !valid()) {
        _handoverSwitching = false;
        return;
      }
      // 提升备用会话为活动会话：迁移路由/转码偏移/位置锚点/看门狗。
      _runtime.takeStandby();
      _runtime.setActive(standby);
      _bumpPlaybackEpoch('handover');
      _syncClock.clear();
      standby.standby = false;
      final targetRoute = standby.targetRoute ?? standby.route;
      standby.route = targetRoute.kind == PlaybackRouteKind.transcode
          ? PlaybackRoute.transcode(
              targetRoute.identity,
              bitrate: targetRoute.bitrate,
              format: targetRoute.format,
              loudnorm: targetRoute.loudnorm,
              startSec: standby.transcodeStartSec,
            )
          : targetRoute;
      standby.targetRoute = null;
      _liveTranscode = standby.liveTranscode;
      _transcodeStartSec = standby.transcodeStartSec;
      final boundaryAbs = standby.boundaryAt;
      standby.lastNativeAbs = boundaryAbs;
      _pendingSeekTarget = null;
      _lastKnownPos = boundaryAbs;
      _verifiedPos = boundaryAbs;
      _lastPlatformPos = standby.liveTranscode && standby.transcodeStartSec > 0
          ? Duration.zero
          : boundaryAbs;
      _resetStallAnchor();
      _playSecPosBase = null;
      _sourceInvalid = false;
      _networkStale = false;
      _bufferProtection.clear();
      _clearNetOutageHold();
      final fp = standby.targetFingerprint;
      if (fp != null) {
        standby.networkFingerprint = fp;
        _loadedNetworkFingerprint = fp;
      }
      _handoverSwitching = false;
      _stopBufferGuardIfIdle();
      // 连续播放语义：不伪造一次暂停/起播状态跳变，手动补做看门狗布防、
      // 守卫检查与歌词边界重排。
      _lastPlayerStatePlaying = true;
      _lastPlayError = null;
      _armStallWatchdog();
      _playbackGuard?.onPlaybackStarted();

      // 先起播 B（从 0 音量淡入），随后停掉并释放 A。
      _setVolumeOn(standby.player, 0.0);
      unawaited(standby.player.play().catchError((Object e) {
        if (_disposed || _shuttingDown || !identical(_activeSession, standby)) {
          return;
        }
        debugPrint('[play] 交接后 play 异常: $e');
        unawaited(_handleFailure(
          song: _current ?? standby.song!,
          error: e,
          at: _recoverAnchor(_current ?? standby.song!),
          allowSkip: !_startedManual,
        ));
      }));
      final activeGuard = _PlaybackAsyncGuard(
        playToken: _playToken,
        handoverOpId: opId,
        activeGeneration: standby.generation,
        standbyGeneration: null,
        standbyIdentity: null,
        songKey: _current == null ? null : _positionKeyOf(_current!),
      );
      _handoverFadeInActive = true;
      unawaited(_fadePlayerVolume(
        standby.player,
        to: _baseVolume,
        targetValue: () => _baseVolume,
        duration: handoverFadeDuration,
        valid: () => activeGuard.isCurrent(this) && !_fadingPause,
      ).whenComplete(() {
        if (opId == _handoverOpId && identical(_activeSession, standby)) {
          _handoverFadeInActive = false;
        }
      }));
      _armHandoverPostStartConfirm(standby, boundaryAbs);
      unawaited(_pauseAndDisposeRetiredSession(old));

      // 均衡器随活动会话重绑（套用当前设置）；系统媒体刷新一次避免旧会话
      // 的暂停事件把通知栏状态打回暂停。不重跑开播统计/断点/元数据/歌词。
      unawaited(_rebindEqualizerToSessionPlayer(standby.player));
      _lyricPositionStream?.bind();
      _lyricPositionStream?.refreshBoundary();
      notifyListeners();
      _syncSystemMedia();
      _onSyncPoke?.call();
      debugPrint('[play] 会话交接完成: activeGen=${standby.generation} '
          'live=$_liveTranscode offset=${_transcodeOffsetMs}ms');
    } catch (e) {
      _handoverSwitching = false;
      debugPrint('[play] 会话交接异常: $e');
    }
  }

  void _armHandoverPostStartConfirm(
      PlaybackSession session, Duration anchorAbs) {
    _handoverStartTimer?.cancel();
    _handoverStartAnchor = anchorAbs;
    _handoverStartTimer = Timer(bufferErrorConfirmWindow, () {
      _handoverStartTimer = null;
      if (_disposed ||
          _shuttingDown ||
          !identical(_activeSession, session) ||
          session.disposed) {
        return;
      }
      final abs = _activeNativeAbsolute();
      if (abs > _handoverStartAnchor + const Duration(milliseconds: 100)) {
        return;
      }
      final cur = _current;
      if (cur == null) return;
      debugPrint('[play] 交接后短确认窗口内未推进→按降级流程处理');
      _sourceInvalid = true;
      unawaited(_handleFailure(
        song: cur,
        error: const PlaybackFault(
          kind: PlaybackFaultKind.transient,
          message: '会话交接后未推进',
        ),
        at: _recoverAnchor(cur),
        allowSkip: !_startedManual,
        skipCheapSteps: true,
      ));
    });
  }

  Future<PlaybackSession> _pauseAndDisposeRetiredSession(
      PlaybackSession old) async {
    old.disposed = true;
    try {
      await old.player.pause();
    } catch (_) {}
    await _disposeSession(old);
    return old;
  }

  Future<bool> _fadePlayerVolume(
    AudioPlayer p, {
    required double to,
    double Function()? targetValue,
    required Duration duration,
    required bool Function() valid,
  }) async {
    final from = p.volume;
    final initialTo = (targetValue?.call() ?? to).clamp(0.0, 1.0).toDouble();
    if (!valid()) return false;
    if (duration <= Duration.zero || (from - initialTo).abs() < 1e-6) {
      _setVolumeOn(p, targetValue?.call() ?? to);
      return valid();
    }
    const tickMs = 16;
    final steps = (duration.inMilliseconds / tickMs).ceil().clamp(1, 1000);
    for (var i = 1; i <= steps; i++) {
      await Future<void>.delayed(const Duration(milliseconds: tickMs));
      if (!valid()) return false;
      final t = i / steps;
      final curTo = (targetValue?.call() ?? to).clamp(0.0, 1.0).toDouble();
      _setVolumeOn(p, from + (curTo - from) * t);
    }
    return valid();
  }

  Future<void> _rebindEqualizerToSessionPlayer(AudioPlayer p) async {
    final eq = _equalizer;
    if (eq == null) {
      _ensureEqualizer(p);
      return;
    }
    try {
      await eq.rebind(p);
      await eq.apply(commit: true);
    } catch (e) {
      debugPrint('[play] 交接后重绑均衡器失败: $e');
    }
  }

  /// 网络类失败判定（与鉴权/永久不可用区分开）：用于决定“跳歌”还是“挂起等待”。
  /// 鉴权被拒、文件不存在等重试无用，绝不能当网络中断处理。
  ///
  /// 兼容包装：分类逻辑已收敛到 [classifyFault]（结构化错误码优先）。
  @visibleForTesting
  static bool isNetworkFailure(Object? e) =>
      classifyFault(e).kind == PlaybackFaultKind.transient;

  /// 重试同一源必定再次失败的失败类型：鉴权被拒 / 源侧永久不可用。
  /// 这类错误不能留在“延迟恢复装载”里反复重装（会遮住 [_sourceInvalid]
  /// 的恢复分支，表现为点播放永远失败且不跳歌）。
  static bool _permanentLoadFailure(Object e) =>
      e is SourceAuthException || e is MediaProxyUnavailableException;

  /// 已处理过 completed 的曲目 key（含暂停导致的二次 completed，见监听器注释）。
  String? _completedKey;

  /// 歌曲身份 key（`sourceKey\0sourceRef`）：completed 去重与乐观位置归属共用。
  static String _positionKeyOf(Song s) => s.uid;

  /// 当前曲是否用户手动点播（playAt/playQueue/「下一首播放」；next/prev/自动/
  /// 失败重试=非手动）。自然完播（>95%）时在此基础上额外累计 `complete_manual`
  /// 权重 +0.1 一档。
  bool _startedManual = false;

  /// 本次曲目占用是否已记录离开样本/权重事件：自然结束与 next/prev 竞态下
  /// 只允许结算一次。换曲（[_play]）时重置。
  bool _departureSampled = false;

  /// 本轮实播秒数：跨暂停/关软件/冷启动/同曲切歌单累计，切歌时结算并清零。
  int _roundPlayedSec = 0;

  /// 本轮归属歌曲（`sourceKey\0sourceRef`）：恢复出的当前曲不一致时不得回填。
  String? _roundSongKey;

  /// 本轮是否已记过开播（同一轮暂停/恢复/错误重载不重复计数）。
  bool _roundStartRecorded = false;

  void _resetRound(Song s) {
    _roundPlayedSec = 0;
    _roundSongKey = _positionKeyOf(s);
    _roundStartRecorded = false;
  }

  /// 记录一次正常开播（加载成功且真正开始播放）：开播次数 +1。
  void _recordStartIfNeeded(Song s) {
    if (_roundStartRecorded || _shuttingDown || _disposed) return;
    final w = _weight;
    if (w == null) return;
    _roundStartRecorded = true;
    unawaited(w.onPlayStarted(s));
  }

  /// 从断点/镜像回填本轮进度：只有落盘时的歌曲与当前曲一致才沿用秒数。
  void _seedRound(Song s, int playedSec, String? storedSongKey) {
    final key = _positionKeyOf(s);
    _roundSongKey = key;
    _roundPlayedSec = storedSongKey == key ? playedSec : 0;
    _lastBpRoundSec = _roundPlayedSec;
  }

  /// 结束本轮：下一次起播（包括同一首重播）重新累计。
  void _endRound() {
    _roundPlayedSec = 0;
    _roundSongKey = null;
    _roundStartRecorded = false;
    _lastBpRoundSec = -1;
  }

  void _addRoundSec(int sec) {
    if (sec <= 0) return;
    final s = _playSecSong;
    if (s == null || _roundSongKey != _positionKeyOf(s)) return;
    _roundPlayedSec += sec;
  }

  /// 测试用：直接注入本轮已实播秒数（fake 时钟不推进位置流）。
  @visibleForTesting
  void debugSetRoundPlayedSec(int sec) {
    _roundPlayedSec = sec < 0 ? 0 : sec;
  }

  /// 结算当前挂钟窗口：整秒同时进入累计播放时长（落 play_meta）和本轮实播。
  void _settlePlaySecWindow() {
    final win = _playSecWindow;
    if (win == null) return;
    final r = settlePlaySecWindow(
      win,
      DateTime.now(),
      position: _lastPlatformPos,
      lastPosition: _playSecPosBase,
    );
    _playSecWindow = r.window;
    _playSecPosBase = _lastPlatformPos;
    if (r.sec > 0) {
      _playSecPending += r.sec;
      _addRoundSec(r.sec);
    }
  }

  /// 完播/进度的分母：播放器实际时长优先，缺失回退歌曲元数据。
  Duration? _meteringDuration(Song s) {
    final loaded = _player?.duration;
    if (loaded != null && loaded.inMilliseconds > 0) return loaded;
    final sec = s.duration;
    if (sec == null || sec <= 0) return null;
    return Duration(seconds: sec);
  }

  // ---------- 装载失败与播放错误（改进.txt：后台有概率停止播放） ----------

  /// 装载退避重试间隔：后台网络被回收/连接超时后重建连接再试一次。
  /// 非常量：测试可临时置零以免真的等待。
  @visibleForTesting
  static List<Duration> loadBackoff = const [
    Duration(seconds: 1),
    Duration(seconds: 3),
  ];

  /// 连续装载失败到该首数才停止：个别坏歌不卡住整条队列，
  /// 整队都不可播时也不会无限跳歌。
  static const int _loadFailSkipLimit = 3;

  /// 装载看门狗：原生装载器（ohos AVPlayer、桌面 mpv）对「主机不可达/
  /// 无响应」的 open 可能没有应用层超时——历史实测（mdk）IPv6 路由丢失时
  /// prepare 永久挂起，UI 卡 00:00/00:00、点播放无响应（2026-09-30）。
  /// AVPlayer 自带 15s 网络超时，本看门狗仍作兜底。
  /// 超时后交 [loadBackoff] 退避重试，重试耗尽走既有装载失败提示/跳曲。
  /// ExoPlayer 自带连接超时通常先于此报错（对 Android 无感）。
  static const Duration _loadUrlTimeout = Duration(seconds: 15);

  /// 装载前探针看门狗：[MusicSource.probe] 的 HttpClient 只有 5s 连接超时，
  /// 不覆盖「连上但无响应」；探针失败本就不阻塞装载，超时同按失败忽略。
  /// 4s 而不是更长的 10s：黑洞路由下主源+备用各等 10s 就是 20s，用户看到
  /// 的是「点了没反应」；探针只用于快速鉴权/可达性判定，宁可早放弃。
  static const Duration _probeTimeout = Duration(seconds: 4);

  /// 连续装载失败计数（成功装载即清零）。
  int _loadFailStreak = 0;

  /// 停滞看门狗：`playing==true` 但位置连续该时长不前进即判为卡死。
  /// 原生播放器断流后常停在 BUFFERING 且不报错（ExoPlayer/mpv/AVPlayer 都
  /// 可能如此），只有错误事件监听时永远等不到恢复。仅测试可改。
  ///
  /// 这是**最慢**的探测器：只在平台不上报错误时兜底。平台报错走统一失败处置，
  /// 停滞也按 transient 交给同一入口，由探测结果决定后续。
  @visibleForTesting
  static Duration stallTimeout = const Duration(seconds: 12);

  /// 看门狗检查周期（仅测试调小以免真等）。
  @visibleForTesting
  static Duration stallCheckInterval = const Duration(seconds: 2);

  /// 网络挂起后的探针间隔与单次超时：对真实音源发 1 字节 Range，
  /// 成功即从挂起进度自动续播（不引入系统网络监听依赖）。
  @visibleForTesting
  static Duration netProbeInterval = const Duration(seconds: 4);
  @visibleForTesting
  static Duration netProbeTimeout = const Duration(seconds: 5);

  Timer? _stallTimer;
  final _PositionStallDetector _stallDetector = _PositionStallDetector();

  /// 进入 buffering 怀疑态时冻结的恢复落点；等待判定期间不得被墙钟插值
  /// 或重载初值覆盖。非 null 表示正在计时。
  Duration? _stallResumeAt;
  Duration _stallBufferedAnchor = Duration.zero;

  /// 平台上报的原生播放位置（`playbackEventStream.updatePosition`，非墙钟插值）。
  /// 它只在平台状态变化时更新，不能当作持续心跳或停滞判据。
  Duration _lastPlatformPos = Duration.zero;

  /// 一次故障周期内已经尝试过的线路：耗尽后不得再切回去形成乒乓。
  String? _recoveryEpisodeKey;
  final Set<int> _recoveryTriedLines = <int>{};

  /// 稳定播放计时：恢复成功后必须真实播稳一个停滞阈值，才重置故障周期。
  DateTime? _recoveryHealthySince;
  Duration _recoveryHealthyAnchor = Duration.zero;

  /// 最后一次被确认的原生播放位置。恢复流程的落点、断点写入的合理下限都读它。
  ///
  /// 旧实现有多个位置副本（player.position / _lastPlatformPos / _lastKnownPos /
  /// _stallAnchorPlayPos / _restorePositionMs），0ms 污染断点正是副本不一致的
  /// 直接后果。现在「最后确认位置」只有这一个字段。
  Duration _verifiedPos = Duration.zero;

  /// 显式 seek 的目标：未确认前 [position] 与断点写入都以它为准，
  /// 避免重载瞬间的原生 pos=0 被当成真实进度。
  Duration? _pendingSeekTarget;

  /// 最后已知播放位置：装载失败后播放器 position 归零，恢复/重载仍能接回原处。
  Duration _lastKnownPos = Duration.zero;

  /// 当前曲没有有效音源（装载失败/播放错误/停止后）。此时播放器的 playing
  /// 可能是残留 true，点播放必须重新装载，不能对空播放器裸 `play()`。
  bool _sourceInvalid = false;

  /// 等待态（无缓存挂起，或本地缓存兜底播放中）。
  _WaitingState? _waiting;
  Timer? _waitTimer;
  bool _waitProbeInFlight = false;

  /// 线路探测选出的可达线路槽位：下一次装载把它排到候选首位。
  int? _preferredLine;

  /// 上次缓存兜底的曲目身份：下次装载优先尝试网络（可达才切回，否则继续用缓存）。
  String? _cacheFallbackKey;

  /// 最近一次 [_play] 装载失败的异常（等待恢复重开失败时用于重新诊断）。
  Object? _lastPlayError;

  /// 恢复协调器：错误/停滞/网络恢复/手动播放四个入口收敛到这里，
  /// 阶梯、截止期、每曲预算、位置验证都在其中（见 playback_recovery.dart）。
  late final RecoveryCoordinator _recovery = RecoveryCoordinator(
    config: _recoveryConfig(),
    host: _RecoveryBridge(this),
    log: _recLog,
  );

  RecoveryConfig _recoveryConfig() => RecoveryConfig(
        // 测试可调：真机默认值由 RecoveryConfig 提供，这里只跟随可调配项。
        reseekDeadline: recoveryReseekDeadline,
        reopenLoadDeadline: recoveryReopenLoadDeadline,
        reopenSeekDeadline: recoveryReopenSeekDeadline,
        verifyWindow: recoveryVerifyWindow,
      );

  /// 恢复阶梯的可调项（仅测试需要，生产用 [RecoveryConfig] 默认值）。
  @visibleForTesting
  static Duration recoveryReseekDeadline = const Duration(seconds: 5);
  @visibleForTesting
  static Duration recoveryReopenLoadDeadline = const Duration(seconds: 15);
  @visibleForTesting
  static Duration recoveryReopenSeekDeadline = const Duration(seconds: 5);
  @visibleForTesting
  static Duration recoveryVerifyWindow = const Duration(seconds: 3);

  void _recLog(String line) => debugPrint(line);

  /// 网络中断挂起中（播放页展示“恢复后自动继续播放”）。
  bool get reconnecting => _waiting != null && !_waiting!.cachePlaying;

  /// 退出中：不再重试/恢复（避免与 dispose 竞争）。
  bool _shuttingDown = false;

  /// 装载动作（测试注入；生产恒走 [_loadRouteCandidatesOnce]）。
  @visibleForTesting
  Future<void> Function(Song s, MusicSource src)? loadOverride;

  /// 测试入口：模拟平台上报播放错误（生产经 playbackEventStream.onError）。
  @visibleForTesting
  void debugPlaybackError(Object e) => _onPlaybackError(e);

  /// 测试入口：直接走统一失败处置（可指定 allowSkip / skipCheapSteps）。
  @visibleForTesting
  Future<void> debugHandleFailure(
    Song s,
    Object error, {
    Duration at = Duration.zero,
    bool allowSkip = false,
    bool skipCheapSteps = false,
  }) =>
      _handleFailure(
        song: s,
        error: error,
        at: at,
        allowSkip: allowSkip,
        skipCheapSteps: skipCheapSteps,
      );

  /// 测试入口：并行探测全部候选线路（诊断）。
  @visibleForTesting
  Future<List<LineProbeResult>> debugDiagnoseLines(Song s) => _diagnoseLines(s);

  /// 测试入口：当前是否处于缓存兜底播放。
  @visibleForTesting
  bool get debugCacheFallback => _waiting?.cachePlaying ?? false;

  /// 测试入口：切网是否已将当前远端播放实例标记为失效。
  @visibleForTesting
  bool get debugNetworkStale => _networkStale;

  /// 测试入口：恢复协调器是否在途。
  @visibleForTesting
  bool get debugRecoveryInFlight => _recovery.inFlight;

  /// 测试入口：当前存活的准备阶段预载数量。
  @visibleForTesting
  int get debugPreparedStageCount => _runtime.stageCount;

  /// 测试入口：某预载 key 是否仍在（租约有效）。
  @visibleForTesting
  bool get debugStagesInvalidated => _preloadLifecycleGeneration > 0;

  /// 测试入口：是否处于缓冲保护过渡态。
  @visibleForTesting
  bool get debugBufferProtected => _bufferProtected;

  /// 测试入口：是否存在备用预热会话 / 是否已就绪。
  @visibleForTesting
  bool get debugHasStandby => _standbySession != null;
  @visibleForTesting
  bool get debugStandbyReady => _standbySession?.ready ?? false;

  /// 测试入口：只跑装载重试（不碰队列/UI）。
  @visibleForTesting
  Future<LineLoadResult> debugLoadDirect(Song s, MusicSource src,
          {required bool Function() alive}) =>
      _playDirect(s, src, alive: alive);

  /// 测试入口：把断点节流时钟拨老（模拟「距上次入队 >25s」），验证节流
  /// 过期后暂停态原样补写仍不回推（无变化不刷 occurred_at 的回归防线）。
  @visibleForTesting
  void debugAgeBreakpointThrottle(Duration age) {
    _lastBpAtMs = DateTime.now().millisecondsSinceEpoch - age.inMilliseconds;
  }

  // ---------- 任务被划掉（Android 通知栏路径） ----------

  /// 已 dispose：生命周期回调可能晚于释放，迟到的通知栏/生命周期事件要挡住。
  bool _disposed = false;

  /// 任务被划掉（Android 通知栏路径）：停止播放但**保留断点/队列**。
  ///
  /// 之前这里走 `stopFromNotifier()`（会清断点），导致划掉/退出后再进入是空队列
  /// 重新从头播放（改进.txt 修复项）。划掉任务只是结束可见 Activity，用户没说要
  /// 丢掉进度——下次启动由断点恢复接回队列（受 resumeOnStartup 开关控制）。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) async {
    if (_disposed || _shuttingDown) return;
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        // 退到后台（后台播放照常继续），但先把在途的本地累计/落库结清：
        // Android 常在进程被杀时根本不给 detached，这段就白丢了；同时把写隔离
        // 里攒的批量落盘，别指望它在后台还能按时刷。
        // 必须等待断点落盘：避免进程被 LMK/Doze 在写入完成前杀掉导致断点丢失。
        // 播放时长先结清（含强制推送），再冲写隔离，保证 outbox 事件不丢。
        await _playSecStop();
        await _flushWritesQuietly();
        break;
      case AppLifecycleState.resumed:
        // 回前台：对账播放时长窗口（后台被节流后位置流可能停过），
        // 并补写断点。注意 [playing]/[position] 都会构造播放器，所以先看有没有
        // 播放现场——冷启动时不该为了这两个值把 AudioPlayer 建出来。
        if (_hasPlayScene) {
          _playSecReconcile(playing: playing);
          unawaited(_saveStateNow());
        }
        break;
      case AppLifecycleState.detached:
        _onDetached();
      case AppLifecycleState.inactive:
        // 短暂失去焦点（通知栏下拉、来电、多任务切换）：播放与累计都不该被打断。
        break;
    }
  }

  /// 有没有可持久化的播放现场（没有就别去碰 [player]——那会为了读一个 position
  /// 把播放器构造出来，冷启动时纯属白做）。
  bool get _hasPlayScene => _queue.isNotEmpty && _current != null;

  /// 落库待结算的播放时长与断点，失败只记日志（生命周期回调不该抛）。
  Future<void> _flushWritesQuietly() async {
    final idx = _index;
    if (idx == null) return;
    try {
      await idx.flushWrites();
      if (_hasPlayScene) await _saveState(position, src: 'background');
    } catch (e) {
      debugPrint('[play] 退后台落库失败（忽略）: $e');
    }
  }

  /// 回前台：强制写一次断点（跳过 [_maybeSaveState] 的 [_stateSaveInterval] 节流）。
  Future<void> _saveStateNow() async {
    if (!_hasPlayScene) return;
    try {
      await _saveState(position, src: 'foreground');
    } catch (e) {
      debugPrint('[play] 回前台写断点失败（忽略）: $e');
    }
  }

  /// 任务被划掉：按媒体应用惯例停止播放，但保留断点/队列供下次启动续播。
  void _onDetached() {
    if (kIsWeb || !Platform.isAndroid) return;
    // 不再按 notificationControls 分流：前台服务恒注册（见 main.dart）。
    debugPrint('[play] 任务被划掉，停止播放（保留断点）');
    unawaited(stopFromNotifier(clearResume: false));
  }

  // ---------- 下一首预载/预读（由 DirectSourceManager 的优先级队列统一调度） ----------

  /// 「下一首」：当前播放模式下接下来会是谁。预载与预读都按它来，
  /// 不能另采一次随机样本，否则预载会落到不会播的那首。
  ///
  /// 单曲循环没有下一首（播放器里已有缓冲，也没有不同的歌要准备）。
  Song? get nextUpSong => _mode == PlayMode.loopOne ? null : peekNext();

  /// 「当前曲元数据/封面」排进直连任务队列（最高优先级，接线见 main.dart）。
  /// 未接线时退回裸并发执行（单测与未接 manager 的场景）。
  void Function(String key, Future<void> Function() body)? _submitCurrentMeta;

  /// 下一首变了（插队/删曲/切模式）：通知外部重排下一两级任务。
  void Function(Song? next)? _onNextChanged;

  /// 与当前转码设置一致的变体缓存路径（无则 null）：由 DirectSourceManager
  /// 按当前码率/响度查变体缓存（接线见 main.dart）。未接线时按无变体处理。
  Future<String?> Function(MusicSource src, Song s)? _resolveTranscodeCache;

  /// 测试：播放器是否已构造。
  @visibleForTesting
  bool get debugPlayerBuilt => _player != null;

  /// 测试：播放器构造时套用的音频焦点开关（未构造时为 null）。
  @visibleForTesting
  bool? get debugBuiltAudioFocus => _player == null ? null : _builtAudioFocus;

  /// 应用音频焦点设置（通话等抢占时是否暂停/恢复）：重建播放器并恢复当前曲目。
  /// 均衡器/淡入淡出不走这里。
  Future<void> applyAudioConfig() async {
    // 还没建播放器：不必重建，首次构造会直接读到新设置。
    if (_player == null) return;
    _cancelBufferHandover(reason: 'applyAudioConfig');
    if (_current == null) {
      // 清理路径：取消渐变 + 收口挂起的淡出 Future（不暂停）+ 复位意图位。
      _cancelFadeAndComplete();
      _fadingPause = false;
      await _disposePlayer();
      _buildAndWire();
      notifyListeners();
      return;
    }
    final pos = position;
    final wasPlaying = player.playing;
    final current = _current!;
    final source = _curSource;
    debugPrint('[play] 音频配置变更→重建播放器 '
        'pos=${pos.inMilliseconds}ms playing=$wasPlaying');
    // 清理路径：同上——重建期间旧渐变作废，挂起的淡出 Future 解挂。
    _cancelFadeAndComplete();
    _fadingPause = false;
    await _disposePlayer();
    _buildAndWire();
    await _play(current,
        source: source, play: wasPlaying, preserveManual: true);
    // 直播转码态走分支 seek（带偏移重载），其余原生 seek。
    try {
      await seek(pos);
    } catch (_) {}
    notifyListeners();
  }

  /// 播放链路/转码设置变化后重载当前曲（直连↔代理、码率、响度均衡即时生效，无需重启）。
  ///
  /// 语义：
  /// - 保位置/保播放态：暂停态重载后仍暂停，播放态重载后从原位置继续；
  /// - 不碰队列/深层历史/睡眠定时/权重手动标记（与 [_play] 全量起播不同，
  ///   这里只换音频源，不视为一次新的播放）；
  /// - 用户缓存（手动/收藏自动缓存）恒播本地原文件（缓存优先，见 [_loadRouteCandidatesOnce]），
  ///   链路/转码变化对它无影响，直接返回 false 跳过重载，避免无谓打断；
  /// - 无当前曲或播放器未建时返回 false。
  ///
  /// 返回 true=已重载，false=跳过（无当前曲/未建播放器/已缓存/无源）。
  Future<bool> reloadCurrentForPlaybackRoute() async {
    final cur = _current;
    if (cur == null || _player == null || _shuttingDown || _disposed) {
      return false;
    }
    _cancelBufferHandover(reason: 'reloadRoute');
    // 经 resolver 取最新源（含编辑后的新 route），并同步 _curSource，
    // 使后续切歌也走新链路（即使本次因缓存跳过重载）。
    final fresh = _resolver?.call(cur.sourceKey) ?? _curSource;
    if (fresh == null) return false;
    _curSource = fresh;
    // 用户缓存优先：已缓存的歌恒播本地原文件，链路/转码变化不影响本次播放。
    try {
      final cached = await fresh.userCachedFilePath(cur);
      if (cached != null) return false;
    } catch (_) {
      // 查缓存失败按未缓存处理，继续重载。
    }
    final pos = position;
    final wasPlaying = player.playing && !_fadingPause;
    debugPrint('[play] 播放链路变更→重载当前曲 '
        'pos=${pos.inMilliseconds}ms playing=$wasPlaying');
    // 重载期间旧渐变作废，与 _play/applyAudioConfig 同口径。
    _cancelFadeAndComplete();
    _fadingPause = false;
    final token = ++_playToken;
    _notePlaybackInstanceInvalidated('reloadRoute');
    bool alive() => token == _playToken;
    String? loadNetworkFp;
    if (_isRemoteSource(fresh)) {
      loadNetworkFp = await _readNetworkFingerprint(bypassCache: _networkStale);
      if (!alive()) return false;
    }
    try {
      // 保位置：把绝对位置当作转码偏移透给装载（命中变体则本地 seek，
      // 命中转码流则服务端 start_sec；直连/字节流装载后仍需原生 seek）。
      final route = _playTraffic?.root
              .child('routeChange', trigger: TrafficTrigger.user) ??
          TrafficContext.root('routeChange',
              songKey: cur.uid, trigger: TrafficTrigger.user);
      final r = await route.run(() => _playDirectTracked(cur, fresh,
          alive: alive, token: token, startAt: pos));
      if (!alive()) return false;
      _curSource = r.source;
      _curLine = r.line;
      // 重载同样可能落到备用（自动线路下主源已不可用）：用户刚点了「切到自动
      // 线路」或改了链路设置，需要知道实际走的是哪条。
      _announceLineChange(cur, r);
      _loadFailStreak = 0;
      _sourceInvalid = false;
      if (_isRemoteSource(_curSource)) {
        _loadedNetworkFingerprint =
            loadNetworkFp ?? NetworkInfo.lastFingerprint;
      } else {
        _loadedNetworkFingerprint = null;
      }
      _networkStale = false;
      final activeReloaded = _activeSession;
      if (activeReloaded != null) {
        activeReloaded.liveTranscode = _liveTranscode;
        activeReloaded.transcodeStartSec = _transcodeStartSec;
        activeReloaded.networkFingerprint = _loadedNetworkFingerprint;
      }
      // 本次重载已把目标曲装好：启动期遗留的延迟恢复不再需要，继续挂着会
      // 让下一次点播放重新走 play:false 的延迟分支而不是直接续播。
      _clearRestorePosition();
      if (wasPlaying) {
        // 与 _play 同口径：自然播完时 playing 不复位，直接 play() 会空转，
        // 先复位再播，避免自动切歌无声。
        if (player.playing) {
          try {
            await player.pause();
          } catch (_) {}
        }
        unawaited(player.play().catchError((Object e) {
          if (!alive() || _shuttingDown) return;
          debugPrint('[play] 重载后 play 异常《${cur.title}》: $e');
        }));
        _recordStartIfNeeded(cur);
        _fadeIn();
      } else if (player.playing) {
        try {
          await player.pause();
        } catch (_) {}
      }
      if (!alive()) return false;
      // 直播转码流已从偏移处起播（变体命中亦已本地 seek），无需再 seek；
      // 其余链路（直连/字节流）仍需原生 seek 回原位置。
      if (!_liveTranscode) {
        try {
          await player.seek(pos);
        } catch (_) {}
      }
      _saveState(player.position, src: 'reload');
      if (wasPlaying && _tracksNetworkSource) {
        _startNetworkFingerprintWatch();
      } else if (!wasPlaying) {
        _stopNetworkFingerprintWatch();
      }
      notifyListeners();
      _syncSystemMedia();
      return true;
    } catch (e) {
      if (!alive()) return false;
      debugPrint('[play] 重载当前曲失败《${cur.title}》: $e');
      // 切换/重载失败要让用户看见，并落到可自动跳歌的 [_sourceInvalid] 恢复
      // 分支：旧实现只写日志，手切线路会表现成“提示成功但没声音”。
      _sourceInvalid = true;
      _deferredRestoreLoad = false;
      _deferredRestoreKey = null;
      _lastKnownPos = pos;
      AppToast.error(e, '切换播放链路失败');
      notifyListeners();
      _syncSystemMedia();
      return false;
    }
  }

  /// 丢弃当前播放器实例（不自动重建；下次访问 [player] 时按最新设置重建）。
  Future<void> _disposePlayer() async {
    _cancelBufferHandover(reason: 'disposePlayer');
    _stopNetworkFingerprintWatch();
    await _disposeEqualizer();
    final old = _activeSession;
    _runtime.takeActive();
    _syncClock.clear();
    await _disposeSession(old);
  }

  // ---------- 应用内音量（settings.md §3.2） ----------

  /// 当前应用内音量（0~100）。独立于系统音量：最终响度 = 系统音量 × 本值。
  int get appVolume => _appVolume;

  /// 调整应用内音量：钳制到 [0, 100]、持久化并立即应用。
  ///
  /// 淡出暂停进行中只更新基准值（不打断暂停语义），淡出完成回调会按新值
  /// 复位；其余情况（含淡入中）以用户拖动为准，取消剩余渐变直接落到新值。
  void setAppVolume(int value) {
    final v = value.clamp(0, 100);
    if (v == _appVolume) return;
    _appVolume = v;
    if (v > 0) _lastNonZeroVolume = v;
    _appSettings?.appVolume = v;
    _applyVolume();
    notifyListeners();
  }

  /// 快捷键/步进调节：每次 ±[delta]（默认 5）。
  void nudgeAppVolume(int delta) => setAppVolume(_appVolume + delta);

  /// 静音/恢复：静音记 0，恢复回到上次非零值（无记忆时回 100）。
  void toggleAppVolumeMute() {
    if (_appVolume > 0) {
      _lastNonZeroVolume = _appVolume;
      setAppVolume(0);
    } else {
      setAppVolume(_lastNonZeroVolume > 0 ? _lastNonZeroVolume : 100);
    }
  }

  /// 应用音量对应的播放器增益（0.0~1.0）。
  double get _baseVolume => _appVolume / 100.0;

  /// 把当前基准音量落到播放器；淡出暂停中不抢占渐变。
  void _applyVolume() {
    if (_player == null) return;
    if (_fadingPause) return;
    if (_fadeTimer != null) _cancelFade();
    _setVolumeSafe(_baseVolume);
  }

  // ---------- 淡入淡出（settings.md §3.2） ----------

  bool get _fadeOn => _appSettings?.fadeEnabled ?? false;

  Duration get _fadeDuration =>
      Duration(milliseconds: _appSettings?.fadeDurationMs ?? 1000);

  /// 平台音量调用：异常一律静默（headless 测试环境的 MissingPluginException、
  /// 播放器重建后的迟到写等），渐变状态机不因平台侧失败而中断。
  void _setVolumeSafe(double v) => _setVolumeOn(player, v);

  /// 指定播放器实例的音量写入（播放器构造期间不能走 [player] getter，避免递归）。
  void _setVolumeOn(AudioPlayer p, double v) {
    try {
      unawaited(p.setVolume(v.clamp(0.0, 1.0)).catchError((Object e) {
        // 静默：见上。
      }));
    } catch (_) {
      // setVolume 同步抛出同样静默。
    }
  }

  /// 平台暂停调用：异常静默（理由同 [_setVolumeSafe]）。
  Future<void> _pauseSafe() async {
    try {
      await player.pause();
    } catch (_) {}
  }

  /// 取消进行中的音量梯度（渐变被切歌/停止/重建/反向打断接管时调用）。
  /// 只停梯度本身，不执行任何暂停/复位副作用。
  void _cancelFade() {
    _fadeTimer?.cancel();
    _fadeTimer = null;
  }

  /// 取消渐变并收口挂起的淡出 Future（不执行暂停）：
  /// [_fadeOutThenPause] 的 await 方在渐变被接管时靠这里解挂，不悬挂。
  void _cancelFadeAndComplete() {
    _cancelFade();
    final c = _fadeOutCompleter;
    if (c != null) {
      _fadeOutCompleter = null;
      if (!c.isCompleted) c.complete();
    }
  }

  /// 统一音量梯度引擎：16ms 周期单定时器，把音量从 `player.volume` **当前值**
  /// 线性推到 [to]（淡入=应用基准音量 / 淡出=0.0），走完触发 [onDone]。
  ///
  /// - 一律从当前音量出发：反向打断时自然形成「从当前音量平滑过渡」，
  ///   不出现音量跳变（淡出若预设基准音量，打断回播瞬间会爆音）；
  /// - 进度按 tick 步进（每 16ms 走 16/duration），单定时器天然可 cancel；
  /// - 新梯度启动前先取消旧梯度（同一时刻至多一条活跃渐变）。
  void _startFade({
    required double to,
    required Duration duration,
    VoidCallback? onDone,
  }) {
    _cancelFade();
    if (duration <= Duration.zero) {
      _setVolumeSafe(to);
      onDone?.call();
      return;
    }
    final from = player.volume;
    if ((from - to).abs() < 1e-9) {
      _setVolumeSafe(to);
      onDone?.call();
      return;
    }
    final step = 16 / duration.inMilliseconds; // 每 tick（16ms）的进度增量
    var p = 0.0;
    _fadeTimer = Timer.periodic(const Duration(milliseconds: 16), (t) {
      p += step;
      if (p >= 1.0) p = 1.0;
      _setVolumeSafe(from + (to - from) * p);
      if (p >= 1.0) {
        t.cancel();
        if (identical(_fadeTimer, t)) _fadeTimer = null;
        onDone?.call();
      }
    });
  }

  /// 淡入：音量渐变回升到应用基准音量（关闭时直接置基准音量）。
  ///
  /// [fromZero] 为 true（默认）：从真实暂停恢复——先归零再渐升，维持既有听感；
  /// false：淡出中被反向打断回播——从当前音量平滑回升（引擎还在播，无需重调
  /// play()）。
  void _fadeIn({bool fromZero = true}) {
    _cancelFade();
    final target = _baseVolume;
    if (!_fadeOn) {
      _setVolumeSafe(target);
      return;
    }
    if (fromZero) _setVolumeSafe(0.0);
    if (target <= 0) {
      _setVolumeSafe(0.0);
      return;
    }
    _startFade(to: target, duration: _fadeDuration);
  }

  /// 淡出后真正暂停（关闭淡入淡出时直接暂停）。
  ///
  /// 返回的 Future 到**实际暂停完成**时才完成（睡眠定时/通知栏暂停依赖此
  /// 语义）；渐变被清理路径（切歌/停止/退出/重建）或反向打断取消时，Future
  /// 同样会完成——但**不**执行暂停，由接管方决定后续状态。
  Future<void> _fadeOutThenPause() async {
    // 启动恢复期已有待播放目标时，主动暂停直接取消它；恢复尾看到 false
    // 就不会再补一次 play。
    if (_restoreResumeTarget != null) _restoreResumeTarget = false;
    // 用户/守卫/通知栏/睡眠/写盘等主动暂停：取消“焦点暂停后自动续播”意图。
    // 焦点抢占本身不经过这里（原生桥已暂停），故不会误清标记。
    _audioFocusPaused = false;
    _audioFocusSavePending = false;
    if (!_fadeOn) {
      // 直接暂停路径同样复位意图位：淡出进行中把开关关掉后再暂停，不能让
      // pending-pause 标志卡死（否则 playing 目标态恒为已暂停）。
      _fadingPause = false;
      await _pauseSafe();
      return;
    }
    _cancelFadeAndComplete();
    _fadingPause = true;
    final completer = Completer<void>();
    _fadeOutCompleter = completer;
    _startFade(
      to: 0.0,
      duration: _fadeDuration,
      onDone: () async {
        await _pauseSafe();
        // 仅当本回调仍是活跃的淡出收尾时才做复位：收尾窗口被新的渐变/
        // 恢复/重入淡出接管时（[_fadeOutCompleter] 已被收口或替换），
        // 迟到的音量/意图位复位会破坏接管的渐变（跳变、目标态错乱）。
        if (identical(_fadeOutCompleter, completer)) {
          if (_fadeTimer == null) _setVolumeSafe(_baseVolume);
          _fadingPause = false;
        }
        _completeFadeOut(completer);
      },
    );
    return completer.future;
  }

  /// 收口挂起的淡出 Future（暂停完成或渐变被取消都走这里）。
  void _completeFadeOut(Completer<void> completer) {
    if (!completer.isCompleted) completer.complete();
    if (identical(_fadeOutCompleter, completer)) _fadeOutCompleter = null;
  }

  // ---------- 均衡器（settings.md §3.2，Android/Windows/Linux） ----------

  /// 当前构建是否具备应用级均衡器能力（鸿蒙 AVPlayer/Web 为 false）。
  bool get equalizerSupported => EqualizerService.supportedOnThisPlatform;

  /// 单段增益写入（UI 拖动中调用）。设置先落内存，随后由后端实时下发；
  /// 桌面走 af-command，Android 原生侧做 40ms 合并。
  Future<void> setEqBand(int index, double db) async {
    final s = _appSettings;
    if (s == null || index < 0 || index >= kEqBandCount) return;
    final bands = s.eqBands;
    bands[index] = db.clamp(kEqMinDb, kEqMaxDb).toDouble();
    s.eqBands = bands;
    await _equalizer?.apply(commit: false);
  }

  /// 应用预设/重置：整组写入并立即落成可跨 seek 的完整参数。
  Future<void> setEqPreset(List<double> gains) async {
    final s = _appSettings;
    if (s == null) return;
    s.eqBands = gains;
    await _equalizer?.apply(commit: true);
  }

  /// 前级衰减（dB，[-12, 0]）：需要重建整条链，直接 commit。
  Future<void> setEqPreamp(double db) async {
    final s = _appSettings;
    if (s == null) return;
    s.eqPreampDb = db;
    await _equalizer?.apply(commit: true);
  }

  /// 开/关均衡器：不再重建播放器；后端立即启用/旁路。
  Future<void> setEqualizerEnabled(bool enabled) async {
    final s = _appSettings;
    if (s == null) return;
    s.equalizerEnabled = enabled;
    await _equalizer?.apply(commit: true);
  }

  /// 拖动结束：把本次实时参数写回后端存储（mpv af set / Android 完整更新）。
  Future<void> flushEqualizer() async {
    await _equalizer?.flush();
  }

  /// 备份导入等外部改动后，重新读取设置并下发。
  Future<void> reloadEqualizerSettings() async {
    await _equalizer?.apply(commit: true);
  }

  /// 关联源解析器（混合队列时按歌曲 sourceKey 逐首选择播放源）。
  void attachSourceResolver(SourceResolver resolver) {
    _resolver = resolver;
  }

  /// 该歌曲在本机是否有可直连的播放源（断点恢复跳过不可播曲目用）。
  bool _playable(MusicSource? src) => src != null && src.supportsDirect;

  /// 关联本地索引（断点持久化/恢复）与权重存储（事件调权）。
  void attachPersistence({
    required LocalIndex index,
    required SongWeightStore weight,
    void Function(MusicSource src, Song s)? onTrackStarted,
    void Function(Song s)? onSongMetaRefreshed,
    void Function(Song? next)? onNextChanged,
    void Function(String key, Future<void> Function() body)? submitCurrentMeta,
    Future<String?> Function(MusicSource src, Song s)? resolveTranscodeCache,
  }) {
    _index = index;
    _weight = weight;
    _onTrackStarted = onTrackStarted;
    _onSongMetaRefreshed = onSongMetaRefreshed;
    _onNextChanged = onNextChanged;
    _submitCurrentMeta = submitCurrentMeta;
    _resolveTranscodeCache = resolveTranscodeCache;
  }

  /// 播放器实例，**首次使用时才构造**。
  ///
  /// 构造 PlayerProvider 时 [attachAppSettings] 还没调用，若此时建播放器，
  /// 音频焦点只能读到默认值——「忽略音频焦点」冷启动永远失效，必须进
  /// 设置页手动切一次开关才生效。延迟构造保证第一次建时就拿到真实设置；
  /// 均衡器服务也在设置注入后才挂到播放器上。
  AudioPlayer get player {
    final cur = _activeSession;
    if (cur != null) return cur.player;
    _buildAndWire();
    return _activeSession!.player;
  }

  PlaybackSession _spawnSession({bool standby = false}) =>
      _runtime.spawnSession(standby: standby);

  AudioPlayer _buildAndWire() {
    // 播放器实例变化会丢位置/重新 prepare：任何意外重建都应留下时间点。
    debugPrint('[play] 创建/重建播放器实例');
    // 重建播放器即放弃旧的焦点暂停意图，避免旧实例的 RESUME 事件误触发。
    _audioFocusPaused = false;
    _audioFocusSavePending = false;
    _syncClock.clear();
    final session = _spawnSession();
    _runtime.setActive(session);
    _lastPlayerStatePlaying = session.player.playing;
    // 新实例音量默认 1.0：立即落到应用基准音量，避免暂停态重建后突然变响。
    _setVolumeOn(session.player, _baseVolume);
    _ensureEqualizer(session.player);
    if (_lyricPositionStream != null) _lyricPositionStream!.bind();
    return session.player;
  }

  Future<void> _disposeSession(PlaybackSession? session) =>
      _runtime.disposeSession(session);

  /// 播放器就绪后挂载均衡器后端（设置尚未注入时留到 attachAppSettings）。
  ///
  /// 先 dispose 旧服务再由 [_buildAndWire] 新建；这里只兜底异常路径。
  void _ensureEqualizer(AudioPlayer p) {
    final s = _appSettings;
    if (s == null || _shuttingDown || _disposed) return;
    if (_equalizer != null) return;
    late final EqualizerService svc;
    svc = EqualizerService(
      player: p,
      settings: s,
      onCapabilities: (caps) {
        // 旧服务在重建/销毁后仍可能回调，按当前实例身份过滤。
        if (_disposed || !identical(_equalizer, svc)) return;
        equalizerCapabilities.value = caps;
      },
    );
    _equalizer = svc;
    unawaited(svc.init());
  }

  Future<void> _disposeEqualizer() async {
    final eq = _equalizer;
    _equalizer = null;
    equalizerCapabilities.value = null;
    if (eq == null) return;
    try {
      await eq.dispose();
    } catch (_) {}
  }

  // ---------- 播放时长采集（改进.txt：播放时长精确到秒） ----------

  /// 累计播放秒数的批量落库阈值：约每 [_playSecFlushAt] 秒写一次库，
  /// 暂停/切歌/退出时立即结清。
  static const int _playSecFlushAt = 20;

  /// 当前挂钟窗口起点（只在「正在播」时非空）。
  DateTime? _playSecWindow;

  /// 已结算但还没落库的秒数。
  int _playSecPending = 0;

  /// [_playSecPending] 归属的歌曲（切歌时先把上一首结清）。
  Song? _playSecSong;

  /// 上次结算时的**原生**播放位置（不是 just_audio 的墙钟插值）：采集断档后
  /// 用它判断挂起期间媒体到底有没有前进（见 [_playSecReconcile]）。
  Duration? _playSecPosBase;

  /// 采集 tick（positionStream，播放中约 200ms 一次）：对齐「当前曲 + 是否在播」
  /// 与挂钟窗口。
  ///
  /// 挂在已有的 positionStream 上而不是另起定时器：播放中位置流本身就是稳定的
  /// 心跳，且自动续播/错误恢复时 `playing` 一直为 true 不产生新事件，靠 playing
  /// 事件会漏采——这里每次都按 [_current] 重新对账，切歌自动归属到新歌。
  ///
  /// 断档保护：设备休眠/进程被冻结时位置流停摆而 `playing` 仍是 true，恢复后
  /// 首个 tick 若按挂钟整段结算，会把几小时挂起时间记成播放（真机事故：一首
  /// 4 分钟的歌累计到 11 小时）。[settlePlaySecWindow] 对超长间隔只认原生位置
  /// 前进量，这里是它的位置基准维护处。
  void _playSecReconcile({required bool playing}) {
    final s = _current;
    if (s == null || !playing) {
      unawaited(_playSecStop());
      return;
    }
    if (_playSecSong == null || !_same(_playSecSong!, s)) {
      unawaited(_playSecFlush(forcePush: true)); // 换歌：先结清上一首并强制推送
      _playSecSong = s;
      _playSecPosBase = null; // 换了音源，旧位置基准不再可比
      // 同曲恢复/切歌单不重置本轮；真正换歌才清零。
      if (_roundSongKey != _positionKeyOf(s)) _resetRound(s);
    }
    _playSecWindow ??= DateTime.now();
    _settlePlaySecWindow();
    if (_playSecPending >= _playSecFlushAt) unawaited(_playSecFlush());
  }

  /// 暂停/停止/退出：结清窗口并立即落库 + 强制推送播放时长。
  Future<void> _playSecStop() async {
    _settlePlaySecWindow();
    _playSecWindow = null;
    _playSecPosBase = null;
    await _playSecFlush(forcePush: true);
  }

  /// 落库待结算秒数 + 节流推送 `song.state`（5 分钟心跳，暂停/切歌/退出强制）。
  /// 播放次数由时长派生，无需单独同步。
  Future<void> _playSecFlush({bool forcePush = false}) async {
    final s = _playSecSong;
    final sec = _playSecPending;
    final w = _weight;
    if (s == null || sec <= 0 || w == null) return;
    _playSecPending = 0;
    try {
      await w.addPlaySec(s, sec);
      await w.syncPlaySec(s, force: forcePush);
    } catch (_) {
      // 落库/入队失败静默：下次 flush 重试，不打断播放。
    }
  }

  /// 关联用户设置：套用默认播放模式（settings.md §3.2 `play_mode_default`），
  /// 之后每次切模式写回。顺带校正播放器构造时读到的音频配置（冷启动）。
  void attachAppSettings(AppSettings settings) {
    _appSettings = settings;
    _appVolume = settings.appVolume;
    if (_appVolume > 0) _lastNonZeroVolume = _appVolume;
    final m = PlayModeParse.fromStored(settings.playModeDefault);
    if (_mode != m) _mode = m;
    _applyAudioConfigIfNeeded();
    _applyVolume();
    refreshPlaybackGuard();
    final p = _player;
    if (p != null) {
      _ensureEqualizer(p);
      unawaited(_equalizer?.apply(commit: true) ?? Future<void>.value());
    }
  }

  /// 装配播放保护统一入口（main 注入 `AudioGuardPlatform` /
  /// `AudioFocusPlatform`）。Android/鸿蒙以外平台两者为 no-op，行为不变。
  /// 装配后立即按当前开关同步订阅，并在播放器已处于播放态时补判一次静音暂停。
  void attachPlaybackGuard(
    AudioGuardPlatform guardPlatform,
    AudioFocusPlatform focusPlatform,
  ) {
    _playbackGuard?.dispose();
    _playbackGuard = PlaybackGuard(
      platform: guardPlatform,
      focusPlatform: focusPlatform,
      volumePauseEnabled: () => _appSettings?.pauseOnZeroVolume ?? false,
      disconnectPauseEnabled: () =>
          _appSettings?.pauseOnDeviceDisconnect ?? false,
      isPlaying: () => _player?.playing ?? false,
      onPause: _handleAutoPause,
      onResume: _handleAutoFocusResume,
    );
    _playbackGuard!.refresh();
    if (_player?.playing ?? false) _playbackGuard!.onPlaybackStarted();
  }

  /// 设置开关变动后同步守卫订阅（开启则订阅原生信号，全关则注销）。
  /// 若播放中刚打开静音暂停（音量已经是 0），补判一次，避免等不到变化事件。
  void refreshPlaybackGuard() {
    _playbackGuard?.refresh();
    _playbackGuard?.onPlaybackStarted();
  }

  /// 播放保护统一自动暂停入口：焦点 / 静音 / 断连共用。
  ///
  /// 静音/断连是应用主动保护性暂停，立即执行（不等淡出）；焦点抢占时
  /// 系统已强制暂停音频，原生桥负责同步 AVPlayer 状态，这里兜底暂停并
  /// 收口 UI/断点，避免原生回调缺失时状态卡在“播放中”。
  Future<void> _handleAutoPause(AutoPauseRequest req) async {
    if (_shuttingDown || _disposed) return;
    _cancelBufferHandover(reason: 'autoPause');
    final p = _player;
    if (p == null) return;
    debugPrint('[play] 自动暂停请求 reason=${req.reason.name} '
        'focus=${req.isFocus} focusWasPlaying=${req.focusWasPlaying} '
        'playing=${p.playing} pos=${p.position.inMilliseconds}ms');

    if (req.isFocus) {
      final wasPlaying = req.focusWasPlaying ?? false;
      // 用户本来就在暂停态，且本地也未播放：无需收口。
      if (!wasPlaying && !p.playing) return;
      // 用户手动暂停的淡出仍在收尾：不抢恢复意图，交给用户暂停路径。
      if (_fadingPause) {
        if (req.reason == AutoPauseReason.audioFocus) {
          _audioFocusPaused = false;
        }
        return;
      }
      // 焦点抢占优先：取消可能还在跑的淡入，避免暂停后音量仍在变。
      _cancelFadeAndComplete();
      _fadingPause = false;
      // 临时失去焦点才记录“焦点暂停”，恢复时按开关自动续播；
      // STOP 是永久失去焦点，只暂停不自动恢复。
      _audioFocusPaused = req.reason == AutoPauseReason.audioFocus;
      if (p.playing) {
        _audioFocusSavePending = true;
        // 原生已判定在播时由 audioInterrupt 回调发起 pause，这里不再重复；
        // 只有原生状态滞后（wasPlaying=false 但本地仍在播）才兜底。
        if (!wasPlaying) await _pauseSafe();
      }
      if (!p.playing) _finishAudioFocusPause();
      notifyListeners();
      _syncSystemMedia();
      return;
    }

    if (_fadingPause || !p.playing) return;
    _userTookOver = true;
    // 保护性暂停接管：取消可能残留的焦点续播意图与淡入。
    _audioFocusPaused = false;
    _audioFocusSavePending = false;
    _cancelFadeAndComplete();
    await _pauseSafe();
    notifyListeners();
    _syncSystemMedia();
    _saveForcedAndPoke();
  }

  /// 焦点恢复：仅临时失去焦点（PAUSE）且开关开启时自动续播。
  Future<void> _handleAutoFocusResume() async {
    if (!_audioFocusPaused) return;
    _audioFocusPaused = false;
    if (!(_appSettings?.audioFocusEnabled ?? true)) return;
    await _resumeFromAudioFocus();
  }

  void _finishAudioFocusPause() {
    _audioFocusSavePending = false;
    final p = _player;
    // 只在“可续播的暂停”上落断点：stop()/idle 的暂停位置恒为 0，写入会
    // 覆盖已有断点（与状态流里的 ready 限定保持同一口径）。
    if (p != null && p.processingState == ProcessingState.ready) {
      _saveForcedAndPoke();
    }
  }

  Future<void> _resumeFromAudioFocus() async {
    if (_shuttingDown || _disposed) return;
    final p = _player;
    if (p == null || p.playing) return;
    debugPrint('[play] 焦点恢复→自动续播 '
        'pos=${p.position.inMilliseconds}ms');
    // 焦点暂停期间可能有挂起的淡出 Future（用户刚点暂停又切走）：先收口，
    // 避免恢复后迟到的淡出回调把音量/意图位复位。
    _cancelFadeAndComplete();
    _fadingPause = false;
    // 焦点恢复也是明确的播放意图：覆盖恢复期被连点取消的目标态。
    if (_restoreFuture != null) _restoreResumeTarget = true;
    await _resumeOrReplay();
    if (_disposed || _shuttingDown) return;
    notifyListeners();
    _syncSystemMedia();
    _onSyncPoke?.call();
  }

  /// 文件写盘/上传前暂停（嵌入等外部写操作调用）：走与暂停同一路径（含
  /// 淡出），并**等待引擎实际暂停完成后**才返回，保证写盘时无人读文件。
  ///
  /// 返回 true 表示本次调用把播放暂停了（调用方写完后应恢复播放）；
  /// 未在播 / 用户刚点的暂停仍在收尾 → 返回 false（不接管、不替用户恢复）。
  Future<bool> pauseForFileWrite() async {
    final p = _player;
    if (p == null || _shuttingDown || _disposed) return false;
    if (_fadingPause) {
      // 淡出在途：等实际暂停落地再放行写盘，但不接管恢复。
      final f = _fadeOutCompleter?.future;
      if (f != null) {
        try {
          await f;
        } catch (_) {}
      }
      return false;
    }
    if (!p.playing) return false;
    _userTookOver = true;
    await _fadeOutThenPause();
    notifyListeners();
    _syncSystemMedia();
    _saveForcedAndPoke();
    return true;
  }

  /// 关联服务器可达性门控（main 注入 `direct.isServerAvailable`）：
  /// 直连歌曲断点仅在连着服务器时上报，避免未配对用户 outbox 积压。
  void attachServerAvailable(bool Function() fn) {
    _serverAvailable = fn;
  }

  /// 同步引擎钩子（main 注入；未注入时播放不受影响）：
  /// - [onPlayingChanged]：实际播放态（播放状态流驱动，含自动续播/守卫全路径），
  ///   供 SyncEngine 做“后台播放中仍同步”门控；
  /// - [onSyncPoke]：播放/暂停/切歌后的即时同步（单飞合并，不断网锤）。
  void Function(bool playing)? _onPlayingChanged;
  void Function()? _onSyncPoke;
  void attachSyncHooks({
    void Function(bool playing)? onPlayingChanged,
    void Function()? onSyncPoke,
  }) {
    _onPlayingChanged = onPlayingChanged;
    _onSyncPoke = onSyncPoke;
  }

  /// 切歌后的即时同步：断点先落 outbox，再 poke（保证本轮 push 能带走新事件）。
  void _pokeSyncAfterSave(Future<void> Function() save) {
    final poke = _onSyncPoke;
    if (poke == null) return;
    unawaited(save().then((_) => poke()));
  }

  /// 队列长度：读长度不必走 [queue] 的不可变拷贝（通知期 select 用）。
  int get queueLength => _queue.length;

  List<Song> get queue => List.unmodifiable(_queue);
  Song? get current => _current;

  /// 当前曲在运行时队列中的下标（面板/队列页高亮与定位用）：
  /// 按下标比较，融合队列里的同首复本不会两行同亮（[isCurrent] 按身份，
  /// 复本行都会亮）。[_idx] 恒被钳在队内；空队时为 0（调用方自行判空）。
  int get currentIndex => _idx;
  bool get hasCurrent => _current != null;

  /// 展示用当前位置：断点恢复的乐观值（[_restorePositionMs]）在装载/seek 完成前
  /// 优先——首帧进度条即停在上次位置；之后与真实播放器位置一致。
  /// 归属校验：中途切到别的歌（恢复装载期用户点播/切歌）时自动失效，不用
  /// 逐个接管点位手动清理。
  Duration get position {
    final r = _restorePositionMs;
    final c = _current;
    if (r != null && c != null && _restorePositionKey == _positionKeyOf(c)) {
      return Duration(milliseconds: r);
    }
    // 未确认的 seek 目标优先于播放器插值：重载期间原生会先报 0，若直接用
    // player.position，进度条会在恢复窗口内闪回开头。
    final pending = _pendingSeekTarget;
    if (pending != null) return pending;
    final base = player.position;
    // 直播转码流：播放器位置从流起点（偏移处）计，展示需叠加服务端 start_sec。
    return absolutePositionForStream(
      base,
      liveTranscode: _liveTranscode,
      transcodeStartSec: _transcodeStartSec,
    );
  }

  /// 当前播放生命周期代次：装载/接管/恢复/切网/停止时递增。控制层据此判断
  /// 之前发出的定位/倍率意图是否仍可作用于当前会话。
  int get playbackEpoch => _playbackEpoch;

  /// 原生实例或网络连接代次：仅在重建、切网失效、停止时递增。
  int get playbackInstanceEpoch => _playbackInstanceEpoch;

  /// 当前播放会话是否可接受齐播闭环控制（seek/倍率/采样）。
  ///
  /// 装载、恢复、切网失效、等待态、缓冲保护/交接和未确认延迟恢复期间都为
  /// false：这些阶段由恢复/装载链推进，控制层不得采样偏差或下发硬修正，
  /// 等新 epoch 就绪后再按最新时间线重新提交。
  bool get syncReady {
    if (_disposed || _shuttingDown) return false;
    final s = _activeSession;
    if (s == null || s.disposed) return false;
    if (_current == null || _curSource == null) return false;
    // 测试注入 loadOverride 时不会驱动原生 processingState（保持 idle），
    // 生产路径必须以平台 ready 为准。
    if (loadOverride == null &&
        s.player.processingState != ProcessingState.ready) {
      return false;
    }
    if (_loadingToken != null ||
        _recovery.inFlight ||
        _recreateInFlight != null ||
        _waiting != null ||
        _hasDeferredRestore) {
      return false;
    }
    if (_bufferProtected ||
        _standbySession != null ||
        _handoverSwitching ||
        _pendingSeekTarget != null) {
      return false;
    }
    if (_networkStale || _sourceInvalid || _fadingPause) return false;
    return true;
  }

  /// 齐播闭环控制使用的播放位置：单调时钟外推 + 原生位置低通校正。
  ///
  /// 与展示用 [position] 的区别：
  /// - 不含断点恢复的乐观值/未确认 seek 目标（那些是展示语义）；
  /// - 原生位置事件只做限幅校正，不受各端 `playbackEvent`/`timeUpdate` 粒度
  ///   与墙钟外推影响；
  /// - 尚未定位（未收到任何平台事件）时回退到 [position]，保证兼容旧测试桩。
  Duration get syncPosition {
    if (!_syncClock.anchored) return position;
    final raw = _syncClock.position();
    return absolutePositionForStream(
      raw,
      liveTranscode: _liveTranscode,
      transcodeStartSec: _transcodeStartSec,
    );
  }

  /// 展示用总时长：播放器未装载出真实时长时，回退到当前歌曲元数据时长
  /// （[Song.duration] 为秒）——首帧即有正确的总时长，不再显示 0:00/0:00。
  Duration? get duration {
    // 延迟装载态播放器里可能还留着上一首的时长（镜像 adopt/回退到延迟路径），
    // 不能拿它显示当前曲：一律回退到当前歌曲元数据时长。
    if (_hasDeferredRestore) {
      final sec = _current?.duration;
      return sec == null ? null : Duration(seconds: sec);
    }
    final loaded = _player?.duration;
    if (loaded != null) return loaded;
    final sec = _current?.duration;
    return sec == null ? null : Duration(seconds: sec);
  }

  /// 界面/目标播放态：淡出暂停进行中（pending-pause，[_fadingPause]）时提前
  /// 翻转为 false——播放/暂停按钮点击后一帧内响应目标意图，不等音频淡出完成；
  /// 启动恢复等待期返回 [_restoreResumeTarget]（连点后的待应用目标态）；
  /// 其余渐变之外的任意时刻与实际播放状态一致。
  ///
  /// provider 内部对**实际**播放状态的判断（睡眠定时、断点保存、切歌复位、
  /// [toggle] 分支等）不经此 getter，一律直引 `player.playing`。
  bool get playing {
    if (_fadingPause) return false;
    final restoreTarget = _restoreResumeTarget;
    if (restoreTarget != null) return restoreTarget;
    return player.playing;
  }

  PlayMode get mode => _mode;

  /// 随机播放模式是否启用加权随机（默认开）。
  /// 关闭后为普通随机：池 = 完整基座 - 深层列表已播身份 - 当前曲，
  /// 按深层列表容量自然换轮（不放回抽取）。
  bool get weightedRandomEnabled => _appSettings?.weightedRandomEnabled ?? true;

  /// 是否为当前播放曲（按 sourceKey + sourceRef，避免多源 id 碰撞）。
  bool isCurrent(Song s) {
    final c = _current;
    return c != null && _same(c, s);
  }

  /// 按「歌曲标题显示格式」格式化（通知栏等无 BuildContext 场景）。
  String displayTitle(Song s) => formatSongTitleWith(s, _appSettings);

  /// 当前歌曲权重因子（无存储时为空；用于播放页展示，可选）。
  /// 展示口径与抽样一致：「不喜欢」锁定态显示 0.1（[SongWeightStore.dislikedFactor]）。
  double? get currentWeightFactor {
    final s = _current;
    final w = _weight;
    if (s == null || w == null) return null;
    return w.effectiveFactorOf(s);
  }

  /// 当前活动播放会话的实际转码状态快照（供播放页信息栏「音质」字段）。
  ///
  /// 只认活动会话已生效的实际路由：不读取转码设置推断；备用路由交接完成前
  /// 不计入；实际回落到直连/缓存/代理时 [PlaybackTranscodeSnapshot.isTranscoding]
  /// 为 false。路由更新后的通知由会话交接/重载/装载流程触发。
  PlaybackTranscodeSnapshot get playbackTranscode {
    final route = _activeSession?.route;
    if (route == null || route.kind != PlaybackRouteKind.transcode) {
      return const PlaybackTranscodeSnapshot.none();
    }
    return PlaybackTranscodeSnapshot.transcoding(
      bitrate: route.bitrate,
      loudnorm: route.loudnorm,
    );
  }

  void setMode(PlayMode m) {
    if (_mode == m) return;
    _mode = m;
    _peekedNext = null; // 模式变了，旧的预取结果作废
    // 离开加权随机时，未落账的拒绝采样计数与次数冷却计数不再有意义。
    if (m != PlayMode.weighted) {
      _pendingWeightedRejections = const <String, int>{};
      _weightedDrawCounts.clear();
    }
    final s = _appSettings;
    if (s != null && s.playModeDefault != m.name) {
      s.playModeDefault = m.name;
    }
    notifyListeners();
    // 播控卡循环模式按钮需要跟随（鸿蒙 AVSession 经 systemMediaSync 回推）。
    _syncSystemMedia();
  }

  /// 通知栏「播放模式」按钮：与播放页模式按钮一致的循环切换。
  void cycleMode() {
    final m = _mode;
    final next = PlayMode.values[(m.index + 1) % PlayMode.values.length];
    setMode(next);
  }

  /// 系统播控卡/设置等入口的播放模式变更：经过统一入口门；遥控/齐播时
  /// 作为会话命令，被控端先本机夺回，本机模式保持原有 setMode 语义。
  Future<void> requestSetMode(PlayMode m) async {
    final gate = _ingressGate;
    if (gate != null && !_isIngressBypassed) {
      final handled = await gate.interceptPlaybackCall(
        LocalIngressRequest('setMode', {'mode': m.name}),
        () async => setMode(m),
      );
      if (handled) return;
    }
    setMode(m);
  }

  Future<void> requestCycleMode() async {
    final m = _mode;
    final next = PlayMode.values[(m.index + 1) % PlayMode.values.length];
    await requestSetMode(next);
  }

  /// 设置页切换「加权随机」开关后调用：作废旧算法预取的下一首，
  /// 关闭加权时丢弃未落账的拒绝采样计数。深层列表保持不变——它本身就是
  /// 普通随机的轮次状态（池 = 基座 - 深层列表）。
  void onRandomAlgorithmChanged() {
    _peekedNext = null;
    if (!weightedRandomEnabled) {
      _pendingWeightedRejections = const <String, int>{};
      _weightedDrawCounts.clear();
    }
    notifyListeners();
    _onNextChanged?.call(nextUpSong);
  }

  // ---------- 控制会话独立播放上下文 ----------

  List<Song> _loadCanonicalDeepSongs(String playlistUuid) {
    final idx = _index;
    if (idx == null) return const <Song>[];
    final raw =
        idx.loadDeepList(PlayerProvider.anchorForPlaylist(playlistUuid));
    if (raw == null || raw.isEmpty) return const <Song>[];
    try {
      return DeepListController.parseEntries(jsonDecode(raw));
    } catch (_) {
      return const <Song>[];
    }
  }

  List<Song>? _playlistSongsForUuid(String playlistUuid) {
    final idx = _index;
    if (idx == null) return null;
    final pid = idx.playlistIdOfUuid(playlistUuid);
    if (pid == null) return null;
    try {
      final songs = idx.playlistSongs(pid);
      if (songs.isEmpty) return null;
      return _resolveLiveAll(songs);
    } catch (_) {
      return null;
    }
  }

  Future<List<Song>> _latestCanonicalDeepSongs(String playlistUuid,
      {required List<Song> fallbackBase}) async {
    // 本地 canonical 优先：会话期间 canonical 未写入，若本地已有历史则它至少
    // 等于进入会话时的 base（可能含尚未同步的本机历史）。镜像可能比 base 旧，
    // 优先套镜像会把 base 回退；并发独立端的更新交给退出后的正常同步三向合并。
    final local = _loadCanonicalDeepSongs(playlistUuid);
    if (local.isNotEmpty) return local;
    final playlistSongs = _playlistSongsForUuid(playlistUuid);
    final idx = _index;
    final mirror = idx?.breakpointMirrorOf(playlistUuid);
    if (mirror != null &&
        mirror.deepListJson != null &&
        mirror.deepListJson!.isNotEmpty) {
      final songs = playlistSongs ?? _fusedBase ?? _queue;
      final refIndex = _refIndexMap(songs);
      final fromMirror =
          _deepListFromMirror(mirror.deepListJson, songs, refIndex);
      if (fromMirror.isNotEmpty) return fromMirror;
    }
    return fallbackBase;
  }

  /// 开始控制会话独立播放上下文（被控端/齐播成员）。
  ///
  /// 会话期间的深层列表只保存在内存 [_controlSession]，不会写 canonical
  /// `deep_lists` 或断点；退出时由 [endControlSessionContext] 三向合并写回。
  void beginControlSessionContext(
      {required String sessionId, String? playlistUuid}) {
    if (_controlSession != null) {
      if (_controlSession!.sessionId == sessionId) return;
      // 上一个会话未清理：丢开旧会话上下文（由调用方保证正常路径先 end）。
      _controlSession = null;
    }
    final uuid = playlistUuid ?? _syncPlaylistUuid;
    String? key;
    final List<Song> base;
    int capacity;
    if (uuid != null) {
      key = PlayerProvider.anchorForPlaylist(uuid);
      var loaded = _loadCanonicalDeepSongs(uuid);
      // 当前内存中的 canonical 历史可能比未落盘的 DB 更新，优先用它作 base。
      if (_anchorKey == key && _deepList != null) {
        final mem = List<Song>.of(_deepList!.entries);
        if (mem.isNotEmpty) loaded = mem;
      }
      base = loaded;
      capacity = _playlistSongsForUuid(uuid)?.length ??
          (_anchorKey == key && _deepList != null
              ? _deepList!.capacity
              : (_queue.isNotEmpty ? _queue.length : base.length));
    } else {
      key = _anchorKey;
      base = List<Song>.of(_deepList?.entries ?? const <Song>[]);
      capacity = _deepList?.capacity ?? _queue.length;
    }
    if (capacity <= 0) capacity = base.isNotEmpty ? base.length : 1;
    final entries = DeepListController(capacity: capacity, entries: base);
    _controlSession = _ControlPlaybackSession(
      sessionId: sessionId,
      playlistUuid: uuid,
      anchorKey: key,
      baseEntries: base,
      baseCapacity: capacity,
      entries: entries,
      previousAnchorKey: _anchorKey,
      previousSyncPlaylistUuid: _syncPlaylistUuid,
      previousDeepEntries: List<Song>.of(_deepList?.entries ?? const <Song>[]),
      previousDeepCapacity: _deepList?.capacity ?? capacity,
      previousFusedBase: _fusedBase == null ? null : List<Song>.of(_fusedBase!),
      previousQueue: List<Song>.of(_queue),
      previousIndex: _idx,
      previousCurrent: _current,
      previousPositionMs: player.position.inMilliseconds,
      previousPlaying: player.playing,
    );
    _deepList = entries;
    if (uuid != null) _anchorKey = key;
    perfLog('session.begin',
        'sid=$sessionId playlist=${uuid ?? '-'} base=${base.length} cap=$capacity');
  }

  Future<void> _mergeControlSessionIntoCanonical(
      _ControlPlaybackSession session,
      {required bool adoptCurrentAsLocal}) async {
    final uuid = session.playlistUuid;
    final idx = _index;
    if (uuid == null || idx == null) {
      _deepList = DeepListController(
          capacity: session.baseCapacity, entries: session.baseEntries);
      _anchorKey = session.anchorKey;
      return;
    }
    final key = PlayerProvider.anchorForPlaylist(uuid);
    final playlistSongs =
        _playlistSongsForUuid(uuid) ?? _fusedBase ?? List<Song>.of(_queue);
    final capacity = playlistSongs.isNotEmpty
        ? playlistSongs.length
        : (session.baseCapacity > 0 ? session.baseCapacity : 1);
    final localDevice = await _currentClientId();
    List<DeepEntry> toEntries(List<Song> songs) => [
          for (final s in songs)
            if (s.source.isNotEmpty && s.sourceRef.isNotEmpty)
              _deepEntryOfSong(s, localDevice: localDevice),
        ];
    final baseEntries = toEntries(session.baseEntries);
    final latestSongs = await _latestCanonicalDeepSongs(uuid,
        fallbackBase: session.baseEntries);
    final serverEntries = toEntries(latestSongs);
    final sessionEntries = toEntries(session.entries.entries);
    final mergedEntries = mergeDeepLists(
      base: baseEntries,
      server: serverEntries,
      device: sessionEntries,
      capacity: capacity,
    );
    final refIndex = _refIndexMap(playlistSongs);
    var mergedSongs =
        _deepListFromMirror(jsonEncode(mergedEntries), playlistSongs, refIndex);
    if (mergedEntries.isNotEmpty && mergedSongs.isEmpty) {
      // 极端情况下本地索引暂无法表示合并结果：宁可保留会话历史，不能丢。
      mergedSongs = List<Song>.of(session.entries.entries);
    }
    if (mergedSongs.length > capacity) {
      mergedSongs = mergedSongs.sublist(mergedSongs.length - capacity);
    }
    final mergedController =
        DeepListController(capacity: capacity, entries: mergedSongs);
    try {
      await idx.saveDeepList(key, jsonEncode(mergedController.toJson()));
    } catch (e) {
      perfLog('session.merge.persistFail',
          'sid=${session.sessionId} playlist=$uuid err=$e');
    }
    _syncPlaylistUuid = uuid;
    _bindV2State(uuid);
    _anchorKey = key;
    _deepList = mergedController;
    _anchorContexts.remove(key);
    if (playlistSongs.isNotEmpty && adoptCurrentAsLocal) {
      _fusedBase = playlistSongs;
      _queue = _fusedQueue(playlistSongs);
      if (_current != null) _rebuildFusedQueue(target: _current);
    }
    perfLog(
        'session.merge',
        'sid=${session.sessionId} playlist=$uuid base=${baseEntries.length} '
            'server=${serverEntries.length} device=${sessionEntries.length} '
            'merged=${mergedEntries.length}');
    try {
      final pos = position;
      await _saveState(pos,
          forceBreakpoint: true, intent: 'play_track', src: 'sessionExit');
    } catch (_) {}
    notifyListeners();
  }

  Future<void> endControlSessionContext(
      {bool mergeHistory = true, bool adoptCurrentAsLocal = true}) async {
    final session = _controlSession;
    if (session == null) return;
    _controlSession = null;
    if (session.playlistUuid != null) {
      if (mergeHistory) {
        await _mergeControlSessionIntoCanonical(session,
            adoptCurrentAsLocal: adoptCurrentAsLocal);
      } else {
        final uuid = session.playlistUuid!;
        final key = PlayerProvider.anchorForPlaylist(uuid);
        final restorePrevious = session.previousAnchorKey != key;
        if (restorePrevious) {
          // 例如目标端原本在播本地歌单 Q，续播到歌单 P 的 commit 失败：丢弃
          // 会话上下文并恢复进入前的 Q 现场，不能把 Q 的队列改建成 P。
          _syncPlaylistUuid = session.previousSyncPlaylistUuid;
          _anchorKey = session.previousAnchorKey;
          _deepList = DeepListController(
            capacity: session.previousDeepCapacity,
            entries: session.previousDeepEntries,
          );
          _fusedBase = session.previousFusedBase;
          _queue = List<Song>.of(session.previousQueue);
          _idx = _queue.isEmpty
              ? 0
              : session.previousIndex.clamp(0, _queue.length - 1);
          final prev = session.previousCurrent;
          if (prev != null && (_current == null || !_same(_current!, prev))) {
            try {
              await _play(
                prev,
                play: session.previousPlaying,
                fromPlaylist: false,
                manual: false,
                preserveManual: true,
                emitBreakpoint: false,
                startAt: Duration(milliseconds: session.previousPositionMs),
              );
            } catch (_) {}
          }
        } else {
          final playlistSongs = _playlistSongsForUuid(uuid) ??
              session.previousFusedBase ??
              _fusedBase ??
              List<Song>.of(_queue);
          final canonical = await _latestCanonicalDeepSongs(uuid,
              fallbackBase: session.baseEntries);
          final capacity = playlistSongs.isNotEmpty
              ? playlistSongs.length
              : (session.baseCapacity > 0 ? session.baseCapacity : 1);
          _syncPlaylistUuid = uuid;
          _bindV2State(uuid);
          _anchorKey = key;
          _deepList =
              DeepListController(capacity: capacity, entries: canonical);
          _anchorContexts.remove(key);
          if (playlistSongs.isNotEmpty && adoptCurrentAsLocal) {
            _fusedBase = playlistSongs;
            _queue = _fusedQueue(playlistSongs);
            if (_current != null) _rebuildFusedQueue(target: _current);
          }
        }
      }
    } else {
      _deepList = DeepListController(
          capacity: session.baseCapacity, entries: session.baseEntries);
      _anchorKey = session.anchorKey;
    }
    perfLog(
        'session.end',
        'sid=${session.sessionId} playlist=${session.playlistUuid ?? '-'} '
            'merge=$mergeHistory adopt=$adoptCurrentAsLocal');
    notifyListeners();
  }

  // ---------- 队列装载 ----------

  /// 载入一个播放队列并从 [index] 开始播放。
  /// [index]：起始曲下标。歌单「播放」传 [startIndexForPlaylist]（按当前播放
  /// 顺序算法决定），「重播」传 0（默认）；点歌传被点行下标。
  /// [playlistUuid]：从已同步歌单播全部/点歌时传入（阶段5 断点归属用），其它队列不传。
  /// [resumeFromBreakpoint]：打开歌单「播放」时开启——若其他设备的断点更新，
  /// 自动定位到该进度并提示（详情页「重播」走默认 false）。
  /// [contextKey]：当前点歌所在列表的锚定键（PlayerProvider.anchorForXxx）。
  /// [resetAnchor]：歌单页「重播」专用——清空目标歌单深层历史并重锚到它。
  /// [switchAnchor]：歌单页「播放」在目标不是当前歌单时专用——快照旧现场，
  /// 载入目标歌单的深层历史与现场后继续播；不传则保持“外点”语义（不切锚定）。
  ///
  /// 锚定语义（深层列表功能）：
  /// - 手动点播一律替换深层末尾（不增长）：首个列表即锚定并建融合队列；
  ///   同锚定键点歌 / 其它列表点歌都不切 base、不重建队列，仅换尾；
  /// - 自动推进（自然播完 / 失败跳歌 / 随机抽样 / 删当前曲续播 / 断点恢复）
  ///   才推入深层末尾；
  /// - switchAnchor 切到目标歌单并恢复其现场；resetAnchor 清空深层 + 重锚。
  Future<void> playQueue(List<Song> songs,
      {int index = 0,
      MusicSource? source,
      String? playlistUuid,
      bool resumeFromBreakpoint = false,
      String? contextKey,
      bool resetAnchor = false,
      bool switchAnchor = false,
      bool play = true,
      bool trustQueue = false,
      String? preloadScope}) async {
    final gate = _ingressGate;
    if (gate != null && !_isIngressBypassed) {
      final handled = await gate.interceptPlaybackCall(
        LocalIngressRequest('playQueue', {
          'songs': songs,
          'index': index,
          'source': source,
          'playlistUuid': playlistUuid,
          'resumeFromBreakpoint': resumeFromBreakpoint,
          'contextKey': contextKey,
          'resetAnchor': resetAnchor,
          'switchAnchor': switchAnchor,
          'play': play,
          'trustQueue': trustQueue,
        }),
        () => _playQueueLocal(songs,
            index: index,
            source: source,
            playlistUuid: playlistUuid,
            resumeFromBreakpoint: resumeFromBreakpoint,
            contextKey: contextKey,
            resetAnchor: resetAnchor,
            switchAnchor: switchAnchor,
            play: play,
            trustQueue: trustQueue,
            preloadScope: preloadScope),
      );
      if (handled) return;
    }
    await _playQueueLocal(songs,
        index: index,
        source: source,
        playlistUuid: playlistUuid,
        resumeFromBreakpoint: resumeFromBreakpoint,
        contextKey: contextKey,
        resetAnchor: resetAnchor,
        switchAnchor: switchAnchor,
        play: play,
        trustQueue: trustQueue,
        preloadScope: preloadScope);
  }

  Future<void> _playQueueLocal(List<Song> songs,
      {int index = 0,
      MusicSource? source,
      String? playlistUuid,
      bool resumeFromBreakpoint = false,
      String? contextKey,
      bool resetAnchor = false,
      bool switchAnchor = false,
      bool play = true,
      bool trustQueue = false,
      String? preloadScope}) async {
    if (songs.isEmpty) return;
    // 统一队列入口：扫描已判定 missing / 索引已无行的直连歌不进入新队列；
    // 起播下标同步映射到过滤后的列表（被点曲不可用时落到其后第一首可播曲）。
    // 远端/续播/齐播计划已由 PlanResolver 校验，trustQueue 时保留计划原样
    // （长度与下标必须与共享时间线一致）。
    if (trustQueue) {
      // 远端/续播/齐播计划已由 PlanResolver 校验：保留计划原始下标与长度，
      // 不能被歌单锚定过滤改变下标（否则会与共享时间线错位）。
      songs = List<Song>.of(songs);
      index = index.clamp(0, songs.length - 1);
    } else if (playlistUuid != null) {
      songs = List<Song>.of(songs);
      index = _playableStartIndex(songs, index);
    } else {
      final filtered = _playableQueue(songs, index);
      if (filtered.songs.isEmpty) return;
      songs = filtered.songs;
      index = filtered.index;
    }
    final resolved = _resolveLiveAll(songs);
    // 起播一批新歌 = 换上下文：旧的「下一首播放」暂存项不再有意义。
    _nextUp = null;
    _pendingNewRoundNext = null;
    final key = contextKey ??
        (playlistUuid != null
            ? PlayerProvider.anchorForPlaylist(playlistUuid)
            : null);

    if (resetAnchor) {
      if (_controlSession != null) {
        // 控制会话独立上下文：共享队列严格等于 resolved，不读写 canonical 深层列表。
        final old = _controlSession!;
        if (playlistUuid != null && old.playlistUuid != playlistUuid) {
          _controlSession = null;
          await _mergeControlSessionIntoCanonical(old,
              adoptCurrentAsLocal: false);
          final base = _loadCanonicalDeepSongs(playlistUuid);
          var cap = _playlistSongsForUuid(playlistUuid)?.length ?? 0;
          if (cap <= 0) cap = base.isNotEmpty ? base.length : resolved.length;
          _controlSession = _ControlPlaybackSession(
            sessionId: old.sessionId,
            playlistUuid: playlistUuid,
            anchorKey: PlayerProvider.anchorForPlaylist(playlistUuid),
            baseEntries: base,
            baseCapacity: cap,
            entries: DeepListController(capacity: cap, entries: base),
            previousAnchorKey: _anchorKey,
            previousSyncPlaylistUuid: _syncPlaylistUuid,
            previousDeepEntries:
                List<Song>.of(_deepList?.entries ?? const <Song>[]),
            previousDeepCapacity: _deepList?.capacity ?? cap,
            previousFusedBase:
                _fusedBase == null ? null : List<Song>.of(_fusedBase!),
            previousQueue: List<Song>.of(_queue),
            previousIndex: _idx,
            previousCurrent: _current,
            previousPositionMs: player.position.inMilliseconds,
            previousPlaying: player.playing,
          );
        }
        final session = _controlSession!;
        if (playlistUuid != null) {
          _syncPlaylistUuid = playlistUuid;
          _anchorKey = PlayerProvider.anchorForPlaylist(playlistUuid);
        }
        _fusedBase = resolved;
        _queue = List<Song>.of(resolved);
        _deepList = session.entries;
        final start = index.clamp(0, resolved.length - 1);
        _idx = start;
        final target = resolved[start];
        _leaveFor(target);
        notifyListeners();
        await _play(target,
            source: source,
            play: play,
            fromPlaylist: false,
            manual: true,
            preloadScope: preloadScope);
        return;
      }
      // 「重播」：目标歌单的旧现场作废；切到别的歌单时先把当前现场存起来。
      if (key != _anchorKey) _snapshotAnchorContext();
      if (key != null) _anchorContexts.remove(key);
      if (playlistUuid != null) _suppressAutoMirror.remove(playlistUuid);
      _syncPlaylistUuid = playlistUuid;
      _bindV2State(playlistUuid);
      _fusedBase = null;
      _bindDeepList(key, listSize: resolved.length, reset: true);
      _fusedBase = resolved;
      _queue = _fusedQueue(resolved);
      // 远端断点更新（歌曲+进度+深层列表）优先：起播前消费，整体委托
      // [_restoreFromMirror]（重建融合队列/套用镜像深层列表/暂停态装载+seek）。
      // 必须在 `_play` **之前**比较：`_play` 的 `_saveState` 会把本地
      // play_state.updated_at 刷成 now，令远端镜像恒判更旧（打开歌单续播失效）。
      if (resumeFromBreakpoint && playlistUuid != null) {
        final idx = _index;
        final m = idx?.breakpointMirrorOf(playlistUuid);
        if (idx != null && m != null) {
          final local = idx.getPlayState();
          final localAt = (local != null && local.playlistUuid == playlistUuid)
              ? DateTime.tryParse(local.updatedAt)
              : null;
          final mAt = DateTime.tryParse(m.compareClock);
          if (mAt != null && (localAt == null || mAt.isAfter(localAt))) {
            if (await _restoreFromMirror(idx, m)) return;
          }
        }
      }
      final target = resolved[index.clamp(0, resolved.length - 1)];
      _idx = _fusedIndexOf(index.clamp(0, resolved.length - 1), resolved);
      _leaveFor(target);
      notifyListeners();
      await _play(target,
          source: source,
          play: play,
          fromPlaylist: false,
          manual: true,
          preloadScope: preloadScope);
      return;
    }

    if (switchAnchor &&
        _anchorKey != null &&
        key != null &&
        key != _anchorKey) {
      // 「播放」切到另一个歌单：恢复目标歌单自己的深层历史与现场。
      await _switchAnchorAndPlay(
        key,
        resolved,
        index,
        source,
        playlistUuid: playlistUuid,
        resumeFromBreakpoint: resumeFromBreakpoint,
      );
      return;
    }

    if (_anchorKey == null) {
      // 首个列表即锚定：建立融合队列。
      if (playlistUuid != null) _suppressAutoMirror.remove(playlistUuid);
      _syncPlaylistUuid = playlistUuid;
      _bindV2State(playlistUuid);
      _bindDeepList(key, listSize: resolved.length);
      _fusedBase = resolved;
      _queue = _fusedQueue(resolved);
      final target = resolved[index.clamp(0, resolved.length - 1)];
      _idx = _fusedIndexOf(index.clamp(0, resolved.length - 1), resolved);
      _leaveFor(target);
      notifyListeners();
      await _play(target,
          source: source,
          fromPlaylist: false,
          manual: true,
          preloadScope: preloadScope);
      return;
    }

    if (key == _anchorKey) {
      // 同一锚定上下文：保留深层历史，仅随列表长度更新容量后重建融合队列。
      if (playlistUuid != null) _suppressAutoMirror.remove(playlistUuid);
      _syncPlaylistUuid = playlistUuid;
      _bindV2State(playlistUuid);
      _bindDeepList(key, listSize: resolved.length);
      _fusedBase = resolved;
      _queue = _fusedQueue(resolved);
      final target = resolved[index.clamp(0, resolved.length - 1)];
      _idx = _fusedIndexOf(index.clamp(0, resolved.length - 1), resolved);
      _leaveFor(target);
      notifyListeners();
      await _play(target,
          source: source,
          fromPlaylist: false,
          manual: true,
          preloadScope: preloadScope);
      return;
    }

    // 其它列表点歌：不切 base、不重建队列，仅替换深层末尾并播放该歌（外部点歌）。
    final target = resolved[index.clamp(0, resolved.length - 1)];
    _leaveFor(target);
    notifyListeners();
    await _play(target,
        source: source,
        fromPlaylist: false,
        manual: true,
        preloadScope: preloadScope);
  }

  Future<void> playAt(int index,
      {MusicSource? source,
      bool fromPlaylist = false,
      String? preloadScope}) async {
    final gate = _ingressGate;
    if (gate != null && !_isIngressBypassed) {
      final handled = await gate.interceptPlaybackCall(
        LocalIngressRequest('playAt',
            {'index': index, 'source': source, 'fromPlaylist': fromPlaylist}),
        () => _playAtLocal(index,
            source: source,
            fromPlaylist: fromPlaylist,
            preloadScope: preloadScope),
      );
      if (handled) return;
    }
    await _playAtLocal(index,
        source: source, fromPlaylist: fromPlaylist, preloadScope: preloadScope);
  }

  /// 该队列下标当前在本机是否可解析播放（控制端 PREPARE_ITEM 预载校验）。
  bool isQueueIndexPlayable(int index) {
    if (index < 0 || index >= _queue.length) return false;
    final target = _queue[index];
    if (isForeignLocalSong(target)) return false;
    final src = _resolver?.call(target.sourceKey) ?? _curSource;
    return src != null && src.supportsDirect;
  }

  Future<void> _playAtLocal(int index,
      {MusicSource? source,
      bool fromPlaylist = false,
      String? preloadScope}) async {
    if (index < 0 || index >= _queue.length) return;
    final target = _queue[index];
    if (isForeignLocalSong(target)) {
      AppToast.show('非本设备的本地歌曲', isError: false);
      return;
    }
    _leaveFor(target);
    _idx = index;
    await _play(target,
        source: source,
        fromPlaylist: fromPlaylist,
        manual: !fromPlaylist,
        preloadScope: preloadScope);
  }

  /// 「下一首播放」：把 [s] 排到当前曲之后（尚未播放任何内容时直接起播）。
  ///
  /// 锚定上下文里 [_queue] 是「深层历史 ‖ 基座续播段」的融合投影且总长恒等于基座长度，
  /// 直接 `_queue.insert` 会被下次 [_rebuildFusedQueue] 整段重算冲掉。因此这里只写
  /// [_nextUp]，由 [_fusedQueue]/[_rebuildFusedQueue] 在 [_nextUpOffset] 处替换拼接，
  /// 队列面板看到的顺序与实际播出一致。非锚定队列不会被重算：直接把「当前曲之后那一格」
  /// 换成新歌，同时记入 [_nextUp] 供 [_advance] 定位——起播按「同点播」口径计权。
  ///
  /// 语义是**替换**：「下一首播放」只有一格，再排别的就顶掉原先那首，队列不腾位置。
  ///
  /// 只改运行时队列，不改写持久化歌单（与 [removeAt] 同源）。已排过的同一首幂等（不重复替换）。
  bool playNext(Song s) {
    // missing/索引已无行的直连歌不再允许排进「下一首播放」。
    if (!_isPlayable(s)) return false;
    _userTookOver = true;
    if (_current == null || _queue.isEmpty) {
      // 没有当前曲：「下一首播放」无从谈起，退化为直接起播。
      unawaited(playQueue([s]));
      return true;
    }
    if (_fusedBase != null && _deepList != null) {
      _normalizePendingNewRound();
      // 深层已覆盖整个基座：没有当前轮的可替换槽位，记为新一轮种子；
      // 不改当前队列投影，等推进边界再换轮。
      if (_deepList!.length >= _fusedBase!.length) {
        if (_pendingNewRoundNext != null && _same(_pendingNewRoundNext!, s)) {
          return false;
        }
        _pendingNewRoundNext = s;
        _nextUp = null;
      } else {
        // 已排在这一格上：幂等，不重复替换自己。
        if (_nextUp != null && _same(_nextUp!, s)) return false;
        // 预载只有一格：排新的会顶掉原先排的那首（替换语义，队列长度不变）。
        _nextUp = s;
        _pendingNewRoundNext = null;
        _rebuildFusedQueue(target: _current);
      }
    } else {
      // 非锚定队列不会被重算：直接把「当前曲之后那一格」换成新歌即可。
      // [_nextUp] 同步记录（不参与拼接，仅供 [_advance] 按身份定位并以点播口径起播）。
      final at = _idx + 1;
      if (at < _queue.length) {
        if (_same(_queue[at], s)) return false;
        _queue[at] = s;
      } else {
        _queue.add(s);
      }
      _nextUp = s;
      _pendingNewRoundNext = null;
    }
    // 下一首变了：作废旧的预取/预热，避免预热到已经不该播的那首。
    _peekedNext = null;
    notifyListeners();
    _syncSystemMedia();
    _onNextChanged?.call(nextUpSong);
    return true;
  }

  /// 移除队列中第 [index] 首（右滑歌单页单曲移除/多选批量共用）。
  /// 只改运行时队列，不改写持久化歌单（与歌单详情不同源）。
  /// - 非当前曲：仅修正 [nextIndexAfterRemove] 并通知；
  /// - 当前曲：记一次离开事件后，续播同位置（滑入的那首）；队列被删光则收尾停止。
  void removeAt(int index) {
    // 运行时队列专用入口：绑定持久化歌单时队列是歌单投影，禁止绕开歌单直接增删。
    if (_syncPlaylistUuid != null) {
      debugPrint(
          '[queue] ignore removeAt while bound to playlist $_syncPlaylistUuid');
      return;
    }
    if (index < 0 || index >= _queue.length) return;
    // 删掉的若是「下一首播放」预载项，清空槽位，否则重建后又冒出来。
    if (_nextUp != null && _same(_nextUp!, _queue[index])) _nextUp = null;
    if (_pendingNewRoundNext != null &&
        _same(_pendingNewRoundNext!, _queue[index])) {
      _pendingNewRoundNext = null;
    }
    final removingCurrent = index == _idx;
    if (removingCurrent) _leaveFor(null);
    _queue.removeAt(index);
    if (removingCurrent) {
      if (_queue.isEmpty) {
        unawaited(_clearStoppedState());
        return;
      }
      _idx = index.clamp(0, _queue.length - 1);
      unawaited(
          _play(_queue[_idx], source: _curSource, autoAdvanceOnFailure: true));
      return;
    }
    _idx = nextIndexAfterRemove(_idx, index);
    notifyListeners();
    _syncSystemMedia();
  }

  /// 清空队列：记录离开事件后停播、清当前曲与断点残留。
  /// 不动持久化歌单，仅运行时播放队列。
  void clearQueue() {
    if (_syncPlaylistUuid != null) {
      debugPrint(
          '[queue] ignore clearQueue while bound to playlist $_syncPlaylistUuid');
      return;
    }
    _nextUp = null;
    _pendingNewRoundNext = null;
    if (_queue.isEmpty) return;
    _leaveFor(null);
    _queue = [];
    _idx = 0;
    unawaited(_clearStoppedState());
  }

  /// 队列被清空/当前曲被删光时收尾：停播、清当前曲与断点残留，通知 + 回推媒体会话。
  Future<void> _clearStoppedState() async {
    _notePlaybackInstanceInvalidated('clearStopped');
    _cancelBufferHandover(reason: 'clearStopped');
    _stopNetworkFingerprintWatch();
    // 清理路径：取消渐变 + 收口挂起的淡出 Future（不暂停）+ 复位意图位。
    _cancelFadeAndComplete();
    _fadingPause = false;
    _peekedNext = null;
    _onNextChanged?.call(null);
    _current = null;
    _curSource = null;
    _networkStale = false;
    _loadedNetworkFingerprint = null;
    _clearRestorePosition();
    clearResumeState();
    unawaited(_mediaProxyClient?.stop());
    try {
      await player.stop();
    } catch (_) {}
    notifyListeners();
    _syncSystemMedia();
  }

  /// 从队列移除 [removed]（非当前曲）后，当前下标 [cur] 的修正值：
  /// 移除位在当前位置之前 → 左移一位；之后 → 不变。
  /// 纯函数（不依赖实例状态），便于直接单测（同 [startIndexForOrder] 约定）。
  static int nextIndexAfterRemove(int cur, int removed) =>
      removed < cur ? cur - 1 : cur;

  /// 以本地索引最新行纠正旧快照（歌单快照/断点恢复可能携带补读前的数据）：
  /// 返回可直接播放的歌曲对象；索引中无此歌（服务端歌）时原样返回。
  Song resolveLiveSong(Song s) =>
      _index?.songByRef(s.sourceKey, s.sourceRef) ?? s;

  /// 整队解析：队列装载时统一纠正为本机索引实时行，
  /// 播放队列面板/后续切歌展示与歌曲页同源（封面/标题格式/歌手·专辑）。
  /// 批量 IN 查询（非逐首 SELECT），启动恢复大队列不再 N+1 阻塞 UI。
  List<Song> _resolveLiveAll(List<Song> songs) {
    final idx = _index;
    if (idx == null || songs.isEmpty) return List<Song>.of(songs);
    return idx.resolveLiveSongs(songs);
  }

  /// 过滤掉扫描已判定 missing / 已配置源里索引已无行的直连歌
  ///（server 歌不受影响）。
  bool _isPlayable(Song s) {
    final idx = _index;
    if (idx == null) return true;
    return !idx.unavailableKeys([s]).contains((s.sourceKey, s.sourceRef));
  }

  /// 队列入口统一过滤不可用曲，并把起播下标映射到过滤后的列表。
  ///
  /// 被点的曲本身不可用时，优先落到它后面的第一首可播曲，其次前一首；
  /// 全空则返回空列表（调用方直接不起播）。
  ({List<Song> songs, int index}) _playableQueue(List<Song> songs, int index) {
    final idx = _index;
    if (idx == null || songs.isEmpty) {
      return (
        songs: List<Song>.of(songs),
        index: songs.isEmpty ? 0 : index.clamp(0, songs.length - 1)
      );
    }
    final dead = idx.unavailableKeys(songs);
    if (dead.isEmpty) {
      return (
        songs: List<Song>.of(songs),
        index: index.clamp(0, songs.length - 1)
      );
    }
    final kept = <Song>[];
    final keptOf = <int, int>{};
    for (var i = 0; i < songs.length; i++) {
      final s = songs[i];
      if (dead.contains((s.sourceKey, s.sourceRef))) continue;
      keptOf[i] = kept.length;
      kept.add(s);
    }
    if (kept.isEmpty) return (songs: kept, index: 0);
    final start = index.clamp(0, songs.length - 1);
    var mapped = keptOf[start];
    if (mapped == null) {
      for (var i = start + 1; i < songs.length; i++) {
        mapped = keptOf[i];
        if (mapped != null) break;
      }
    }
    if (mapped == null) {
      for (var i = start - 1; i >= 0; i--) {
        mapped = keptOf[i];
        if (mapped != null) break;
      }
    }
    return (songs: kept, index: mapped ?? 0);
  }

  /// 歌单锚定起播下标：优先被点曲，不可播则向后、再向前找第一首可播曲；
  /// 不删除任何条目（队列长度必须等于歌单长度）。
  int _playableStartIndex(List<Song> songs, int index) {
    if (songs.isEmpty) return 0;
    final start = index.clamp(0, songs.length - 1);
    final idx = _index;
    if (idx == null) return start;
    final dead = idx.unavailableKeys(songs);
    if (dead.isEmpty ||
        !dead.contains((songs[start].sourceKey, songs[start].sourceRef))) {
      return start;
    }
    for (var i = start + 1; i < songs.length; i++) {
      if (!dead.contains((songs[i].sourceKey, songs[i].sourceRef))) return i;
    }
    for (var i = start - 1; i >= 0; i--) {
      if (!dead.contains((songs[i].sourceKey, songs[i].sourceRef))) return i;
    }
    return start;
  }

  /// 两列引用一致性（sourceKey+sourceRef 逐位）：供 mirror 复用基座判定（D），
  /// O(n) 纯内存比较，无 DB。长度先比对，基座被删歌等变更即失配走全量路径。
  bool _sameSongRefs(List<Song> a, List<Song> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_same(a[i], b[i])) return false;
    }
    return true;
  }

  /// 用户修改元数据后：刷新队列与当前歌曲中的同源对象并通知（含断点快照）。
  ///
  /// 深层列表与融合基座是 [_rebuildFusedQueue] 的拼接来源，也必须同步换新：
  /// 否则「下一首播放」等触发重建时会用起播时的旧快照覆盖 [_current]，
  /// 典型表现为刚内嵌/在线获取的封面突然回退为空。
  ///
  /// 改的是当前曲时同时回推通知栏/鸿蒙播控卡：此前只 notifyListeners，
  /// 系统媒体元数据要等下一次播放状态变化（暂停/seek/切歌）才跟上。
  /// [forceMedia]：封面原地重写（同路径新内容）时去重层看不出变化，强制重推。
  void refreshSongMeta(Song updated, {bool forceMedia = false}) {
    var changed = false;
    for (var i = 0; i < _queue.length; i++) {
      if (_same(_queue[i], updated)) {
        _queue[i] = updated;
        changed = true;
      }
    }
    final cur = _current;
    if (cur != null && _same(cur, updated)) {
      _current = updated;
      changed = true;
    }
    final dl = _deepList;
    if (dl != null && dl.replaceRefs(updated, same: _same)) {
      _persistDeepList();
      changed = true;
    }
    final base = _fusedBase;
    if (base != null) {
      for (var i = 0; i < base.length; i++) {
        if (_same(base[i], updated)) {
          base[i] = updated;
          changed = true;
        }
      }
    }
    if (_nextUp != null && _same(_nextUp!, updated)) {
      _nextUp = updated;
      changed = true;
    }
    if (_pendingNewRoundNext != null && _same(_pendingNewRoundNext!, updated)) {
      _pendingNewRoundNext = updated;
      changed = true;
    }
    if (_peekedNext != null && _same(_peekedNext!, updated)) {
      _peekedNext = updated;
    }
    if (changed) {
      notifyListeners();
      // 只有改的是当前曲才需要回推系统媒体（非当前曲改元数据只刷列表）。
      final cur = _current;
      if (cur != null && _same(cur, updated)) {
        _syncSystemMedia(force: forceMedia);
      }
    }
  }

  /// 在线歌词保存后：若 [song] 正在播放，重载歌词展示。
  /// 非当前曲无需动作（下次播放时 `_loadLyrics` 会从索引读到新值）。
  void reloadLyricsIfCurrent(Song song) {
    final cur = _current;
    if (cur == null || !_same(cur, song)) return;
    unawaited(_loadLyrics(cur, _curSource));
  }

  /// [fromPlaylist]：true = 自动推进（推入深层末尾）；false = 手动点播
  /// （替换深层末尾，不增长）。调用方约定：playAt / playQueue 手动路径一律
  /// false；_advance / _playRandom / 删当前曲续播 / 断点恢复一律 true。
  /// [autoAdvanceOnFailure]：自动续播链路（自然播完/失败跳歌）专用——装载彻底失败
  /// 时不逐首弹 toast，统一交给失败处置（[_handleFailure]）决策。
  /// [manual]：本曲是否用户主动选择（playAt/playQueue/「下一首播放」）——自然完播时
  /// 额外走 `complete_manual` 权重 +0.1 一档（改进.txt 功能7）；next/prev/自动/失败重试
  /// 均非手动。
  /// [preserveManual]：同曲重载（恢复重开/音频配置重建/音源无效续播）沿用本轮已有的
  /// 手动标记，不因重新装载被重置为非手动。
  Future<bool> _play(Song s,
      {MusicSource? source,
      bool play = true,
      bool fromPlaylist = true,
      bool autoAdvanceOnFailure = false,
      bool manual = false,
      bool preserveManual = false,
      bool emitBreakpoint = true,
      bool silentErrorToast = false,
      bool preloadOnly = false,
      bool fromRecovery = false,
      Duration? startAt,
      String? preloadScope}) async {
    if (_shuttingDown || _disposed) return false;
    // 别机 local 占位条不可装载：显式操作给提示；自动/恢复路径静默放弃，
    // 由 _advance/prev 先跳过占位。
    if (isForeignLocalSong(s)) {
      if (manual) AppToast.show('非本设备的本地歌曲', isError: false);
      return false;
    }
    final previous = _playTraffic;
    final (action, trigger) = switch ((emitBreakpoint, manual)) {
      (false, _) => ('restore', TrafficTrigger.system),
      (true, true) => ('play', TrafficTrigger.user),
      (true, false) => ('advance', TrafficTrigger.automatic),
    };
    final traffic =
        (fromRecovery || preserveManual) && previous?.songKey == s.uid
            ? previous!.root.child('reload', purpose: TrafficPurpose.playback)
            : TrafficContext.root(action,
                trigger: trigger,
                songKey: s.uid,
                purpose: TrafficPurpose.playback);
    _playTraffic = traffic;
    return traffic.run(() => _loadTrack(s,
        source: source,
        play: play,
        fromPlaylist: fromPlaylist,
        autoAdvanceOnFailure: autoAdvanceOnFailure,
        manual: manual,
        preserveManual: preserveManual,
        emitBreakpoint: emitBreakpoint,
        silentErrorToast: silentErrorToast,
        preloadOnly: preloadOnly,
        fromRecovery: fromRecovery,
        startAt: startAt,
        preloadScope: preloadScope));
  }

  /// L1 瞬态复位：只清理本次装载/重建的一次性运行状态（挂钟、完成/预取、
  /// 淡入淡出、断网续播点、当前路由/转码展示态等）。断点位置、恢复锚点、
  /// 本轮累计等 continuity 状态由 [_applyLoadContinuityState] 按入参显式维护。
  void _resetTransientLoadState() {
    if (_waiting != null) _clearWaiting();
    // 新起播/切歌：先停旧 MediaProxy session；消息有序，_loadRouteCandidatesOnce
    // 里的 start 会排在 stop 之后。失败回退路径不会误用旧 session。
    if (_mediaProxyClient != null) unawaited(_mediaProxyClient!.stop());
    _playSecPosBase = null;
    _playSecWindow = null;
    _resetStallDetection();
    _resetRecoveryHealthyWindow();
    _netOutageResumePos = null;
    _netOutageKey = null;
    _sourceInvalid = false;
    _peekedNext = null;
    _completedKey = null;
    _cancelFadeAndComplete();
    _fadingPause = false;
    _audioFocusPaused = false;
    _audioFocusSavePending = false;
    _onNextChanged?.call(null);
    // 新曲装载前复位直播转码态；实际链路由 _loadRouteCandidatesOnce 重记。
    _liveTranscode = false;
    _transcodeStartSec = 0;
    final active = _activeSession;
    if (active != null) {
      active.route = const PlaybackRoute.unknown();
      active.targetRoute = null;
      active.liveTranscode = false;
      active.transcodeStartSec = 0;
    }
  }

  /// L1 连续性状态：由调用方（普通起播 / 同曲恢复 / H9 切网重载）通过参数
  /// 显式传入保留的落点、手动标记、轮次累计等，避免重构装载时误丢断点。
  void _applyLoadContinuityState(
    Song song, {
    required Duration? startAt,
    required bool manual,
    required bool preserveManual,
    required bool emitBreakpoint,
    required bool preloadOnly,
    required bool fromRecovery,
  }) {
    if (startAt == null) _clearRestorePosition();
    _lastKnownPos = startAt ?? Duration.zero;
    _lastPlatformPos = startAt ?? Duration.zero;
    _resetNativePlaybackProgress(anchorMs: _lastPlatformPos.inMilliseconds);
    _cancelSyncSeekRecovery();
    // 用户手动起播新曲：恢复期等待中的播放/暂停目标态作废，避免旧意图
    // 在恢复收尾后又对新曲补一次 play。恢复自身的 `_play(play:false)` 不能
    // 取消——用户可能在恢复的异步前缀期间已经点过播放。
    if (manual && _restoreResumeTarget != null) {
      _restoreResumeTarget = false;
    }
    if (!preserveManual) _startedManual = manual;
    _departureSampled = false;
    if (_roundSongKey != _positionKeyOf(song)) _resetRound(song);
    if (!fromRecovery && !preloadOnly && !preserveManual && emitBreakpoint) {
      _roundStartRecorded = false;
    }
    if (manual) {
      _userTookOver = true;
      _clearRestorePosition();
      _breakpointBaselineAt = DateTime.now();
    }
    if (_sleepPendingStop) {
      _clearSleep();
      notifyListeners();
    }
  }

  Future<bool> _loadTrack(Song s,
      {required MusicSource? source,
      required bool play,
      required bool fromPlaylist,
      required bool autoAdvanceOnFailure,
      required bool manual,
      required bool preserveManual,
      required bool emitBreakpoint,
      required bool silentErrorToast,
      required bool preloadOnly,
      required bool fromRecovery,
      required Duration? startAt,
      String? preloadScope}) async {
    // 连按切歌 guard：每次 _play 领一个单调令牌，后续 await 间隙若令牌过期
    //（更新的切歌已接管），静默丢弃，不报错、不覆盖、不触发副作用。
    // 解决了快速 next/prev 时旧 setUrl 的 connection abort / source error  toast 刷屏。
    final token = ++_playToken;
    _bumpPlaybackEpoch('load');
    bool alive() => token == _playToken;
    // 切歌/重载：作废上一首的起播后补读任务；同曲重载保留已完成标记。
    _postStartMediaEpoch++;
    _postStartMediaTimer?.cancel();
    _postStartMediaTimer = null;
    if (_current == null || !_same(_current!, s)) {
      _postStartMediaDoneKey = null;
    }
    final loadWatch = Stopwatch()..start();
    _cancelBufferHandover(reason: 'loadTrack');
    // 任何一次装载都会换音源/归零位置：播中若再次出现本行即为「重播」嫌疑点。
    debugPrint('[play] 装载《${s.title}》'
        'startAt=${startAt?.inMilliseconds ?? -1}ms play=$play '
        'preload=$preloadOnly emitBp=$emitBreakpoint');
    // 深层/队列现场（排查「切歌在两首之间打转」）：每次装载都记录队列形态，
    // 便于把「谁调用的 _play」与「当时队列长什么样」对上。
    _logDeepState('play',
        detail: 'song=${_refTail(s.sourceRef)} fromPlaylist=$fromPlaylist '
            'manual=$manual');
    // 任何新的装载都意味着用户/自动链路已接管：中止在途恢复并取消网络挂起
    // 探针，避免旧恢复在装载成功后又把播放器 reload 一次。
    // 恢复自身的重载（fromRecovery）不能中止它自己：那会把本轮阶梯判成
    // aborted，白白耗尽一次预算。
    if (!fromRecovery) _recovery.abort();
    _resetTransientLoadState();
    if (_playbackRate != 1.0) {
      final oldRateSession = _activeSession;
      _playbackRate = 1.0;
      _syncClock.setRate(1.0);
      if (oldRateSession != null && !oldRateSession.disposed) {
        unawaited(
            oldRateSession.player.setSpeed(1.0).catchError((Object _) {}));
      }
    }
    _applyLoadContinuityState(
      s,
      startAt: startAt,
      manual: manual,
      preserveManual: preserveManual,
      emitBreakpoint: emitBreakpoint,
      preloadOnly: preloadOnly,
      fromRecovery: fromRecovery,
    );
    try {
      final src = _resolver?.call(s.sourceKey) ?? source ?? _curSource;
      // 以索引最新行纠正调用方可能携带的旧快照（歌单快照/断点恢复等）：
      // 后台补读过的歌名/歌手/封面立即可见，不再等重新读头或重启。
      final cur = resolveLiveSong(s);
      if (!identical(cur, s)) {
        for (var i = 0; i < _queue.length; i++) {
          if (_same(_queue[i], s)) _queue[i] = cur;
        }
      }
      // 立即切换当前曲目并通知：后面的网络装载/缓冲再慢，播放页也先显示新曲。
      _current = cur;
      _curSource = src;
      _curLine = 0;
      // 会话归属到新曲（路由/转码态已在 transient 复位阶段清空）。
      final activeAtLoad = _activeSession;
      if (activeAtLoad != null) {
        activeAtLoad.song = cur;
        activeAtLoad.source = src;
      }
      if (!_suppressSyncNotify) notifyListeners();
      if (src == null || !src.supportsDirect) {
        // 无本地源（如同步快照行且本机未配置对应源）：不崩，提示后由调用方决定。
        throw StateError('找不到该歌曲的播放源，请先配置对应播放源');
      }
      // 远端源装载前记录当前网络指纹：成功后作为基线，后续切网（WiFi→蜂窝、
      // IP 变更）据此判定旧连接失效。必须在装载前取，避免中途切网把旧实例
      // 误记为已在新网络上。
      String? loadNetworkFp;
      if (_isRemoteSource(src)) {
        loadNetworkFp =
            await _readNetworkFingerprint(bypassCache: _networkStale);
        if (!alive()) return false;
      }
      final preloaded = _takeMatchingPreparedStage(cur,
          scope: preloadScope, networkFingerprint: loadNetworkFp);
      _lastPreloadHitKey = preloaded?.key;
      var usedPreloadedStage = false;
      LineLoadResult r;
      Duration? preloadedStart;
      if (preloaded != null) {
        usedPreloadedStage = true;
        // 命中准备阶段预载：直接接管已装载好的独立播放器，跳过 setUrl/缓冲等待。
        // 旧活动会话立即暂停并释放，保证同一时刻只有一个输出实例。
        // 校验（租约/网络）已在 _takeMatchingPreparedStage 完成；此处同步完成
        // 活动会话交换与 epoch 递增，再进入异步暂停/释放，旧意图随 epoch 作废。
        final oldActive = _activeSession;
        final nextSession = preloaded.session;
        nextSession.standby = false;
        nextSession.song = cur;
        nextSession.source = preloaded.source;
        _runtime.setActive(nextSession);
        _bumpPlaybackEpoch('promote');
        _syncClock.clear();
        _setVolumeOn(nextSession.player, _baseVolume);
        if (nextSession.player.playing) {
          try {
            await nextSession.player.pause();
          } catch (_) {}
        }
        if (oldActive != null && !identical(oldActive, nextSession)) {
          try {
            await oldActive.player.pause();
          } catch (_) {}
          unawaited(_disposeSession(oldActive));
        }
        _lastPlayerStatePlaying = nextSession.player.playing;
        // 活动播放器已换实例：均衡器与歌词位置流跟随到新会话。
        unawaited(_rebindEqualizerToSessionPlayer(nextSession.player));
        _lyricPositionStream?.bind();
        _curSource = preloaded.source;
        _recordActiveSessionRoute(nextSession.route);
        final desired = startAt ?? Duration(milliseconds: preloaded.positionMs);
        if (nextSession.route.kind != PlaybackRouteKind.unknown) {
          if ((nextSession.player.position - desired).abs() >
              const Duration(milliseconds: 20)) {
            try {
              await nextSession.player.seek(desired);
            } catch (_) {}
            if (!alive()) return false;
          }
          preloadedStart = desired;
        } else {
          // 测试注入 loadOverride 时没有真实路由/时长，沿用播放器当前位置。
          preloadedStart = nextSession.player.position;
        }
        r = (
          source: preloaded.source,
          line: 0,
          failover: false,
          auto: false,
        );
        debugPrint('[stage] hit key=${preloaded.key} song=${cur.sourceRef} '
            'pos=${desired.inMilliseconds}ms '
            'preloadMs=${preloaded.elapsedMs}');
      } else {
        // 睡眠定时曲末预切（play=false）：装载前先暂停，避免 just_audio 因
        // playing 仍为 true（自然播完不复位）而在 setUrl 后自动续播下一首，
        // 从装载开始一路发声到暂停写回，漏出可闻的下一首片段。
        if (!play && player.playing) {
          try {
            await player.pause();
          } catch (_) {}
        }
        r = await _playDirectTracked(cur, src,
            alive: alive,
            token: token,
            startAt: startAt ?? Duration.zero,
            preloadOnly: preloadOnly);
      }
      if (!alive()) return false; // 已被更新的切歌接管
      // Failover 成功：后续缓存/补读/歌词/预热一律走实际线路。
      _curSource = r.source;
      _curLine = r.line;
      // 用户可感知的起播才提示线路变化：启动预载（preloadOnly）/静默装载
      // （play=false，如睡眠曲末预切）/恢复装载（不是用户操作）都不该弹 toast。
      if (!preloadOnly && play && !fromRecovery) _announceLineChange(cur, r);
      _loadFailStreak = 0;
      // 恢复装载的落点由协调器给定，绝不在这里二次改写。
      var targetPos = startAt ?? preloadedStart;
      if (!fromRecovery && targetPos != null && _hasDeferredRestore) {
        targetPos = Duration(milliseconds: _restorePositionMs!);
      }
      if (targetPos != null) {
        if (!usedPreloadedStage &&
            !_liveTranscode &&
            targetPos > Duration.zero) {
          _pendingSeekTarget = targetPos;
          try {
            await player.seek(targetPos);
          } finally {
            // 这里不等待确认：确认由恢复阶梯的 _seekAndConfirm 负责，
            // 首次装载路径沿用既有「乐观 seek」语义。
            _pendingSeekTarget = null;
          }
        }
        if (!fromRecovery) _clearRestorePosition();
      }
      if (play) {
        final routeNow = _activeSession?.route;
        debugPrint('[play] 起播《${cur.title}》'
            'route=${routeNow == null ? '-' : _describePlaybackRoute(routeNow)} '
            'pos=${(targetPos ?? Duration.zero).inMilliseconds}ms '
            '装载总耗时=${loadWatch.elapsedMilliseconds}ms '
            '预载=$preloadOnly 恢复=$fromRecovery');
        // just_audio 的 play() 在内部 playing==true 时空转。上一首自然播完
        // 时 playing 不会自动复位，直接 play() 会静默跳过：平台层（ohos 的
        // mdk 停在 prepare 后的 paused、Android 的 ExoPlayer 也不发 play）
        // 收不到播放指令——表现为自动切歌无声、进度条靠 just_audio 时钟
        // 插值假走。装载新曲后先复位 playing 再播。
        if (player.playing) {
          await player.pause();
        }
        // play() 的 Future 要到本曲播完/被暂停才 complete（just_audio 契约；
        // Android 插件把 playResult 延迟到 STATE_ENDED/pause 才回调）。不能
        // await：否则后面的 _syncSystemMedia()（驱动 audio_service 前台服务 +
        // 播放期 wake lock）、元数据补读、下一首预热全被推迟到曲末——后台播放
        // 期间没有前台服务/唤醒锁，息屏/Doze 下进程被冻结回收，表现为
        // 「放着放着就没声了」。错误仍按原 catch 的口径处理（toast/自动跳歌）。
        unawaited(player.play().catchError((Object e) {
          if (!alive() || _shuttingDown) return;
          debugPrint('[play] play 调用异常《${cur.title}》: $e');
          unawaited(_handleFailure(
            song: cur,
            error: e,
            at: _lastKnownPos,
            allowSkip: autoAdvanceOnFailure,
          ));
        }));
        _fadeIn();
      } else if (player.playing) {
        // play=false 兜底：装载完成后若仍在发声（平台差异）立即暂停。
        await player.pause();
      }
      if (!alive()) return false;
      unawaited(_equalizer?.apply(commit: true) ?? Future<void>.value());
      // 切歌即时同步：断点先落 outbox 再 poke（自动续播/手动点播同一路径）。
      // 恢复装载不产生 head 事件：启动恢复只是应用状态，不是用户操作。
      //
      // intent 必须**随本次调用直传**，不能用共享字段中转：`_saveState` 内部有
      // await，让出期间位置流会插进来跑一轮 `_maybeSaveState`。共享字段会被它
      // 抢先读走（且把 _lastBpKey 设好），等本次调用回来时又读到同一个值，
      // 于是同一次切歌推出两条 play_track——第二条带着已经增长过的 deep_list
      // 和没前进的 base，把同一格重复当成 deep_added 追加（abcd → abcdd）。
      // 深层列表维护：歌单内播放推入末尾；外部点歌替换末尾。
      // 恢复装载（emitBreakpoint=false）不是真实播放操作，绝不能借 pushPlayed
      // 改写历史（容量已满且当前曲不在尾部时会把历史清空重来）。
      //
      // 必须先于 _saveState：后者同步捕获 _encodedQueue()/_idx 落 play_state，
      // 反序会保存切歌前的旧融合队列与旧下标，崩溃/强杀后冷启动恢复错位。
      if (emitBreakpoint) _trackDeepList(cur, push: fromPlaylist);
      if (emitBreakpoint) {
        _pokeSyncAfterSave(
            () => _saveState(position, intent: 'play_track', src: 'play'));
      } else {
        unawaited(_saveState(position, enqueueBreakpoint: false, src: 'play'));
      }
      _onTrackStarted?.call(_curSource ?? src, cur);
      // 恢复装载只是「把同一首重新播起来」：元数据/歌词/备用补齐都不该重跑。
      // 旧实现每次重载都会触发备用补齐，向备用槽发一次 1 字节探测——凭据失效
      // 的槽位每次必 401（真机日志每轮恢复都有 `[webdav:401] ... pwd=19`）。
      if (!fromRecovery) {
        final enrichSrc = _curSource ?? src;
        if (_isRemoteSource(enrichSrc)) {
          // 远端源：先只读索引里已有歌词（不发网络请求），元数据补读与 sidecar
          // 候选探测全部推迟到实际播放稳定后，避免和起播/预载/齐播时间线抢资源。
          unawaited(_loadLyrics(cur, enrichSrc, allowRemote: false));
          if (play) _schedulePostStartMediaWork(cur, enrichSrc);
        } else {
          // 本地源：读本地文件，无远端秒级等待；保持既有即时补全路径。
          // 播放即重读当前歌曲元数据（不管之前是否读过，保证展示最新）。
          // 走直连任务队列：它必须抢在「下一首预载」和全库后台补读前面——
          // 界面上正显示着的那一行的标题/封面，比什么都急。
          final meta = TrafficContext.current!
              .child('currentMeta', purpose: TrafficPurpose.metadata);
          Future<void> enrichCurrent() =>
              meta.run(() => _enrichLazily(cur, enrichSrc));
          final submitMeta = _submitCurrentMeta;
          if (submitMeta != null) {
            submitMeta(cur.uid, enrichCurrent);
          } else {
            unawaited(enrichCurrent());
          }
          unawaited(
              meta.child('lyrics').run(() => _loadLyrics(cur, enrichSrc)));
        }
      }
      _sourceInvalid = false;
      // 远端装载成功：记录本次装载网络基线并解除切网失效标记；本地源清空
      // 基线（本地播放不受网络变化影响）。
      if (_isRemoteSource(_curSource)) {
        _loadedNetworkFingerprint =
            loadNetworkFp ?? NetworkInfo.lastFingerprint;
      } else {
        _loadedNetworkFingerprint = null;
      }
      _networkStale = false;
      _lastPlayError = null;
      final loadedSession = _activeSession;
      if (loadedSession != null) {
        loadedSession.lastNativeAbs = targetPos ?? Duration.zero;
        if (loadedSession.route.kind == PlaybackRouteKind.unknown) {
          final ds = _curSource?.directStream(cur);
          if (ds != null) {
            loadedSession.route =
                PlaybackRoute.direct(ds.url, headers: ds.headers);
          }
        }
        loadedSession.liveTranscode = _liveTranscode;
        loadedSession.transcodeStartSec = _transcodeStartSec;
        loadedSession.networkFingerprint = _loadedNetworkFingerprint;
        loadedSession.song = cur;
        loadedSession.source = _curSource;
      }
      if (play && !preloadOnly) _recordStartIfNeeded(cur);
      if (play) {
        _armStallWatchdog();
        final activePlayer = _activeSession?.player;
        if (activePlayer != null &&
            activePlayer.playing &&
            !_fadingPause &&
            _tracksNetworkSource) {
          _startNetworkFingerprintWatch();
        } else {
          _stopNetworkFingerprintWatch();
        }
      } else {
        _stopNetworkFingerprintWatch();
      }
      notifyListeners();
      _syncSystemMedia();
      return true;
    } catch (e) {
      if (!alive()) return false; // 旧切歌被接管后的 abort：静默丢弃
      _lastPlayError = e;
      // 装载失败：当前曲没有有效音源，点播放必须重新装载（见 [_sourceInvalid]）。
      _sourceInvalid = true;
      if (startAt != null) {
        final cur = _current;
        final pos = _restorePositionMs;
        if (cur != null && pos != null && _same(cur, s)) {
          if (_permanentLoadFailure(e)) {
            // 鉴权/源永久不可用：重试同一源不会成功，退出延迟恢复死循环。
            // 保留乐观位置，点播放走 [_sourceInvalid] 恢复分支（可自动跳歌）。
            _deferredRestoreLoad = false;
            _deferredRestoreKey = null;
            _lastKnownPos = Duration(milliseconds: pos);
          } else {
            _deferRestoreLoad(cur, pos);
          }
        }
      }
      debugPrint('[play] 装载失败《${s.title}》: $e');
      // 新曲没装起来时旧音源可能还在响，而 [_current]/界面已经切到新曲——
      // 不处理就是「UI 切歌、耳朵没切」，且用户会以为切歌没生效而反复按键。
      // 直接暂停让两者一致：界面显示新曲但暂停，点播放走重新装载。
      // `play: false`（睡眠预切/启动预载）本来就不该出声，不在此收口。
      if (play && _player != null) unawaited(_pauseSafe());
      notifyListeners();
      if (!autoAdvanceOnFailure && !silentErrorToast) {
        AppToast.error(e, '播放失败');
      }
      // 预载/恢复内部调用（silentErrorToast）不在这里决策：上层（协调器/等待恢复）
      // 负责；其余（手动点播、自动续播）统一交给失败处置。
      if (!silentErrorToast) {
        unawaited(_handleFailure(
          song: s,
          error: e,
          at: startAt ?? _lastKnownPos,
          allowSkip: autoAdvanceOnFailure,
          // 装载失败时播放器里可能还是旧曲音频：只能重建重开，不能在旧实例上
          // nudge/reseek（那会把旧曲又播起来）。
          skipCheapSteps: true,
          // 手动点播已在上面同步弹过「播放失败」，处置阶段不重复弹。
          notifyError: autoAdvanceOnFailure,
        ));
      }
      return false;
    }
  }

  /// 过期装载立即中止：抛与 just_audio 切歌打断同类的异常，供 [_playDirect]
  /// 直接 rethrow，避免旧链路继续走缓存/直连兜底把新曲覆盖掉。
  void _ensureLoadAlive(bool Function() alive) {
    if (_shuttingDown || !alive()) {
      throw PlayerInterruptedException('装载已被更新的切歌接管');
    }
  }

  /// [_playDirect] 的令牌包装：装载期间置 [_loadingToken]，让播放错误/完成
  /// 事件知道当前有音源正在切换，不得在此时发起恢复或自动切歌。
  Future<LineLoadResult> _playDirectTracked(Song s, MusicSource src,
      {required bool Function() alive,
      required int token,
      Duration startAt = Duration.zero,
      bool preloadOnly = false}) async {
    _loadingToken = token;
    try {
      return await _playDirect(s, src,
          alive: alive, startAt: startAt, preloadOnly: preloadOnly);
    } finally {
      if (_loadingToken == token) _loadingToken = null;
    }
  }

  /// 每个源上一次实际使用的线路：用于「与上次不同才提示」的去重。
  final Map<String, int> _lastLineOf = {};

  /// 线路变化提示（只在用户可感知的播放路径调用；预载/静默装载不提示）。
  ///
  /// 规则：
  /// - 锁定线路（`auto == false`）不提示：落到备用是用户自选，锁定动作本身
  ///   已有 toast，这里再来一条只会误报「主源不可用」；
  /// - 与上一次**同线路** → 静默，网络故障期间不逐首刷；
  /// - 故障转移（自动线路主源失败落到备用）→ 提示；
  /// - 从备用回到主源 → 提示。
  void _announceLineChange(Song s, LineLoadResult r) {
    final key = s.sourceKey;
    final prev = _lastLineOf[key];
    _lastLineOf[key] = r.line;
    if (!r.auto || prev == r.line) return;
    if (r.failover) {
      AppToast.show('主源不可用，已切换到备用${r.line}', isError: false);
      return;
    }
    // 只有「之前确实走过备用」才算切回主源（首次起播 prev 为 null）。
    if (r.line == 0 && prev != null) {
      AppToast.show('已切回主源', isError: false);
    }
  }

  /// 直连源装载（带退避重试 + 备用 Failover）：「切后台后还能播一两首、
  /// 播完静默停住」的主因是后台网络被回收/连接超时，失败后没有重试也没有
  /// 下一首兜底。重试会重建连接；主源耗尽后按线路候选自动试备用（同
  /// `sourceRef` 相对路径对应，跨类型亦可）；锁定线路时只走该路。
  /// [alive] 为假（已被更新的切歌接管）或正在退出时立即放弃，不再触碰播放器。
  /// 成功返回实际使用的源/线路（[LineLoadResult]），调用方据此更新
  /// [_curSource]/[_curLine] 并决定是否提示线路变化。
  /// [startAt] 透传候选路由计划（保位置重载用；首播/重试为 0）。
  Future<LineLoadResult> _playDirect(Song s, MusicSource src,
      {required bool Function() alive,
      Duration startAt = Duration.zero,
      bool preloadOnly = false}) async {
    var cands = _resolveLineCandidates(
      s,
      fallbackSource: src,
      fallbackLine: 0,
      applyPreferredLine: true,
    );
    if (cands.isEmpty) cands = [(src, 0)];
    // 多候选 = 自动线路（主→备故障转移）；锁定线路只有单个候选，落到备用是
    // 用户自选结果，不能当成 failover 提示。
    final auto = cands.length > 1;
    LineLoadResult done(MusicSource source, int line, int c) =>
        (source: source, line: line, failover: c > 0, auto: auto);
    Object? last;
    for (var c = 0; c < cands.length; c++) {
      final (cand, line) = cands[c];
      final isLast = c == cands.length - 1;
      // 有备用线路时每个候选只试一次：failover 要快，主线路的退避重试
      // 会让备用在几十秒后才被想起（用户视角=自动切换失效）。单线路
      // 仍走完整退避。
      final attempts = cands.length > 1 ? 1 : loadBackoff.length + 1;
      var probeUsable = true;
      for (var i = 0; i < attempts; i++) {
        // 已被更新的切歌接管/正在退出：装载未完成，结果只用于收尾，不提示。
        if (!alive() || _shuttingDown) return done(cand, line, c);
        if (i > 0) {
          final wait = loadBackoff[i - 1];
          debugPrint('[play] ${wait.inSeconds}s 后重试装载《${s.title}》');
          await Future.delayed(wait);
          if (!alive() || _shuttingDown) return done(cand, line, c);
        }
        try {
          final injected = loadOverride;
          if (injected != null) {
            await injected(s, cand);
            if (!alive() || _shuttingDown) {
              throw PlayerInterruptedException('装载已被更新的切歌接管');
            }
          } else {
            // 重试轮跳过转码（首轮已试过，见 _loadRouteCandidatesOnce.skipTranscode）。
            final parent = TrafficContext.current ??
                TrafficContext.root('play', songKey: s.uid);
            final attempt = parent.child(
                i > 0
                    ? 'retry'
                    : c > 0
                        ? 'fallback'
                        : 'load',
                trigger:
                    i > 0 || c > 0 ? TrafficTrigger.automatic : parent.trigger,
                purpose: TrafficPurpose.playback);
            await attempt.run(() => _loadRouteCandidatesOnce(s, cand,
                alive: alive,
                probe: probeUsable,
                skipTranscode: i > 0,
                startAt: startAt,
                preloadOnly: preloadOnly));
          }
          if (c > 0) {
            final label = line == 0 ? '主源' : '备用$line';
            debugPrint('[play] 主源不可用，已切换到$label《${s.title}》');
            // 用户提示由调用方统一处理（[_play]/[reloadCurrentForPlaybackRoute]
            // 只在用户可感知的播放路径提示，预载/静默装载不打扰）。
          }
          return done(cand, line, c);
        } catch (e) {
          // 只有「装载已被更新的切歌接管」（令牌过期/退出）才终止整条候选链。
          // 平台层的 Loading interrupted（网络中断、底层请求被取消）必须继续
          // 试下一线路，否则有备用时自动切换也永远不会触发。
          if (e is PlayerInterruptedException) {
            if (!alive() || _shuttingDown) rethrow;
            last = e;
            if (isLast) rethrow;
            break;
          }
          final action = _decideLineFailureAction(e, isLastLine: isLast);
          if (action == _LineFailureAction.abort) rethrow;
          last = e;
          // 探针超时说明线路可能不可达，后续同线路重试不再重复等待探针。
          if (e is _DirectProbeTimeoutException) probeUsable = false;
          if (action == _LineFailureAction.nextLine) break;
        }
      }
      if (!alive() || _shuttingDown) return done(cand, line, c);
      if (!isLast) {
        debugPrint(
            '[play] 线路${c == 0 ? '主源' : '备用$c'}失败，试下一线路《${s.title}》: $last');
      }
    }
    throw last ?? StateError('装载失败');
  }

  /// 当前播放是否为直播转码流（服务端无时长/不可 Range，见 S1）。
  /// 为 true 时展示/存档位置 = [_transcodeStartSec] + 播放器位置；
  /// seek 走带偏移重载（[_seekLiveTranscode]），不调原生 seek。
  bool _liveTranscode = false;

  /// 直播转码流的起始偏移（秒）：服务端 `start_sec`，首播/重载为 0。
  double _transcodeStartSec = 0;

  /// 偏移毫秒（position 叠加/positionStream 映射共用，避免重复换算）。
  int get _transcodeOffsetMs =>
      transcodeOffsetForStartSec(_transcodeStartSec).inMilliseconds;

  /// 当前设置/网络条件下该源是否应走转码（装载规划与直播转码重开共用）。
  Future<bool> _resolveTranscodeActive(MusicSource src) async {
    final settings = _appSettings;
    final api = _transcodeApi;
    if (settings == null || api == null) return false;
    return shouldUseTranscode(
      enabled: await settings.resolveTranscodeEnabled(),
      apiBaseUrl: (api.baseUrl as String?) ?? '',
      src: src,
    );
  }

  /// 按当前设置与起播位置构造转码路由（唯一构造入口，供首次装载/重载/直播
  /// 转码 seek 共用，避免设置解析与路由参数在两处漂移）。
  Future<PlaybackRoute?> _resolveTranscodeRoute(
    MusicSource src,
    String originUrl,
    Duration startAt, {
    required bool Function() alive,
  }) async {
    if (!await _resolveTranscodeActive(src)) return null;
    _ensureLoadAlive(alive);
    final settings = _appSettings;
    if (settings == null) return null;
    final q = settings.transcodeQuality;
    return PlaybackRoute.transcode(
      originUrl,
      bitrate: q.bitrate,
      format: q.codec,
      loudnorm: settings.transcodeLoudnorm,
      startSec: transcodeStartSecForPosition(startAt),
    );
  }

  /// 直播转码流按目标偏移重开：成功返回 true（已 setUrl），失败/未启用返回 false
  /// 由调用方回退原偏移或整曲重装。整曲转码不支持 Range，seek 走带偏移重载
  /// （[startAt] → 服务端输出端 -ss）。
  Future<bool> _tryLoadLiveTranscodeAt(
      Song s, MusicSource src, String originUrl, dynamic tag,
      {required bool Function() alive,
      Duration startAt = Duration.zero}) async {
    try {
      _ensureLoadAlive(alive);
      final route =
          await _resolveTranscodeRoute(src, originUrl, startAt, alive: alive);
      if (route == null) return false;
      return await _loadTranscodeRoute(s, src, route, tag, alive: alive);
    } catch (e) {
      if (!alive() || _shuttingDown || e is PlayerInterruptedException) {
        throw PlayerInterruptedException('装载已被更新的切歌接管');
      }
      debugPrint('[play] 转码失败回落直连: $e');
      return false;
    }
  }

  /// 解析单次路由规划所需的异步上下文。纯顺序由
  /// [_buildPlaybackRouteCandidates] 统一决定，调用方不再各自维护优先级。
  Future<_PlaybackRoutePlanContext> _collectPlaybackRoutePlanContext(
    Song song,
    MusicSource src, {
    required bool Function() alive,
    required Duration startPosition,
    required bool skipTranscode,
    required bool forStandby,
  }) async {
    _ensureLoadAlive(alive);
    final settings = _appSettings;
    final api = _transcodeApi;
    var transcodeOn = false;
    if (settings != null && api != null) {
      if (forStandby) {
        try {
          transcodeOn = await _resolveTranscodeActive(src);
        } catch (_) {
          transcodeOn = false;
        }
      } else {
        transcodeOn = await _resolveTranscodeActive(src);
      }
    }
    _ensureLoadAlive(alive);

    var preferNetwork = false;
    if (!forStandby &&
        _cacheFallbackKey != null &&
        _cacheFallbackKey == _positionKeyOf(song)) {
      // 「下次装载再切回」：上次用过缓存兜底的曲目，本次装载先探一次线路；
      // 任一可达就优先走网络路径（跳过缓存优先），全不可达才继续用缓存。
      _cacheFallbackKey = null;
      final probes = await _diagnoseLines(song);
      _ensureLoadAlive(alive);
      preferNetwork = probes.any((p) => p.status == LineProbeStatus.ok);
      debugPrint('[play] 缓存兜底后再装载《${song.title}》网络可达=$preferNetwork');
    }

    String? userCached;
    if (forStandby) {
      try {
        userCached = await src.userCachedFilePath(song);
      } catch (_) {}
      _ensureLoadAlive(alive);
    } else {
      userCached = await src.userCachedFilePath(song);
      _ensureLoadAlive(alive);
    }

    String? variantCache;
    if (transcodeOn && !skipTranscode) {
      try {
        variantCache = await _resolveTranscodeCache?.call(src, song);
      } catch (e) {
        if (!forStandby &&
            (!alive() || _shuttingDown || e is PlayerInterruptedException)) {
          throw PlayerInterruptedException('装载已被更新的切歌接管');
        }
        variantCache = null;
      }
      _ensureLoadAlive(alive);
    }

    String? fallbackCached;
    if (!forStandby) {
      try {
        fallbackCached = await src.cachedFilePath(song);
      } catch (_) {
        fallbackCached = null;
      }
      _ensureLoadAlive(alive);
    }

    final direct = src.directStream(song);
    final proxyOrigin = src.proxyOrigin(song);
    final q = settings?.transcodeQuality;
    return _PlaybackRoutePlanContext(
      preferNetwork: preferNetwork,
      transcodeOn: transcodeOn,
      skipTranscode: skipTranscode,
      allowMediaProxy: kMediaProxyEnabled,
      userCachedPath: userCached,
      variantCachePath: variantCache,
      fallbackCachedPath: fallbackCached,
      proxyOrigin: proxyOrigin,
      directStream: direct,
      transcodeBitrate: q?.bitrate ?? 0,
      transcodeFormat: q?.codec ?? 'mp3',
      transcodeLoudnorm: settings?.transcodeLoudnorm ?? 'off',
      transcodeStartSec: transcodeStartSecForPosition(startPosition),
      standbyOnly: forStandby,
    );
  }

  Future<_PlaybackRoutePlan> _planPlaybackRouteForLoad(
    Song song,
    MusicSource src, {
    required bool Function() alive,
    required Duration startAt,
    required bool skipTranscode,
  }) async {
    final ctx = await _collectPlaybackRoutePlanContext(
      song,
      src,
      alive: alive,
      startPosition: startAt,
      skipTranscode: skipTranscode,
      forStandby: false,
    );
    return _PlaybackRoutePlan(
      _buildPlaybackRouteCandidates(ctx),
      transcodeOn: ctx.transcodeOn,
    );
  }

  Future<PlaybackRoute?> _planStandbyRoute(
    Song song,
    MusicSource src, {
    required Duration startPosition,
  }) async {
    try {
      final ctx = await _collectPlaybackRoutePlanContext(
        song,
        src,
        alive: () => !_disposed && !_shuttingDown,
        startPosition: startPosition,
        skipTranscode: false,
        forStandby: true,
      );
      final plan = _PlaybackRoutePlan(
        _buildPlaybackRouteCandidates(ctx),
        transcodeOn: ctx.transcodeOn,
      );
      for (final candidate in plan.candidates) {
        final route = candidate.route;
        final kind = route.kind;
        if (kind == PlaybackRouteKind.cached) {
          final path = route.cachePath!;
          try {
            if (!await File(path).exists()) continue;
          } catch (_) {
            continue;
          }
          return route;
        }
        if (kind == PlaybackRouteKind.direct ||
            kind == PlaybackRouteKind.transcode) {
          return route;
        }
      }
    } catch (e) {
      debugPrint('[play] 备用路由规划失败（忽略）: $e');
    }
    return null;
  }

  /// 统一的网络 URL 装载 + 超时看门狗：超时后丢弃迟到的 load Future，
  /// 确认令牌仍有效再抛出统一的超时异常。直连与转码共用。
  Future<void> _setPlayerUrlWithGuard(
    AudioPlayer target,
    String url, {
    Map<String, String>? headers,
    dynamic tag,
    required bool Function() alive,
  }) async {
    final load = target.setUrl(url, headers: headers, tag: tag);
    try {
      await load.timeout(_loadUrlTimeout);
    } on TimeoutException {
      load.ignore();
      _ensureLoadAlive(alive);
      throw TimeoutException(
          '装载超时（${_loadUrlTimeout.inSeconds}s）：服务器无响应或网络不可达');
    }
    _ensureLoadAlive(alive);
  }

  /// 按路由描述配置指定 AudioPlayer：设置源/请求头/转码鉴权并按需定位。
  /// 活动装载与备用预热共用这一处，避免转码头/转码 URL/seek 逻辑漂移。
  Future<void> _applyPlaybackRoute(
    AudioPlayer target,
    PlaybackRoute route, {
    required Song song,
    required MusicSource src,
    required dynamic tag,
    required bool Function() alive,
    required bool recordTraffic,
    Duration? seekTo,
    Duration? fileLoadTimeout,
    bool swallowSeekError = false,
  }) async {
    _ensureLoadAlive(alive);
    switch (route.kind) {
      case PlaybackRouteKind.cached:
        final path = route.cachePath!;
        debugPrint('[play] ${src.kind} 缓存文件: $path');
        final load = target.setFilePath(path, tag: tag);
        if (fileLoadTimeout != null) {
          try {
            await load.timeout(fileLoadTimeout);
          } on TimeoutException {
            load.ignore();
            rethrow;
          }
        } else {
          await load;
        }
        _ensureLoadAlive(alive);
        if (seekTo != null && seekTo > Duration.zero) {
          try {
            await target.seek(seekTo);
          } catch (_) {
            if (!swallowSeekError) rethrow;
          }
        }
        return;
      case PlaybackRouteKind.direct:
        final headers = route.headers;
        debugPrint('[play] ${src.kind} URL: ${route.url}'
            '${headers != null && headers.isNotEmpty ? ' (headers: ${headers.keys.join(",")})' : ' (无 headers)'}');
        await _setPlayerUrlWithGuard(
          target,
          route.url!,
          headers: headers,
          tag: tag,
          alive: alive,
        );
        if (recordTraffic) {
          TrafficStats.instance.add(
              TrafficScene.stream, song.fileSize > 0 ? song.fileSize : 0,
              measurement: song.fileSize > 0
                  ? TrafficMeasurement.estimated
                  : TrafficMeasurement.unknown,
              status: TrafficStatus.unknown,
              sourceKey: src.key,
              songKey: song.uid);
        }
        if (seekTo != null && seekTo > Duration.zero) {
          try {
            await target.seek(seekTo);
          } catch (_) {
            if (!swallowSeekError) rethrow;
          }
        }
        return;
      case PlaybackRouteKind.transcode:
        final api = _transcodeApi;
        final settings = _appSettings;
        if (api == null || settings == null) {
          throw StateError('转码 API/设置不可用');
        }
        final turl = api.transcodeStreamUrl(
          route.identity,
          route.bitrate,
          format: route.format,
          loudnorm: route.loudnorm,
          startSec: route.startSec,
        ) as String?;
        if (turl == null) throw StateError('无法构造转码 URL');
        final headers = <String, String>{};
        try {
          final token = await api.getAccessToken() as String?;
          if (token != null && token.isNotEmpty) {
            headers['Authorization'] = 'Bearer $token';
          }
        } catch (_) {}
        // 回源鉴权随请求转发（不落地）：各源经 proxyAuthHeaders 自备
        // （WebDAV Basic / SFTP 信封），默认空。
        _ensureLoadAlive(alive);
        headers.addAll(await src.proxyAuthHeaders(song));
        _ensureLoadAlive(alive);
        debugPrint('[play] 转码代理 ${route.format}'
            '${route.bitrate > 0 ? ' ${route.bitrate}k' : ''}'
            ' loudnorm=${route.loudnorm}'
            '${route.startSec > 0 ? ' start_sec=${route.startSec}' : ''}: $turl');
        await _setPlayerUrlWithGuard(
          target,
          turl,
          headers: headers,
          tag: tag,
          alive: alive,
        );
        if (recordTraffic) {
          // 原生播放器直接连接后端，Dart 不可见其接收字节。保留未知计量次数。
          TrafficStats.instance.add(TrafficScene.stream, 0,
              sourceKey: 'server',
              songKey: song.uid,
              route: TrafficRoute.transcode,
              measurement: TrafficMeasurement.unknown,
              status: TrafficStatus.unknown);
        }
        return;
      case PlaybackRouteKind.mediaProxy:
      case PlaybackRouteKind.byteStream:
      case PlaybackRouteKind.unknown:
        throw UnsupportedError('路由 ${route.kind.name} 不能直接应用到播放器');
    }
  }

  void _recordActiveSessionRoute(PlaybackRoute route) {
    final isTranscode = route.kind == PlaybackRouteKind.transcode;
    _liveTranscode = isTranscode;
    _transcodeStartSec = isTranscode ? route.startSec : 0;
    final active = _activeSession;
    if (active != null) {
      active.route = route;
      active.liveTranscode = isTranscode;
      active.transcodeStartSec = _transcodeStartSec;
      if (isTranscode) {
        active.lastNativeAbs = transcodeOffsetForStartSec(route.startSec);
      }
    }
  }

  Future<bool> _tryLoadCachedRoute(
    PlaybackRoute route,
    MusicSource src,
    dynamic tag, {
    required bool Function() alive,
    Duration? seekTo,
    String? debugLabel,
  }) async {
    _ensureLoadAlive(alive);
    if (debugLabel == '转码变体缓存') {
      debugPrint('[play] ${src.kind} 转码变体缓存: ${route.cachePath}');
    }
    try {
      await _applyPlaybackRoute(
        player,
        route,
        song: _current!,
        src: src,
        tag: tag,
        alive: alive,
        recordTraffic: false,
        seekTo: seekTo,
        swallowSeekError: true,
      );
      _recordActiveSessionRoute(route);
      return true;
    } catch (e) {
      if (!alive() || _shuttingDown || e is PlayerInterruptedException) {
        throw PlayerInterruptedException('装载已被更新的切歌接管');
      }
      debugPrint('[play] 缓存文件装载失败（回退后续路由）: $e');
      return false;
    }
  }

  Future<bool> _loadTranscodeRoute(
    Song song,
    MusicSource src,
    PlaybackRoute route,
    dynamic tag, {
    required bool Function() alive,
  }) async {
    final sw = Stopwatch()..start();
    final routeDesc = _describePlaybackRoute(route);
    try {
      await _applyPlaybackRoute(
        player,
        route,
        song: song,
        src: src,
        tag: tag,
        alive: alive,
        recordTraffic: true,
      );
      _recordActiveSessionRoute(route);
      final active = _activeSession;
      if (active != null) {
        active.song = song;
        active.source = src;
      }
      debugPrint('[play] 转码流已就绪 $routeDesc '
          '耗时=${sw.elapsedMilliseconds}ms《${song.title}》');
      return true;
    } catch (e) {
      if (!alive() || _shuttingDown || e is PlayerInterruptedException) {
        throw PlayerInterruptedException('装载已被更新的切歌接管');
      }
      if (e is TimeoutException) {
        debugPrint('[play] 转码流装载超时 $routeDesc '
            '耗时=${sw.elapsedMilliseconds}ms：'
            '原生播放器未在超时内进入 prepared/ready（或服务端未吐流），'
            '回落后续路由《${song.title}》');
      } else {
        // 429 并发满 / 503 无 ffmpeg / 502 源失败：一律静默回落直连原文件。
        debugPrint('[play] 转码流装载失败 $routeDesc '
            '耗时=${sw.elapsedMilliseconds}ms，回落后续路由: $e《${song.title}》');
      }
      return false;
    }
  }

  Future<void> _probeDirectSourceBeforeLoad(
    Song song,
    MusicSource src, {
    required bool probe,
    required bool Function() alive,
  }) async {
    if (!probe) return;
    try {
      final probeTask = src.probe(song);
      try {
        await probeTask.timeout(_probeTimeout);
      } on TimeoutException {
        probeTask.ignore(); // 看门狗放弃后，迟到的失败静默丢弃防 unhandled
        debugPrint('[play] 直连探针超时（${_probeTimeout.inSeconds}s）'
            '《${song.title}》：后续同线路重试跳过探针');
        throw const _DirectProbeTimeoutException(_probeTimeout);
      }
    } on SourceAuthException {
      rethrow;
    } on _DirectProbeTimeoutException {
      rethrow;
    } catch (e) {
      debugPrint('[play] 装载前探针失败（忽略，继续装载）: $e');
    }
    _ensureLoadAlive(alive);
  }

  Future<_MediaProxyRouteResult> _tryLoadMediaProxyRoute(
    Song song,
    MusicSource src,
    dynamic tag, {
    required bool Function() alive,
    required bool preloadOnly,
  }) async {
    Map<String, Object?>? cfg;
    try {
      cfg = _mediaProxyConfigFor(src, song);
    } catch (e) {
      perfLog('mediaProxy.configFail', 'kind=${src.kind} e=$e');
    }
    if (cfg == null && src is MediaProxySource) {
      perfLog(
          'mediaProxy.configUnavailable', 'kind=${src.kind} key=${src.key}');
    }
    if (cfg == null) return const _MediaProxyRouteResult.fallback();
    perfLog('mediaProxy.pick',
        'kind=${cfg['kind']} key=${cfg['sourceKey']} preload=$preloadOnly');
    final started = await _startMediaProxy(cfg, song, alive);
    if (!alive() || _shuttingDown || _disposed) {
      throw PlayerInterruptedException('装载已被更新的切歌接管');
    }
    final proxyUrl = started.url;
    if (proxyUrl != null) {
      try {
        debugPrint(
            '[play] ${src.kind} MediaProxy: 127.0.0.1:${proxyUrl.port}/${proxyUrl.pathSegments.last}');
        await player.setUrl(proxyUrl.toString(), tag: tag);
        _ensureLoadAlive(alive);
        _recordActiveSessionRoute(PlaybackRoute.direct(proxyUrl.toString()));
        return const _MediaProxyRouteResult.loaded();
      } catch (e) {
        if (!alive() || _shuttingDown || e is PlayerInterruptedException) {
          rethrow;
        }
        perfLog('mediaProxy.loadFail',
            'kind=${src.kind} key=${cfg['sourceKey']} e=$e');
        await _mediaProxyClient?.stop();
        if (preloadOnly) throw const PreloadUnsafeSourceException();
        return const _MediaProxyRouteResult.fallback();
      }
    }
    if (started.permanent) {
      perfLog('mediaProxy.unavailable',
          'kind=${src.kind} key=${cfg['sourceKey']} err=${started.error}');
      if (preloadOnly) throw const PreloadUnsafeSourceException();
      return _MediaProxyRouteResult.unavailable(
          '音频源不可用：${started.error ?? '文件不存在或无权限'}');
    }
    perfLog('mediaProxy.fallback',
        'kind=${src.kind} key=${cfg['sourceKey']} preload=$preloadOnly err=${started.error}');
    if (preloadOnly) throw const PreloadUnsafeSourceException();
    return const _MediaProxyRouteResult.fallback();
  }

  Future<void> _loadByteStreamRoute(
    Song song,
    MusicSource src,
    dynamic tag, {
    required bool Function() alive,
    required bool preloadOnly,
  }) async {
    _ensureLoadAlive(alive);
    if (preloadOnly) {
      // 启动预载只允许原生/本地/代理链路；此处只剩自建字节流（桌面
      // SMB/SFTP），会经 just_audio 回环代理把整首音频压到 UI isolate，必须中止。
      throw const PreloadUnsafeSourceException();
    }
    debugPrint('[play] ${src.kind} 自建字节流: ${song.title}');
    _ensureLoadAlive(alive);
    await player
        .setAudioSource(DirectAudioSource(source: src, song: song, tag: tag));
    _ensureLoadAlive(alive);
    _recordActiveSessionRoute(
        PlaybackRoute.direct('stream:${src.key}:${song.uid}'));
  }

  /// 单次装载（按统一候选计划执行）：
  /// 用户缓存 → 转码变体缓存 → 转码流 → 预载原文件缓存 → 直连 URL →
  /// MediaProxy → 自建字节流。具体优先级只在
  /// [_buildPlaybackRouteCandidates] 维护，这里只负责按计划执行副作用及
  /// 维持既有失败回落语义（转码/缓存失败继续后续候选，直连失败直接失败）。
  Future<void> _loadRouteCandidatesOnce(
    Song s,
    MusicSource src, {
    required bool Function() alive,
    bool probe = true,
    bool skipTranscode = false,
    Duration startAt = Duration.zero,
    bool preloadOnly = false,
  }) async {
    _ensureLoadAlive(alive);
    final tag = mediaItemOf(s, title: displayTitle(s));
    // 先按非直播态复位：各成功分支按实际链路重记（转码分支记 true）。
    _liveTranscode = false;
    _transcodeStartSec = 0;
    final activeReset = _activeSession;
    if (activeReset != null) {
      activeReset.liveTranscode = false;
      activeReset.transcodeStartSec = 0;
      activeReset.route = const PlaybackRoute.unknown();
    }
    final plan = await _planPlaybackRouteForLoad(
      s,
      src,
      alive: alive,
      startAt: startAt,
      skipTranscode: skipTranscode,
    );
    final planText = plan.candidates
        .map((c) => _describePlaybackRoute(c.route, debugLabel: c.debugLabel))
        .join(' → ');
    debugPrint('[play] 路由候选《${s.title}》'
        '(${plan.candidates.length}): ${planText.isEmpty ? '（空）' : planText}');
    for (var i = 0; i < plan.candidates.length; i++) {
      _ensureLoadAlive(alive);
      final candidate = plan.candidates[i];
      final desc = _describePlaybackRoute(candidate.route,
          debugLabel: candidate.debugLabel);
      final sw = Stopwatch()..start();
      debugPrint('[play] 尝试路由 ${i + 1}/${plan.candidates.length}: $desc'
          '《${s.title}》');
      final loaded = await _executePlaybackRouteCandidate(
        candidate,
        s,
        src,
        tag,
        alive: alive,
        probe: probe,
        startAt: startAt,
        preloadOnly: preloadOnly,
      );
      if (loaded) {
        debugPrint('[play] 路由已装载 ${i + 1}/${plan.candidates.length}: '
            '$desc 耗时=${sw.elapsedMilliseconds}ms《${s.title}》');
        return;
      }
      debugPrint('[play] 路由未就绪，回落下一候选 ${i + 1}/${plan.candidates.length}: '
          '$desc 耗时=${sw.elapsedMilliseconds}ms《${s.title}》');
    }
    throw StateError('无可用播放路由');
  }

  /// 执行单个候选路由：返回 true=已装载（调用方结束本次装载），
  /// false=该候选可回落继续尝试后续候选；不可回落的失败直接抛出。
  Future<bool> _executePlaybackRouteCandidate(
    _PlaybackRouteCandidate candidate,
    Song s,
    MusicSource src,
    dynamic tag, {
    required bool Function() alive,
    required bool probe,
    required Duration startAt,
    required bool preloadOnly,
  }) async {
    final route = candidate.route;
    switch (route.kind) {
      case PlaybackRouteKind.cached:
        return _tryLoadCachedRoute(
          route,
          src,
          tag,
          alive: alive,
          seekTo:
              candidate.seekOnApply && startAt > Duration.zero ? startAt : null,
          debugLabel: candidate.debugLabel,
        );
      case PlaybackRouteKind.transcode:
        return _loadTranscodeRoute(s, src, route, tag, alive: alive);
      case PlaybackRouteKind.direct:
        final sw = Stopwatch()..start();
        try {
          await _probeDirectSourceBeforeLoad(s, src,
              probe: probe, alive: alive);
          await _applyPlaybackRoute(
            player,
            route,
            song: s,
            src: src,
            tag: tag,
            alive: alive,
            recordTraffic: true,
          );
        } on TimeoutException {
          debugPrint('[play] 直连流装载超时 url=${route.url} '
              '耗时=${sw.elapsedMilliseconds}ms：原生播放器未在超时内 ready'
              '《${s.title}》');
          rethrow;
        }
        _recordActiveSessionRoute(route);
        return true;
      case PlaybackRouteKind.mediaProxy:
        final result = await _tryLoadMediaProxyRoute(
          s,
          src,
          tag,
          alive: alive,
          preloadOnly: preloadOnly,
        );
        final unavailable = result.unavailableMessage;
        if (unavailable != null) {
          throw MediaProxyUnavailableException(unavailable);
        }
        return result.loaded;
      case PlaybackRouteKind.byteStream:
        await _loadByteStreamRoute(
          s,
          src,
          tag,
          alive: alive,
          preloadOnly: preloadOnly,
        );
        return true;
      case PlaybackRouteKind.unknown:
        return false;
    }
  }

  /// 懒补全：播放后把解析出的完整元数据（标题/歌手/专辑/专辑歌手/时长/曲目/年份/封面）
  /// 回填索引。从头完整读取（采样不足时读满整个文件，不截断），失败静默不影响播放。
  /// 成功后刷新队列与当前歌曲对象并通知，播放页即时展示新读到的信息；
  /// 另有变化时通过 [_onSongMetaRefreshed] 通知全局库就地刷新，并失效旧封面图像缓存。
  /// 当前曲封面变化时补一次 [_syncSystemMedia]（问题2：晚到封面也要进通知栏；
  /// 无图→有图换图，有图→无图（极少）同样刷新，避免残留）。
  /// 同步拉到文件变更（meta_read=0）时立即重读当前正在播放的曲。
  ///
  /// 后台补读会跳过正在播放曲（避免与播放链路重复），但播放链路只在装载时
  /// 重读一次；这里补上“播放中收到变更”的入口，不写文件、不需要暂停。
  Future<void> refreshCurrentMetaIfStale() async {
    final idx = _index;
    final cur = current;
    if (idx == null || cur == null || !cur.isDirect) return;
    final fresh = idx.songByRef(cur.sourceKey, cur.sourceRef);
    if (fresh == null || fresh.metaRead) return;
    final src = _resolver?.call(fresh.sourceKey) ?? _curSource;
    if (src == null) return;
    if (_enriching.contains(fresh.uid)) {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final again = idx.songByRef(fresh.sourceKey, fresh.sourceRef);
      if (again == null || again.metaRead) return;
      await _enrichLazily(again, src);
      return;
    }
    await _enrichLazily(fresh, src);
  }

  /// 排起播稳定后的远端元数据/歌词探测。
  ///
  /// 只有实际处于播放态才会计时；暂停/缓冲期间到期会直接返回，待下一次
  /// `playingChanged=true` 重新排期。切歌或 dispose 通过代次令牌作废旧定时器。
  void _schedulePostStartMediaWork(Song song, MusicSource? src) {
    if (_disposed || !_isRemoteSource(src)) return;
    final key = song.uid;
    if (_postStartMediaDoneKey == key) return;
    final epoch = ++_postStartMediaEpoch;
    _postStartMediaTimer?.cancel();
    _postStartMediaTimer = Timer(postStartMediaDelay, () {
      _postStartMediaTimer = null;
      if (_disposed || epoch != _postStartMediaEpoch) return;
      final cur = _current;
      if (cur == null || !_same(cur, song) || !player.playing) return;
      if (_postStartMediaDoneKey == key) return;
      _postStartMediaDoneKey = key;
      _runPostStartMediaWork(song, src);
    });
  }

  void _runPostStartMediaWork(Song song, MusicSource? src) {
    if (_disposed || src == null) return;
    final root = _playTraffic ??
        TrafficContext.root('play',
            songKey: song.uid, purpose: TrafficPurpose.playback);
    final meta = root.child('currentMeta', purpose: TrafficPurpose.metadata);
    Future<void> work() async {
      try {
        await meta.run(() => _enrichLazily(song, src));
        if (_disposed) return;
        final cur = _current;
        if (cur == null || !_same(cur, song)) return;
        // enrich 可能已把 sidecar/内嵌歌词写入索引：此时 _loadLyrics 会直接
        // 命中有内容的分支，不再重复发 6 个 sidecar 候选探测。
        await meta.child('lyrics').run(() => _loadLyrics(song, src));
      } catch (_) {
        // 后台补全失败不影响播放；不标已读，下次起播再试。
      }
    }

    final submitMeta = _submitCurrentMeta;
    if (submitMeta != null) {
      // 用独立 key 避免与手动 refreshCurrentMetaIfStale 的 currentMeta 任务
      // 互相去重吞掉；DirectTaskQueue 仍按 currentMeta 高优先级串行执行。
      submitMeta('${song.uid}:postStart', work);
    } else {
      unawaited(work());
    }
  }

  Future<void> _enrichLazily(Song s, MusicSource src) async {
    final idx = _index;
    if (idx == null) return;
    final k = s.uid;
    if (_enriching.contains(k)) return;
    _enriching.add(k);
    try {
      final coverBefore = coverStampOf(s.coverPath);
      await enrichSongMeta(idx, src, s);
      final updated = idx.songByRef(s.sourceKey, s.sourceRef);
      if (updated != null) {
        final coverChanged = coverStampOf(updated.coverPath) != coverBefore;
        final changed = updated.title != s.title ||
            updated.artist != s.artist ||
            updated.albumName != s.albumName ||
            updated.albumArtist != s.albumArtist ||
            updated.duration != s.duration ||
            updated.genre != s.genre ||
            updated.trackNo != s.trackNo ||
            updated.year != s.year ||
            updated.coverPath != s.coverPath ||
            coverChanged;
        // 晚到封面是当前曲才推系统媒体（通知栏/OHOS 播控卡），
        // refreshSongMeta 内部按「是否当前曲」判断；封面原地重写靠 forceMedia。
        refreshSongMeta(updated, forceMedia: coverChanged);
        if (coverChanged) {
          // 同路径封面被重写：FileImage/ResizeImage 的缓存 key 都只认路径，
          // 直接清 ImageCache，保证下一次绘制重新解码。
          PaintingBinding.instance.imageCache
            ..clear()
            ..clearLiveImages();
        }
        if (changed) {
          _onSongMetaRefreshed?.call(updated);
        }
      }
      _applyLyricsIfCurrent(s);
    } catch (_) {
      // 后台补全失败不影响播放（不标已读，下次播放再试）。
    } finally {
      _enriching.remove(k);
    }
  }

  // ---------- 歌词（内嵌标签 / 同目录 .lrc） ----------

  List<LyricLine> _lyricLines = const [];
  String? _plainLyrics;

  /// 首个时间标签之前的无时间轴块（`作词/作曲` 等）。
  ///
  /// 编辑窗口/详情窗能看到它，播放页此前会丢掉；现在单独保留，由
  /// `LyricsView` 作为列表首项渲染（不参与高亮/seek）。
  List<String> _lyricHeader = const [];
  bool _lyricsLoading = false;

  /// 当前歌词加载目标（sourceKey\0sourceRef）：异步结果回填时的切歌竞态守卫。
  String? _lyricsKey;

  /// 最近一次应用到播放器的歌词原文：判断歌词是否变化，变化后补推系统媒体。
  String? _lyricRawContent;

  List<LyricLine> get lyricLines => _lyricLines;
  String? get plainLyrics => _plainLyrics;
  List<String> get lyricHeader => _lyricHeader;
  bool get lyricsLoading => _lyricsLoading;

  /// 当前歌词是否有译文 / 罗马音可切（供歌词页右下角切换按钮决定档位）。
  ///
  /// 缓存而非每次遍历：[_applyLyrics] / [_applyRomaji] 末尾各扫一次，
  /// 之后读取为 O(1)——按钮在 build 里读，每帧都调用。
  bool _hasTranslation = false;
  bool _hasRomaji = false;
  bool get lyricHasTranslation => _hasTranslation;
  bool get lyricHasRomaji => _hasRomaji;

  /// 是否有任何可切换的次级内容（两者皆无时切换按钮不显示）。
  bool get lyricHasSecondaryContent => _hasTranslation || _hasRomaji;

  /// 重算次级内容标记（歌词内容变化后必须调用）。
  void _rescanLyricContentFlags() {
    var t = false;
    var r = false;
    for (final line in _lyricLines) {
      if (!t && line.translation != null) t = true;
      if (!r && line.romaji != null) r = true;
      if (t && r) break;
    }
    _hasTranslation = t;
    _hasRomaji = r;
  }

  /// 歌词位置流最近一次的值。
  ///
  /// 重绘信号要复用「歌词口径」的位置（含直播转码偏移、测试注入），
  /// 不能直接读底层播放器。
  Duration _lastLyricPos = Duration.zero;

  /// UI 高频位置流缓存（按播放器实例失效）。
  ///
  /// 各端统一成 16ms（约 60Hz）采样：just_audio 默认 `positionStream` 的周期 =
  /// 时长/800，夹在 16~200ms（4 分钟歌曲 5Hz），鸿蒙 AVPlayer 的 timeUpdate
  /// 也有 100ms 粒度，都会让歌词逐字/进度条/悬浮歌词发顿。`just_audio.position`
  /// 本身会在原生事件之间按墙钟外推，因此其它端也能用高频定时器平滑跟上。
  AudioPlayer? _uiPositionPlayer;
  Stream<Duration>? _uiPositionStreamCache;

  Stream<Duration> _uiPositionStream(AudioPlayer p) {
    if (!identical(_uiPositionPlayer, p)) {
      _uiPositionPlayer = p;
      _uiPositionStreamCache = p.createPositionStream(
        steps: 800,
        minPeriod: const Duration(milliseconds: 16),
        maxPeriod: const Duration(milliseconds: 16),
      );
    }
    return _uiPositionStreamCache!;
  }

  /// 供进度条等纯 UI 使用的高频位置流（全平台约 60Hz）。
  Stream<Duration> get positionTickerStream => _uiPositionStream(player);

  /// 歌词口径位置换算：直播转码态叠加服务端偏移（歌词按绝对时间轴对齐）。
  Duration _lyricAdjustedPosition(Duration raw) {
    return absolutePositionForStream(
      raw,
      liveTranscode: _liveTranscode,
      transcodeStartSec: _transcodeStartSec,
    );
  }

  /// 歌词位置流枢纽（首次访问时创建）。
  LyricPositionStream? _lyricPositionStream;

  /// 歌词页位置流（生产走 [player]，懒构造不额外建播放器）。
  ///
  /// 播放页歌词与桌面悬浮歌词共享同一条广播流；除 16ms 高频位置采样外，
  /// 临近下一句起点时由 [LyricBoundaryTicker] 到点主动补发一次位置事件，
  /// 换句不必等下一个采样周期。
  Stream<Duration> get lyricPositionStream {
    final hub = _lyricPositionStream ??= LyricPositionStream(
      sourceFactory: () => _lyricsPositionOverride ?? _uiPositionStream(player),
      convert: _lyricAdjustedPosition,
      linesOf: () => _lyricLines,
      positionOf: () =>
          _lyricAdjustedPosition(_player?.position ?? Duration.zero),
      isPlaying: () =>
          !_disposed && !_shuttingDown && (_player?.playing ?? false),
      activeTicksEnabled: () => _lyricsPositionOverride == null,
      onTick: (pos) => _lastLyricPos = pos,
    );
    return hub.stream;
  }

  /// 歌词页位置流覆盖（仅测试：避免 widget 测试构造真实 AudioPlayer）。
  Stream<Duration>? _lyricsPositionOverride;

  @visibleForTesting
  Stream<Duration>? get lyricsPositionOverride => _lyricsPositionOverride;

  @visibleForTesting
  set lyricsPositionOverride(Stream<Duration>? value) {
    _lyricsPositionOverride = value;
    _lyricPositionStream?.bind();
  }

  /// 歌词口径的当前位置（含直播转码偏移）。
  ///
  /// 位置流在**暂停期间不产生事件**，而歌词页/桌面歌词只在事件里重算行号
  /// 与逐字进度。视图重建时用这个值补算一次，暂停中调完时间轴也能对齐。
  Duration get lastLyricPosition => _lastLyricPos;

  /// 测试注入歌词内容（生产走 [song_lyrics] / 同目录 `.lrc`）。
  @visibleForTesting
  void debugApplyLyrics(String content) => _applyLyrics(content);

  /// 测试注入逐字数据（生产走 `song_lyrics.tokens`）。
  @visibleForTesting
  Future<void> debugApplyTokens(String? enhanced) async =>
      _applyTokens(enhanced);

  static String _songKey(Song s) => s.uid;

  /// 通知栏 / 媒体会话元数据（settings.md §3.6）。
  ///
  /// Android 走 just_audio_background 时由它在 `setAudioSource` 时从 **tag** 读取，
  /// 自研 handler 则是主动回推；两条路径共用这一个构造，避免字段各写一套后漂移。
  /// `id` 必须唯一且非空（包依赖它标识曲目）。
  static MediaItem mediaItemOf(Song s, {String? title, Duration? duration}) {
    // 未给格式化标题时退回歌曲自身标题：通知栏宁可显示原名，也不要空行。
    final t = (title == null || title.isEmpty) ? zhDisplay(s.title) : title;
    // 问题2修复：悬空路径（文件被删/半图被清理/尚未落盘）不得发 file://，
    // 否则原生解码失败后部分系统 Controller 不清旧图，残留上一首封面。
    // 校验失败一律发 null，原生侧走清图分支。
    Uri? art;
    final cover = s.coverPath;
    if (cover != null && cover.isNotEmpty) {
      try {
        if (File(cover).existsSync()) art = Uri.file(cover);
      } catch (_) {
        art = null;
      }
    }
    return MediaItem(
      id: '${s.sourceKey}:${s.sourceRef}',
      album: s.albumName == null ? null : zhDisplay(s.albumName!),
      artist: s.artist == null ? null : zhDisplay(s.artist!),
      title: t.isEmpty ? '未知曲目' : t,
      duration: duration,
      artUri: art,
    );
  }

  /// 加载当前歌曲歌词：
  /// 1. 索引已有（内嵌补读 / 上次读取的同名 .lrc）→ 直接展示；
  /// 2. 直连源尝试同目录 `.lrc`；等待期间内嵌补读可能已写入索引，内嵌优先；
  /// 3. 都没有 → 写「无歌词」标记，避免每次播放重复请求。
  /// [allowRemote] 为 false 时只读本地索引已有歌词，不发起 sidecar 候选探测；
  /// 远端曲目起播先用缓存展示，稳定后再由 [_schedulePostStartMediaWork] 补读。
  Future<void> _loadLyrics(Song s, MusicSource? src,
      {bool allowRemote = true}) async {
    final idx = _index;
    final key = _songKey(s);
    // 同一首曲的「重载」（如调完时间轴）保留旧列表：清空会让歌词页整表销毁
    // 重建（滚动与高亮全部丢失，播放中表现为闪一下又回原样）。切歌才清。
    final sameSong = _lyricsKey == key;
    _lyricsKey = key;
    if (!sameSong) {
      _lyricLines = const [];
      _plainLyrics = null;
      _lyricHeader = const [];
      _rescanLyricContentFlags();
    }
    _lyricsLoading = true;
    if (!sameSong) _lyricPositionStream?.cancelBoundary();
    notifyListeners();

    String? content = idx?.lyricsOf(s.sourceKey, s.sourceRef);
    final stale = idx?.isLyricsStale(s.sourceKey, s.sourceRef) ?? false;
    if (allowRemote &&
        (content == null || content.isEmpty || stale) &&
        idx != null &&
        src != null &&
        src.supportsDirect) {
      final bundle = await readLyricsSidecarBundle(idx, src, s);
      if (_lyricsKey != key) return; // 已切歌：丢弃本次结果
      if (bundle.lrc != null) {
        if (idx.lyricsOf(s.sourceKey, s.sourceRef) != bundle.lrc) {
          await idx.setLyrics(s.sourceKey, s.sourceRef, bundle.lrc!);
        }
        if (idx.romajiOf(s.sourceKey, s.sourceRef) != bundle.romaji) {
          await idx.setRomaji(s.sourceKey, s.sourceRef, bundle.romaji);
        }
        if (idx.tokensOf(s.sourceKey, s.sourceRef) != bundle.tokens) {
          await idx.setTokens(s.sourceKey, s.sourceRef, bundle.tokens);
        }
        if (stale) await idx.clearLyricsStale(s.sourceKey, s.sourceRef);
        content = bundle.lrc;
      } else if (content == null || content.isEmpty) {
        idx.markLyricsMissing(s.sourceKey, s.sourceRef);
      } else if (stale) {
        await idx.clearLyricsStale(s.sourceKey, s.sourceRef);
      }
    }
    if (_lyricsKey != key) return;
    _applyLyrics(content);
    _applyRomaji(idx?.romajiOf(s.sourceKey, s.sourceRef));
    _applyTokens(idx?.tokensOf(s.sourceKey, s.sourceRef));
  }

  /// 内嵌补读成功后调用：当前曲有新歌词且尚未展示时即时刷新。
  void _applyLyricsIfCurrent(Song s) {
    if (_lyricsKey != _songKey(s)) return;
    final content = _index?.lyricsOf(s.sourceKey, s.sourceRef);
    if (content != null && content.isNotEmpty) {
      _applyLyrics(content);
      _applyRomaji(_index?.romajiOf(s.sourceKey, s.sourceRef));
      _applyTokens(_index?.tokensOf(s.sourceKey, s.sourceRef));
    }
  }

  void _applyLyrics(String? content) {
    final lyricChanged = content != _lyricRawContent;
    _lyricRawContent = content;
    if (content == null || content.isEmpty) {
      _lyricLines = const [];
      _plainLyrics = null;
      _lyricHeader = const [];
    } else {
      final parsed = parseLyrics(content);
      _lyricLines = parsed.lines;
      _plainLyrics = parsed.plain;
      _lyricHeader = parsed.header;
    }
    _lyricsLoading = false;
    _rescanLyricContentFlags();
    _lyricPositionStream?.refreshBoundary();
    notifyListeners();
    // 歌词晚到/在线回填/时间轴平移后补推系统媒体：鸿蒙播控卡与桌面歌词
    // 读取 metadata.lyric，不重推会停留在空歌词或旧歌词。
    if (lyricChanged) _syncSystemMedia();
  }

  /// 并入罗马音（网易 `romalrc` 单独存的列，不进 LRC 正文）。
  ///
  /// 与 [_applyLyrics] 分开：罗马音是可选增强，读库是同步操作，失败/缺失
  /// 时保持原文不动，不影响歌词主体展示。
  void _applyRomaji(String? romaLrc) {
    if (_lyricLines.isEmpty) return;
    final merged = mergeRomaji(_lyricLines, romaLrc);
    if (identical(merged, _lyricLines)) return;
    _lyricLines = merged;
    _rescanLyricContentFlags();
    _lyricPositionStream?.refreshBoundary();
    notifyListeners();
  }

  /// 并入逐字时间轴（Enhanced LRC 单独存的 `tokens` 列）。
  ///
  /// 必须在 [_applyLyrics] 之后、且应在 [_applyRomaji] 之后调用：tokens 是
  /// 按「行时间 + 正文文本」匹配的，前两步都要先就位。
  void _applyTokens(String? enhanced) {
    if (_lyricLines.isEmpty) return;
    final merged = mergeEnhancedLrc(_lyricLines, enhanced);
    if (identical(merged, _lyricLines)) return;
    _lyricLines = merged;
    _lyricPositionStream?.refreshBoundary();
    notifyListeners();
  }

  /// 尝试读取同目录同名 `.lrc`（大小写两种扩展名），失败/不存在返回 null。
  Future<String?> _fetchSiblingLrc(MusicSource src, Song s) async {
    final stem = refStemPathOrNull(s.sourceRef);
    if (stem == null) return null;
    for (final ext in const ['.lrc', '.LRC']) {
      try {
        final probe = Song.direct(
          id: s.id,
          sourceKey: s.sourceKey,
          title: s.title,
          source: s.source,
          sourceRef: '$stem$ext',
          fileSize: 0,
          format: 'lrc',
        );
        final opened = await src.open(probe,
            range: const IntRange(0, 512 * 1024),
            scene: TrafficScene.lyric,
            songKey: s.uid);
        final bytes = <int>[];
        var hitCap = false;
        await for (final chunk in opened.stream) {
          bytes.addAll(chunk);
          if (bytes.length >= 512 * 1024) {
            hitCap = true;
            break;
          }
        }
        // 与封面同口径：读满上限或流短于资源真实长度都算「没读全」，
        // 不把半截歌词写库并标已读（否则永不重试）。
        final total = opened.totalLength;
        if (bytes.isEmpty ||
            hitCap ||
            (total != null && total > bytes.length)) {
          continue;
        }
        final text = _decodeTextBytes(bytes);
        if (text.trim().isNotEmpty) return text;
      } catch (_) {
        // 不存在/无权限：尝试下一个扩展名。
      }
    }
    return null;
  }

  /// 歌词文件字节解码：兼容 UTF-16 BOM 与 UTF-8（含 BOM / 宽松容错）。
  static String _decodeTextBytes(List<int> bytes) {
    if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
      final buf = StringBuffer();
      for (var i = 2; i + 1 < bytes.length; i += 2) {
        buf.writeCharCode(bytes[i] | (bytes[i + 1] << 8));
      }
      return buf.toString();
    }
    if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
      final buf = StringBuffer();
      for (var i = 2; i + 1 < bytes.length; i += 2) {
        buf.writeCharCode((bytes[i] << 8) | bytes[i + 1]);
      }
      return buf.toString();
    }
    var start = 0;
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      start = 3;
    }
    return utf8.decode(bytes.sublist(start), allowMalformed: true);
  }

  // ---------- 前进/后退 ----------

  /// 预取的下一首（随机播放用它保证「确定的结果 = 实际播放」；其余模式可随时重算）。
  Song? _peekedNext;

  // ---------- 加权随机削峰（冷却） ----------

  /// 次数冷却计数（规则1）：键 `sourceKey\u0000sourceRef` → 自上次播放以来
  /// 被抽中却抛弃的次数（落账时结算；起播落账时本歌清零为 0 而不删映射——落账
  /// 即「播放过」，下次被抽中时规则1 生效）。曲数冷却（规则2）不走计数——取
  /// 深层列表末尾的曲数窗口（见 [weightedCooldownWindowOf]，天生持久化），窗口
  /// 内的歌进轮盘前即从候选池剔除（见 [excludeCooldownCandidates]），不参与
  /// 随机、不再给规则1 供数，两规则彻底解耦（实验 ⑥）。
  final Map<String, int> _weightedDrawCounts = {};

  /// 最近一次 [_weightedPickIndex] 抽样链中被抛弃的抽中次数（键→次数），
  /// 待 [_commitWeightedPlay] 落账；预取结果被作废时直接丢弃、不落账。
  Map<String, int> _pendingWeightedRejections = const <String, int>{};

  /// 歌曲身份键（`sourceKey\0sourceRef`，与 completed 去重同口径）。
  static String weightedKeyOf(Song s) => s.uid;

  /// 【削峰补丁】加权抽样的次数冷却判定（规则1，纯函数，便于单测）：
  /// 自上次播放起被抽中的前 [drawLimit] 次抛弃（[draws] 为含本次的抽中次数，
  /// 第 drawLimit+1 次才作数）；上限按权重档由设置决定，`0`=关闭规则1。
  /// 曲数冷却（规则2）不再经由这里判定——窗口内的歌在进轮盘前已被
  /// [excludeCooldownCandidates] 从候选池剔除、不参与随机（实验 ⑥：池排除
  /// 覆盖更好、重抽更省，且不再给规则1 供数）。
  static bool weightedCooldownReject({
    required int draws,
    required int drawLimit,
  }) {
    return draws <= drawLimit;
  }

  /// 【削峰补丁】曲数冷却窗口：深层列表（各锚定上下文持久化的播放历史）末尾
  /// [window] 条的身份集合。窗口随列表长度走比例，跨重启/跨设备同步后仍在
  /// （深层列表本就落库）。[window]<=0 或历史为空 → 空集（规则2 关闭）。
  @visibleForTesting
  static Set<String> weightedCooldownWindowOf(
      Iterable<Song> history, int window) {
    if (window <= 0) return const <String>{};
    final list = history is List<Song> ? history : history.toList();
    final start = list.length > window ? list.length - window : 0;
    return <String>{
      for (var i = start; i < list.length; i++) weightedKeyOf(list[i]),
    };
  }

  /// 【削峰补丁】规则2 的候选池剔除（纯函数，便于单测）：从 [candidates] 中剔除
  /// 身份落在 [cooldownKeys]（[weightedCooldownWindowOf] 给出的深层列表末尾窗口）
  /// 内的下标——窗口内的歌不参与随机。若剔除后为空（窗口覆盖整表）则原样返回
  /// 全量（交由规则1 兜底，避免空池）。
  @visibleForTesting
  static List<int> excludeCooldownCandidates(
      List<int> candidates, List<Song> pool, Set<String> cooldownKeys) {
    if (cooldownKeys.isEmpty) return candidates;
    final kept = <int>[
      for (final i in candidates)
        if (!cooldownKeys.contains(weightedKeyOf(pool[i]))) i,
    ];
    return kept.isEmpty ? candidates : kept;
  }

  /// 【削峰补丁】加权随机实际播放落账：结算上一次抽样链的抛弃次数，并把本首歌
  /// 的次数计数重置为 0（不清映射——落账即「播放过」，离开曲数窗口后被抽中时
  /// 规则1 生效；规则2 的「近期已播」由深层列表末端自然承担）。
  /// 必须在歌曲真正起播时调用一次（见 [_playRandom] 与 [startIndexForPlaylist]）。
  void _commitWeightedPlay(Song s) {
    _pendingWeightedRejections.forEach((key, times) {
      _weightedDrawCounts[key] = (_weightedDrawCounts[key] ?? 0) + times;
    });
    _pendingWeightedRejections = const <String, int>{};
    _weightedDrawCounts[weightedKeyOf(s)] = 0;
  }

  /// 按当前播放顺序算法确定下一首（不播放，只确定；开关与预载无关）：
  /// 顺序/列表循环/单曲循环可确定；随机播放先抽样并记住，
  /// 切歌时复用同一结果，保证预载命中。
  Song? peekNext() {
    if (_queue.isEmpty || _current == null) return null;
    // 单曲循环与 [_advance] 口径一致：连预载也压住，否则会预热一首永远不会播的歌。
    if (_mode == PlayMode.loopOne) return _current;
    // 满轮待开启新一轮的种子同样优先于普通推进/随机。
    if (_pendingNewRoundNext != null) {
      final pending = _pendingNewRoundNext!;
      if (isForeignLocalSong(pending)) {
        _peekedNext = null;
        return null;
      }
      _peekedNext = pending;
      return _peekedNext;
    }
    // 「下一首播放」优先：预热/系统媒体「下一首」都要与 [_advance] 的口径一致。
    if (_nextUp != null) {
      if (isForeignLocalSong(_nextUp!)) {
        _peekedNext = null;
        return null;
      }
      _peekedNext = _nextUp;
      return _peekedNext;
    }
    if (_mode == PlayMode.loopList) {
      // 预取口径与 [_advance] 一致：越过接缝复本，越过队尾则回绕。
      var landed = (_idx + 1) % _queue.length;
      final cur = _current;
      if (cur != null) {
        landed = skipSeamDupIndex(
                landed, _deepList?.length ?? 0, _queue, cur, _same,
                anchored: _fusedBase != null && _deepList != null) %
            _queue.length;
      }
      landed = _skipForeignLocalForward(landed, wrap: true);
      if (landed < 0) {
        _peekedNext = null;
        return null;
      }
      _peekedNext = _queue[landed];
      return _peekedNext;
    }
    if (_mode == PlayMode.weighted) {
      _peekedNext = _pickRandom();
      return _peekedNext;
    }
    // 预取口径与 [_advance] 一致：落到接缝复本上则越过一位，别机 local 占位
    // 也跳过；越过队尾即无下一首。
    var landed = _idx + 1;
    final curSeq = _current;
    if (curSeq != null) {
      landed = skipSeamDupIndex(
          landed, _deepList?.length ?? 0, _queue, curSeq, _same,
          anchored: _fusedBase != null && _deepList != null);
    }
    landed = _skipForeignLocalForward(landed, wrap: false);
    if (landed >= 0) {
      _peekedNext = _queue[landed];
      return _peekedNext;
    }
    // 队尾：顺序模式会清零深层从头播放（与 [_advance] 同口径）→ 预取基座首曲；
    // 非锚定则无下一首（收尾停止口径）。
    final base = _fusedBase;
    if (base != null &&
        _deepList != null &&
        base.isNotEmpty &&
        !isForeignLocalSong(base[0])) {
      _peekedNext = base[0];
      return _peekedNext;
    }
    return null;
  }

  /// 取出并校验预取的下一首（队列/当前曲变化后失效则返回 null 重新采样）。
  /// 普通随机按完整基座 [_randomAll] 校验：基座里存在、但融合队列暂时没有的
  /// 未播歌同样有效（播放后由深层列表重建融合队列）。
  Song? _takePeeked() {
    final p = _peekedNext;
    _peekedNext = null;
    if (p == null || _current == null || _same(p, _current!)) return null;
    if (_mode == PlayMode.weighted && !weightedRandomEnabled) {
      final all = _randomAll;
      final i = all.indexWhere((s) => _same(s, p));
      return i < 0 ? null : all[i];
    }
    final i = _queue.indexWhere((s) => _same(s, p));
    return i < 0 ? null : _queue[i];
  }

  /// 用户切歌入口（下一首/上一首共用）：串行化 + 合并连按。
  ///
  /// 正在推进时新的请求只覆盖「待办」那一格，不并发下发装载；当前这次
  /// 收尾后再执行一次。既有语义不变（一次请求推进一首），只是把连按/
  /// 全局热键自动重复产生的风暴压成最多一格待办。
  Future<void> _requestSwitch(Future<void> Function() run) {
    _pendingSwitch = run;
    final inFlight = _switchInFlight;
    if (inFlight != null) return inFlight;
    final done = Completer<void>();
    _switchInFlight = done.future;
    unawaited(_drainSwitches(done));
    return done.future;
  }

  Future<void> _drainSwitches(Completer<void> done) async {
    try {
      while (true) {
        if (_disposed || _shuttingDown) {
          _pendingSwitch = null;
          break;
        }
        final nextSwitch = _pendingSwitch;
        if (nextSwitch == null) break;
        _pendingSwitch = null;
        try {
          await nextSwitch();
        } catch (e, st) {
          // 单个切换失败不应让整条队列停摆（下一次按键仍要能切歌）。
          debugPrint('[play] 切歌失败: $e\n$st');
        }
      }
    } finally {
      _switchInFlight = null;
      if (!done.isCompleted) done.complete();
    }
  }

  Future<void> next() async {
    final gate = _ingressGate;
    if (gate != null && !_isIngressBypassed) {
      final handled = await gate.interceptPlaybackCall(
          const LocalIngressRequest('next'), _nextLocal);
      if (handled) return;
    }
    await _nextLocal();
  }

  Future<void> _nextLocal() => _requestSwitch(() {
        _userTookOver = true;
        _leaveFor(null);
        return _advance();
      });

  /// 从 [start] 起找下一个可播放行（跳过别机 local 占位）；
  /// [wrap] 为 true 时环形回绕。全不可播返回 -1。
  int _skipForeignLocalForward(int start, {required bool wrap}) {
    final n = _queue.length;
    if (n == 0) return -1;
    var i = start;
    for (var k = 0; k < n; k++) {
      if (i < 0 || i >= n) {
        if (!wrap) return -1;
        i %= n;
        if (i < 0) i += n;
      }
      if (!isForeignLocalSong(_queue[i])) return i;
      i++;
    }
    return -1;
  }

  /// 从 [start] 往前找上一个可播放行（跳过别机 local 占位）。
  int _skipForeignLocalBackward(int start, {required bool wrap}) {
    final n = _queue.length;
    if (n == 0) return -1;
    var i = start;
    for (var k = 0; k < n; k++) {
      if (i < 0 || i >= n) {
        if (!wrap) return -1;
        i %= n;
        if (i < 0) i += n;
      }
      if (!isForeignLocalSong(_queue[i])) return i;
      i--;
    }
    return -1;
  }

  /// 推进到下一首。[autoAdvanceOnFailure] 为 true 表示这是自动续播链路
  /// （自然播完、失败跳歌、播放错误恢复），装载失败时继续跳下一首而非停住。
  /// [play] 为 false 时只装载下一首并暂停（睡眠定时曲末预切），不发声。
  Future<void> _advance(
      {bool autoAdvanceOnFailure = false, bool play = true}) async {
    if (_queue.isEmpty || _current == null) return;
    final gate = _ingressGate;
    if (gate != null && !_isIngressBypassed && gate.groupTimelineOwnsQueue) {
      // 齐播成员共享队列由服务端时间线推进；睡眠定时/恢复重载等旁路不得本地切歌。
      return;
    }
    if (gate != null && !_isIngressBypassed && gate.remoteControlOwnsQueue) {
      // 被控目标由控制端决定下一首，本地旁路不得推进。
      return;
    }
    // 单曲循环是显式的「不要推进」：连 [_nextUp] 也压住，等用户切模式或手动下一首。
    if (_mode == PlayMode.loopOne) {
      await _replay(play: play);
      return;
    }
    // 满轮种子：到推进边界时旧深层列表完成，以该曲开启新一轮深层列表。
    final pendingNewRound = _pendingNewRoundNext;
    if (pendingNewRound != null) {
      _pendingNewRoundNext = null;
      final dl = _deepList;
      final base = _fusedBase;
      if (dl != null &&
          base != null &&
          base.isNotEmpty &&
          !isForeignLocalSong(pendingNewRound)) {
        dl.clear();
        dl.pushPlayed(pendingNewRound, same: _same);
        _persistDeepList();
        _rebuildFusedQueue(target: pendingNewRound);
        _logDeepState('advance.newRoundSeed',
            detail: 'song=${_refTail(pendingNewRound.sourceRef)}');
        await _play(pendingNewRound,
            source: _curSource,
            autoAdvanceOnFailure: autoAdvanceOnFailure,
            play: play,
            manual: true);
        return;
      }
    }
    // 「下一首播放」优先于随机抽样与列表循环：无论何种模式，用户排的那首都先播。
    // 用户显式排入的下一首按「点播」口径起播（自然完播时同样 complete_manual +0.1）。
    if (_nextUp != null) {
      final queued = _nextUp!;
      if (!isForeignLocalSong(queued)) {
        // 锚定队列里预载项位于深层尾之后（[_nextUpOffset]）；非锚定队列直接占
        // 「当前曲之后那一格」。按身份定位，兼容两种队列形态。
        final located = _queue.indexWhere((s) => _same(s, queued));
        _idx = (located >= 0 ? located : _nextUpOffset)
            .clamp(0, _queue.length - 1);
        final target = located >= 0 ? _queue[located] : queued;
        // 先出队再播：装载失败时 [_skipSong] 会重入 [_advance]，
        // 槽位若还在就会一直重播同一首。播成后由 [_rebuildFusedQueue] 让基座补位。
        _nextUp = null;
        await _play(target,
            source: _curSource,
            autoAdvanceOnFailure: autoAdvanceOnFailure,
            play: play,
            manual: true);
        return;
      }
      // 显式排入又不可播的条目：丢掉，继续走正常推进。
      _nextUp = null;
    }
    if (_mode == PlayMode.weighted) {
      await _playRandom(autoAdvanceOnFailure: autoAdvanceOnFailure, play: play);
      return;
    }
    if (_mode == PlayMode.loopList) {
      // 接缝复本（深层尾在续播段首位的复本）不是真正的下一首，越过它；
      // 越过队尾则回绕到深层头部（既有列表循环口径）。别机 local 占位同样跳过。
      final prev = _current;
      var landed = (_idx + 1) % _queue.length;
      if (prev != null) {
        landed = skipSeamDupIndex(
                landed, _deepList?.length ?? 0, _queue, prev, _same,
                anchored: _fusedBase != null && _deepList != null) %
            _queue.length;
      }
      landed = _skipForeignLocalForward(landed, wrap: true);
      if (landed < 0) {
        await _finishQueue();
        return;
      }
      _idx = landed;
      await _play(_queue[_idx],
          source: _curSource,
          autoAdvanceOnFailure: autoAdvanceOnFailure,
          play: play);
      return;
    }
    // 顺序推进：落到接缝复本上则越过一位；别机 local 占位也跳过；
    // 越过队尾（>= 队长）即播完收尾。
    var landed = _idx + 1;
    final prevSeq = _current;
    if (prevSeq != null) {
      landed = skipSeamDupIndex(
          landed, _deepList?.length ?? 0, _queue, prevSeq, _same,
          anchored: _fusedBase != null && _deepList != null);
    }
    landed = _skipForeignLocalForward(landed, wrap: false);
    if (landed >= 0) {
      _idx = landed;
      _logDeepState('advance.seq',
          detail: 'from=${_refTail(prevSeq?.sourceRef)} landed=$landed');
      await _play(_queue[_idx],
          source: _curSource,
          autoAdvanceOnFailure: autoAdvanceOnFailure,
          play: play);
      return;
    }
    // 顺序模式播到队尾：深层清零后从头播放（仅锚定融合队列；非锚定仍收尾停止）。
    // 即深层「播完一轮清空重来」在顺序模式的形态：自动历史不断推入，
    // 到队尾时不清零就会停住（此前即 `_finishQueue`）。
    final dlEnd = _deepList;
    if (_fusedBase != null && dlEnd != null) {
      dlEnd.clear();
      _persistDeepList();
      _rebuildFusedQueue();
      _idx = 0;
      _logDeepState('advance.clear', detail: '队尾清零重来');
      await _play(_queue[_idx],
          source: _curSource,
          autoAdvanceOnFailure: autoAdvanceOnFailure,
          play: play);
      return;
    }
    // 顺序模式播到队尾：显式收尾。此前这里什么都不做，播放器停在 completed 且
    // playing 仍为 true，界面一直显示「播放中」却早已没声音。
    await _finishQueue();
  }

  /// 队列播完（或连续装载失败放弃）收尾：暂停 + 通知 + 回推媒体会话。
  Future<void> _finishQueue() async {
    _cancelBufferHandover(reason: 'finishQueue');
    try {
      await player.pause();
    } catch (_) {}
    notifyListeners();
    _syncSystemMedia();
  }

  Future<void> prev() async {
    final gate = _ingressGate;
    if (gate != null && !_isIngressBypassed) {
      final handled = await gate.interceptPlaybackCall(
          const LocalIngressRequest('prev'), _prevLocal);
      if (handled) return;
    }
    await _prevLocal();
  }

  Future<void> _prevLocal() => _requestSwitch(() {
        _userTookOver = true;
        _leaveFor(null);
        return _prevStep();
      });

  Future<void> _prevStep() async {
    if (_queue.isEmpty || _current == null) return;
    // 深层列表（改进.txt 1.4）：上一首 = 弹出深层末尾（当前曲），新末尾从头播放。
    // 融合队列下同样弹栈——历史在深层中；深层空时退队列线性上一首。
    final dl = _deepList;
    if (dl != null && dl.length >= 2) {
      if (_mode == PlayMode.loopOne) return _replay();
      dl.popTail();
      // 上一首若连续落在别机 local 占位：一并弹出，直到可播或只剩当前位。
      while (dl.length >= 2 && isForeignLocalSong(dl.tail!)) {
        dl.popTail();
      }
      _persistDeepList();
      _logDeepState('prev.pop');
      final target = dl.tail;
      if (target != null) {
        if (isForeignLocalSong(target)) return;
        // 满轮种子在真正退回上一首后转成普通预载槽：此时深层不再满，
        // 下一首仍应跟随用户选的 X（占当前曲之后的可替换槽位）。
        if (_pendingNewRoundNext != null) {
          _nextUp ??= _pendingNewRoundNext;
          _pendingNewRoundNext = null;
        }
        if (_fusedBase != null) _rebuildFusedQueue(target: target);
        await _play(target, source: _curSource, fromPlaylist: false);
        return;
      }
    }
    // 无深层列表/仅一首：沿用队列上一首逻辑（跳过别机 local 占位）。
    if (_mode == PlayMode.loopOne) return _replay();
    if (_mode == PlayMode.loopList) {
      final landed = _skipForeignLocalBackward(
          (_idx - 1 + _queue.length) % _queue.length,
          wrap: true);
      if (landed < 0) return;
      _idx = landed;
      await _play(_queue[_idx], source: _curSource);
      return;
    }
    var back = _idx - 1;
    for (var k = 0; k < _queue.length && back >= 0; k++) {
      if (!isForeignLocalSong(_queue[back])) break;
      back--;
    }
    if (back >= 0) {
      _idx = back;
      await _play(_queue[_idx], source: _curSource);
      return;
    }
  }

  /// 单曲循环：同一首重播。[play] 为 false 时只回到开头并暂停（睡眠定时曲末预切）。
  Future<void> _replay({bool play = true}) async {
    _cancelBufferHandover(reason: 'replay');
    _completedKey = null;
    // 单曲循环的新一轮占用：允许再次记录离开样本/权重事件。
    _departureSampled = false;
    // 先把上一轮的零头结清，再开新的一轮。
    _settlePlaySecWindow();
    // 同一首重播也开新的一轮：本轮实播从 0 重新累计。
    final replaying = _current;
    if (replaying != null) {
      _resetRound(replaying);
      _lastBpRoundSec = -1;
    }
    if (_hasDeferredRestore) {
      final cur = _current;
      if (cur != null) {
        _clearRestorePosition();
        final ok = await _play(cur,
            fromPlaylist: false,
            emitBreakpoint: false,
            play: play,
            startAt: Duration.zero);
        if (ok && play && _breakpointV2) {
          _v2SessionId = null; // 新一轮：用新 session/head 让 round 清零同步出去
          _saveForcedAndPoke(intent: 'play_track');
        }
        return;
      }
    }
    debugPrint('[play] 单曲重播→seek(0) '
        'pos=${player.position.inMilliseconds}ms playing=${player.playing}');
    _setActiveNativeAbs(Duration.zero);
    await player.seek(Duration.zero);
    if (play) {
      await player.play();
      if (replaying != null) _recordStartIfNeeded(replaying);
      if (_breakpointV2) {
        _v2SessionId = null; // 新一轮：用新 session/head 让 round 清零同步出去
        _saveForcedAndPoke(intent: 'play_track');
      }
    } else if (player.playing) {
      await player.pause();
    }
  }

  /// 随机播放下一首（stage2.md §2.2）：优先采用 peekNext 已抽样的结果
  /// （保证预载的就是实际要播的），失效则重新抽样。
  /// 加权开启：从队列全量排除上一首按 factor 采样并落账冷却；
  /// 加权关闭：普通随机，池 = 完整基座 - 深层列表已播身份 - 当前曲。
  Future<void> _playRandom(
      {bool autoAdvanceOnFailure = false, bool play = true}) async {
    final picked = _takePeeked() ?? _pickRandom();
    if (picked == null) return;
    if (weightedRandomEnabled) {
      // 【削峰补丁】抽样已确定、即将起播 → 落账冷却（结算抛弃次数 + 重置本歌）。
      _commitWeightedPlay(picked);
    }
    // 普通随机不需要额外落账：实际播放成功后 [_trackDeepList] 会把本曲
    // 推入深层列表，池 = 基座 - 深层列表自然前移；深层满容量时自动换轮。
    // 定位优先深层尾（同 [_rebuildFusedQueue]；播后重建还会再纠一次）。
    final i = locateCurrentIndex(_queue, _deepList?.length ?? 0, picked, _same);
    _idx = i < 0 ? 0 : i;
    await _play(picked,
        source: _curSource,
        autoAdvanceOnFailure: autoAdvanceOnFailure,
        play: play);
  }

  /// 按当前随机算法抽一首。
  Song? _pickRandom() =>
      weightedRandomEnabled ? _pickWeighted() : _pickShuffle();

  /// 按权重随机抽一首（排除当前曲；只剩当前曲时允许重播）。
  Song? _pickWeighted() {
    final i = _weightedPickIndex(_queue, _current);
    return i == null ? null : _queue[i];
  }

  /// 普通随机池的「全量」：锚定上下文用完整基座（融合队列可能因深层历史
  /// 投影漏掉未播歌），非锚定队列用当前队列（[_fusedBase] 在非锚定时可能
  /// 只是初始快照，队列增删后不会同步）。
  List<Song> get _randomAll {
    final base = _fusedBase;
    if (_deepList != null && base != null && base.isNotEmpty) return base;
    return _queue;
  }

  /// 深层列表已播身份集合（普通随机的“不放回”状态）。
  /// 深层列表是持久化/同步的历史栈，容量满后由 [DeepListController.pushPlayed]
  /// 自动清空换轮；因此普通随机不额外维护已抽集合。
  Set<String> get _deepKeys {
    final dl = _deepList;
    if (dl == null) return const <String>{};
    return {for (final s in dl.entries) weightedKeyOf(s)};
  }

  /// 普通随机候选下标（纯函数，便于单测）：
  /// 从 [all] 按身份去重，排除当前曲与 [deepKeys] 中已播的歌。
  /// 若剩余为空（本轮已播完），返回“除当前曲外的全部唯一曲目”作为新一轮候选；
  /// 若池里只有当前曲，返回当前曲下标以允许重播。
  @visibleForTesting
  static List<int> shuffleCandidateIndices(
      List<Song> all, Set<String> deepKeys, String? currentKey) {
    final seen = <String>{};
    final candidates = <int>[];
    final restart = <int>[];
    final firstUnique = <int>[];
    for (var i = 0; i < all.length; i++) {
      final key = weightedKeyOf(all[i]);
      if (!seen.add(key)) continue;
      firstUnique.add(i);
      if (currentKey != null && key == currentKey) continue;
      restart.add(i);
      if (!deepKeys.contains(key)) candidates.add(i);
    }
    if (candidates.isNotEmpty) return candidates;
    if (restart.isNotEmpty) return restart;
    return firstUnique.isEmpty ? const [] : [firstUnique.first];
  }

  /// 普通随机抽一个池内下标；[all] 为空返回 null。
  int? _shufflePickIndex(List<Song> all, Set<String> deepKeys, Song? exclude) {
    final candidates = PlayerProvider.shuffleCandidateIndices(
      all,
      deepKeys,
      exclude == null ? null : weightedKeyOf(exclude),
    );
    if (candidates.isEmpty) return null;
    return candidates[_rng.nextInt(candidates.length)];
  }

  /// 普通随机抽一首（排除当前曲；池空时开新一轮）。
  Song? _pickShuffle() {
    final all = _randomAll;
    final i = _shufflePickIndex(all, _deepKeys, _current);
    return i == null ? null : all[i];
  }

  /// 加权抽样的下标版（队列下一首与歌单起播共用）：
  /// 在 [pool] 中排除 [exclude] 后按 factor 抽样，返回**池内下标**；池空返回 null。
  /// 已应用时长削弱（改进.txt 功能8）：effective = factor × 时长系数，钳回 [0.5,1.5]；
  /// 「不喜欢」锁定行例外，恒按 0.1 计权（见 [effectiveWeight]）。
  ///
  /// 【削峰补丁】规则2 改为候选池剔除：深层列表末尾 [window] 条内的歌先从候选池
  /// 拿掉（见 [excludeCooldownCandidates]），不参与随机、不再给规则1 供数；
  /// 规则1（次数冷却）仍对池内已播过的歌做拒绝采样，抛弃计入
  /// [_pendingWeightedRejections]，实际起播时由 [_commitWeightedPlay] 落账。
  /// [useHistoryCooldown]：歌单「播放/从头播放」即将重锚清空深层列表，起播抽样
  /// 不带历史冷却（false）；常规推进取锚定上下文深层列表作冷却（true）。
  int? _weightedPickIndex(List<Song> pool, Song? exclude,
      {bool useHistoryCooldown = true}) {
    if (pool.isEmpty) return null;
    final curve = _durationCurve;
    var candidates = <int>[
      for (var i = 0; i < pool.length; i++)
        if (exclude == null || !_same(pool[i], exclude)) i,
    ];
    // 只剩当前曲（或全被排除）时退回全量，允许重播。
    if (candidates.isEmpty) {
      candidates = [for (var i = 0; i < pool.length; i++) i];
    }
    // 规则2 窗口 = 列表长度 × 设置比例（默认 20%；比例 0=关闭规则2）；
    // 冷却集合 = 深层列表（持久化播放历史）末尾 window 条，直接从候选池剔除
    // （窗口覆盖整表时保留全量，交由规则1 兜底）。
    final cooldown =
        _appSettings?.weightedDrawCooldown ?? WeightedDrawCooldown.normal;
    final ratio = _appSettings?.weightedCountCooldownRatio ??
        AppSettings.defaultWeightedCountCooldownRatio;
    final window = (pool.length * ratio).round();
    final dl = _deepList;
    final cooldownKeys = useHistoryCooldown && dl != null
        ? PlayerProvider.weightedCooldownWindowOf(dl.entries, window)
        : const <String>{};
    candidates = PlayerProvider.excludeCooldownCandidates(
        candidates, pool, cooldownKeys);
    final store = _weight;
    // 整队一次性取回权重行（按 sourceKey 分组批量查询），循环内不再逐首同步查库。
    final rows = store == null
        ? const <String,
            Map<
                String,
                ({
                  double factor,
                  bool frozen,
                  bool favorite,
                  int playSec,
                  PlayCounters counters,
                })>>{}
        : store.weightRowsOf(pool);
    final boost = _appSettings?.unplayedWeightBoost ?? 1.0;
    final skipRule = _appSettings?.feedbackRule(WeightFeedbackRuleKind.skip) ??
        WeightFeedback.defaultRule(WeightFeedbackRuleKind.skip);
    final completeRule =
        _appSettings?.feedbackRule(WeightFeedbackRuleKind.complete) ??
            WeightFeedback.defaultRule(WeightFeedbackRuleKind.complete);
    final pointRule =
        _appSettings?.feedbackRule(WeightFeedbackRuleKind.point) ??
            WeightFeedback.defaultRule(WeightFeedbackRuleKind.point);
    final feedbackEnabled =
        skipRule.enabled || completeRule.enabled || pointRule.enabled;
    final weights = <double>[];
    final baseFactors = <double>[];
    for (final i in candidates) {
      final row = rows[pool[i].sourceKey]?[pool[i].sourceRef];
      final f = row?.factor ?? SongWeightStore.defaultFactor;
      baseFactors.add(f);
      var feedback = feedbackEnabled && row != null
          ? WeightFeedback.evaluate(
              row.counters,
              skipRule: skipRule,
              completeRule: completeRule,
              pointRule: pointRule,
            )
          : WeightFeedbackResult.neutral;
      if (row?.favorite ?? false) feedback = feedback.withoutSkip();
      weights.add(PlayerProvider.effectiveWeight(
        factor: f,
        frozen: row?.frozen ?? false,
        curveMultiplier: curve.multiplierFor(pool[i].duration?.toDouble()),
        playSec: row?.playSec,
        unplayedBoost: boost,
        feedbackPositiveGain: feedback.positiveGain,
        feedbackSkipGain: feedback.skipGain,
        feedbackSkipCap: feedback.skipCap,
      ));
    }
    // 规则1 拒绝采样：已播过的歌（计数非空）按档位抛弃前 N 次抽中。
    final overlay = <String, int>{};
    var rejects = 0;
    while (true) {
      final k = weightedPickByWheel(weights, _rng.nextDouble());
      final i = candidates[k];
      final key = weightedKeyOf(pool[i]);
      final count = _weightedDrawCounts[key];
      // 从未播放（计数为空）：次数冷却不适用，直接命中。
      if (count != null) {
        final draws = count + (overlay[key] ?? 0) + 1;
        final reject = PlayerProvider.weightedCooldownReject(
          draws: draws,
          drawLimit: cooldown.limitFor(baseFactors[k]),
        );
        // 硬上限兜底：极端情况下避免死循环。
        if (reject && rejects < 100000) {
          overlay[key] = (overlay[key] ?? 0) + 1;
          rejects++;
          continue;
        }
      }
      _pendingWeightedRejections = overlay;
      return i;
    }
  }

  /// 单曲有效抽样权重（纯函数，便于直接单测）：
  /// 「不喜欢」锁定态（[frozen]）恒为 [SongWeightStore.dislikedFactor]——这是低于
  /// 自动调权下限的唯一取值，不乘时长削弱曲线、不被下限钳回（用户手动确认的
  /// 「不想听」优先级高于一切自动调整）；其余歌曲 = `factor × 时长系数` 钳回
  /// [SongWeightStore.minFactor, SongWeightStore.maxFactor]。
  ///
  /// 未播增益（[unplayedBoost]，默认 1.0=不启用）由 [boostedBaseFactor] 先折算进
  /// 基础权重，再乘时长系数：`boost(factor) × curveMultiplier`。
  static double effectiveWeight({
    required double factor,
    required bool frozen,
    required double curveMultiplier,
    int? playSec,
    double unplayedBoost = 1.0,
    double feedbackPositiveGain = 1.0,
    double feedbackSkipGain = 1.0,
    double? feedbackSkipCap,
  }) {
    if (frozen) return SongWeightStore.dislikedFactor;
    var w = (PlayerProvider.boostedBaseFactor(
              factor: factor,
              playSec: playSec,
              unplayedBoost: unplayedBoost,
            ) *
            curveMultiplier *
            feedbackPositiveGain *
            feedbackSkipGain)
        .clamp(SongWeightStore.minFactor, SongWeightStore.maxFactor)
        .toDouble();
    if (feedbackSkipCap != null && w > feedbackSkipCap) {
      w = feedbackSkipCap;
    }
    return w;
  }

  /// 未播增益折算（纯函数，便于直接单测）：**仅当**基础权重恰为
  /// [SongWeightStore.defaultFactor]（1.0）**且**全库从未播放（`playSec` 为
  /// null/0，`play_meta` 无行同样算未播）时，乘 [unplayedBoost] 并钳回
  /// `[1.0, maxFactor]`；其余情况原样返回。
  ///
  /// 为什么只作用于 1.0：已被自动调权/手动喜欢/不喜欢的歌曲本身已有明确的用户
  /// 或算法信号，不应再被「没听过」这一无关维度改写；同时 1.0 × 1.5 = 1.5 恰好
  /// 不越出既有权重上界，[effectiveWeight] 的外层钳制不会把增益吃掉。
  static double boostedBaseFactor({
    required double factor,
    required int? playSec,
    required double unplayedBoost,
  }) {
    if (unplayedBoost <= 1.0) return factor;
    if ((factor - SongWeightStore.defaultFactor).abs() > 1e-9) return factor;
    if ((playSec ?? 0) > 0) return factor;
    return (factor * unplayedBoost)
        .clamp(SongWeightStore.defaultFactor, SongWeightStore.maxFactor);
  }

  /// 加权轮盘：把 [weights] 按比例铺成 `[0,total)` 上的连续区段，取随机点 [r]
  /// （`[0,1)`，由调用方注入）落中哪段即返回该下标。
  ///
  /// 纯函数（不依赖实例状态），随机值由调用方注入——同 [startIndexForOrder]
  /// 的约定，便于确定性单测。每次命中概率 = `weights[i] / total`。
  /// [weights] 需非空（调用方已保证池非空），且各权重恒为正（上层 [effectiveWeight]
  /// 保证：常规钳回 `[minFactor, maxFactor]`，锁定态取 [SongWeightStore.dislikedFactor]，
  /// 杜绝零概率空槽）。
  static int weightedPickByWheel(List<double> weights, double r) {
    var total = 0.0;
    for (final w in weights) {
      total += w;
    }
    var pos = r * total;
    var picked = 0;
    for (var i = 0; i < weights.length; i++) {
      pos -= weights[i];
      if (pos <= 0) {
        picked = i;
        break;
      }
    }
    return picked;
  }

  /// 时长增益曲线（设置>播放·随机权重）：仅影响加权抽样的即时计算，不落库。
  WeightCurve get _durationCurve {
    final s = _appSettings;
    if (s == null || !s.weightCurveEnabled) return const WeightCurve();
    return WeightCurve.fromSettings(
      true,
      s.weightCurvePoints,
      maxSec: s.weightCurveMaxSec,
    );
  }

  /// 歌单「播放」的起始下标（改进.txt：按当前播放顺序决定，而非固定从头）：
  /// - 顺序 / 单曲循环：首曲；
  /// - 列表循环：当前曲在歌单内则接续其后（末尾回绕到首曲），否则首曲；
  /// - 随机播放：采用抽样下标（加权或普通随机由调用方决定，null 时退回首曲）。
  ///
  /// 纯函数（不依赖实例状态），便于直接单测；实例入口见 [startIndexForPlaylist]。
  static int startIndexForOrder(PlayMode mode, int length,
      {int? currentIndex, int? weightedIndex}) {
    if (length <= 0) return 0;
    switch (mode) {
      case PlayMode.loopList:
        if (currentIndex == null || currentIndex < 0) return 0;
        return (currentIndex + 1) % length;
      case PlayMode.weighted:
        final w = weightedIndex;
        return (w == null || w < 0 || w >= length) ? 0 : w;
      case PlayMode.sequence:
      case PlayMode.loopOne:
        return 0;
    }
  }

  /// 实例版起播下标：把「当前曲在歌单内的位置」与随机抽样结果喂给
  /// [startIndexForOrder]。
  /// - 加权开启：按权重抽样（不带历史冷却——「播放/从头播放」会重锚清空深层列表）；
  /// - 加权关闭：普通随机，新上下文深层列表为空，池 = 歌单 - 当前曲。
  int startIndexForPlaylist(List<Song> songs) {
    if (songs.isEmpty) return 0;
    final cur = _current;
    final currentIndex =
        cur == null ? -1 : songs.indexWhere((s) => _same(s, cur));
    int? pickedIndex;
    if (_mode == PlayMode.weighted) {
      pickedIndex = weightedRandomEnabled
          ? _weightedPickIndex(songs, cur, useHistoryCooldown: false)
          : _shufflePickIndex(songs, const <String>{}, cur);
    }
    final start = startIndexForOrder(_mode, songs.length,
        currentIndex: currentIndex < 0 ? null : currentIndex,
        weightedIndex: pickedIndex);
    // 【削峰补丁】加权起播：抽样已确定起始曲，落账冷却。
    // 普通随机无需落账：playQueue 起播后 [_trackDeepList] 会替换深层末尾，
    // 下一首自然从“基座 - 深层列表”继续。
    if (weightedRandomEnabled &&
        pickedIndex != null &&
        start >= 0 &&
        start < songs.length) {
      _commitWeightedPlay(songs[start]);
    }
    return start;
  }

  // ---------- 事件采集（stage2.md §2.3） ----------

  void _emitWeight(Song s) {
    final w = _weight;
    if (w == null || _departureSampled) return;
    // 采样前先结清当前挂钟窗口，确保最后一秒也计入本轮。
    _settlePlaySecWindow();
    final playedSec = _roundPlayedSec;
    final dur = _meteringDuration(s);
    final j = judgeProgressRatio(dur, playedSec);
    final pct = progressPercentOf(dur, playedSec);
    // 用户手动点播 / 「下一首播放」并自然完播（>95%）：额外记一次 complete_manual——
    // 权重 +0.1 一档并清空双 streak（改进.txt 功能7）。非手动起点（next/prev/自动/
    // 失败重试）不触发。
    final manual = _startedManual;
    _startedManual = false;
    _departureSampled = true;
    if (j == WeightJudgement.complete) {
      unawaited(_emitCompleted(w, s, pct, manual));
    } else if (j == WeightJudgement.skip) {
      unawaited(w.onSkipped(s, progressPct: pct));
    } else if (pct != null) {
      // 30%~95% 等无权重事件的离开：只记进度样本，不动 streak/权重。
      unawaited(w.recordProgress(s, pct));
    }
    _endRound();
  }

  /// complete 必须先落库/入队，manual 再沿用同一批直方图评比，避免 outbox 乱序。
  Future<void> _emitCompleted(
      SongWeightStore w, Song s, int? pct, bool manual) async {
    await w.onCompleted(s, progressPct: pct);
    if (manual) await w.onCompletedManual(s, tracked: true);
  }

  /// 手动离开当前歌前调用（避免对同一首重复判定）。
  void _leaveFor(Song? target) {
    final c = _current;
    if (c == null) return;
    if (target != null && _same(c, target)) return;
    _emitWeight(c);
  }

  // ---------- 播放控制 ----------

  /// 播放/暂停切换：目标态（[playing]）一帧内响应点击，音频渐变在后台完成；
  /// 渐变进行中再次点击 = 反向打断，任意时刻点击都有响应：
  /// - 淡出中点「播放」→ 取消暂停意图，音量从当前值平滑回升（引擎从未停，
  ///   不重新调 play()）；
  /// - 淡入中点「暂停」→ 自然落入暂停分支，从当前音量淡出（两个方向对称）；
  /// - 淡出收尾窗口（实际已暂停、完成回调仍在途）点「播放」→ 正常恢复，
  ///   归零淡入（此刻音量≈0，无跳变）。
  Future<void> toggle() async {
    final gate = _ingressGate;
    if (gate != null && !_isIngressBypassed) {
      final handled = await gate.interceptPlaybackCall(
          const LocalIngressRequest('toggle'), _toggleLocal);
      if (handled) return;
    }
    await _toggleLocal();
  }

  Future<void> _toggleLocal() async {
    final cur = _current;
    if (cur != null && isForeignLocalSong(cur) && !player.playing) {
      AppToast.show('非本设备的本地歌曲', isError: false);
      return;
    }
    _userTookOver = true;
    _cancelBufferHandover(reason: 'toggle');
    // 用户主动点按钮（含“系统暂停后点恢复”）：取消焦点恢复意图。
    _audioFocusPaused = false;
    _audioFocusSavePending = false;
    // 启动恢复还没收尾：连点只翻转待应用目标态。奇数次恢复完播放，
    // 偶数次保持暂停；恢复尾只执行一次，不会叠多次 play()/淡入。
    final restoreTarget = _restoreResumeTarget;
    if (restoreTarget != null) {
      _restoreResumeTarget = !restoreTarget;
      notifyListeners();
      return;
    }
    // 播放器没有有效音源（上次装载失败/断网）：playing 可能仍是残留的 true，
    // 此时按按钮若走“暂停”分支等于空转（用户以为点了没反应）。直接按“播放”
    // 语义重新装载并从最后位置继续。
    if (_loadingToken == null &&
        _sourceInvalid &&
        _current != null &&
        _curSource != null) {
      await _resumeOrReplay();
      notifyListeners();
      _syncSystemMedia();
      return;
    }
    if (player.playing) {
      if (_fadingPause) {
        // 淡出进行中反向打断：取消暂停意图，音量从当前值平滑回升。
        // 引擎从未实际暂停（playing 仍 true），无需也不应重新调 play()。
        _cancelFadeAndComplete();
        _fadingPause = false;
        // 若淡出期间已收到切网/断网失效标记，旧连接不能继续播：走恢复分支
        // 重建实例重载（目标态是播放），不能在旧连接上直接淡入。
        if (_networkStale &&
            _isRemoteSource(_curSource) &&
            _current != null &&
            !_cacheFallbackPlaying) {
          await _resumeOrReplay();
          notifyListeners();
          _syncSystemMedia();
          _onSyncPoke?.call();
          return;
        }
        _fadeIn(fromZero: false);
        notifyListeners();
        return;
      }
      // 暂停方向不再阻塞等待淡出：目标态（[playing]）经 pending-pause 位
      // 一帧内翻转为「已暂停」，音频淡出在后台完成，实际 pause() 发生在
      // 淡出完成回调里（[_fadeOutThenPause] 内部 onDone）。
      _fadingPause = true;
      notifyListeners();
      // 暂停即时同步：先推一次积压，实际暂停完成后强制落最终断点再推一次。
      _onSyncPoke?.call();
      unawaited(_fadeOutThenPause().then((_) {
        // 实际暂停完成后（或渐变被清理路径/反向打断取消）再通知与回推
        // 系统媒体：通知栏/媒体中心以**实际**状态为准（规格假设），
        // 不随按钮提前翻转。
        notifyListeners();
        _syncSystemMedia();
        _saveForcedAndPoke();
      }));
      return;
    }
    if (_fadingPause) {
      // 淡出收尾窗口：实际已暂停（player.playing==false 才会走到这里）、
      // 完成回调仍在途。收口挂起 Future 并复位意图位；随后的恢复走归零
      // 淡入（此刻音量≈0，无跳变），迟到的 onDone 检测到新渐变已接管，
      // 不会再动音量。
      _cancelFadeAndComplete();
      _fadingPause = false;
    }
    if (_restoreFuture != null) {
      // 恢复装载/seek 还没收尾：先立目标态（按钮立即翻「播放中」），
      // 由 [_resumeOrReplay] 等恢复完再真正下发 play。
      _restoreResumeTarget = true;
      notifyListeners();
    }
    await _resumeOrReplay();
    notifyListeners();
    _syncSystemMedia();
    // 恢复播放即时同步（播放态门控由状态流驱动，这里只推积压）。
    _onSyncPoke?.call();
  }

  /// 歌单页「播放」且当前队列已锚定该歌单：播放中保持原状，暂停则继续。
  /// 不重建队列、不清深层历史——真正“从头”由「重播」负责。
  Future<void> resumeCurrentIfPaused() async {
    if (_current == null || playing) return;
    await toggle();
  }

  /// 恢复播放：若当前曲已播完（顺序模式队尾收尾或单曲播完），
  /// 先回到 0 处再播——否则 play() 会立刻再次 completed，表现为「按了没反应」。
  ///
  /// 启动恢复（[_restoreFuture]）尚未收尾时先等它：恢复链的 `_play(play:false)`
  /// 仍在装载/seek，此时直接下发 play 会与恢复尾的 pause 打架——冷启动/
  /// 播控卡点播放无声即此竞态。等待期间连点由 [_restoreResumeTarget] 记录，
  /// 恢复完后只执行一次，避免多次 play()/淡入叠加。
  Future<void> _resumeOrReplay() async {
    if (_shuttingDown || _disposed) return;
    final restoring = _restoreFuture;
    if (restoring != null) {
      final inFlight = _restoreResumeFuture;
      if (inFlight != null) {
        await inFlight;
        return;
      }
      final f = _resumeAfterRestore(restoring);
      _restoreResumeFuture = f;
      try {
        await f;
      } finally {
        if (identical(_restoreResumeFuture, f)) _restoreResumeFuture = null;
      }
      return;
    }
    await _resumePlaybackNow();
  }

  /// 等启动恢复收尾后按最新目标态执行一次恢复。
  Future<void> _resumeAfterRestore(Future<void> restoring) async {
    try {
      try {
        await restoring;
      } catch (e) {
        debugPrint('[play] 等待启动恢复失败（忽略）：$e');
        return;
      }
      if (_shuttingDown || _disposed) return;
      // 连点偶数次：恢复完保持暂停；无现场也不 play（避免本地 playing
      // 置真却没有音源）。目标态在真正下发 play 前还可能被再次翻转。
      final target = _restoreResumeTarget;
      if (target == false) return;
      if (_current == null) return;
      await _resumePlaybackNow();
    } finally {
      // 无论正常/取消/异常，等待期目标态都不留到恢复之后。
      _restoreResumeTarget = null;
    }
  }

  Future<void> _resumePlaybackNow() async {
    debugPrint('[play] 续播请求 pos=${_player?.position.inMilliseconds ?? -1}ms '
        'playing=${_player?.playing ?? false} '
        'state=${_player?.processingState.name ?? '-'} '
        'restore=$_restorePositionMs deferred=$_hasDeferredRestore '
        'waiting=${_waiting != null}');
    // 等待态（无缓存挂起）：用户点播放/通知栏播放 → 立即走统一失败处置（探测→恢复）。
    final wait = _waiting;
    if (wait != null && !wait.cachePlaying) {
      debugPrint('[play] 续播分支：等待态→立即重连');
      final pos = wait.position;
      final allowSkip = wait.allowSkip;
      _clearWaiting();
      _sourceInvalid = true;
      notifyListeners();
      _syncSystemMedia();
      await _handleFailure(
        song: wait.song,
        error: const PlaybackFault(
          kind: PlaybackFaultKind.transient,
          message: '用户点播放（等待态）',
        ),
        at: pos,
        allowSkip: allowSkip,
      );
      return;
    }
    // 切网/断网后旧原生实例已不可信：暂停态恢复播放前先比对网络指纹，
    // 变化（或已被网络边沿标记失效）则直接重建实例并从当前落点重载，
    // 绝不在旧连接上 seek/play（否则旧实例可能永不回调，只能等 12s 看门狗）。
    if (_loadingToken == null &&
        _isRemoteSource(_curSource) &&
        _current != null &&
        !_cacheFallbackPlaying) {
      final keyBefore = _positionKeyOf(_current!);
      await _refreshNetworkStale(bypassCache: true);
      if (_shuttingDown || _disposed) return;
      final curNow = _current;
      if (curNow == null || _positionKeyOf(curNow) != keyBefore) return;
      if (_networkStale) {
        final waitNow = _waiting;
        if (waitNow != null && !waitNow.cachePlaying) {
          // 等待态已重新出现：交由其重连路径处理，避免此时抢占。
          return;
        }
        if (_restoreResumeTarget == false) {
          _restoreResumeTarget = null;
          return;
        }
        _restoreResumeTarget = null;
        final startAt = _networkResumeAnchor();
        debugPrint('[play] 续播分支：网络变化→重建实例并重载 '
            'startAt=${startAt.inMilliseconds}ms');
        final ok = await _reloadForNetworkSwitch(at: startAt, play: true);
        if (!ok || _shuttingDown || _disposed) return;
        _saveForcedAndPoke(intent: 'resume');
        return;
      }
    }
    final p = _player;
    // 音源无效优先于延迟恢复：延迟分支只会用同一个源 `play:false` 反复装载，
    // 永久类失败会一直在这里打转、永远到不了下面的恢复/跳歌分支。
    // 上次装载失败/源已失效（[_sourceInvalid]）：播放器停在 idle/loading，裸
    // play() 是空转（表现为「点了没反应」，只能重启软件）。重新装载当前曲并
    // 从最后已知位置继续。装载中（_loadingToken 非空）不抢。
    if (_loadingToken == null &&
        _current != null &&
        _curSource != null &&
        (_sourceInvalid || p == null)) {
      if (_restoreResumeTarget == false) {
        _restoreResumeTarget = null;
        return;
      }
      _restoreResumeTarget = null;
      final startAt = _restorePositionMs != null
          ? Duration(milliseconds: _restorePositionMs!)
          : _lastKnownPos;
      debugPrint('[play] 续播分支：音源无效→重载当前曲 '
          'startAt=${startAt.inMilliseconds}ms');
      final ok = await _play(_current!,
          source: _curSource,
          play: true,
          fromPlaylist: false,
          emitBreakpoint: false,
          startAt: startAt,
          autoAdvanceOnFailure: true,
          preserveManual: true);
      if (!ok || _shuttingDown || _disposed) return;
      _saveForcedAndPoke(intent: 'resume');
      return;
    }
    if (_hasDeferredRestore) {
      if (_restoreResumeTarget == false) {
        _restoreResumeTarget = null;
        return;
      }
      debugPrint('[play] 续播分支：延迟恢复装载 '
          'startAt=${_restorePositionMs}ms');
      final ok = await _play(
        _current!,
        play: false,
        fromPlaylist: false,
        emitBreakpoint: false,
        startAt: Duration(milliseconds: _restorePositionMs!),
        preserveManual: true,
      );
      if (!ok || _restoreResumeTarget == false) {
        _restoreResumeTarget = null;
        notifyListeners();
        _syncSystemMedia();
        return;
      }
      _restoreResumeTarget = null;
      unawaited(player.play().catchError((Object e) {
        debugPrint('[play] play 调用异常（忽略）：$e');
      }));
      _recordStartIfNeeded(_current!);
      _fadeIn();
      _saveForcedAndPoke(intent: 'resume');
      return;
    }
    if (player.processingState == ProcessingState.completed) {
      debugPrint('[play] 续播分支：completed→seek(0) '
          'pos=${player.position.inMilliseconds}ms');
      _setActiveNativeAbs(Duration.zero);
      try {
        await player.seek(Duration.zero);
      } catch (_) {}
    }
    // 恢复期目标态可能在上面的 seek 期间又被连点翻转；以最新值为准。
    if (_restoreResumeTarget == false) return;
    _restoreResumeTarget = null;
    debugPrint('[play] 续播分支：直接 play() '
        'pos=${player.position.inMilliseconds}ms '
        'state=${player.processingState.name}');
    // 同 [_play]：play() 的 Future 到播完/暂停才 complete，不能 await，否则
    // toggle()/通知栏「播放」的 _syncSystemMedia() 被推迟（前台服务/唤醒锁
    // 起不来，后台播放不成立）。
    unawaited(player.play().catchError((Object e) {
      debugPrint('[play] play 调用异常（忽略）：$e');
    }));
    if (_current != null) _recordStartIfNeeded(_current!);
    _fadeIn();
    // v2：继续播放是真实操作，参与 head 仲裁（旧协议下 intent 被忽略）。
    _saveForcedAndPoke(intent: 'resume');
  }

  /// 通知栏「播放」回调（settings.md §3.6）。
  Future<void> resumeFromNotifier() async {
    final gate = _ingressGate;
    if (gate != null && !_isIngressBypassed) {
      final handled = await gate.interceptPlaybackCall(
          const LocalIngressRequest('systemResume'), _resumeFromNotifierLocal);
      if (handled) return;
    }
    await _resumeFromNotifierLocal();
  }

  Future<void> _resumeFromNotifierLocal() async {
    _cancelBufferHandover(reason: 'resumeNotifier');
    final cur = _current;
    if (cur != null && isForeignLocalSong(cur)) {
      AppToast.show('非本设备的本地歌曲', isError: false);
      return;
    }
    // 无播放现场且没有在途恢复（队列为空/已被清空）：播控卡点播放不应白建
    // 播放器、把本地 playing 置真。恢复中即使当前曲还没落位也要继续，
    // 交给 [_resumeOrReplay] 等恢复收尾后再判断。
    if (_current == null && _restoreFuture == null) return;
    if (_restoreFuture != null) _restoreResumeTarget = true;
    _userTookOver = true;
    _audioFocusPaused = false;
    _audioFocusSavePending = false;
    // 淡出被通知栏「播放」打断（系统侧反向打断）：收口挂起的淡出 Future
    //（不暂停）+ 复位意图位，随后正常恢复（归零淡入）。
    _cancelFadeAndComplete();
    _fadingPause = false;
    await _resumeOrReplay();
    notifyListeners();
    _syncSystemMedia();
    _onSyncPoke?.call();
  }

  /// 播控中心 PlayMusicList 意图调用（鸿蒙「冷启动续播/历史歌单」，经
  /// ohos_media_session.dart 'insightPlay' 转发）。[playlistId] 为播控中心
  /// 回传的歌单标识（avQueueId 口径），v1 语义统一为「续播最近队列」：
  /// 有播放现场（含恢复中）先等恢复尾收尾再续播；无现场（冷启动未恢复——
  /// 含「断点续播」开关关闭场景，卡片播放是显式用户动作，恢复链照走）
  /// 先走断点恢复（暂停态装载）再续播。无可恢复队列时空转（不抛错）。
  Future<void> insightPlayFromSystem(String? playlistId) async {
    debugPrint('[player] 播控中心意图播放：playlistId=$playlistId');
    if (_shuttingDown) return;
    if (!_hasPlayScene) {
      // 幂等恢复入口（_restored 守卫）：未恢复才发起，恢复中/已恢复立即返回。
      await restorePreferRemote();
    } else {
      final restoring = _restoreFuture;
      if (restoring != null) await restoring;
    }
    if (_shuttingDown || !_hasPlayScene) return;
    await resumeFromNotifier();
  }

  /// 通知栏「暂停/停止」回调（settings.md §3.6）。
  Future<void> pauseFromNotifier() async {
    final gate = _ingressGate;
    if (gate != null && !_isIngressBypassed) {
      final handled = await gate.interceptPlaybackCall(
          const LocalIngressRequest('systemPause'), _pauseFromNotifierLocal);
      if (handled) return;
    }
    await _pauseFromNotifierLocal();
  }

  Future<void> _pauseFromNotifierLocal() async {
    _userTookOver = true;
    _cancelBufferHandover(reason: 'pauseNotifier');
    await _fadeOutThenPause();
    notifyListeners();
    _syncSystemMedia();
    _saveForcedAndPoke();
  }

  /// 通知栏「停止」/ 任务被划掉：停止播放；默认清断点（通知栏「停止」= 用户显式
  /// 停掉，与丢弃队列一致），划掉任务路径传 `clearResume: false` 保留断点/队列。
  /// 处理器的 `super.stop()` 随后把状态置 idle，前台服务/通知随之结束。
  Future<void> stopFromNotifier({bool clearResume = true}) async {
    final gate = _ingressGate;
    if (gate != null && !_isIngressBypassed) {
      final handled = await gate.interceptPlaybackCall(
        LocalIngressRequest('stop', {'clearResume': clearResume}),
        () => _stopFromNotifierLocal(clearResume: clearResume),
      );
      if (handled) return;
    }
    await _stopFromNotifierLocal(clearResume: clearResume);
  }

  Future<void> _stopFromNotifierLocal({bool clearResume = true}) async {
    ++_playToken;
    _notePlaybackInstanceInvalidated('stop');
    _cancelBufferHandover(reason: 'stopNotifier');
    _stopNetworkFingerprintWatch();
    // 显式停止：取消网络挂起与停滞看门狗，避免恢复探针在停止后又把播放拉起来。
    _clearWaiting();
    _disarmStallWatchdog();
    // 停止后播放器无有效音源：再次点播放要重新装载。
    _sourceInvalid = true;
    // 启动恢复期已有待播放目标时，停止直接取消它。
    if (_restoreResumeTarget != null) _restoreResumeTarget = false;
    // 清理路径：取消渐变 + 收口挂起的淡出 Future（不暂停）+ 复位意图位。
    _cancelFadeAndComplete();
    _fadingPause = false;
    _audioFocusPaused = false;
    _audioFocusSavePending = false;
    // 显式停止：恢复期的乐观位置一并失效（停后位置恒为 0）。
    _clearRestorePosition();
    unawaited(_mediaProxyClient?.stop());
    try {
      await player.stop();
    } catch (_) {
      // 平台停止失败不阻塞退出流程。
    }
    if (clearResume) clearResumeState();
    notifyListeners();
    _onSyncPoke?.call();
  }

  Future<void> seek(Duration d) async {
    final gate = _ingressGate;
    if (gate != null && !_isIngressBypassed) {
      final handled = await gate.interceptPlaybackCall(
          LocalIngressRequest('seek', {'positionMs': d.inMilliseconds}),
          () => _seekLocal(d));
      if (handled) return;
    }
    await _seekLocal(d);
  }

  /// 齐播/自动对齐专用 seek：只对当前就绪会话执行定位并等待平台确认，
  /// 返回明确状态、耗时与 epoch；不经过 ingress，不触发切网重载，也不把
  /// 超时/被取代升级成普通播放故障恢复。
  Future<
      ({
        bool confirmed,
        SyncSeekStatus status,
        int epoch,
        Duration position,
        int elapsedMs,
      })> seekForSync(
    Duration target, {
    Duration? timeout,
  }) async {
    final sw = Stopwatch()..start();
    final startEpoch = _playbackEpoch;
    final session = _activeSession;
    final p = session?.player;

    ({
      bool confirmed,
      SyncSeekStatus status,
      int epoch,
      Duration position,
      int elapsedMs,
    }) result(SyncSeekStatus status, bool confirmed) => (
          confirmed: confirmed,
          status: status,
          epoch: _playbackEpoch,
          position: syncPosition,
          elapsedMs: sw.elapsedMilliseconds,
        );

    if (_disposed ||
        _shuttingDown ||
        session == null ||
        p == null ||
        !syncReady) {
      return result(SyncSeekStatus.notReady, false);
    }
    final d = target.isNegative ? Duration.zero : target;
    Duration toStreamClock(Duration absPos) {
      if (!_liveTranscode || _transcodeStartSec <= 0) return absPos;
      final rawMs = absPos.inMilliseconds - (_transcodeStartSec * 1000).round();
      return Duration(milliseconds: rawMs < 0 ? 0 : rawMs);
    }

    _userTookOver = true;
    _lyricPositionStream?.cancelBoundary();
    _clearRestorePosition();
    _resetStallAnchor();
    _lastPlatformPos = d;
    _cancelSyncSeekRecovery();
    _resetNativePlaybackProgress(anchorMs: d.inMilliseconds);
    final seqBefore = _nativeSeekSeq;
    var performed = false;
    var ok = false;
    var status = SyncSeekStatus.confirmed;

    _syncSeekInFlight = true;
    _controlSeekInFlight = true;
    _syncClock.seekTo(toStreamClock(d), playing: false, rate: _playbackRate);
    try {
      if (_liveTranscode) {
        final liveOk = await _seekLiveTranscode(d);
        if (liveOk) {
          ok = true;
          performed = true;
        } else {
          status = SyncSeekStatus.failed;
        }
      } else {
        _setActiveNativeAbs(d);
        _nativeSeekSeq++;
        performed = true;
        final future = p.seek(d);
        await (timeout == null ? future : future.timeout(timeout));
        ok = true;
      }
    } on TimeoutException catch (e) {
      status = SyncSeekStatus.timeout;
      _armSyncSeekErrorGuard();
      debugPrint('[play] seekForSync 超时 '
          'target=${d.inMilliseconds}ms epoch=$startEpoch: $e');
    } catch (e) {
      String? code;
      try {
        final dynamic de = e;
        final c = de.code;
        if (c is String) code = c;
      } catch (_) {}
      if (code == 'seekTimeout') {
        status = SyncSeekStatus.timeout;
      } else if (code == 'seekSuperseded' ||
          code == 'released' ||
          _isSyncSeekControlError(e)) {
        status = SyncSeekStatus.superseded;
      } else {
        status = SyncSeekStatus.failed;
      }
      if (status == SyncSeekStatus.timeout) _armSyncSeekErrorGuard();
      debugPrint('[play] seekForSync ${status.name} '
          'target=${d.inMilliseconds}ms epoch=$startEpoch: $e');
    } finally {
      _syncSeekInFlight = false;
      _controlSeekInFlight = false;
      final curP = _player;
      final sameSession = identical(_activeSession, session);
      if (sameSession && curP != null) {
        final playingNow =
            curP.playing && curP.processingState == ProcessingState.ready;
        _syncClock.seekTo(
          toStreamClock(ok ? d : curP.position),
          playing: playingNow,
          rate: _playbackRate,
        );
      }
    }

    final sameEpoch =
        _playbackEpoch == startEpoch && identical(_activeSession, session);
    if (!sameEpoch) status = SyncSeekStatus.superseded;
    final pos = syncPosition;
    final landed = (pos - d).abs() <= const Duration(milliseconds: 200);
    final confirmed = status == SyncSeekStatus.confirmed &&
        ok &&
        performed &&
        _nativeSeekSeq != seqBefore &&
        sameEpoch &&
        landed;
    if (status == SyncSeekStatus.confirmed && !confirmed) {
      status = SyncSeekStatus.notPerformed;
    }
    if (confirmed) {
      // v2：seek 是真实操作，参与 head 仲裁；进度心跳不能代替它。
      _saveForcedAndPoke(intent: 'seek');
      _syncSystemMedia();
    } else if (status == SyncSeekStatus.timeout &&
        sameEpoch &&
        session.player.playing) {
      // 同步 seek 超时后不能无限重试把卡死的原生实例继续覆盖；延迟确认
      // 原生是否仍在推进，不推进则只触发一次协调恢复。
      _scheduleSyncSeekStuckRecovery(
        session: session,
        epoch: startEpoch,
        target: d,
      );
    }
    return (
      confirmed: confirmed,
      status: status,
      epoch: _playbackEpoch,
      position: pos,
      elapsedMs: sw.elapsedMilliseconds,
    );
  }

  Future<void> _seekLocal(Duration d) async {
    _userTookOver = true;
    _cancelBufferHandover(reason: 'seek');
    debugPrint('[play] seek 请求 target=${d.inMilliseconds}ms '
        'playing=${_player?.playing ?? false} '
        'state=${_player?.processingState.name ?? '-'} '
        'deferred=$_hasDeferredRestore live=$_liveTranscode');
    // seek 改变了换句位置：丢掉按旧进度排好的主动补发定时器，等新位置事件重排。
    _lyricPositionStream?.cancelBoundary();
    // 等待态（无缓存挂起）：只用目标位置更新等待进度，等探针/用户播放时从那续播。
    final wait = _waiting;
    if (wait != null && !wait.cachePlaying) {
      var ms = d.inMilliseconds;
      if (ms < 0) ms = 0;
      final dur = duration;
      if (dur != null && ms > dur.inMilliseconds) ms = dur.inMilliseconds;
      wait.position = Duration(milliseconds: ms);
      _lastKnownPos = wait.position;
      _lastBpPosMs = ms;
      notifyListeners();
      _syncSystemMedia();
      return;
    }
    if (_hasDeferredRestore) {
      var ms = d.inMilliseconds;
      if (ms < 0) ms = 0;
      final dur = duration;
      if (dur != null && ms > dur.inMilliseconds) ms = dur.inMilliseconds;
      _restorePositionMs = ms;
      _restorePositionKey = _positionKeyOf(_current!);
      _lastBpPosMs = ms;
      _saveForcedAndPoke(intent: 'seek');
      notifyListeners();
      _syncSystemMedia();
      return;
    }
    // 切网后暂停/播放中 seek：先校验网络指纹，变化则重建实例后再定位，
    // 不能对旧连接上的原生实例直接 seek（可能挂住无回调）。
    final p0 = _player;
    if (_loadingToken == null &&
        _isRemoteSource(_curSource) &&
        _current != null &&
        !_cacheFallbackPlaying) {
      final keyBefore = _positionKeyOf(_current!);
      await _refreshNetworkStale(bypassCache: true);
      if (_shuttingDown || _disposed) return;
      final curNow = _current;
      if (curNow == null || _positionKeyOf(curNow) != keyBefore) return;
      if (_networkStale) {
        final waitNow = _waiting;
        if (waitNow != null && !waitNow.cachePlaying) {
          var ms = d.inMilliseconds;
          if (ms < 0) ms = 0;
          final dur = duration;
          if (dur != null && ms > dur.inMilliseconds) ms = dur.inMilliseconds;
          waitNow.position = Duration(milliseconds: ms);
          _lastKnownPos = waitNow.position;
          _lastBpPosMs = ms;
          notifyListeners();
          _syncSystemMedia();
          return;
        }
        if (_hasDeferredRestore) {
          var ms = d.inMilliseconds;
          if (ms < 0) ms = 0;
          final dur = duration;
          if (dur != null && ms > dur.inMilliseconds) ms = dur.inMilliseconds;
          _restorePositionMs = ms;
          _restorePositionKey = _positionKeyOf(_current!);
          _lastBpPosMs = ms;
          _saveForcedAndPoke(intent: 'seek');
          notifyListeners();
          _syncSystemMedia();
          return;
        }
        final wasPlaying = (p0?.playing ?? false) && !_fadingPause;
        final clamped = d.isNegative ? Duration.zero : d;
        _clearRestorePosition();
        _lastKnownPos = d;
        _verifiedPos = clamped;
        _resetStallAnchor();
        _lastPlatformPos = clamped;
        final ok = await _reloadForNetworkSwitch(at: d, play: wasPlaying);
        if (ok && !_shuttingDown && !_disposed) {
          _saveForcedAndPoke(intent: 'seek');
        }
        notifyListeners();
        _syncSystemMedia();
        return;
      }
    }
    // 播放器未装载（上次装载失败停在 idle/loading）：原生 seek 无从落地，改为
    // 按目标位置重新装载，避免拖动进度条同样“没反应”。
    if (_loadingToken == null &&
        _current != null &&
        _curSource != null &&
        (_sourceInvalid || p0 == null)) {
      _clearRestorePosition();
      _lastKnownPos = d;
      final ok = await _play(_current!,
          source: _curSource,
          play: true,
          fromPlaylist: false,
          emitBreakpoint: false,
          startAt: d,
          autoAdvanceOnFailure: true,
          preserveManual: true);
      if (ok && !_shuttingDown && !_disposed) {
        _saveForcedAndPoke(intent: 'seek');
      }
      notifyListeners();
      _syncSystemMedia();
      return;
    }
    // 用户手动 seek 接管：恢复期的乐观位置失效，之后走真实位置。
    _clearRestorePosition();
    // 拖进度改写了位置基准：看门狗锚点与新基准一起重建（seek 到 0 时原生
    // 位置事件会被 `> 0` 过滤，这里必须先把基准落到位），否则回拨后 12s
    // 会被误判为卡死并按回拨前的位置重载。
    _resetStallAnchor();
    final seekTarget = d.isNegative ? Duration.zero : d;
    _lastPlatformPos = seekTarget;
    _cancelSyncSeekRecovery();
    _resetNativePlaybackProgress(anchorMs: seekTarget.inMilliseconds);
    // seek 期间位置事件可能是原生乐观回写/旧位置回退，控制时钟先冻结在目标，
    // 等平台 seek 完成（鸿蒙 seek Future 会等 seekDone）后再按实际播放态重锚；
    // 否则 300~500ms 的 seek 耗时会全被外推成“播放位置已前进”。
    Duration toStreamClock(Duration absPos) {
      if (!_liveTranscode || _transcodeStartSec <= 0) return absPos;
      final rawMs = absPos.inMilliseconds - (_transcodeStartSec * 1000).round();
      return Duration(milliseconds: rawMs < 0 ? 0 : rawMs);
    }

    _syncSeekInFlight = true;
    _syncClock.seekTo(toStreamClock(seekTarget),
        playing: false, rate: _playbackRate);
    var syncSeekOk = false;
    try {
      // 直播转码流不可原生 seek：带偏移重开流（服务端输出端 -ss）。
      if (_liveTranscode) {
        await _seekLiveTranscode(d);
        syncSeekOk = true;
      } else {
        _setActiveNativeAbs(seekTarget);
        _nativeSeekSeq++;
        await player.seek(d);
        syncSeekOk = true;
      }
    } finally {
      _syncSeekInFlight = false;
      final curP = _player;
      if (syncSeekOk && curP != null) {
        final playingNow =
            curP.playing && curP.processingState == ProcessingState.ready;
        _syncClock.seekTo(toStreamClock(seekTarget),
            playing: playingNow, rate: _playbackRate);
      } else if (curP != null) {
        final playingNow =
            curP.playing && curP.processingState == ProcessingState.ready;
        _syncClock.seekTo(toStreamClock(curP.position),
            playing: playingNow, rate: _playbackRate);
      } else {
        _syncClock.clear();
      }
    }
    // v2：seek 是真实操作，参与 head 仲裁；进度心跳不能代替它。
    _saveForcedAndPoke(intent: 'seek');
    _syncSystemMedia();
  }

  /// 直播转码流 seek：用目标位置作 `start_sec` 重开一条转码流，保播放态。
  /// 旧链由 [_playToken] 作废（setUrl 打断旧流，迟到结果静默丢弃）；
  /// 新流起不来时先回退原偏移（不断流），都不行才整曲重装。
  Future<bool> _seekLiveTranscode(Duration target) async {
    final cur = _current;
    final src = _curSource;
    if (cur == null || src == null) return false;
    var ms = target.inMilliseconds;
    if (ms < 0) ms = 0;
    final dur = duration;
    if (dur != null && ms > dur.inMilliseconds) ms = dur.inMilliseconds;
    final prevSec = _transcodeStartSec;
    final wasPlaying = player.playing && !_fadingPause;
    final token = ++_playToken;
    bool alive() => token == _playToken;
    _loadingToken = token;
    try {
      final proxyUrl = src.proxyOrigin(cur);
      final tag = mediaItemOf(cur, title: displayTitle(cur));
      if (proxyUrl == null) return false;
      final seek =
          _playTraffic?.root.child('seek', trigger: TrafficTrigger.user) ??
              TrafficContext.root('seek',
                  songKey: cur.uid, trigger: TrafficTrigger.user);
      var ok = await seek.run(() => _tryLoadLiveTranscodeAt(
          cur, src, proxyUrl, tag,
          alive: alive, startAt: Duration(milliseconds: ms)));
      if (!alive()) return false;
      if (!ok) {
        // 新偏移起不来：回退原偏移保住不断流。
        debugPrint('[play] 转码 seek 回退原偏移《${cur.title}》');
        ok = await seek.child('retry').run(() => _tryLoadLiveTranscodeAt(
            cur, src, proxyUrl, tag,
            alive: alive, startAt: transcodeOffsetForStartSec(prevSec)));
        if (!alive()) return false;
        if (!ok) {
          AppToast.show('转码 seek 失败，已保持原进度', isError: true);
          return false;
        }
      }
      // 与 _play 同口径：先复位再播，避免自然播完态的 play() 空转。
      if (wasPlaying) {
        if (player.playing) {
          try {
            await player.pause();
          } catch (_) {}
        }
        unawaited(player.play().catchError((Object e) {
          if (!alive() || _shuttingDown) return;
          debugPrint('[play] seek 后 play 异常《${cur.title}》: $e');
        }));
        _recordStartIfNeeded(cur);
        _fadeIn();
      } else if (player.playing) {
        try {
          await player.pause();
        } catch (_) {}
      }
      if (!alive()) return false;
      _saveState(position, src: 'transcodeSeek');
      notifyListeners();
      _syncSystemMedia();
      return true;
    } catch (e) {
      if (!alive()) return false;
      debugPrint('[play] 转码 seek 失败《${cur.title}》: $e');
      return false;
    } finally {
      if (_loadingToken == token) _loadingToken = null;
    }
  }

  // ---------- 断点（stage2.md §7） ----------

  void _maybeSaveState(Duration pos) {
    // 退出/释放中：播放器 stop/dispose 会补发 position=0 事件，不能让它
    // 覆盖 shutdown 刚落库的最终断点（延迟装载态尤其明显）。
    if (_shuttingDown || _disposed) return;
    final now = DateTime.now();
    final key = _current == null ? null : _positionKeyOf(_current!);
    // 切歌：立即落一次（否则崩溃后回到上一首）；其余按 [_stateSaveInterval] 节流。
    final songChanged = key != _lastSavedSongKey;
    if (songChanged ||
        _lastStateSave == null ||
        now.difference(_lastStateSave!) >= _stateSaveInterval) {
      _lastStateSave = now;
      _lastSavedSongKey = key;
      perfLog('bp.saveState',
          'src=position songChanged=$songChanged pos=${pos.inMilliseconds}ms');
      unawaited(_saveState(pos, src: 'position'));
    }
  }

  Future<void> _saveState(Duration pos,
      {bool forceBreakpoint = false,
      bool enqueueBreakpoint = true,
      String? intent,
      String src = '-'}) async {
    final idx = _index;
    if (idx == null || _queue.isEmpty || _current == null) return;
    if (_controlSession != null) {
      perfLog('bp.saveState skip',
          'controlSession=${_controlSession!.sessionId} src=$src');
      return;
    }
    // 诊断：谁发起的这一次落盘（play 即时 / 位置流 / 强制），以及显式 intent。
    // 本轮秒数随断点一起落盘：冷启动恢复同一首时接着累计。
    _settlePlaySecWindow();
    perfLog(
        'bp.saveState',
        'src=$src intent=${intent ?? '-'} '
            'pos=${pos.inMilliseconds}ms round=${_roundPlayedSec}s '
            'entries=${_deepList?.length ?? -1}');
    await idx.savePlayState(
      _encodedQueue(),
      _idx,
      pos.inMilliseconds,
      playlistUuid: _syncPlaylistUuid,
      anchorKey: _anchorKey,
      sessionId: _v2SessionId,
      roundPlayedSec: _roundPlayedSec,
      roundSongKey: _roundSongKey,
    );
    if (!enqueueBreakpoint) return;
    await _maybeEnqueueBreakpoint(idx, pos,
        force: forceBreakpoint, intent: intent);
  }

  /// 暂停/停止后的最终断点：强制进一次 outbox（不受 25s 节流限），
  /// 落库完成后再 poke 即时同步，保证本轮 push 带走最终位置。
  ///
  /// [intent] 是 v2 语义：pause/resume/seek 都是真实播放操作，会参与 head
  /// 仲裁；旧协议忽略该参数。
  void _saveForcedAndPoke({String intent = 'pause'}) {
    if (_controlSession != null) {
      perfLog('bp.skip',
          '控制会话中不写 canonical 断点 sid=${_controlSession!.sessionId} intent=$intent');
      return;
    }
    if (_onSyncPoke == null || !_hasPlayScene) return;
    Duration pos;
    try {
      pos = position;
    } catch (_) {
      return;
    }
    _pokeSyncAfterSave(() =>
        _saveState(pos, forceBreakpoint: true, intent: intent, src: 'forced'));
  }

  /// 关闸（启动恢复发起时）：见 [_bootConverged]。兜底超时防「同步从未
  /// 回调、闸门永闭」；30s 远大于快路径/首拉 + 恢复尾的耗时量级。
  void _closeBootGate() {
    _bootConverged = false;
    _bootGateTimer?.cancel();
    _bootGateTimer = Timer(const Duration(seconds: 30), () {
      _openBootGate('超时兜底');
    });
    perfLog('bp.bootGate close', '等待首个远端镜像判定');
  }

  /// 开闸（首个镜像判定跑完/超时兜底）：被挡下的强制断点在闸开后补跑一次。
  void _openBootGate(String why) {
    if (_bootConverged) return;
    _bootConverged = true;
    _bootGateTimer?.cancel();
    _bootGateTimer = null;
    perfLog('bp.bootGate open', why);
    if (_bootForcedPending) {
      _bootForcedPending = false;
      _saveForcedAndPoke();
    }
  }

  /// 阶段5 断点进 outbox（节流：同歌 25s 一次，切歌立即；暂停/停止强制一次）。
  /// 队列归属已同步歌单且当前歌曲有身份即上报：服务器模式恒上报，
  /// 直连歌曲需连着服务器；其它情况只活本机。
  /// 跳过/入队均有日志（[bp.skip]/[bp.enqueue]）：排查「断点没推上去」用。
  Future<void> _maybeEnqueueBreakpoint(LocalIndex idx, Duration pos,
      {bool force = false, String? intent}) async {
    if (_controlSession != null) {
      _logBpSkip('控制会话独立上下文（等待退出合并后同步）');
      return;
    }
    if (!_breakpointV2 && !_bootConverged) {
      // F1（仅旧协议）：启动恢复出的本机断点可能已被远端更新——等首个镜像
      // 判定给出结论再入队。v2 的 head 由 HLC/版本仲裁，不需要这个闸门。
      if (force) _bootForcedPending = true;
      _logBpSkip('启动收敛未完成（暂不推送，防旧态盖新）');
      return;
    }
    final uuid = _syncPlaylistUuid;
    final cur = _current;
    if (uuid == null || cur == null) {
      _logBpSkip(cur == null ? '无当前曲' : '无归属歌单（未绑定已同步歌单）');
      return;
    }
    if (cur.source.isEmpty || cur.source == 'server' || cur.sourceRef.isEmpty) {
      _logBpSkip('歌曲无同步身份（source/sourceRef 空）');
      return;
    }
    if (cur.sourceKey != 'server' && !(_serverAvailable?.call() ?? false)) {
      _logBpSkip('直连源且服务器不可用');
      return;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final key = _bpKeyOf(cur);
    // head 意图只由显式参数给出（`_play` 的切歌是唯一需要产生 play_track 的
    // 路径，且它已经直传 intent）。这里不再按「当前曲变了」反推意图：
    // 位置流也会改 key，反推会把一条普通心跳升格成真实操作，重复参与 head 仲裁。
    final bpIntent = _breakpointV2 ? (intent ?? 'progress') : null;
    // 诊断：确认显式参数是否生效，以及节流窗口状态。
    perfLog(
        'bp.intent',
        'param=$intent bpIntent=$bpIntent '
            'lastBpKeyHit=${_lastBpKey == key} '
            'sinceLastMs=${nowMs - _lastBpAtMs} pos=${pos.inMilliseconds}ms '
            'force=$force entries=${_deepList?.length ?? -1}');
    // occurred_at 语义=「最后操作时间」：非强制的落盘补写（回前台/退后台/退出
    // 落盘、周期保存）只在断点**真的变了**（切歌/位置前进）时才入队；暂停态
    // 原样补写直接跳过——否则会把本机陈旧断点盖上 now 推上服务端。
    // v2 只有 progress 受此限制；pause/resume/seek/play_track 是真实操作，
    // 即使位置相同也必须参与 head 仲裁。
    if (!force &&
        key == _lastBpKey &&
        pos.inMilliseconds == _lastBpPosMs &&
        _roundPlayedSec == _lastBpRoundSec &&
        (!_breakpointV2 || bpIntent == 'progress')) {
      _logBpSkip('断点无变化（补写不刷新 occurred_at）');
      return;
    }
    final throttled =
        !force && key == _lastBpKey && nowMs - _lastBpAtMs <= 25000;
    final allowed =
        _breakpointV2 ? (bpIntent != 'progress' || !throttled) : !throttled;
    if (allowed) {
      _lastBpKey = key;
      _lastBpPosMs = pos.inMilliseconds;
      _lastBpRoundSec = _roundPlayedSec;
      _lastBpAtMs = nowMs;
      _bpSkipLog.reset();
      final sourceId = idx.sourceUuidOf(cur.sourceKey);
      final dl = _deepList;
      // local 源的文件只在本机硬盘上，别机永远播不了：身份必须带设备维度，
      // 否则两台机器路径相同的两首本地歌会被服务端当成同一首，别机也无法把它
      // 从自己的历史里剔除（会每轮被丢弃、钉住 deepLen）。
      final localDevice = await _currentClientId();
      // 深层列表以身份数组随断点携带（有序 {source, source_ref[, device]}）。
      final deepList = <DeepEntry>[
        for (final s in (dl?.entries ?? const <Song>[]))
          if (s.source.isNotEmpty && s.sourceRef.isNotEmpty)
            _deepEntryOfSong(s, localDevice: localDevice),
      ];
      // base = 上次与服务端确认的深层列表。本地若只是在其后追加，合并只消费
      // deep_added 后缀，服务端保留另一设备并发的分支；pop/replace/clear 等
      // 非追加操作则带全量 base 走三向合并（第一版自动裁决，不做冲突弹窗）。
      // deep_list 仍随载荷携带：用于服务端首写兜底、无合并回执时确认 base。
      final base = _withLocalDevice(
          parseDeepEntries(idx.breakpointBaseDeepList(uuid)), localDevice);
      // 本机确认死掉的深层条目：随本次推送请服务端剪掉其历史里的同一 ref。
      // 不带上就会每轮被快照送回、又被本机丢弃，令本地历史恒少几条（切歌落点
      // 按 deepLen 切基座，长度钉住 = 落点钉住 = 两首歌打转）。
      final deepRemoved = await idx.takeDeepRemovals(uuid);
      // base 为空（升级后首次/从未确认过）时不能把它当成“公共前缀为空”的
      // 三向 base：那会把本机整段历史当成对端没有的分支重复拼接。只发全量
      // deep_list，让服务端以自身历史为 base 做安全合并。
      final hasBase = base.isNotEmpty;
      final appendMode = hasBase && deepListStartsWith(base, deepList);
      // 历史与已确认 base 完全一致且无待剪枝项：v2 不再背整份 deep_list（位置/进度
      // 心跳绝大多数落在这里）；服务端按「无历史字段」走不改历史，只刷新 head/进度。
      final historyUnchanged =
          deepRemoved.isEmpty && sameDeepList(base, deepList);
      final omitHistory = _breakpointV2 && historyUnchanged;
      final payload = <String, dynamic>{
        'playlist_uuid': uuid,
        'source': cur.source,
        'source_ref': cur.sourceRef,
        if (sourceId != null) 'source_id': sourceId,
        'position_ms': pos.inMilliseconds,
        'round_played_sec': _roundPlayedSec,
        // 本机锚定歌单长度（含 local）：服务端取各设备最大值作为深层容量。
        'deep_capacity': _deepList?.capacity ?? _fusedBase?.length ?? 0,
        // 本机该歌单已应用的历史版本：服务端据此在历史未变时省略回执 deep_list。
        if (_breakpointV2)
          'known_history_rev': _appliedHistoryRevFor(idx, uuid),
        if (!omitHistory) 'deep_list': deepList,
        if (!omitHistory && appendMode)
          'deep_added': deepList.sublist(base.length),
        if (!omitHistory && hasBase && !appendMode) 'base_deep_list': base,
        if (deepRemoved.isNotEmpty) 'deep_removed': deepRemoved,
      };
      String? pendingOpId;
      String? pendingSession;
      if (_breakpointV2 && bpIntent != null) {
        final session = bpIntent == 'play_track'
            ? _newSessionId()
            : (_v2SessionId ??= _newSessionId());
        _v2SessionId = session;
        final opId = LocalIndex.newEventUuid();
        final playingNow = player.playing && !_fadingPause;
        final headPlaying = switch (bpIntent) {
          'pause' => false,
          'resume' || 'play_track' => true,
          _ => playingNow,
        };
        payload.addAll({
          'protocol': 2,
          'op_id': opId,
          'op_clock': idx.nextBreakpointClock(),
          'intent': bpIntent,
          'head': <String, dynamic>{
            'source': cur.source,
            'source_ref': cur.sourceRef,
            if (sourceId != null) 'source_id': sourceId,
            'position_ms': pos.inMilliseconds,
            'round_played_sec': _roundPlayedSec,
            'playing': headPlaying,
            'session_id': session,
          },
        });
        if (bpIntent != 'progress') {
          pendingOpId = opId;
          pendingSession = session;
        }
      }
      final eventUuid =
          await idx.enqueueOutbox(SyncEventTypes.breakpointSet, payload);
      // pending head 只在事件确实入队后落库：先落 pending 再入队，若进程在
      // 两者之间被杀/入队失败，会留下一个没有对应 outbox 事件的 pending，
      // 远端 head 被永久 defer（重启也从 DB 恢复）。内存值同样在入队后设置，
      // 避免「事件已入队但 pending 还没落库」的窗口里 ack 到达后被旧 guard 误挡。
      if (pendingOpId != null) {
        _pendingHeadOpId = pendingOpId;
        try {
          await idx.saveBreakpointSyncState(
            playlistUuid: uuid,
            pendingHeadOpId: pendingOpId,
            sessionId: pendingSession,
            serverEpoch: _v2ServerEpoch,
          );
        } catch (_) {}
      }
      perfLog('bp.enqueue',
          'uuid=$eventUuid playlist=$uuid ref=${cur.sourceRef} pos=${pos.inMilliseconds}ms force=$force intent=${bpIntent ?? 'legacy'} base=${base.length} append=$appendMode skew=${idx.clockSkew.inMilliseconds}ms');
    } else {
      _logBpSkip('节流中（同歌 25s 一次）');
    }
  }

  String _newSessionId() {
    final a = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    final b = _rng.nextInt(0x7fffffff).toRadixString(36);
    return 's-$a-$b';
  }

  /// 断点跳过原因日志（同因只打一次，见 [_bpSkipLog]）。
  void _logBpSkip(String reason) {
    if (_bpSkipLog.shouldLog(reason)) perfLog('bp.skip', reason);
  }

  /// 启动恢复（仅本机断点）：装载上次队列与位置，暂停态不自动播放。
  Future<void> restoreIfAny() {
    final idx = _index;
    if (idx == null || _restored) return Future<void>.value();
    _restored = true;
    _closeBootGate();
    _suppressSyncNotify = true;
    scheduleMicrotask(() => _suppressSyncNotify = false);
    final f = _restoreLocal(idx, idx.getPlayState());
    _restoreFuture = f;
    return f;
  }

  /// 启动恢复（跨设备优先）：本机与所有镜像断点中取最新者；
  /// 远端更新且其歌单在本机存在时，重建该歌单队列并从该进度恢复（暂停态）。
  Future<void> restorePreferRemote() {
    final idx = _index;
    if (idx == null || _restored) return Future<void>.value();
    _restored = true;
    _closeBootGate();
    // 同步恢复前缀在 Root.initState 的 build 期内执行，期间的 notify 会被
    // framework 断言（setState during build）；同步前缀结束时（首个 await 后
    // 的微任务）解除，后续异步阶段的通知照常。
    _suppressSyncNotify = true;
    scheduleMicrotask(() => _suppressSyncNotify = false);
    final f = _restorePreferRemoteInner(idx);
    _restoreFuture = f;
    return f;
  }

  Future<void> _restorePreferRemoteInner(LocalIndex idx) async {
    final local = idx.getPlayState();
    // 启动先校验 pending head 是否还有对应的 outbox 事件；没有就是历史遗留的
    // 孤儿（旧版本先落 pending 再入队 / ack 回调前被杀 / 被旧合并规则顶掉），
    // 不清掉会永久 defer 远端 head（`mirror.apply skip 本机 head 待确认`）。
    final stalePendingCleared = _dropStalePendingSync(idx, local?.playlistUuid);
    final best = _newestMirror(idx);
    var preferMirror = false;
    if (best != null) {
      final state = idx.breakpointSyncStateOf(best.playlistUuid);
      final localUuid = local?.playlistUuid;
      final localPending = stalePendingCleared
          ? null
          : (localUuid == null
              ? null
              : idx.breakpointSyncStateOf(localUuid)?.pendingHeadOpId);
      final isV2 = best.headRev > 0 || (state?.appliedHeadRev ?? 0) > 0;
      if (localPending != null && localPending != best.headOpId) {
        // 本机还有未确认的真实操作：先保留本机现场，等 push 裁决（即使
        // 全局最新镜像属于别的歌单，也不在 pending 未定时切走）。
        preferMirror = false;
      } else if (isV2 && localUuid == best.playlistUuid) {
        // 同一歌单按版本判断。
        preferMirror = best.headRev > (state?.appliedHeadRev ?? 0);
      } else {
        final rawBest =
            isV2 && best.headUpdatedAt != null && best.headUpdatedAt!.isNotEmpty
                ? best.headUpdatedAt!
                : best.compareClock;
        final bestAt = DateTime.tryParse(rawBest);
        final localAt =
            local == null ? null : DateTime.tryParse(local.updatedAt);
        preferMirror =
            bestAt != null && (localAt == null || bestAt.isAfter(localAt));
      }
    }
    if (preferMirror && best != null) {
      if (await _restoreFromMirror(idx, best, startup: true)) return;
    }
    await _restoreLocal(idx, local);
  }

  /// 当前全部断点镜像里最新的一行。v2 行用服务端 head_updated_at 排序
  /// （不受客户端墙钟影响）；旧行进回 lastEventAt/updatedAt。
  BreakpointMirrorRow? _newestMirror(LocalIndex idx) {
    BreakpointMirrorRow? best;
    DateTime? bestAt;
    for (final m in idx.allBreakpointMirrors()) {
      if (_suppressAutoMirror.contains(m.playlistUuid)) continue;
      final raw = (m.headRev > 0 &&
              m.headUpdatedAt != null &&
              m.headUpdatedAt!.isNotEmpty)
          ? m.headUpdatedAt!
          : m.compareClock;
      final t = DateTime.tryParse(raw);
      if (t == null) continue;
      if (bestAt == null || t.isAfter(bestAt)) {
        best = m;
        bestAt = t;
      }
    }
    return best;
  }

  /// 已应用的 head/history 版本：当前歌单读内存，其它歌单读同步状态表。
  ///
  /// 必须同时校验 [_v2StatePlaylistUuid]：切歌单只改 [_syncPlaylistUuid] 而不
  /// 重装内存时，`_appliedHeadRev` 仍属于上一个歌单，拿它比较会把低版本歌单
  /// 的远端断点永久判为「未前进」。
  int _appliedHeadRevFor(LocalIndex idx, String uuid) =>
      uuid == _v2StatePlaylistUuid
          ? _appliedHeadRev
          : (idx.breakpointSyncStateOf(uuid)?.appliedHeadRev ?? 0);

  int _appliedHistoryRevFor(LocalIndex idx, String uuid) =>
      uuid == _v2StatePlaylistUuid
          ? _appliedHistoryRev
          : (idx.breakpointSyncStateOf(uuid)?.appliedHistoryRev ?? 0);

  /// 把内存 v2 状态（已应用版本 / pending head / 会话）切到 [uuid]。
  ///
  /// 切换歌单的唯一入口：从库里该歌单的同步状态行重装，没有行就归零。
  /// 不同歌单的 revision 空间互相独立，绝不能让上一个歌单的版本溢出过来。
  /// [reload]：同一个 uuid 也要重读（库里的行刚被重置时用）。
  void _bindV2State(String? uuid, {bool reload = false}) {
    if (_v2StatePlaylistUuid == uuid && !reload) return;
    _v2StatePlaylistUuid = uuid;
    final idx = _index;
    if (idx == null || uuid == null) {
      _appliedHeadRev = 0;
      _appliedHistoryRev = 0;
      _pendingHeadOpId = null;
      _v2SessionId = null;
      return;
    }
    final ss = idx.breakpointSyncStateOf(uuid);
    if (ss == null) {
      _appliedHeadRev = 0;
      _appliedHistoryRev = 0;
      _pendingHeadOpId = null;
      _v2SessionId = null;
      return;
    }
    _appliedHeadRev = ss.appliedHeadRev;
    _appliedHistoryRev = ss.appliedHistoryRev;
    _pendingHeadOpId = ss.pendingHeadOpId;
    _v2SessionId = ss.sessionId;
    if (ss.appliedHeadRev > 0 || ss.appliedHistoryRev > 0) {
      _breakpointV2 = true;
    }
    _clampAppliedRevsToMirror(idx, uuid);
  }

  /// 已应用版本不可能超过该歌单镜像记录的版本；超过就是历史上跨歌单比较
  /// 溢出的污染（旧版本切歌单不重装内存，且 upsert 用 MAX 写死了错误值）。
  ///
  /// 这种行会让 `headRev > appliedHeadRev` 恒不成立，远端断点被永久跳过，
  /// 且重启不恢复。这里按镜像版本钳一次并写回，自愈后远端断点即可套用。
  void _clampAppliedRevsToMirror(LocalIndex idx, String uuid) {
    final m = idx.breakpointMirrorOf(uuid);
    if (m == null) return;
    final headOverflow = _appliedHeadRev > m.headRev;
    final historyOverflow = _appliedHistoryRev > m.historyRev;
    if (!headOverflow && !historyOverflow) return;
    final fixedHead = headOverflow ? m.headRev : _appliedHeadRev;
    final fixedHistory = historyOverflow ? m.historyRev : _appliedHistoryRev;
    perfLog('bp.revPoison',
        'uuid=$uuid 已应用版本超出镜像，钳制 head=$_appliedHeadRev/${m.headRev} history=$_appliedHistoryRev/${m.historyRev}');
    _appliedHeadRev = fixedHead;
    _appliedHistoryRev = fixedHistory;
    unawaited(idx
        .saveBreakpointSyncState(
          playlistUuid: uuid,
          appliedHeadRev: fixedHead,
          appliedHistoryRev: fixedHistory,
          serverEpoch: _v2ServerEpoch,
          replaceRevs: true,
        )
        .catchError((Object _) {}));
  }

  /// 仅把 v2 镜像里的历史合并进当前歌单（head 版本不变）。
  Future<void> _applyV2HistoryOnly(
      LocalIndex idx, BreakpointMirrorRow m) async {
    if (m.playlistUuid != _syncPlaylistUuid) return;
    if (m.deepListJson == null) {
      // 服务端没有完整 deep_list：按“不改历史”处理，也不推进已应用版本，
      // 等带完整列表的快照（同 history_rev 也会被重新处理）。
      perfLog('bp.historyOnly',
          '缺 deep_list 不改历史 uuid=${m.playlistUuid} rev=${m.historyRev}');
      return;
    }
    if (_deepList == null || _fusedBase == null) return;
    final baseRaw = idx.breakpointBaseDeepList(m.playlistUuid);
    final base = parseDeepEntries(baseRaw);
    final snapshot = <String, dynamic>{
      'client_uuid': m.playlistUuid,
      'deep_list': m.deepListJson == null ? null : jsonDecode(m.deepListJson!),
      'history_rev': m.historyRev,
      'updated_at': m.updatedAt,
      'last_event_at': m.lastEventAt,
    };
    await applyMergedBreakpointHistory(snapshot, base);
    _appliedHistoryRev = m.historyRev;
    try {
      await idx.saveBreakpointSyncState(
        playlistUuid: m.playlistUuid,
        appliedHistoryRev: m.historyRev,
        serverEpoch: _v2ServerEpoch,
      );
    } catch (_) {}
  }

  /// 应用 push 合并回执里的深层列表：只更新历史/融合队列，**不 seek、不打断**。
  ///
  /// [sentDeepList] 是本设备刚推上去的分支（base）；[snapshot.deep_list] 是
  /// 服务端合并结果（含对端分支）。若 push 在途期间本地又播了新歌，以
  /// base=sent、server=merged、device=当前本地做三向合并，保住 ack 期间新增。
  Future<void> applyMergedBreakpointHistory(
      Map<String, dynamic> snapshot, List<dynamic> sentDeepList,
      {int? historyRev}) async {
    final uuid = snapshot['client_uuid'] as String?;
    if (uuid == null || uuid.isEmpty) return;
    // 控制会话使用独立深层列表上下文：同步回执不能把 canonical 合并结果写进
    // 会话深层列表（否则退出合并的 base/device 分支会被污染）。退出后由普通
    // 同步重新收敛。
    if (_controlSession != null) {
      perfLog('bp.mergedHistory skip',
          'controlSession=${_controlSession!.sessionId} uuid=$uuid');
      return;
    }
    // 非当前歌单：merged 已由 SyncEngine 强制落 mirror；base 保持本机旧值，
    // 下次恢复/绑定时由镜像采用流程推进。
    if (uuid != _syncPlaylistUuid) {
      _suppressAutoMirror.add(uuid);
      return;
    }
    if (_deepList == null || _fusedBase == null) return;
    final dl = _deepList!;
    final capacity = dl.capacity > 0 ? dl.capacity : _fusedBase!.length;
    if (capacity <= 0) return;
    final sent = parseDeepEntries(sentDeepList);
    final server = parseDeepEntries(snapshot['deep_list']);
    final local = <DeepEntry>[
      for (final s in dl.entries)
        if (s.source.isNotEmpty && s.sourceRef.isNotEmpty) _deepEntryOfSong(s),
    ];
    final merged = mergeDeepLists(
      base: sent,
      server: server,
      device: local,
      capacity: capacity,
    );
    final refIndex = _refIndexMap(_fusedBase!);
    final songs =
        _deepListFromMirror(jsonEncode(merged), _fusedBase!, refIndex);
    if (songs.isEmpty && merged.isNotEmpty) return;
    _deepList = DeepListController(capacity: capacity, entries: songs);
    _persistDeepList();
    _rebuildFusedQueue(target: _current);
    // 本设备已成为更“新”的合并态：抬基准，避免随后 pull 的自写回声
    // 或 applyNewerMirrorIfAny 再把队列/进度回切。
    final last = snapshot['last_event_at'] as String?;
    final rawClock = (last == null || last.isEmpty)
        ? snapshot['updated_at'] as String?
        : last;
    final at = rawClock == null ? null : DateTime.tryParse(rawClock);
    if (at != null) _breakpointBaselineAt = at;
    perfLog('bp.mergedHistory',
        'uuid=$uuid sent=${sent.length} server=${server.length} local=${local.length} merged=${merged.length}');
    _logDeepState('merged.apply',
        detail: 'sent=${sent.length} server=${server.length} '
            'local=${local.length} merged=${merged.length}');
    notifyListeners();
    // 本地历史/队列已应用，base 落库放到最后：DB 慢或失败不能拖住/回滚
    // 运行时合并，下一轮仍可按全量重新收敛。
    final idx = _index;
    if (idx != null) {
      try {
        // base 取服务端已确认的原始条目（栈，逐条保序含重复、含 local 的
        // device）；不能经 Song 解析——那会丢重复、也丢 device。
        // 为什么取 server 而非本地 merged：push 在途期间新播的 X 只在本地，
        // base=merged+X 会让下一轮误判成「无新增」而永远不把 X 推上去；
        // base=server 时下一轮正好把 X 作为后缀补推。
        await idx.setBreakpointBaseDeepList(uuid, jsonEncode(server),
            historyRev:
                historyRev ?? (snapshot['history_rev'] as num?)?.toInt());
      } catch (_) {}
    }
  }

  /// 断点事件已被服务端处理（applied/duplicates）：若正好是本机当前 pending
  /// 的 op 才清除；更晚的新 pending 不能被更早的回执误清。清除后立刻尝试
  /// 套用服务端权威 head（此前被 pending defer 的远端赢家）。
  Future<void> onBreakpointAckedOps(Map<String, String> opByPlaylist) async {
    final uuid = _syncPlaylistUuid;
    if (uuid == null) return;
    final opId = opByPlaylist[uuid];
    if (opId == null || opId != _pendingHeadOpId) return;
    _pendingHeadOpId = null;
    final idx = _index;
    if (idx != null) {
      try {
        await idx.saveBreakpointSyncState(
          playlistUuid: uuid,
          clearPending: true,
          serverEpoch: _v2ServerEpoch,
        );
      } catch (_) {}
    }
    perfLog('bp.pendingClear', 'acked op=$opId playlist=$uuid');
    await applyNewerMirrorIfAny(viaSync: true);
  }

  /// 清理孤儿 pending head：outbox 里已没有对应事件（已被 ack/旧合并规则删除，
  /// 或旧版本“先落 pending 再入队”留下的残留）。这种 pending 永远等不到 ack，
  /// 会让远端 head 采用被 `本机 head 待确认` 永久挡住（重启也恢复）。
  ///
  /// 同步执行（主连接读 outbox）：启动恢复的同步前缀必须在首帧前跑完，不能
  /// await 写隔离。DB 清理 fire-and-forget；返回值表示「DB 里的 pending 已
  /// 作废」，调用方本次决策不得再使用它。读失败时保守保留。
  bool _dropStalePendingSync(LocalIndex idx, String? uuid) {
    if (uuid == null) return false;
    final op = idx.breakpointSyncStateOf(uuid)?.pendingHeadOpId;
    if (op == null) return false;
    List<OutboxRow> pending;
    try {
      pending = idx.pendingOutboxSync();
    } catch (_) {
      return false;
    }
    for (final e in pending) {
      if (e.type != SyncEventTypes.breakpointSet) continue;
      if (e.payload['playlist_uuid'] != uuid) continue;
      if (e.payload['op_id'] == op) return false;
    }
    if (_pendingHeadOpId == op) _pendingHeadOpId = null;
    unawaited(idx
        .saveBreakpointSyncState(
          playlistUuid: uuid,
          clearPending: true,
          serverEpoch: _v2ServerEpoch,
        )
        .catchError((Object _) {}));
    perfLog('bp.pendingClear', 'stale(no outbox event) op=$op playlist=$uuid');
    return true;
  }

  /// 断点事件被服务端死信：只清匹配的 pending head（旧事件无 op_id 时才无条件
  /// 清），允许后续 pull 套用服务端权威状态，同时不误清刚产生的更新操作。
  Future<void> clearPendingHeadFor(Map<String, String> opByPlaylist) async {
    final uuid = _syncPlaylistUuid;
    if (uuid == null) return;
    final opId = opByPlaylist[uuid];
    if (opId == null) return;
    if (_pendingHeadOpId == null) return;
    if (opId.isNotEmpty && opId != _pendingHeadOpId) return;
    _pendingHeadOpId = null;
    final idx = _index;
    if (idx != null) {
      try {
        await idx.saveBreakpointSyncState(
          playlistUuid: uuid,
          clearPending: true,
          serverEpoch: _v2ServerEpoch,
        );
      } catch (_) {}
    }
    perfLog('bp.pendingClear', 'rejected playlist=$uuid');
  }

  /// 应用 push 回执里的 v2 权威快照（按 playlist）。
  ///
  /// - 历史有前进：合并进本地深层列表，但绝不 seek/打断播放；
  /// - head 是本机刚推的 op：确认并清 pending，不改当前播放；
  /// - head 是服务端裁决出的别家操作：先记录版本，真正套用交给
  ///   [applyNewerMirrorIfAny]（播放中会跳过，暂停/下次同步再切）。
  Future<void> applyV2BreakpointSnapshot(
      Map<String, dynamic> snapshot, List<dynamic>? sentDeepList) async {
    final uuid = snapshot['client_uuid'] as String?;
    if (uuid == null || uuid.isEmpty) return;
    _breakpointV2 = true;
    final inHeadRev = (snapshot['head_rev'] as num?)?.toInt() ?? 0;
    final inHistoryRev = (snapshot['history_rev'] as num?)?.toInt() ?? 0;
    final opId = snapshot['head_op_id'] as String?;
    final ownHead = opId != null && opId == _pendingHeadOpId;
    if (uuid != _syncPlaylistUuid) {
      // 非当前歌单只落镜像（SyncEngine 已强制写）；禁止自动切歌。
      _suppressAutoMirror.add(uuid);
      if (ownHead) _pendingHeadOpId = null;
      return;
    }
    final historyIncluded = snapshot['history_included'] != false;
    final hasDeepList = historyIncluded && snapshot['deep_list'] is List;
    final historyAdvanced = inHistoryRev > _appliedHistoryRev && hasDeepList;
    if (historyAdvanced) {
      List<dynamic> sent = sentDeepList ?? const [];
      if (sentDeepList == null) {
        // 推送事件未带 deep_list（历史未变的心跳）但回执带回服务端历史变化
        // （补尾/对端分支合并）：用当时已确认的 base 作为设备分支做三路合并。
        final baseRaw = _index?.breakpointBaseDeepList(uuid);
        if (baseRaw != null) sent = parseDeepEntries(baseRaw);
      }
      await applyMergedBreakpointHistory(snapshot, sent,
          historyRev: inHistoryRev);
      _appliedHistoryRev = inHistoryRev;
    } else if (inHistoryRev > _appliedHistoryRev) {
      perfLog('bp.v2Ack.historyOmitted',
          'uuid=$uuid history=$inHistoryRev/$_appliedHistoryRev 缺 deep_list，暂不推进');
    }
    final headAdvanced = inHeadRev > _appliedHeadRev;
    if (ownHead) {
      _pendingHeadOpId = null;
      if (headAdvanced) _appliedHeadRev = inHeadRev;
      final session = snapshot['head_session'] as String?;
      if (session != null && session.isNotEmpty) _v2SessionId = session;
    } else if (headAdvanced) {
      // 服务端 head 是别家操作：不能在这里把 _appliedHeadRev 推进到服务端
      // 版本，否则随后的 applyNewerMirrorIfAny 会误以为「已应用」而永远不
      // 切换；也不能在此清 pending——快照可能对应的是更早的 push，而本机
      // 可能已有更晚的 pending 操作在飞（ack 回报会按 op_id 精确清理）。
      // 不直接 seek：让镜像状态机在空闲时套用，播放中仍不打断。
      unawaited(applyNewerMirrorIfAny(viaSync: true));
    }
    final idx = _index;
    if (idx != null) {
      try {
        await idx.saveBreakpointSyncState(
          playlistUuid: uuid,
          appliedHeadRev: _appliedHeadRev,
          appliedHistoryRev: _appliedHistoryRev,
          clearPending: _pendingHeadOpId == null,
          sessionId: _v2SessionId,
          serverEpoch: _v2ServerEpoch,
        );
      } catch (_) {}
    }
    notifyListeners();
    perfLog('bp.v2Ack',
        'uuid=$uuid own=$ownHead head=$inHeadRev/$_appliedHeadRev history=$inHistoryRev/$_appliedHistoryRev pending=$_pendingHeadOpId');
  }

  /// 有比「当前会话所依据的断点」更新的远端镜像时切过去（歌曲+进度+深层列表）。
  ///
  /// 基准用 [_breakpointBaselineAt]（恢复时 adopted 的时间，或用户起播时的 now），
  /// **不是** `play_state.updated_at`——后者在 `_play` 起播时即被 `_saveState`
  /// 覆盖为客户端 now，用它比较会使远端镜像恒判更旧（跨设备续播永不生效的回归根因）。
  ///
  /// [viaSync]：由同步回调（手动「立即同步」/回前台）触发——此时不再受
  /// [_userTookOver] 限制（用户明确要套用）；无论何时，**正在播放时不打断**。
  ///
  /// single-flight：进行中再触发只记待办，收尾后用最新镜像补跑一次；且先等
  /// 首次恢复的异步尾（音频装载/seek）结束——两者并发会双重装载、连续换曲
  /// （冷启动断点快路径 + 多页 pull 回调解锁后的卡顿根因）。
  Future<void> applyNewerMirrorIfAny({bool viaSync = false}) async {
    final idx = _index;
    if (idx == null || !_restored || _shuttingDown || _disposed) return;
    if (_applyingMirror) {
      _mirrorApplyQueued = true;
      if (viaSync) _mirrorApplyViaSync = true;
      perfLog('mirror.apply queued', 'viaSync=$viaSync（进行中，收尾后补跑）');
      return;
    }
    _applyingMirror = true;
    _mirrorApplyViaSync = viaSync;
    try {
      do {
        final sync = _mirrorApplyViaSync;
        _mirrorApplyQueued = false;
        _mirrorApplyViaSync = false;
        final ingress = _ingressGate;
        if (ingress != null &&
            !_isIngressBypassed &&
            ingress.breakpointMirrorSuspended) {
          _mirrorApplyQueued = false;
          _mirrorApplyViaSync = false;
          perfLog('mirror.apply skip', '控制会话活跃，暂停套用断点镜像');
          return;
        }
        // 播放中绝不打断领播端（缓冲中的瞬态 false 由基准比较再兜一层）。
        if (_hasPlayScene && playing) {
          perfLog('mirror.apply skip', '正在播放不打断');
          return;
        }
        // 启动补切：用户已主动交互过则不再回切（viaSync 的显式同步不受此限）。
        if (!sync && _userTookOver) {
          perfLog('mirror.apply skip', '用户已接管');
          return;
        }
        final swWait = Stopwatch()..start();
        final restoring = _restoreFuture;
        if (restoring != null) await restoring;
        perfLog('mirror.apply waitRestore',
            '${swWait.elapsedMilliseconds}ms viaSync=$sync');
        if (_shuttingDown || _disposed) {
          perfLog('mirror.apply skip', '应用退出中');
          return;
        }
        final swPreload = Stopwatch()..start();
        await _awaitRestorePreload();
        perfLog('mirror.apply waitPreload',
            '${swPreload.elapsedMilliseconds}ms viaSync=$sync');
        if (_shuttingDown || _disposed) {
          perfLog('mirror.apply skip', '应用退出中（预载后）');
          return;
        }
        if (_hasPlayScene && playing) {
          perfLog('mirror.apply skip', '正在播放不打断（恢复尾后）');
          return;
        }
        if (!sync && _userTookOver) {
          perfLog('mirror.apply skip', '用户已接管（恢复尾后）');
          return;
        }
        if (_loadingToken != null) {
          // 启动预载已收尾，但用户点播放触发的装载可能正在进行：套用镜像会
          // 抢走 token/音源，等本轮装载结束后的下一轮同步再处理。
          perfLog('mirror.apply skip', '用户装载中');
          return;
        }
        final swLookup = Stopwatch()..start();
        final best = _newestMirror(idx);
        if (best == null) {
          perfLog('mirror.apply skip', '无断点镜像');
          return;
        }
        perfLog('mirror.apply lookup', '${swLookup.elapsedMilliseconds}ms');
        final useV2 = _breakpointV2 || best.headRev > 0;
        if (useV2) {
          // 本机还有待确认的 head 操作：先把服务端快照让给 push 回执裁决。
          // 否则 pull 的旧 head（包括别的歌单）可能在我们 push 前把本地新
          // head 套掉。
          if (_pendingHeadOpId != null && best.headOpId != _pendingHeadOpId) {
            perfLog('mirror.apply skip',
                '本机 head 待确认 pending=$_pendingHeadOpId remote=${best.headOpId}');
            return;
          }
          final appliedHead = _appliedHeadRevFor(idx, best.playlistUuid);
          final appliedHistory = _appliedHistoryRevFor(idx, best.playlistUuid);
          final headNewer = best.headRev > appliedHead;
          final historyNewer = best.historyRev > appliedHistory;
          if (!headNewer && !historyNewer) {
            perfLog('mirror.apply skip',
                'v2 版本未前进 uuid=${best.playlistUuid} head=${best.headRev}/$appliedHead history=${best.historyRev}/$appliedHistory');
            return;
          }
          if (!headNewer && historyNewer) {
            await _applyV2HistoryOnly(idx, best);
            perfLog('mirror.apply historyOnly',
                'uuid=${best.playlistUuid} history=${best.historyRev}');
            continue;
          }
        } else {
          final bestAt = DateTime.tryParse(best.compareClock);
          if (bestAt == null) {
            perfLog('mirror.apply skip',
                '镜像比较时钟无效 uuid=${best.playlistUuid} clock=${best.compareClock} updated=${best.updatedAt}');
            return;
          }
          final base = _breakpointBaselineAt;
          if (base != null && !bestAt.isAfter(base)) {
            perfLog('mirror.apply skip',
                '镜像不新于基准 uuid=${best.playlistUuid} clock=${bestAt.toIso8601String()} base=${base.toIso8601String()}');
            return;
          }
        }
        perfLog('mirror.apply adopt',
            'uuid=${best.playlistUuid} device=${best.deviceId} pos=${best.positionMs}ms headRev=${best.headRev} historyRev=${best.historyRev} lastEvent=${best.lastEventAt} updated=${best.updatedAt} viaSync=$sync');
        final swApply = Stopwatch()..start();
        await _restoreFromMirror(idx, best);
        perfLog('mirror.apply restoreFromMirror',
            '${swApply.elapsedMilliseconds}ms uuid=${best.playlistUuid} viaSync=$sync');
      } while (_mirrorApplyQueued);
    } finally {
      _applyingMirror = false;
      // F1：首个镜像判定跑完即开闸——无论套用与否，「远端有什么」已掌握，
      // 此后本机状态（套用了远端或确认本机最新）可以正常上报。
      _openBootGate('首个镜像判定完成');
    }
  }

  /// 本机旧断点缺失归属歌单 uuid 时，从已同步歌单中按队列匹配恢复绑定：
  /// 优先「队列全部歌曲都在该歌单中」（允许歌单含 missing/不可播多出的项），
  /// 取多出项最少者；兜底允许 >=80% 覆盖且包含当前曲。返回歌单 client_uuid。
  String? _inferPlaylistUuidForRestoredQueue(
      LocalIndex idx, List<Song> queue, Song current) {
    if (queue.isEmpty) return null;
    String keyOf(String sourceKey, String ref) => '$sourceKey\u0000$ref';
    String songKey(Song s) => keyOf(s.sourceKey, s.sourceRef);
    final queueKeys = <String>{
      for (final s in queue)
        if (s.sourceRef.isNotEmpty) songKey(s),
    };
    if (queueKeys.isEmpty) return null;
    final currentKey = songKey(current);
    String? bestUuid;
    var bestCoverage = -1;
    var bestExtra = 1 << 30;
    var bestAll = false;
    for (final pl in idx.listPlaylists()) {
      final uuid = pl.clientUuid;
      if (uuid == null || uuid.isEmpty) continue;
      final items = idx.playlistItems(pl.id);
      if (items.isEmpty) continue;
      final keys = <String>{
        for (final it in items)
          if (it.songRef.isNotEmpty) keyOf(it.sourceKey, it.songRef),
      };
      if (!keys.contains(currentKey)) continue;
      final coverage = queueKeys.where(keys.contains).length;
      if (coverage <= 0) continue;
      final extra = keys.length - coverage;
      final all = coverage == queueKeys.length;
      final accept = all || coverage * 10 >= queueKeys.length * 8;
      if (!accept) continue;
      final better = (all && !bestAll) ||
          (all == bestAll &&
              (coverage > bestCoverage ||
                  (coverage == bestCoverage && extra < bestExtra)));
      if (better) {
        bestUuid = uuid;
        bestCoverage = coverage;
        bestExtra = extra;
        bestAll = all;
      }
    }
    return bestUuid;
  }

  Future<void> _restoreLocal(LocalIndex idx, PlayStateRow? st) async {
    final swAll = Stopwatch()..start();
    // 基准取「本机断点自身时间」：后续 `_play` 的 `_saveState` 会刷新
    // play_state.updated_at，但不会改这里，故远端更新的镜像仍可被套用。
    _breakpointBaselineAt = st == null ? null : DateTime.tryParse(st.updatedAt);
    if (st == null || st.queueJson.isEmpty) return;
    try {
      final list = (jsonDecode(st.queueJson) as List)
          .map((e) => Song.fromJson(e as Map<String, dynamic>))
          .toList();
      perfLog('restoreLocal decode',
          '${swAll.elapsedMilliseconds}ms n=${list.length}');
      if (list.isEmpty) {
        idx.clearPlayState();
        return;
      }
      // 旧断点可能还带着扫描后已 missing 的曲：恢复时同样过滤，起播下标
      // 落到其后第一首可播曲；全空则视为无断点。
      final filtered = _playableQueue(list, st.idx);
      if (filtered.songs.isEmpty) {
        idx.clearPlayState();
        return;
      }
      final swResolve = Stopwatch()..start();
      _queue = _resolveLiveAll(filtered.songs);
      perfLog('restoreLocal resolveLiveAll',
          '${swResolve.elapsedMilliseconds}ms n=${_queue.length}');
      _idx = filtered.index.clamp(0, _queue.length - 1);
      final storedCurrent = _queue[_idx];
      // 归属歌单仍在则保留（断点继续上报），否则清除。
      var restoredPlaylistUuid = st.playlistUuid;
      if (restoredPlaylistUuid != null &&
          idx.playlistIdOfUuid(restoredPlaylistUuid) == null) {
        restoredPlaylistUuid = null;
      }
      // anchor_key 明确是 playlist:<uuid> 但 playlist_uuid 丢失时优先采用锚定键。
      final rawAnchor = st.anchorKey ?? '';
      if (restoredPlaylistUuid == null && rawAnchor.startsWith('playlist:')) {
        final fromAnchor = rawAnchor.substring('playlist:'.length);
        if (fromAnchor.isNotEmpty && idx.playlistIdOfUuid(fromAnchor) != null) {
          restoredPlaylistUuid = fromAnchor;
        }
      }
      // 仅在完全无锚定键（历史版本播控 resetAnchor 把 playlist_uuid 与
      // anchor_key 一起写成 NULL 的毒化库）时，按恢复队列匹配已同步歌单恢复
      // 归属；liked/album/artist 等非歌单锚定不得误绑到歌单。
      if (restoredPlaylistUuid == null && rawAnchor.isEmpty) {
        // 兼容历史版本播控装载 resetAnchor 时把 play_state.playlist_uuid 写成
        // NULL 的本机库：按恢复队列与当前曲匹配已同步歌单，重新绑定断点归属，
        // 否则后续会一直 bp.skip 无归属歌单，点同步也永远推不上新断点。
        restoredPlaylistUuid =
            _inferPlaylistUuidForRestoredQueue(idx, _queue, storedCurrent);
        if (restoredPlaylistUuid != null) {
          perfLog('restoreLocal playlistRebind',
              'uuid=$restoredPlaylistUuid was=${st.playlistUuid ?? '-'}');
        }
      }
      _syncPlaylistUuid = restoredPlaylistUuid;
      // v2 本地状态：会话/已应用版本/pending head。旧库没有这些行，保持
      // 内存默认值，不误判为已应用。
      if (_syncPlaylistUuid != null) {
        final ss = idx.breakpointSyncStateOf(_syncPlaylistUuid!);
        final knownEpoch = _v2ServerEpoch;
        if (knownEpoch != null &&
            ss != null &&
            ss.serverEpoch != null &&
            ss.serverEpoch != knownEpoch) {
          // 网络响应先到（已知新 epoch），本机旧状态后到：按 epoch 变化
          // 先作废旧 revision，再恢复本机断点。
          await idx.resetBreakpointSyncRevs(knownEpoch);
          // 库里的状态行已被清空，重读后自然归零，不会留下旧 revision。
          _bindV2State(_syncPlaylistUuid, reload: true);
          _v2SessionId = st.sessionId;
          perfLog('bp.epoch', 'restore saw stale epoch -> reset revisions');
        } else {
          _bindV2State(_syncPlaylistUuid);
          if (ss != null) {
            _v2SessionId = ss.sessionId ?? st.sessionId;
            _v2ServerEpoch = ss.serverEpoch ?? knownEpoch;
          } else {
            _v2SessionId = st.sessionId;
          }
        }
        _dropStalePendingSync(idx, _syncPlaylistUuid);
      }
      // 锚定键：新版断点携带 anchorKey；旧行按 playlistUuid 推导。
      final anchorKey = _syncPlaylistUuid != null
          ? PlayerProvider.anchorForPlaylist(_syncPlaylistUuid!)
          : st.anchorKey;
      _bindDeepList(anchorKey, listSize: _queue.length);
      // 深层历史允许重复（复播旧歌会在前面留下旧副本）：恢复必须先保证
      // 当前曲位于深层尾，否则重建融合队列后 indexWhere 会命中旧副本。
      _alignDeepTailTo(storedCurrent);
      // 歌单上下文：用本机深层列表 + 当前歌单重建融合队列（不信任旧快照顺序）；
      // 找不到歌单时退回旧快照原样（融合基座为空，后续只走快照）。
      final pid = _syncPlaylistUuid == null
          ? null
          : idx.playlistIdOfUuid(_syncPlaylistUuid!);
      final deepLen = _deepList?.length ?? 0;
      if (_syncPlaylistUuid != null && pid != null) {
        final base = _resolveLiveAll(idx.playlistSongs(pid));
        if (base.isNotEmpty) {
          _fusedBase = base;
          _queue = _fusedQueue(base);
          // 定位优先深层尾（同 [_rebuildFusedQueue]）：同曲旧副本在前时不能取首个。
          var targetI =
              locateCurrentIndex(_queue, deepLen, storedCurrent, _same);
          if (targetI < 0) {
            targetI =
                deepLen > 0 ? (deepLen - 1).clamp(0, _queue.length - 1) : 0;
          }
          _idx = targetI.clamp(0, _queue.length - 1);
          _current = _queue[_idx];
        }
      } else if (anchorKey != null) {
        // 非歌单锚定：深层历史随锚定键恢复；基座无法离线重建，沿用队列快照。
        _fusedBase = null;
        var targetI = locateCurrentIndex(_queue, deepLen, storedCurrent, _same);
        if (targetI < 0) {
          targetI = deepLen > 0 ? (deepLen - 1).clamp(0, _queue.length - 1) : 0;
        }
        _idx = targetI.clamp(0, _queue.length - 1);
        _current = _queue[_idx];
      }
      if (_current == null) {
        if (_queue.isEmpty) {
          idx.clearPlayState();
          return;
        }
        _current = _queue[0];
      }
      // 恢复本机断点同样不立即回推（复用 25s 节流 + 装载后记录位置进
      // [_lastBpPosMs]：暂停态原样补写不再入队）：避免本机旧位置以更新的
      // occurred_at 覆盖正在播放的领播端；随后真实播放位置流会重新入队。
      _lastBpKey = _bpKeyOf(_current!);
      _lastBpAtMs = DateTime.now().millisecondsSinceEpoch;
      // 从断点位置起装载（暂停态）：目标歌曲本机无源（如同步来的歌单行但未配置
      // 对应源）时，静默退到其后第一首可播曲目（与 _restoreFromMirror 一致），
      // 全部不可播则保持队列暂停、不装载——启动恢复不弹「播放失败」。
      var resume = _idx;
      while (resume < _queue.length &&
          !_playable(_resolver?.call(_queue[resume].sourceKey))) {
        resume++;
      }
      int? preloadPosMs;
      if (resume < _queue.length) {
        final atBreakpoint = resume == _idx;
        _idx = resume;
        _current = _queue[resume];
        // 跳过无源曲后当前曲可能换了：重新对齐深层尾并让融合队列落回尾位。
        if (_alignDeepTailTo(_current!) && _fusedBase != null) {
          _rebuildFusedQueue(target: _current);
        }
        final posMs = (atBreakpoint && st.positionMs > 0) ? st.positionMs : 0;
        _deferRestoreLoad(_current!, posMs);
        _lastBpPosMs = posMs;
        preloadPosMs = posMs;
        perfLog('restoreLocal deferred', 'pos=$posMs');
      }
      // 本轮实播秒数随断点恢复：只有当前曲与落盘时一致才回填。
      if (_current != null) {
        _seedRound(_current!, st.roundPlayedSec, st.roundSongKey);
      }
      await Future<void>.value();
      final restored = _current!;
      _curSource = _resolver?.call(restored.sourceKey) ?? _curSource;
      // 先让首帧拿到乐观断点，再在后台做暂停态预载（预载完成前用户操作
      // 由 _playToken / _restorePositionKey 守卫接管）。
      notifyListeners();
      _syncSystemMedia();
      if (preloadPosMs != null) {
        if (_isDesktop && debugForceRestorePreload != false) {
          // 桌面：首帧后再预载，不阻塞 restoreFuture；镜像套用会等它收尾。
          _scheduleRestorePreload(restored, preloadPosMs);
        } else {
          await _preloadRestored(restored, preloadPosMs);
          notifyListeners();
          _syncSystemMedia();
        }
      } else {
        unawaited(_loadLyrics(restored, _curSource));
      }
    } catch (e) {
      _clearRestorePosition();
      AppToast.error(e, '断点恢复失败');
      notifyListeners();
    }
  }

  /// 用远端断点重建歌单队列并恢复进度；目标歌本机无源时退到其后第一首可播条目。
  /// 镜像携带深层列表时，按身份重建该歌单的深层历史，并重建融合队列。
  Future<bool> _restoreFromMirror(LocalIndex idx, BreakpointMirrorRow m,
      {bool startup = false}) async {
    final swAll = Stopwatch()..start();
    final pid = idx.playlistIdOfUuid(m.playlistUuid);
    if (pid == null) {
      perfLog('restoreMirror', 'no local playlist uuid=${m.playlistUuid}');
      return false;
    }
    _pendingNewRoundNext = null;
    final swSongs = Stopwatch()..start();
    // 歌单锚定：保留完整条目以维持队列长度=歌单长度；起播下标再避开不可播曲。
    final songs = _resolveLiveAll(idx.playlistSongs(pid));
    perfLog('restoreMirror playlistSongs',
        '${swSongs.elapsedMilliseconds}ms n=${songs.length}');
    if (songs.isEmpty) return false;
    final swFind = Stopwatch()..start();
    final refIndex = _refIndexMap(songs);
    final mirrorRef = m.sourceRef;
    final found = mirrorRef == null ? -1 : _refIndexOf(refIndex, mirrorRef);
    perfLog('restoreMirror findRef',
        '${swFind.elapsedMilliseconds}ms found=$found');
    var start = found < 0 ? 0 : found;
    while (start < songs.length &&
        !_playable(_resolver?.call(songs[start].sourceKey))) {
      start++;
    }
    if (start >= songs.length) return false;
    // 复用基座判定（D）：本机已绑定同一歌单时暂存旧基座；引用一致则跳过
    // 整队 resolve（单设备自回显的常见情形，1262 首 ~670ms UI 线程）。
    // 深层历史/融合队列/seek 照常按镜像重建，仅省掉 DB 查询与行映射。
    final prevBase = (_syncPlaylistUuid == m.playlistUuid) ? _fusedBase : null;
    _suppressAutoMirror.remove(m.playlistUuid);
    _syncPlaylistUuid = m.playlistUuid;
    _bindV2State(m.playlistUuid);
    _bindDeepList(PlayerProvider.anchorForPlaylist(m.playlistUuid),
        listSize: songs.length);
    // 镜像深层列表（按身份匹配到本机歌单）→ 重建深层历史；缺失时保持本机。
    final swDeep = Stopwatch()..start();
    final dlEntries = _deepListFromMirror(m.deepListJson, songs, refIndex);
    perfLog('restoreMirror deepList',
        '${swDeep.elapsedMilliseconds}ms entries=${dlEntries.length}');
    final rawDeep = m.deepListJson;
    var mirrorCleared = false;
    if (rawDeep != null && rawDeep.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawDeep);
        // 只有合法的空数组才代表服务端明确清空；坏 JSON 不能用来清本机历史。
        if (decoded is List) mirrorCleared = decoded.isEmpty;
      } catch (_) {}
    }
    String? adoptedBaseJson;
    if (dlEntries.isNotEmpty || mirrorCleared) {
      _deepList =
          DeepListController(capacity: songs.length, entries: dlEntries);
      _deepList!.trimOldestTo(songs.length);
      _persistDeepList();
      _logDeepState('mirror.adopt',
          detail: 'mirrorSongs=${songs.length} cleared=$mirrorCleared '
              'uuid=${m.playlistUuid}');
      // base 只跟本机实际采用的深层列表对齐（空镜像=服务端明确清空）。
      // 直接取镜像原始条目（保留栈的重复与 local 的 device），只滤掉本机无法
      // 表示的——经 Song 重建会丢这两样。
      adoptedBaseJson =
          jsonEncode(_deepEntriesFromMirror(rawDeep, songs, refIndex));
    }
    final swResolve = Stopwatch()..start();
    if (prevBase != null && _sameSongRefs(songs, prevBase)) {
      _fusedBase = prevBase;
      perfLog('restoreMirror resolveLiveAll',
          'reused ${swResolve.elapsedMilliseconds}ms n=${songs.length}');
    } else {
      _fusedBase = _resolveLiveAll(songs);
      perfLog('restoreMirror resolveLiveAll',
          '${swResolve.elapsedMilliseconds}ms n=${songs.length}');
    }
    _queue = _fusedQueue(_fusedBase!);
    // 采用远端断点时当前曲应回到「历史尾」而不是基座里的同曲复本：深层列表是
    // 最近播放栈，队列形态为 深层 ‖ 基座续播段；落到基座副本会把深层历史和
    // 中间一段基座都当成「已过去」，下一首也会与领播端不一致。
    final adoptedSong = songs[start];
    final deepLen = _deepList?.length ?? 0;
    var adoptedIdx = deepLen > 0
        ? locateCurrentIndex(_queue, deepLen, adoptedSong, _same)
        : -1;
    if (adoptedIdx < 0) adoptedIdx = _fusedIndexOf(start, songs);
    _idx = adoptedIdx.clamp(0, _queue.length - 1);
    _current = _queue[_idx];
    // 采用远端断点为当前状态：基准=镜像比较时钟（最后操作时间，F4），
    // 并对刚 adopted 的状态做一次回推节流——跟随端不应以更新的 occurred_at
    // 把暂停位置写回服务端、反过来覆盖正在播放的领播端（25s 节流 + 装载后
    // 记录位置：无变化补写永不回推）。
    _breakpointBaselineAt = DateTime.tryParse(m.compareClock);
    final adopted = _current!;
    _lastBpKey = _bpKeyOf(adopted);
    _lastBpAtMs = DateTime.now().millisecondsSinceEpoch;
    // v2：采用远端 head/history 后推进本地版本；pending head 已由服务端
    // 裁决（接受或拒绝），这里都清掉，避免后续快照被旧 guard 永久挡住。
    if (m.headRev > 0 || m.historyRev > 0) {
      _breakpointV2 = true;
      _v2SessionId = m.headSession ?? _v2SessionId;
      _appliedHeadRev = m.headRev;
      _appliedHistoryRev = m.historyRev;
      _pendingHeadOpId = null;
      try {
        await idx.saveBreakpointSyncState(
          playlistUuid: m.playlistUuid,
          appliedHeadRev: m.headRev,
          appliedHistoryRev: m.historyRev,
          clearPending: true,
          sessionId: _v2SessionId,
          serverEpoch: _v2ServerEpoch,
        );
      } catch (_) {}
    }
    // 旧实现这里会 _play(play:false) 换源并停下旧音频；延迟装载分支不再
    // 经过 _play，必须显式压住旧音频，避免界面/通知栏已切新曲而声音还是旧曲。
    final oldPlayer = _player;
    if (oldPlayer != null && oldPlayer.playing) {
      _cancelFadeAndComplete();
      _fadingPause = false;
      try {
        await oldPlayer.pause();
      } catch (_) {}
    }
    // 乐观位置（同步前缀即设）：退到断点曲之后的首曲时为 0。
    final pos = (found >= 0 && start == found) ? m.positionMs : 0;
    // 本轮实播秒数随断点采用：同一首歌才回填，退到别的歌则从 0 开始。
    final roundSec = (found >= 0 && start == found) ? m.roundPlayedSec : 0;
    _seedRound(adopted, roundSec, _positionKeyOf(adopted));
    perfLog('restoreMirror adopt',
        'uuid=${m.playlistUuid} device=${m.deviceId} ref=${m.sourceRef} pos=${pos}ms round=${roundSec}s base=${m.compareClock} lastEvent=${m.lastEventAt} updated=${m.updatedAt} found=$found');
    _deferRestoreLoad(adopted, pos);
    // base 写库放在同步前缀（当前曲/乐观位置就绪）之后：启动恢复首帧不能被
    // 写隔离阻塞，否则会先闪占位再跳曲。base 仍只跟本机实际采用的列表对齐。
    if (adoptedBaseJson != null) {
      try {
        await idx.setBreakpointBaseDeepList(m.playlistUuid, adoptedBaseJson,
            historyRev: m.historyRev > 0 ? m.historyRev : null);
      } catch (_) {
        // base 是同步优化元数据，写失败不应阻断本次恢复；下一轮按全量/
        // 前缀重新收敛。
      }
    }
    _lastBpPosMs = pos;
    perfLog('restoreMirror deferred', 'pos=$pos round=${roundSec}s');
    await Future<void>.value();
    _curSource = _resolver?.call(adopted.sourceKey) ?? _curSource;
    notifyListeners();
    _syncSystemMedia();
    if (startup && _isDesktop && debugForceRestorePreload != false) {
      // 桌面启动：首帧后再预载，不阻塞 restoreFuture；镜像套用会等它收尾。
      _scheduleRestorePreload(adopted, pos);
    } else {
      await _preloadRestored(adopted, pos);
    }
    if (_same(_current ?? adopted, adopted)) {
      AppToast.show('已从其他设备继续播放（${_fmtMs(pos)}）', isError: false);
    }
    notifyListeners();
    _syncSystemMedia();
    perfLog('restoreMirror total',
        '${swAll.elapsedMilliseconds}ms uuid=${m.playlistUuid} pos=$pos');
    return true;
  }

  /// 镜像身份列表 → 本机可表示的深层条目（保持顺序）。
  ///
  /// [refIndex] 为 [_refIndexMap] 预建的 ref→下标映射：此前对每条深层条目都
  /// `indexWhere` 全量扫描且每次比较重建 WebDAV 变体集合，O(条目×歌曲) 的
  /// 同步热点（启动恢复 366 条 × 1262 首实测 14.8s 卡死 UI 的根因）。
  ///
  /// 歌单内匹配不到时再按协议 kind 在本机索引兜底解析（历史可能来自对端分支、
  /// 条目已删但曲库仍在、或外部点歌替换过末尾）。只按歌单过滤会让服务端 699
  /// 条到本机只剩 690 条，base 与 history_rev 对不上，下一次非追加合并会拿
  /// 错 base 把列表越拼越乱；本机完全无法表示的条目才跳过（记日志）。
  List<Song> _deepListFromMirror(
      String? deepListJson, List<Song> songs, Map<String, int> refIndex) {
    if (deepListJson == null || deepListJson.isEmpty) return const [];
    try {
      final raw = jsonDecode(deepListJson);
      if (raw is! List) return const [];
      final out = <Song>[];
      var dropped = 0;
      final droppedRefs = <({String? kind, String ref})>[];
      final hasLocal = _hasLocalSource();
      final myDevice = _cachedClientId;
      List<DirectSourceRow>? sources;
      for (final e in raw) {
        if (e is! Map) continue;
        final ref = e['source_ref'];
        if (ref is! String || ref.isEmpty) continue;
        final kind = e['source'];
        // local 条目按设备隔离：旧数据（无 device）丢弃；别机 local 保留占位
        // （长度/位置与同步端一致，但不可解析、不可播放）；本机 local 无源时
        // 丢弃，避免不可表示条目钉住本地历史长度。
        if (kind == kDeepLocalKind) {
          final device = e['device'];
          if (device is! String || device.isEmpty) {
            dropped++;
            perfLog('deep.dropDev', 'kind=local ref=$ref reason=无 device（旧数据）');
            continue;
          }
          if (myDevice == null) {
            dropped++;
            perfLog('deep.dropDev', 'kind=local ref=$ref reason=本机设备号未就绪');
            continue;
          }
          if (device != myDevice) {
            // 别机 local：保留占位，长度/位置与同步端一致；不解析、不可播放。
            out.add(foreignLocalPlaceholder(device: device, ref: ref));
            continue;
          }
          if (!hasLocal) {
            dropped++;
            perfLog('deep.dropDev', 'kind=local ref=$ref reason=本机无 local 源');
            continue;
          }
        }
        // 不去重：深层列表是「有界历史栈」，同一首歌的多次播放是合法记录
        // （DEVELOPER.md:1164）。这里只做 local 的设备归属过滤。
        final entryKey = deepEntryKey(<String, dynamic>{
          if (kind is String) 'source': kind,
          'source_ref': ref,
          if (e['device'] is String) 'device': e['device'],
        });
        if (entryKey == null) continue;
        final i = _refIndexOf(refIndex, ref);
        if (i >= 0) {
          out.add(songs[i]);
          continue;
        }
        sources ??= _index?.listSources() ?? const [];
        final ext = _resolveDeepRef(kind is String ? kind : null, ref, sources);
        if (ext != null) {
          out.add(ext);
        } else {
          dropped++;
          droppedRefs.add((kind: kind is String ? kind : null, ref: ref));
          // 逐条打印：定位「本地历史长度恒少几」时要知道丢的是谁——
          // 是已删的歌、还是本机未配置的源的歌，两者处置完全不同。
          perfLog('deep.drop', 'kind=${kind is String ? kind : '-'} ref=$ref');
        }
      }
      if (dropped > 0) {
        perfLog('restoreMirror deepUnmatched',
            'raw=${raw.length} entries=${out.length} dropped=$dropped');
        _noteUnresolvedDeepRefs(
            droppedRefs, sources ?? (_index?.listSources() ?? const []));
      }
      // 本机锚定歌单长度是本地轮次的容量；服务端取各设备最大值，可能更长，
      // 本机只保留最近 N 条（占位条也计入，保证队列位置与服务端接缝一致）。
      if (songs.isNotEmpty && out.length > songs.length) {
        return out.sublist(out.length - songs.length);
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// 快照里解析不到的深层条目：只把**本机确认已死**的登记为待上报。
  ///
  /// 解析不到有两种来源，处置必须区分：
  /// - 该 ref 所属协议的源在本机**已配置**，但曲库里查不到它（删了/扫描判
  ///   missing）→ 服务端历史里同样是死引用，登记后随下一次断点推送剪掉，
  ///   本地长度才能追上；
  /// - 该 ref 所属的源在本机**未配置**（同一播放源在不同设备可走不同路径，
  ///   本机只配了代理源等）→ 歌没删，只是本机表示不出来。**绝不能上报**，
  ///   否则会误删对端有效历史。
  void _noteUnresolvedDeepRefs(List<({String? kind, String ref})> dropped,
      List<DirectSourceRow> sources) {
    final idx = _index;
    final uuid = _syncPlaylistUuid;
    if (idx == null || uuid == null || dropped.isEmpty) return;
    final dead = <String>[];
    for (final d in dropped) {
      // 同协议（kind）在本机配置的源；kind 缺失时退化为全部已配源。
      final peers = sources
          .where((s) => s.enabled && (d.kind == null || s.kind == d.kind))
          .toList(growable: false);
      if (peers.isEmpty) continue; // 未配置的源：不是「已删」，不上报
      final alive = peers.any((s) => idx.songByRef(s.key, d.ref) != null);
      if (!alive) dead.add(d.ref);
    }
    if (dead.isEmpty) return;
    perfLog('deep.reap', 'uuid=$uuid n=${dead.length} refs=${dead.join(",")}');
    unawaited(idx.recordDeepRemovals([uuid], dead));
  }

  /// 镜像身份列表 → 本机可表示的**原始条目**（保持顺序与重复）。
  ///
  /// 与 [_deepListFromMirror] 同过滤口径（local 按设备归属、本机解析不到的丢），
  /// 但输出原始 `{source, source_ref[, device]}` 而非 Song：写 `breakpoint_sync_base`
  /// 时必须保留栈的重复与 local 的设备维度，经 Song 重建会丢这两样。
  List<DeepEntry> _deepEntriesFromMirror(
      String? deepListJson, List<Song> songs, Map<String, int> refIndex) {
    if (deepListJson == null || deepListJson.isEmpty) return const [];
    try {
      final raw = jsonDecode(deepListJson);
      if (raw is! List) return const [];
      final hasLocal = _hasLocalSource();
      final myDevice = _cachedClientId;
      List<DirectSourceRow>? sources;
      final out = <DeepEntry>[];
      for (final e in raw) {
        if (e is! Map) continue;
        final ref = e['source_ref'];
        if (ref is! String || ref.isEmpty) continue;
        final kind = e['source'];
        if (kind == kDeepLocalKind) {
          final device = e['device'];
          if (device is! String || device.isEmpty) continue;
          if (myDevice == null) continue;
          if (device != myDevice) {
            // 别机 local：base 保留原始条目（运行时是占位 Song，顺序一致）。
            out.add(<String, dynamic>{
              'source': kind,
              'source_ref': ref,
              'device': device,
            });
            continue;
          }
          if (!hasLocal) continue;
        }
        final entry = <String, dynamic>{
          if (kind is String) 'source': kind,
          'source_ref': ref,
          if (e['device'] is String) 'device': e['device'],
        };
        if (deepEntryKey(entry) == null) continue;
        final i = _refIndexOf(refIndex, ref);
        if (i >= 0) {
          out.add(entry);
          continue;
        }
        sources ??= _index?.listSources() ?? const [];
        final ext = _resolveDeepRef(kind is String ? kind : null, ref, sources);
        if (ext != null) out.add(entry);
      }
      // base 与本机实际采用的深层列表对齐（同 [_deepListFromMirror] 的容量裁剪）。
      if (songs.isNotEmpty && out.length > songs.length) {
        return out.sublist(out.length - songs.length);
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// 歌单外的深层条目兜底：按协议 kind 在各启用源里按 ref（含编码变体）找歌。
  Song? _resolveDeepRef(
      String? kind, String ref, List<DirectSourceRow> sources) {
    final idx = _index;
    if (idx == null) return null;
    try {
      for (final src in sources) {
        if (!src.enabled) continue;
        if (kind != null && kind.isNotEmpty && src.kind != kind) continue;
        final s = idx.songByRef(src.key, ref);
        if (s != null) return s;
      }
    } catch (_) {}
    return null;
  }

  /// ref→歌单位（含 WebDAV 编码变体）预建索引；配合 [_refIndexOf] 使用。
  static Map<String, int> _refIndexMap(List<Song> songs) {
    final map = <String, int>{};
    for (var i = 0; i < songs.length; i++) {
      for (final v in webdavRefVariants(songs[i].sourceRef)) {
        map.putIfAbsent(v, () => i);
      }
    }
    return map;
  }

  /// 在 [_refIndexMap] 索引中按 ref（含编码变体）取下标；未命中返回 -1。
  static int _refIndexOf(Map<String, int> refIndex, String ref) {
    final direct = refIndex[ref];
    if (direct != null) return direct;
    for (final v in webdavRefVariants(ref)) {
      final i = refIndex[v];
      if (i != null) return i;
    }
    return -1;
  }

  static String _fmtMs(int ms) => formatDurationMs(ms, empty: '00:00');

  void clearResumeState() {
    _clearRestorePosition();
    _index?.clearPlayState();
  }

  // ---------- 深层列表（隐藏历史栈，任意列表锚定上下文） ----------

  static bool _isPlaylistAnchor(String key) => key.startsWith('playlist:');

  /// 把当前歌单现场存进内存缓存（只存歌单锚定：其它锚定没有切换入口）。
  /// 深层历史不在这里存——它已按锚定键落 `deep_lists`，切回时从库读取，
  /// 这样歌单删歌/删源的库侧清理能自然生效。
  void _snapshotAnchorContext() {
    final key = _anchorKey;
    if (key == null || !_isPlaylistAnchor(key)) return;
    final cur = _current;
    if (cur == null || _queue.isEmpty) {
      _anchorContexts.remove(key);
      return;
    }
    Duration pos;
    try {
      pos = position;
    } catch (_) {
      pos = _lastKnownPos;
    }
    _anchorContexts[key] = _AnchorContext(
      current: cur,
      position: pos,
      nextUp: _nextUp,
      pendingNewRoundNext: _pendingNewRoundNext,
    );
  }

  /// 清掉某一个歌单锚定的内存现场中已失效的当前曲/预载槽。
  void _pruneAnchorContext(String key, bool Function(Song s) dead) {
    final c = _anchorContexts[key];
    if (c == null) return;
    if (dead(c.current)) {
      _anchorContexts.remove(key);
      return;
    }
    final nextDead = c.nextUp != null && dead(c.nextUp!);
    final pendingDead =
        c.pendingNewRoundNext != null && dead(c.pendingNewRoundNext!);
    if (nextDead || pendingDead) {
      _anchorContexts[key] = _AnchorContext(
        current: c.current,
        position: c.position,
        nextUp: nextDead ? null : c.nextUp,
        pendingNewRoundNext: pendingDead ? null : c.pendingNewRoundNext,
      );
    }
  }

  /// 硬删歌/删源：所有歌单现场里的死引用一起清（歌已不存在，任何上下文都别留）。
  void _pruneAllAnchorContexts(bool Function(Song s) dead) {
    for (final key in _anchorContexts.keys.toList()) {
      _pruneAnchorContext(key, dead);
    }
  }

  /// 非活动歌单删歌：直接改该锚定键的持久化深层历史（活动上下文走
  /// [_trackDeepList] 同源的内存/落库路径）。
  void _pruneDeepListForAnchor(String key, bool Function(Song s) dead) {
    final idx = _index;
    if (idx == null) return;
    final raw = idx.loadDeepList(key);
    if (raw == null || raw.isEmpty) return;
    List<Song> entries;
    try {
      entries = DeepListController.parseEntries(jsonDecode(raw));
    } catch (_) {
      return;
    }
    final before = entries.length;
    entries.removeWhere(dead);
    if (entries.length == before) return;
    if (entries.isEmpty) {
      idx.deleteDeepList(key);
    } else {
      idx.saveDeepList(key, jsonEncode([for (final s in entries) s.toJson()]));
    }
  }

  /// 「播放」切到另一个歌单：快照旧现场 → 恢复目标歌单的深层历史与现场。
  /// 目标没有本机现场时，若远端断点更新则套用（与打开歌单续播同口径）；
  /// 仍没有就按传入的 [index]（歌单页的模式起播下标）从目标歌单起播。
  Future<void> _switchAnchorAndPlay(
    String key,
    List<Song> resolved,
    int index,
    MusicSource? source, {
    String? playlistUuid,
    bool resumeFromBreakpoint = false,
  }) async {
    _snapshotAnchorContext();
    _peekedNext = null;
    final idx = _index;
    final cached = _anchorContexts.remove(key);
    // 深层历史以库为准：先把排队中的写落盘，再绑定目标歌单。
    if (idx != null) {
      try {
        await idx.flushWrites();
      } catch (_) {}
    }
    if (cached == null &&
        resumeFromBreakpoint &&
        playlistUuid != null &&
        idx != null) {
      final m = idx.breakpointMirrorOf(playlistUuid);
      if (m != null) {
        final local = idx.getPlayState();
        final localAt = (local != null && local.playlistUuid == playlistUuid)
            ? DateTime.tryParse(local.updatedAt)
            : null;
        final mAt = DateTime.tryParse(m.compareClock);
        if (mAt != null && (localAt == null || mAt.isAfter(localAt))) {
          if (await _restoreFromMirror(idx, m)) {
            // 镜像恢复是暂停态装载；「播放」按钮要求直接起播。
            await resumeFromNotifier();
            return;
          }
        }
      }
    }
    if (playlistUuid != null) _suppressAutoMirror.remove(playlistUuid);
    _syncPlaylistUuid = playlistUuid;
    _bindV2State(playlistUuid);
    _bindDeepList(key, listSize: resolved.length);
    _fusedBase = resolved;
    _nextUp = cached?.nextUp;
    _pendingNewRoundNext = cached?.pendingNewRoundNext;
    final savedCurrent = cached?.current;
    if (savedCurrent != null &&
        _nextUp != null &&
        _same(savedCurrent, _nextUp!)) {
      _nextUp = null;
    }
    if (savedCurrent != null &&
        _pendingNewRoundNext != null &&
        _same(savedCurrent, _pendingNewRoundNext!)) {
      _pendingNewRoundNext = null;
    }
    _queue = _fusedQueue(resolved);
    final start = index.clamp(0, resolved.length - 1);
    Song? target;
    var at = -1;
    if (savedCurrent != null) {
      at = locateCurrentIndex(
          _queue, _deepList?.length ?? 0, savedCurrent, _same);
      if (at >= 0) target = _queue[at];
    }
    var resumePos = Duration.zero;
    if (target != null) {
      final p = cached?.position ?? Duration.zero;
      if (p > Duration.zero) resumePos = p;
    } else {
      at = _fusedIndexOf(start, resolved);
      target = _queue[at.clamp(0, _queue.length - 1)];
    }
    _idx = at.clamp(0, _queue.length - 1);
    final chosen = target;
    _leaveFor(chosen);
    notifyListeners();
    await _play(
      chosen,
      source: source,
      fromPlaylist: false,
      manual: true,
      startAt: resumePos > Duration.zero ? resumePos : null,
    );
  }

  /// 绑定（或解绑）当前锚定列表的深层列表；同一锚定重复绑定仅更新容量。
  /// [listSize]：锚定列表当前歌曲总数（容量；>0 时更新）。
  /// [reset]：切换锚定（播放/重播）——清空深层历史后按空栈重建。
  void _bindDeepList(String? anchorKey,
      {int listSize = 0, bool reset = false}) {
    if (anchorKey == null) {
      // 解锚后 [_queue] 保留（其中已含「下一首播放」实际位置），暂存区必须清空：
      // 否则 [_nextUpOffset] 会退化成 0，推进时跳回队首。
      _nextUp = null;
      _pendingNewRoundNext = null;
      _deepList = null;
      _anchorKey = null;
      _fusedBase = null;
      return;
    }
    if (!reset && _deepList != null && _anchorKey == anchorKey) {
      if (listSize > 0) {
        _deepList!.capacity = listSize;
        _deepList!.trimOldestTo(listSize);
      }
      return;
    }
    _anchorKey = anchorKey;
    List<Song> entries = const [];
    if (!reset) {
      final raw = _index?.loadDeepList(anchorKey);
      if (raw != null && raw.isNotEmpty) {
        try {
          entries = DeepListController.parseEntries(jsonDecode(raw));
        } catch (_) {
          entries = const [];
        }
      }
    }
    _deepList = DeepListController(
        capacity: listSize > 0 ? listSize : entries.length, entries: entries);
    // 旧断点/深层历史里可能残留扫描后已 missing 的曲：恢复时一并过滤，
    // 避免下次重建融合队列时把死引用带回队列。
    if (entries.isNotEmpty) {
      final dead =
          _index?.unavailableKeys(entries) ?? const <(String, String)>{};
      if (dead.isNotEmpty) {
        _deepList!.removeIf((s) => dead.contains((s.sourceKey, s.sourceRef)));
        _persistDeepList();
      }
    }
    if (reset) _persistDeepList();
    _logDeepState('bind',
        detail: 'anchor=$anchorKey listSize=$listSize reset=$reset');
  }

  void _persistDeepList() {
    final idx = _index;
    final key = _anchorKey;
    final dl = _deepList;
    if (idx == null || key == null || dl == null) return;
    if (_controlSession != null) {
      perfLog('deep.session.persist.skip',
          'sid=${_controlSession!.sessionId} entries=${dl.length}');
      return;
    }
    idx.saveDeepList(key, jsonEncode(dl.toJson()));
  }

  /// 恢复断点后把当前曲补到深层末尾（不变量：当前曲恒为深层尾）。
  ///
  /// - 尾已是当前曲：不动；
  /// - 历史前面已有当前曲旧副本（复播留下的合法重复）：不重排历史（定位交给
  ///   [locateCurrentIndex] 的深层尾优先），避免破坏原顺序；
  /// - 当前曲不在历史里（落盘滞后/断点快照超前）：未满容量按播入口径追加，
  ///   已满容量替换末尾（保持长度语义，不清空整轮历史）并落库。
  /// 返回是否发生了改写。
  bool _alignDeepTailTo(Song s) {
    final dl = _deepList;
    if (dl == null || _anchorKey == null) return false;
    final t = dl.tail;
    if (t != null && _same(t, s)) return false;
    final entries = dl.entries;
    if (entries.any((e) => _same(e, s))) return false;
    if (dl.capacity > 0 && entries.length >= dl.capacity) {
      dl.replaceTail(s, same: _same);
    } else {
      dl.pushPlayed(s, same: _same);
    }
    _persistDeepList();
    perfLog(
        'deep.state align',
        'anchor=$_anchorKey entries=${dl.length} cap=${dl.capacity} '
            'song=${_refTail(s.sourceRef)}');
    return true;
  }

  /// 本机配对后的设备号（clientId）：深层列表里 local 条目的设备维度。
  ///
  /// 未配对返回 null——此时本机不参与同步，不产生断点推送，也就无需过滤。
  /// 复用 [attachApi] 注入的 ApiClient，不新增依赖。
  String? _cachedClientId;

  Future<String?> _currentClientId() async {
    final cached = _cachedClientId;
    if (cached != null) return cached;
    final api = _transcodeApi;
    if (api == null) return null;
    try {
      final v = await api.getClientId() as String?;
      if (v == null || v.isEmpty) return null;
      _cachedClientId = v;
      return v;
    } catch (_) {
      return null;
    }
  }

  /// 给 local 条目补当前设备的 `device`（base 从库里读时缺该字段）。
  List<DeepEntry> _withLocalDevice(List<DeepEntry> entries, String? device) {
    if (device == null) return entries;
    return [
      for (final e in entries)
        if (e['source'] == kDeepLocalKind && (e['device'] as String?) == null)
          <String, dynamic>{...e, 'device': device}
        else
          e,
    ];
  }

  /// Song → 断点深层身份条目。
  ///
  /// local 必须带设备维度：本机 local 用 [localDevice]（或缓存的 clientId），
  /// 别机 local 占位从合成 sourceKey `local@<device>` 解出。三向合并的
  /// device 分支与推送 deep_list 共用这一口径，避免 base/server/device 身份错位。
  Map<String, dynamic> _deepEntryOfSong(Song s, {String? localDevice}) {
    final device = s.source == kDeepLocalKind
        ? (foreignLocalDeviceOf(s) ?? localDevice ?? _cachedClientId)
        : null;
    return <String, dynamic>{
      'source': s.source,
      'source_ref': s.sourceRef,
      if (device != null) 'device': device,
    };
  }

  /// 本机是否有 local 源（深层里 local 条目能否被表示的前提）。
  bool _hasLocalSource() {
    final sources = _index?.listSources() ?? const <DirectSourceRow>[];
    return sources.any((s) => s.enabled && s.kind == kDeepLocalKind);
  }

  /// 深层列表状态埋点（排查「切歌在两首之间打转」）。
  ///
  /// 一次打齐长度/容量/融合队列下标/尾部与当前曲是否同首，用于区分三类成因：
  /// 历史被截断（entries 骤降）、容量未随歌单更新（cap 明显小于歌单曲数）、
  /// 深层尾与当前曲脱节（tailIsCur=false 时下一首从错误的基座位续播）。
  void _logDeepState(String op, {String? detail}) {
    final dl = _deepList;
    final tail = dl?.tail;
    final cur = _current;
    final sameTail = tail != null && cur != null && _same(tail, cur);
    perfLog(
        'deep.state',
        'op=$op entries=${dl?.length ?? -1} cap=${dl?.capacity ?? -1} '
            'queue=${_queue.length} idx=$_idx base=${_fusedBase?.length ?? -1} '
            'tail=${_refTail(tail?.sourceRef)} cur=${_refTail(cur?.sourceRef)} '
            'tailIsCur=$sameTail${detail == null ? '' : ' $detail'}');
  }

  /// ref 的文件名部分：日志可读性用，完整 ref 过长。
  static String _refTail(String? ref) {
    if (ref == null || ref.isEmpty) return '-';
    final i = ref.lastIndexOf('/');
    return i >= 0 && i + 1 < ref.length ? ref.substring(i + 1) : ref;
  }

  /// 播放成功后的深层列表维护：自动推进推入末尾，手动点播替换末尾。
  void _trackDeepList(Song s, {required bool push}) {
    final session = _controlSession;
    if (session != null) {
      final dl = session.entries;
      if (push) {
        dl.pushPlayed(s, same: _same);
      } else {
        dl.replaceTail(s, same: _same);
      }
      _logDeepState(push ? 'session.track.push' : 'session.track.replace',
          detail: 'sid=${session.sessionId} song=${_refTail(s.sourceRef)} '
              'playlist=${session.playlistUuid ?? '-'}');
      return;
    }
    final dl = _deepList;
    if (dl == null || _anchorKey == null) return;
    if (push) {
      dl.pushPlayed(s, same: _same);
    } else {
      dl.replaceTail(s, same: _same);
    }
    _persistDeepList();
    // 深层列表变化 → 重建融合队列（深层占前 N，基座第 N+1 位起接续）。
    _rebuildFusedQueue(target: _current);
    _logDeepState(push ? 'track.push' : 'track.replace',
        detail: 'song=${_refTail(s.sourceRef)} anchor=$_anchorKey');
  }

  /// 融合队列：队列 = 深层列表（前 N 位）+ 基座第 N+1 位起（后 M-N 位），
  /// 不按内容去重。锚定上下文（[_fusedBase] 非空）时启用；外部队列原样。
  /// 定位到 [target]（按身份）；找不到则退到深层末尾。返回是否命中目标。
  bool _rebuildFusedQueue({Song? target}) {
    if (_controlSession != null) return false;
    final base = _fusedBase;
    final dl = _deepList;
    if (base == null || dl == null) return false;
    _normalizePendingNewRound();
    final n = dl.length;
    // 「下一首播放」预载项已播完（推进到它之后自然出队并让基座补位），避免重复出现在融合队列里。
    if (_nextUp != null && _current != null && _same(_nextUp!, _current!)) {
      _nextUp = null;
    }
    // 预载必须有可替换的剩余歌单槽位（n < base.length）；没有槽位时撤掉预载，
    // 否则会拼出 M+1 条，破坏“队列长度=歌单长度”。
    if (_nextUp != null && n >= base.length) _nextUp = null;
    // 预载占掉基座第 n+1 首，故续播段从 n+1（或无预载时的 n）接续，总长守恒。
    final cut = n + (_nextUp != null ? 1 : 0);
    final rest = base.length > cut ? base.sublist(cut) : const <Song>[];
    _queue = [...dl.entries, if (_nextUp != null) _nextUp!, ...rest];
    final t = target ?? _current;
    // 定位优先深层尾：刚播完的歌恒为深层尾，旧复本在前时不再指回旧行。
    final i = t == null ? -1 : locateCurrentIndex(_queue, dl.length, t, _same);
    if (i >= 0) {
      _idx = i;
      _current = _queue[i];
      return true;
    }
    _idx = n > 0 ? n - 1 : 0;
    if (_queue.isNotEmpty) _current = _queue[_idx.clamp(0, _queue.length - 1)];
    if (_pendingNewRoundNext != null &&
        _current != null &&
        _same(_pendingNewRoundNext!, _current!)) {
      _pendingNewRoundNext = null;
    }
    return false;
  }

  /// 歌单/锚定列表删歌联动：深层列表移除该歌引用（始终同步删）；
  /// 若删的是当前曲，则播放下一首（被删曲在基座中的后一首，从头开始）——
  /// [deletedBaseIndex] 为被删曲在旧基座中的下标（歌单路径由调用方传入，
  /// 定位不到/删的是基座末尾时退回播新深层尾）。[anchorKey] 只作用于当前锚定上下文：
  /// 不匹配时直接返回（如「取消喜欢」用喜欢锚定调用，不该动别的锚定列表）。
  Future<void> onAnchorSongRemoved(String anchorKey, Song s,
      {int? newCount, int? deletedBaseIndex}) async {
    final dl = _deepList;
    if (_anchorKey != anchorKey || dl == null) return;
    // 歌单里删掉的这首若正排在「下一首播放」，一并撤掉。
    if (_nextUp != null && _same(_nextUp!, s)) _nextUp = null;
    if (_pendingNewRoundNext != null && _same(_pendingNewRoundNext!, s)) {
      _pendingNewRoundNext = null;
    }
    // 基座快照同步去掉死引用：删歌后旧基座里的残留不再参与续播拼接
    //（歌单路径基座已整体刷新，这里兜住喜欢/专辑等快照锚定）。
    _fusedBase?.removeWhere((e) => _same(e, s));
    if (newCount != null) {
      dl.capacity = newCount;
      dl.trimOldestTo(newCount);
    }
    final removedCurrent = _current != null && _same(_current!, s);
    dl.removeRef(s, same: _same);
    _persistDeepList();
    _rebuildFusedQueue(target: _current);
    if (!removedCurrent) {
      // 非当前曲也要让队列面板立即反映删除；播放器本身不打断。
      notifyListeners();
      _syncSystemMedia();
      return;
    }
    if (_queue.isEmpty) {
      await _clearStoppedState();
      return;
    }
    Song? target;
    final fresh = _fusedBase;
    if (deletedBaseIndex != null &&
        fresh != null &&
        deletedBaseIndex >= 0 &&
        deletedBaseIndex < fresh.length) {
      target = fresh[deletedBaseIndex];
    }
    target ??= dl.tail;
    // 删的是基座末尾/仅剩的历史尾已被清：退回融合队列当前位，避免停在
    // 已从队列移除的旧 _current 上。
    target ??= _queue[_idx.clamp(0, _queue.length - 1).toInt()];
    final resolved = target;
    final i = _queue.indexWhere((x) => _same(x, resolved));
    if (i >= 0) _idx = i;
    await _play(resolved, source: _curSource);
  }

  /// 单曲被硬删（任意上下文）：把该歌从当前队列/深层历史/融合基座里剔掉。
  ///
  /// 删歌不挑上下文（可以在源浏览页删掉当前歌单/喜欢里的歌），所以不像
  /// [onAnchorSongRemoved] 那样要求调用方指明锚定键：锚定上下文内直接复用其
  /// 容量与续播定位口径；未锚定则只在普通队列里剔除死引用。
  Future<void> onSongDeleted(Song s) async {
    _pruneAllAnchorContexts((e) => _same(e, s));
    final dl = _deepList;
    final base = _fusedBase;
    if (dl == null || _anchorKey == null || base == null) {
      // 未锚定：队列是外部队列，剔掉该死引用即可，不改深层/基座。
      if (_nextUp != null && _same(_nextUp!, s)) _nextUp = null;
      final removedCurrent = _current != null && _same(_current!, s);
      if (_queue.any((e) => _same(e, s))) _pruneQueueIf((e) => _same(e, s));
      if (!removedCurrent) return;
      if (_queue.isEmpty) {
        await _clearStoppedState();
        return;
      }
      final target = _queue[_idx.clamp(0, _queue.length - 1).toInt()];
      final i = _queue.indexWhere((x) => _same(x, target));
      if (i >= 0) _idx = i;
      await _play(_queue[_idx], autoAdvanceOnFailure: true);
      return;
    }
    // 锚定上下文：容量按「被删曲是否属于该锚定列表基座」收缩，
    // 续播定位交给 onAnchorSongRemoved（deletedBaseIndex 即基座里被删位）。
    var deletedBaseIndex = -1;
    for (var i = 0; i < base.length; i++) {
      if (_same(base[i], s)) {
        deletedBaseIndex = i;
        break;
      }
    }
    await onAnchorSongRemoved(_anchorKey!, s,
        newCount:
            deletedBaseIndex >= 0 ? (dl.capacity - 1).clamp(0, 1 << 30) : null,
        deletedBaseIndex: deletedBaseIndex >= 0 ? deletedBaseIndex : null);
  }

  /// 歌单批量删歌联动：一次刷新基座、一次重建融合队列。
  ///
  /// 与逐首走 [onAnchorSongRemoved] 的区别只在实现：先记住当前曲在**旧基座**
  /// 的下标，再统一移除；续播仍按“旧歌单顺序中当前曲之后的第一首存活曲”，
  /// 不因批量左移而错位。融合公式与深历史语义不变。
  Future<void> onPlaylistSongsRemoved(String playlistUuid, List<Song> songs,
      {int? newPlaylistCount}) async {
    final key = PlayerProvider.anchorForPlaylist(playlistUuid);
    final dl = _deepList;
    if (songs.isEmpty) return;
    bool dead(Song s) => songs.any((x) => _same(x, s));
    if (_anchorKey != key || dl == null) {
      // 非活动歌单：内存现场与持久化深层历史同步剔除，切回时不复活已删歌。
      _pruneAnchorContext(key, dead);
      _pruneDeepListForAnchor(key, dead);
      return;
    }
    // 统一对账回调与旧 UI 显式调用可能重复到达；已剔除完毕时幂等返回。
    final hasAny = (_fusedBase?.any(dead) ?? false) ||
        dl.entries.any(dead) ||
        _queue.any(dead);
    if (!hasAny) return;
    // 必须拷贝：后面会对 _fusedBase 原地 removeWhere，直接引用会让“旧歌单
    // 顺序”少掉被删曲、下标右移，续播定位错到后一首。
    final oldBase = _fusedBase == null ? null : List<Song>.of(_fusedBase!);
    final cur = _current;
    int? currentBaseIndex;
    if (cur != null && oldBase != null) {
      final i = oldBase.indexWhere((e) => _same(e, cur));
      if (i >= 0) currentBaseIndex = i;
    }
    final currentRemoved = cur != null && dead(cur);
    if (_nextUp != null && dead(_nextUp!)) _nextUp = null;
    if (_pendingNewRoundNext != null && dead(_pendingNewRoundNext!)) {
      _pendingNewRoundNext = null;
    }
    _fusedBase?.removeWhere(dead);
    for (final s in songs) {
      dl.removeRef(s, same: _same);
    }
    final idx = _index;
    final pid = idx?.playlistIdOfUuid(playlistUuid);
    if (idx != null && pid != null) {
      final fresh = _resolveLiveAll(idx.playlistSongs(pid));
      _fusedBase = fresh;
      // 歌单已空：深历史不再有合法来源，整栈清空，避免旧条目被融合回队列。
      if (fresh.isEmpty) {
        dl.clear();
        _pendingNewRoundNext = null;
      }
      dl.capacity = fresh.length;
      dl.trimOldestTo(fresh.length);
    } else if (newPlaylistCount != null) {
      dl.capacity = newPlaylistCount;
      dl.trimOldestTo(newPlaylistCount);
    }
    _persistDeepList();
    _rebuildFusedQueue(target: currentRemoved ? null : cur);
    if (!currentRemoved) {
      notifyListeners();
      _syncSystemMedia();
      return;
    }
    if (_queue.isEmpty) {
      await _clearStoppedState();
      return;
    }
    Song? target;
    if (currentBaseIndex != null && oldBase != null) {
      // 旧歌单顺序里当前曲之后的第一首存活曲（跳过本批一起删掉的）。
      for (var i = currentBaseIndex + 1; i < oldBase.length; i++) {
        final candidate = oldBase[i];
        if (!dead(candidate)) {
          target = candidate;
          break;
        }
      }
    }
    target ??= dl.tail;
    target ??= _queue[_idx.clamp(0, _queue.length - 1).toInt()];
    final resolved = target;
    final i = _queue.indexWhere((x) => _same(x, resolved));
    if (i >= 0) _idx = i;
    await _play(resolved, source: _curSource, autoAdvanceOnFailure: true);
  }

  /// 歌单内容变化统一对账：本地/同步新增、删除、排序后都由这里驱动播放器投影。
  /// 保持「队列 = 深层列表 + 剩余歌单」公式，仅刷新基座、修剪深层容量并按需重建。
  Future<void> reconcilePlaylist(String playlistUuid) async {
    final idx = _index;
    if (idx == null) return;
    final pid = idx.playlistIdOfUuid(playlistUuid);
    if (pid == null) {
      onPlaylistDeleted(playlistUuid);
      return;
    }
    final key = PlayerProvider.anchorForPlaylist(playlistUuid);
    final dl = _deepList;
    if (_anchorKey != key || dl == null) return;
    final fresh = _resolveLiveAll(idx.playlistSongs(pid));
    final oldBase = _fusedBase;
    final removed = <Song>[];
    if (oldBase != null) {
      for (final e in oldBase) {
        if (fresh.any((n) => _same(n, e))) continue;
        if (removed.any((r) => _same(r, e))) continue;
        removed.add(e);
      }
    }
    if (removed.isNotEmpty) {
      await onPlaylistSongsRemoved(playlistUuid, removed,
          newPlaylistCount: fresh.length);
      return;
    }
    _fusedBase = fresh;
    dl.capacity = fresh.length;
    if (fresh.isEmpty) dl.clear();
    dl.trimOldestTo(fresh.length);
    _persistDeepList();
    _rebuildFusedQueue(target: _current);
    notifyListeners();
    _syncSystemMedia();
  }

  /// 歌单删歌联动（单曲入口，转批量收口）。
  Future<void> onPlaylistSongRemoved(String playlistUuid, Song s,
          {int? newPlaylistCount}) =>
      onPlaylistSongsRemoved(playlistUuid, [s],
          newPlaylistCount: newPlaylistCount);

  /// 扫描判定某源若干曲 missing：按“删除”口径剔除运行时队列、深层历史、
  /// 融合基座与「下一首播放」槽。源本身仍在，故不作废 `source:<key>` 锚定。
  Future<void> onSongsMissing(String sourceKey, Set<String> refs) async {
    if (refs.isEmpty) return;
    bool dead(Song s) => s.sourceKey == sourceKey && refs.contains(s.sourceRef);
    final cur = _current;
    final currentRemoved = cur != null && dead(cur);
    // 拷贝旧基座：下面会原地 removeWhere，续播定位必须基于删除前的顺序。
    final oldBase = _fusedBase == null ? null : List<Song>.of(_fusedBase!);
    int? currentBaseIndex;
    if (cur != null && oldBase != null) {
      final i = oldBase.indexWhere((e) => _same(e, cur));
      if (i >= 0) currentBaseIndex = i;
    }
    if (_nextUp != null && dead(_nextUp!)) _nextUp = null;
    if (_pendingNewRoundNext != null && dead(_pendingNewRoundNext!)) {
      _pendingNewRoundNext = null;
    }
    final dl = _deepList;
    final dlChanged = dl?.removeIf(dead) ?? false;
    final base = _fusedBase;
    var baseChanged = false;
    if (base != null) {
      final before = base.length;
      base.removeWhere(dead);
      baseChanged = base.length != before;
      if (dl != null) {
        dl.capacity = base.length;
        dl.trimOldestTo(base.length);
      }
    }
    if (dl != null && base != null) {
      if (dlChanged || baseChanged) {
        _persistDeepList();
        _rebuildFusedQueue(target: currentRemoved ? null : cur);
      }
    } else {
      if (dlChanged) _persistDeepList();
      if (_queue.any(dead)) _pruneQueueIf(dead);
    }
    if (currentRemoved) {
      if (_queue.isEmpty) {
        await _clearStoppedState();
        return;
      }
      Song? target;
      if (currentBaseIndex != null && oldBase != null) {
        for (var i = currentBaseIndex + 1; i < oldBase.length; i++) {
          final candidate = oldBase[i];
          if (!dead(candidate)) {
            target = candidate;
            break;
          }
        }
      }
      target ??= dl?.tail;
      target ??= _queue[_idx.clamp(0, _queue.length - 1).toInt()];
      final resolved = target;
      final i = _queue.indexWhere((x) => _same(x, resolved));
      if (i >= 0) _idx = i;
      await _play(resolved, source: _curSource, autoAdvanceOnFailure: true);
      return;
    }
    if (dlChanged || baseChanged) {
      notifyListeners();
      _syncSystemMedia();
    }
  }

  /// 歌单被整体删除：解绑其深层列表与断点归属。
  /// 若正在播放/锚定该歌单，按确认方案停播并清空该歌单现场。
  void onPlaylistDeleted(String playlistUuid) {
    final key = PlayerProvider.anchorForPlaylist(playlistUuid);
    final active = _anchorKey == key;
    _anchorContexts.remove(key);
    if (active) {
      final wasPlaying = _queue.isNotEmpty || _current != null;
      _nextUp = null;
      _pendingNewRoundNext = null;
      _deepList = null;
      _anchorKey = null;
      _fusedBase = null;
      _queue = [];
      _idx = 0;
      _index?.deleteDeepList(key);
      if (wasPlaying) {
        _leaveFor(null);
        unawaited(_clearStoppedState());
      }
    }
    _suppressAutoMirror.remove(playlistUuid);
    if (_syncPlaylistUuid == playlistUuid) {
      _syncPlaylistUuid = null;
      _bindV2State(null);
    }
    notifyListeners();
  }

  /// 播放源被删除（本机删除与「其它设备同步删除」共用出口）。
  ///
  /// 源已不可播放：队列、融合基座、深层历史、「下一首播放」槽里属于该源的歌
  /// 一律移除——否则播到就抛「找不到该歌曲的播放源」，播放中断点快照还会把
  /// 死引用反复写回库。库侧同一事实由 `LocalIndex.deleteSource` 收口
  /// （play_state 队列 / deep_lists 历史），这里只负责运行时与 UI 的一致。
  ///
  /// 当前曲正是该源的歌时按「删当前曲」口径续播其后存活的歌（锚定上下文取基座
  /// 里被删位置上的第一首存活曲，同 [onAnchorSongRemoved]）；队列里已无存活曲
  /// 则收尾停止（同 [removeAt] 删光队列）。
  Future<void> onSourceRemoved(String sourceKey) async {
    bool dead(Song s) => s.sourceKey == sourceKey;
    _pruneAllAnchorContexts(dead);
    final cur = _current;
    final currentRemoved = cur != null && dead(cur);
    // 该源自身的浏览列表锚定随源消失（库里的锚定行已一并删除）。
    final anchorDead = _anchorKey == PlayerProvider.anchorForSource(sourceKey);
    final nextUpDead = _nextUp != null && dead(_nextUp!);
    if (nextUpDead) _nextUp = null;
    final pendingDead =
        _pendingNewRoundNext != null && dead(_pendingNewRoundNext!);
    if (pendingDead) _pendingNewRoundNext = null;
    final dl = _deepList;
    final dlChanged = dl != null && dl.removeIf(dead);
    final base = _fusedBase;
    int? deadBaseIndex;
    if (base != null) {
      for (var i = 0; i < base.length; i++) {
        if (dead(base[i])) {
          deadBaseIndex = i;
          break;
        }
      }
    }
    final baseChanged = deadBaseIndex != null;
    // 基座（锚定列表快照）里的死引用同步剔除：续播段与后续重建都按新基座算。
    if (baseChanged) base!.removeWhere(dead);
    final queueChanged = _queue.any(dead);

    if (anchorDead) {
      _deepList = null;
      _anchorKey = null;
      _fusedBase = null;
      _pruneQueueIf(dead);
    } else if (dl != null && base != null) {
      // 锚定上下文：队列是「深层 ‖ 预载槽 ‖ 基座续播段」的融合投影，整段重算。
      if (dlChanged || baseChanged || nextUpDead || pendingDead) {
        _persistDeepList();
        _rebuildFusedQueue(target: currentRemoved ? null : cur);
      }
    } else {
      if (dlChanged) _persistDeepList();
      if (queueChanged) _pruneQueueIf(dead);
    }

    if (currentRemoved) {
      if (_queue.isEmpty) {
        await _clearStoppedState();
        return;
      }
      // 续播目标：锚定上下文取基座里被删位置上的第一首存活曲（批量删整源时
      // 连续多首同时失效，这里天然落到源外的第一首）；否则退到当前下标。
      final resume = (!anchorDead &&
              base != null &&
              deadBaseIndex != null &&
              deadBaseIndex < base.length)
          ? base[deadBaseIndex]
          : null;
      final target = resume ?? _queue[_idx.clamp(0, _queue.length - 1).toInt()];
      final i = _queue.indexWhere((x) => _same(x, target));
      if (i >= 0) _idx = i;
      await _play(_queue[_idx], autoAdvanceOnFailure: true);
      return;
    }
    if (dlChanged || baseChanged || queueChanged || nextUpDead || anchorDead) {
      notifyListeners();
      _syncSystemMedia();
    }
  }

  /// 运行时队列去掉 [dead] 的歌（深层/基座由调用方先行处理）。
  /// 下标按「移除位在当前位置之前 → 左移一位」修正（同 [nextIndexAfterRemove]）。
  void _pruneQueueIf(bool Function(Song s) dead) {
    var idx = _idx;
    var removed = false;
    final kept = <Song>[];
    for (var i = 0; i < _queue.length; i++) {
      final s = _queue[i];
      if (dead(s)) {
        removed = true;
        if (i < idx) idx--;
        continue;
      }
      kept.add(s);
    }
    if (!removed) return;
    _queue = kept;
    _idx = _queue.isEmpty ? 0 : idx.clamp(0, _queue.length - 1).toInt();
  }

  /// 退出软件前清理：保存断点、停止并释放播放器（确保 mpv 等外部子进程退出）。
  Future<void> shutdown() async {
    _shuttingDown = true;
    final standbyAtShutdown = _standbySession;
    cancelPlaybackStages();
    _cancelBufferHandover(reason: 'shutdown');
    _stopNetworkFingerprintWatch();
    _bufferGuardTimer?.cancel();
    _bufferGuardTimer = null;
    _lyricPositionStream?.cancelBoundary();
    ++_playToken;
    // 中止在途恢复：否则 _verify/_probe 的轮询会在退出后继续跑。
    _recovery.abort();
    _disarmStallWatchdog();
    _clearWaiting();
    _playbackGuard?.dispose();
    _playbackGuard = null;
    // 清理路径：取消渐变 + 收口挂起的淡出 Future（不暂停）+ 复位意图位。
    _cancelFadeAndComplete();
    _fadingPause = false;
    _sleepTick?.cancel();
    // 先结清播放时长（含强制推送），再落库，保证最后一段不丢。
    try {
      await _playSecStop();
    } catch (_) {}
    final p = _player;
    // 延迟装载态没有真实播放器位置（idle=0）：用乐观断点落库，否则
    // 冷启动后未播放就退出会把断点清零。播放页进度条会构造播放器，故
    // 不能只在 p == null 分支兜底。
    //
    // 退出是最后一次落盘：位置相较上次入队确有前进时强制进 outbox（跳过
    // 25s 节流），否则最末一段进度要等下一个心跳才有机会上推。位置没变则
    // 维持普通补写——别把陈旧断点盖上 now 再推给服务端。
    //
    // 容差 1s：`_positionForPersist` 可能是播放器插值（关掉播放器后取的是
    // 最后已知位置），几毫秒的抖动不算「进度前进了」。
    final pos = _positionForPersist;
    final cur = _current;
    final bpChanged = cur != null &&
        (_bpKeyOf(cur) != _lastBpKey ||
            (pos.inMilliseconds - _lastBpPosMs).abs() > 1000 ||
            _roundPlayedSec != _lastBpRoundSec);
    await _saveState(pos,
        forceBreakpoint: bpChanged,
        intent: bpChanged ? 'pause' : null,
        src: 'shutdown');
    // 退出前等写隔离队列落库（否则最后断点/设置随进程一起消失）。
    try {
      await _index?.flushWrites();
    } catch (_) {}
    try {
      await _mediaProxyClient?.close();
    } catch (_) {}
    _mediaProxyClient = null;
    await TrafficStats.instance.flush(reason: 'shutdown');
    await _disposeSession(standbyAtShutdown);
    if (p == null) return;
    try {
      await p.stop();
    } catch (_) {}
    await _disposePlayer();
  }

  bool _same(Song a, Song b) =>
      a.sourceKey == b.sourceKey && a.sourceRef == b.sourceRef;

  @override
  void dispose() {
    if (!kIsWeb) WidgetsBinding.instance.removeObserver(this);
    _disposed = true;
    ++_playToken;
    cancelPlaybackStages();
    _cancelBufferHandover(reason: 'dispose');
    _stopNetworkFingerprintWatch();
    _cancelSyncSeekRecovery();
    _cancelPlayStartWatchdog();
    _bufferGuardTimer?.cancel();
    _bufferGuardTimer = null;
    // 先中止恢复，再撤看门狗：否则 _verify/_probe 的轮询会在释放后继续跑，
    // 下一次访问 player 会重新建实例（测试里表现为跨用例的状态泄漏）。
    _recovery.abort();
    _disarmStallWatchdog();
    _clearWaiting();
    _restoreResumeTarget = null;
    // 清理路径：取消渐变 + 收口挂起的淡出 Future（不暂停）+ 复位意图位。
    _cancelFadeAndComplete();
    _fadingPause = false;
    _sleepTick?.cancel();
    _bootGateTimer?.cancel();
    _bootGateTimer = null;
    _postStartMediaEpoch++;
    _postStartMediaTimer?.cancel();
    _postStartMediaTimer = null;
    _playbackGuard?.dispose();
    _playbackGuard = null;
    _lyricPositionStream?.dispose();
    _lyricPositionStream = null;
    unawaited(_disposeEqualizer());
    equalizerCapabilities.dispose();
    // 退出前把最后一段播放时长结清（与 _saveState 同样不等待）。
    unawaited(_playSecStop());
    final proxy = _mediaProxyClient;
    _mediaProxyClient = null;
    unawaited(proxy?.close());
    final active = _activeSession;
    _runtime.takeActive();
    if (active != null) {
      active.disposed = true;
      unawaited(_saveState(_positionForPersist, src: 'exit'));
      unawaited(_runtime.disposeAll());
    } else {
      unawaited(_runtime.disposeAll());
    }
    super.dispose();
  }
}

/// 绝对播放位置 → 转码接口 `start_sec`（秒，唯一换算入口）。
double transcodeStartSecForPosition(Duration absolutePosition) {
  if (absolutePosition.isNegative) return 0;
  return absolutePosition.inMilliseconds / 1000.0;
}

/// 转码 `start_sec`（秒）→ 会话对外偏移时长（唯一反向换算入口）。
Duration transcodeOffsetForStartSec(double startSec) {
  if (startSec <= 0) return Duration.zero;
  return Duration(milliseconds: (startSec * 1000).round());
}

/// 流内位置 → 对外绝对位置（直播转码叠加流起点偏移）。
Duration absolutePositionForStream(
  Duration streamPosition, {
  required bool liveTranscode,
  required double transcodeStartSec,
}) {
  if (!liveTranscode || transcodeStartSec <= 0) return streamPosition;
  return streamPosition + transcodeOffsetForStartSec(transcodeStartSec);
}

/// 路由的日志可读描述（排查首播卡在哪个候选/哪种格式）。
String _describePlaybackRoute(PlaybackRoute route, {String? debugLabel}) {
  switch (route.kind) {
    case PlaybackRouteKind.cached:
      return debugLabel ?? '缓存';
    case PlaybackRouteKind.transcode:
      final rate = route.bitrate > 0 ? '${route.bitrate}k' : 'lossless';
      return '转码(${route.format}/$rate loudnorm=${route.loudnorm} start_sec=${route.startSec})';
    case PlaybackRouteKind.direct:
      return '直连';
    case PlaybackRouteKind.mediaProxy:
      return 'MediaProxy';
    case PlaybackRouteKind.byteStream:
      return '字节流';
    case PlaybackRouteKind.unknown:
      return '未知';
  }
}

/// MediaProxy 候选执行结果：显式区分已装载 / 可回落下一候选 / 源永久不可用，
/// 不再用 bool 返回值 + 异常混表达。
class _MediaProxyRouteResult {
  const _MediaProxyRouteResult.loaded()
      : loaded = true,
        unavailableMessage = null;
  const _MediaProxyRouteResult.fallback()
      : loaded = false,
        unavailableMessage = null;
  const _MediaProxyRouteResult.unavailable(this.unavailableMessage)
      : loaded = false;

  final bool loaded;
  final String? unavailableMessage;
}

/// 单次路由规划所需的已解析上下文（缓存路径、转码参数、直连流等）。
/// 纯函数构建候选列表，不再在装载/备用预热/巡检里各自维护优先级。
class _PlaybackRoutePlanContext {
  const _PlaybackRoutePlanContext({
    required this.preferNetwork,
    required this.transcodeOn,
    required this.skipTranscode,
    required this.allowMediaProxy,
    required this.userCachedPath,
    required this.variantCachePath,
    required this.fallbackCachedPath,
    required this.proxyOrigin,
    required this.directStream,
    required this.transcodeBitrate,
    required this.transcodeFormat,
    required this.transcodeLoudnorm,
    required this.transcodeStartSec,
    this.standbyOnly = false,
  });

  final bool preferNetwork;
  final bool transcodeOn;
  final bool skipTranscode;
  final bool allowMediaProxy;
  final String? userCachedPath;
  final String? variantCachePath;
  final String? fallbackCachedPath;
  final String? proxyOrigin;
  final DirectStream? directStream;
  final int transcodeBitrate;
  final String transcodeFormat;
  final String transcodeLoudnorm;
  final double transcodeStartSec;

  /// 备用预热只接受能被独立 AudioPlayer 配置的路由（缓存/直连/转码），
  /// 不包含 MediaProxy/自建字节流的共享代理资源。
  final bool standbyOnly;
}

class _PlaybackRouteCandidate {
  const _PlaybackRouteCandidate(
    this.route, {
    this.seekOnApply = false,
    this.debugLabel,
  });

  final PlaybackRoute route;

  /// 命中转码变体缓存时沿用旧行为：装载即按保位置目标 seek。
  final bool seekOnApply;
  final String? debugLabel;
}

class _PlaybackRoutePlan {
  const _PlaybackRoutePlan(this.candidates, {required this.transcodeOn});

  final List<_PlaybackRouteCandidate> candidates;
  final bool transcodeOn;
}

/// 统一路由优先级（纯函数）：
/// 用户缓存 → 转码变体缓存 → 转码流 → 预载原文件缓存 → 直连 URL →
/// MediaProxy → 自建字节流。装载、备用预热都只消费这一份顺序。
List<_PlaybackRouteCandidate> _buildPlaybackRouteCandidates(
    _PlaybackRoutePlanContext c) {
  final out = <_PlaybackRouteCandidate>[];
  if (!c.preferNetwork && c.userCachedPath != null) {
    out.add(_PlaybackRouteCandidate(
      PlaybackRoute.cached(c.userCachedPath!),
      debugLabel: '用户缓存',
    ));
  }
  if (!c.preferNetwork &&
      c.transcodeOn &&
      !c.skipTranscode &&
      c.variantCachePath != null) {
    out.add(_PlaybackRouteCandidate(
      PlaybackRoute.cached(c.variantCachePath!),
      seekOnApply: true,
      debugLabel: '转码变体缓存',
    ));
  }
  if (!c.skipTranscode && c.transcodeOn && c.proxyOrigin != null) {
    out.add(_PlaybackRouteCandidate(PlaybackRoute.transcode(
      c.proxyOrigin!,
      bitrate: c.transcodeBitrate,
      format: c.transcodeFormat,
      loudnorm: c.transcodeLoudnorm,
      startSec: c.transcodeStartSec,
    )));
  }
  if (!c.preferNetwork &&
      c.fallbackCachedPath != null &&
      c.fallbackCachedPath != c.userCachedPath) {
    out.add(_PlaybackRouteCandidate(
      PlaybackRoute.cached(c.fallbackCachedPath!),
      debugLabel: '预载原文件缓存',
    ));
  }
  final direct = c.directStream;
  if (direct != null) {
    out.add(_PlaybackRouteCandidate(PlaybackRoute.direct(
      direct.url,
      headers: direct.headers,
    )));
  } else if (!c.standbyOnly) {
    if (c.allowMediaProxy) {
      out.add(const _PlaybackRouteCandidate(
          PlaybackRoute.mediaProxy('mediaProxy')));
    }
    out.add(
        const _PlaybackRouteCandidate(PlaybackRoute.byteStream('byteStream')));
  }
  return out;
}

/// 轻量位置推进/停滞计时器：只记录最近一次位置推进时间与位置，
/// 由调用方决定观察信号（单路原生位置或缓冲+原生双路）和超时阈值。
class _PositionStallDetector {
  Duration _lastPosition = Duration.zero;
  DateTime? _lastProgressAt;

  Duration get lastPosition => _lastPosition;
  DateTime? get lastProgressAt => _lastProgressAt;
  bool get hasProgress => _lastProgressAt != null;

  void mark(Duration position, DateTime now) {
    _lastPosition = position;
    _lastProgressAt = now;
  }

  bool observe(Duration position, DateTime now) {
    if (_lastProgressAt == null || position > _lastPosition) {
      mark(position, now);
      return true;
    }
    return false;
  }

  bool isStalled(DateTime now, Duration timeout) {
    final at = _lastProgressAt;
    return at != null && now.difference(at) >= timeout;
  }

  void reset() {
    _lastPosition = Duration.zero;
    _lastProgressAt = null;
  }
}

/// 缓冲保护过渡态的唯一状态与时间预算：
/// - `lastProgressAt/lastProgressPos` 供停滞短检测；
/// - `deferredError + confirmDeadline` 供网络类错误短确认；
/// 两者由同一个定时 tick 驱动，避免两套计时器互相打架。
class _BufferProtectionState {
  bool active = false;
  bool routeAvailable = false;
  Object? deferredError;
  Duration deferredErrorAnchor = Duration.zero;
  DateTime? confirmDeadline;
  bool errorConfirmed = false;
  final _PositionStallDetector _progress = _PositionStallDetector();

  Duration get lastProgressPos => _progress.lastPosition;
  DateTime? get lastProgressAt => _progress.lastProgressAt;

  void activate({
    required Duration position,
    required DateTime now,
    bool routeAvailable = false,
  }) {
    if (!active) {
      deferredError = null;
      deferredErrorAnchor = Duration.zero;
      confirmDeadline = null;
      errorConfirmed = false;
    }
    this.routeAvailable = routeAvailable;
    active = true;
    _progress.mark(position, now);
  }

  void deferError(
    Object error, {
    required Duration position,
    required DateTime now,
  }) {
    active = true;
    deferredError = error;
    deferredErrorAnchor = position;
    confirmDeadline = now.add(PlayerProvider.bufferErrorConfirmWindow);
    errorConfirmed = false;
    _progress.mark(position, now);
  }

  void markProgress(
    Duration position,
    DateTime now, {
    bool? active,
  }) {
    if (active != null) this.active = active;
    _progress.mark(position, now);
  }

  bool observeProgress(Duration position, DateTime now) {
    if (!active) return false;
    if (!_progress.observe(position, now)) return false;
    if (deferredError != null &&
        !errorConfirmed &&
        position > deferredErrorAnchor + const Duration(milliseconds: 100)) {
      errorConfirmed = true;
      confirmDeadline = null;
    }
    return true;
  }

  String? expiryReason(DateTime now) {
    if (!active) return null;
    final deadline = confirmDeadline;
    if (deferredError != null &&
        !errorConfirmed &&
        deadline != null &&
        !now.isBefore(deadline)) {
      return 'errorUnconfirmed';
    }
    if (_progress.isStalled(now, PlayerProvider.bufferStallWindow)) {
      return 'positionStalled';
    }
    return null;
  }

  void clear() {
    active = false;
    routeAvailable = false;
    deferredError = null;
    deferredErrorAnchor = Duration.zero;
    confirmDeadline = null;
    errorConfirmed = false;
    _progress.reset();
  }
}

/// 异步回调守卫：跨 await 后统一校验播放令牌 / 会话代次 / 备用会话 /
/// 交接代次 / 当前曲，防止用户切歌、暂停、seek 或新一轮保护后写回脏状态。
class _PlaybackAsyncGuard {
  const _PlaybackAsyncGuard({
    required this.playToken,
    required this.handoverOpId,
    required this.activeGeneration,
    required this.standbyGeneration,
    required this.standbyIdentity,
    required this.songKey,
  });

  final int playToken;
  final int handoverOpId;
  final int? activeGeneration;
  final int? standbyGeneration;
  final PlaybackSession? standbyIdentity;
  final String? songKey;

  bool isCurrent(PlayerProvider p) {
    if (p._disposed || p._shuttingDown) return false;
    if (p._playToken != playToken) return false;
    if (p._handoverOpId != handoverOpId) return false;
    if (p._activeSession?.generation != activeGeneration) return false;
    if (p._standbySession?.generation != standbyGeneration ||
        !identical(p._standbySession, standbyIdentity)) {
      return false;
    }
    if (songKey != null) {
      final cur = p._current;
      if (cur == null || PlayerProvider._positionKeyOf(cur) != songKey) {
        return false;
      }
    }
    return true;
  }
}

/// 一个歌单锚定的本机现场：切走时快照，切回时恢复。
/// 深层历史不在此列（见 [PlayerProvider._snapshotAnchorContext]）。
class _ControlPlaybackSession {
  final String sessionId;
  final String? playlistUuid;
  final String? anchorKey;
  final List<Song> baseEntries;
  final int baseCapacity;
  final DeepListController entries;
  final String? previousAnchorKey;
  final String? previousSyncPlaylistUuid;
  final List<Song> previousDeepEntries;
  final int previousDeepCapacity;
  final List<Song>? previousFusedBase;
  final List<Song> previousQueue;
  final int previousIndex;
  final Song? previousCurrent;
  final int previousPositionMs;
  final bool previousPlaying;

  _ControlPlaybackSession({
    required this.sessionId,
    required this.playlistUuid,
    required this.anchorKey,
    required this.baseEntries,
    required this.baseCapacity,
    required this.entries,
    required this.previousAnchorKey,
    required this.previousSyncPlaylistUuid,
    required this.previousDeepEntries,
    required this.previousDeepCapacity,
    required this.previousFusedBase,
    required this.previousQueue,
    required this.previousIndex,
    required this.previousCurrent,
    required this.previousPositionMs,
    required this.previousPlaying,
  });
}

class _AnchorContext {
  final Song current;
  final Duration position;
  final Song? nextUp;
  final Song? pendingNewRoundNext;

  const _AnchorContext({
    required this.current,
    required this.position,
    this.nextUp,
    this.pendingNewRoundNext,
  });
}

/// 把 [PlayerProvider] 的内部能力暴露给 [RecoveryCoordinator]。
///
/// 刻意只做转发、不含决策：协调器负责「何时做哪一步」，这里负责「怎么做」。
class _RecoveryBridge implements RecoveryHost {
  _RecoveryBridge(this._p);

  final PlayerProvider _p;

  @override
  bool get isPlaying => _p.player.playing;

  @override
  Future<bool> nudge() => _p._nudgePlay();

  @override
  Future<bool> seekAndConfirm(Duration at, Duration deadline) =>
      _p._seekAndConfirm(at, deadline);

  @override
  Future<bool> reopen(Duration at, {required bool forceRecreate}) =>
      _p._reopenAt(at, forceRecreate: forceRecreate);
}

/// 本地缓存兜底结果：显式区分是否进入缓存态及未进入原因。
class _CacheFallbackResult {
  const _CacheFallbackResult.entered()
      : entered = true,
        failureReason = null;
  const _CacheFallbackResult.skipped(this.failureReason) : entered = false;

  final bool entered;
  final String? failureReason;
}

/// 等待态：网络不可达时停在原位置等恢复（无缓存），或正在用本地缓存兜底。
class _WaitingState {
  _WaitingState({
    required this.song,
    required this.position,
    required this.reason,
    this.cachePlaying = false,
    this.allowSkip = false,
  });

  final Song song;
  Duration position;
  final String reason;

  /// 正在播本地缓存（降级态）：不曲中切回，下次装载再试网络。
  final bool cachePlaying;

  /// 恢复失败后是否允许自动跳下一首（手动点播为 false）。
  final bool allowSkip;
}
