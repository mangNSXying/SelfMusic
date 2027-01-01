import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/painting.dart' show PaintingBinding;
import 'package:flutter/widgets.dart' show WidgetsBinding;
import 'package:path/path.dart' as p;

import '../data/sources/music_source.dart';
import '../data/sources/transcode_variant.dart';
import '../data/sources/meta_enrich.dart';
import '../data/sources/scan_worker.dart';
import '../data/sources/webdav_direct_source.dart';
import '../data/sources/local_direct_source.dart';
import '../data/sources/local_file_direct_source.dart';
import '../data/sources/sftp_direct_source.dart';
import '../data/sources/smb_direct_source.dart';
import '../data/local/local_index.dart';
import '../data/local/sync_event_types.dart';
import '../data/local/app_settings.dart';
import '../data/local/cache_manager.dart';
import '../data/local/song_weight_store.dart';
import '../data/local/playlist_store.dart';
import '../models/song.dart';
import '../services/api_client.dart';
import '../services/artist_resolver.dart';
import '../services/origin_envelope.dart';
import '../services/secret_store.dart';
import '../services/traffic_stats.dart';
import '../services/online_meta/online_meta_service.dart';
import '../services/tag_embed_service.dart';
import '../utils/backoff.dart';
import '../utils/cover_thumb.dart';
import '../utils/chunked_scheduler.dart';
import '../utils/network_info.dart';
import '../utils/zh_variant.dart';
import '../utils/source_folders.dart';
import '../utils/song_key.dart';
import '../utils/source_ref.dart';
import '../utils/perf_log.dart';
import '../utils/main_thread_probe.dart';
import '../utils/interaction_gate.dart';
import '../utils/lrc_parser.dart';
import '../utils/thumb_gen_stats.dart';
import '../platform/harmonyos/ohos_bootstrap.dart' show isOhos;
import '../platform/harmonyos/ohos_platform_bridge.dart';
import 'direct_task_queue.dart';

/// 缩略图回填的批间让出间隔：线程下沉后原逐张固定间隔（ohos 50ms）已**放宽为 0**
/// ——节奏改由有界并发（[DirectSourceManager.thumbBackfillMaxInflight]）控制，
/// 不再逐张串行顿挫（R-5 / US2）。其余平台原即为 0，行为不变（R-9）。
const Duration _thumbBackfillGap = Duration.zero;

/// 备用源「WiFi时」网络探测（测试可注入）；默认 Wi-Fi 与有线均算满足，
/// 探测失败返回 false → 跳过备份。
@visibleForTesting
Future<bool> Function() fallbackBackupWifiProbe =
    () => NetworkInfo.isUnmetered(onUnknown: false);

/// 备用源代理头映射为服务端备份作业的目标头（X-Origin-* → X-Target-*）。
@visibleForTesting
Map<String, String> backupTargetHeaders(Map<String, String> headers) {
  const rename = {
    'X-Origin-Auth': 'X-Target-Auth',
    'X-Origin-Ssh': 'X-Target-Ssh',
    'X-Origin-Smb': 'X-Target-Smb',
  };
  return {
    for (final e in headers.entries) (rename[e.key] ?? e.key): e.value,
  };
}

/// 交互期错峰等待步长（R-5 / T011）：交互进行中暂停推进「下一批」，交互结束
/// 立即续跑（幂等、最终一致，只是错开动画窗口）。
const Duration _interactionWaitStep = Duration(milliseconds: 120);

/// 回填默认并发上限 / 批大小（可配；R-4）。仅 ohos 启用多并发，其余平台保持
/// 串行（maxInflight=1），确保非 ohos 行为零回退（R-9）。
const int _thumbBackfillDefaultMaxInflight = 2;
const int _thumbBackfillDefaultBatchSize = 16;

/// 后台补读「整批提交」的分片大小（spec/ohos-meta-enrich-native R-2 / FR-001）：
/// 逐首提交任务（游标推进 + 入队）虽轻，但整批 100 首的同步遍历仍可能形成长块；
/// 用 [runChunked] 每 [kEnrichSubmitChunk] 首让出一次事件循环，保证单次同步块 ≪ 50ms。
const int kEnrichSubmitChunk = 16;

/// 默认让出实现（可注入以便确定性测试）。
Future<void> _defaultThumbSleep(Duration d) => Future<void>.delayed(d);

/// 有界并发 + 批驱动的封面缩略图回填调度（R-4 / R-5，T010 / T011）。
///
/// - **去重**：同一 [covers] 路径只处理一次（保留首次出现的顺序）；
/// - **有界并发**：同一批内至多 [maxInflight] 个 [generate] 在飞（交互期收紧为 1）；
/// - **批驱动**：每批 [batchSize] 个跑完再取下一批，避免一次性倾泻任务/结果回主线程；
/// - **交互错峰**：每批开始前等待交互结束（[interactionWaitStep] 步长，幂等、最终
///   一致），交互期并发收紧为 1，结束后自动恢复；
/// - 返回「成功把展示路径切到缩略图」的数量。
///
/// [sleep] 可注入以便确定性测试（默认 `Future.delayed`）。
Future<int> runThumbBackfill({
  required List<String> covers,
  required Future<bool> Function(String cover) generate,
  required bool Function() isInteracting,
  int maxInflight = _thumbBackfillDefaultMaxInflight,
  int batchSize = _thumbBackfillDefaultBatchSize,
  Duration gap = _thumbBackfillGap,
  Duration interactionWaitStep = _interactionWaitStep,
  Future<void> Function(Duration) sleep = _defaultThumbSleep,
}) async {
  // 同目标去重：保留首次出现的顺序。
  final seen = <String>{};
  final queue = <String>[];
  for (final c in covers) {
    if (seen.add(c)) queue.add(c);
  }
  if (queue.isEmpty) return 0;
  final limit = maxInflight < 1 ? 1 : maxInflight;
  final batch = batchSize < 1 ? 1 : batchSize;
  var made = 0;
  var cursor = 0;
  while (cursor < queue.length) {
    // 交互期错峰：等交互结束再推进下一批（期间不派发新任务）。
    while (isInteracting()) {
      await sleep(interactionWaitStep);
    }
    final end = (cursor + batch < queue.length) ? cursor + batch : queue.length;
    final inflight = <Future<bool>>[];
    for (var i = cursor; i < end; i++) {
      final activeLimit = isInteracting() ? 1 : limit;
      while (inflight.length >= activeLimit) {
        if (await inflight.removeAt(0)) made++;
      }
      inflight.add(generate(queue[i]));
    }
    for (final f in inflight) {
      if (await f) made++;
    }
    cursor = end;
    if (gap > Duration.zero && cursor < queue.length) {
      await sleep(gap);
    }
  }
  return made;
}

/// 直连源管理（阶段 3 / 阶段 4 接收器）。
///
/// - 持有 [LocalIndex]（本地事实源）。
/// - 管理已配置的直连源（WebDAV / 本地 / SFTP / SMB 完整实现）。
/// - 所有源默认激活，歌曲经 [allSongs] 合并进全局图库。
/// - 提供 添加/删除/扫描/检索/收藏/缓存 等操作，并驱动 UI 刷新。
class DirectSourceManager extends ChangeNotifier {
  final LocalIndex index = LocalIndex();
  final List<MusicSource> _sources = [];

  /// 备用源实例缓存：`lineCandidates` 每次播放都会调用，旧实现每次新建实例，
  /// SFTP 走 worker 后会按播放次数泄漏 isolate/SSH 会话。[_fallbackSignature]
  /// 用持久化配置 + 内存密钥表身份做失效判定；实例无读流时 worker 侧还会空闲
  /// 自收，配置变更后即使缓存旧实例也不再累积。
  final Map<String, List<MusicSource>> _fallbackCache = {};
  final Map<String, String> _fallbackSignature = {};

  /// 直连补读的串行优先级队列（当前曲元数据 → 下一首音频 → 下一首元数据 → 全库）。
  final DirectTaskQueue tasks = DirectTaskQueue();
  bool _ready = false;
  bool scanning = false;
  String? error;

  late AppSettings settings;
  late CacheManager cache;
  SongWeightStore? _weight;
  SongWeightStore get weight => _weight!;
  set weight(SongWeightStore v) => _weight = v;

  /// 未初始化时返回 null（如仅测试设置页的轻量场景，供信息栏等只读访问）。
  SongWeightStore? get weightOrNull => _weight;
  late PlaylistStore playlists;

  /// 歌手身份解析服务（歌手处理.txt）：扫描/补读后经 [_reconcileArtists] 唤醒。
  ArtistResolver? artistResolver;
  void attachArtistResolver(ArtistResolver r) => artistResolver = r;

  /// 交互门控（R-2）：由 main 注入。未注入时为 null，通知行为与改动前一致。
  InteractionGate? _interactionGate;
  void attachInteractionGate(InteractionGate gate) => _interactionGate = gate;

  /// 回填并发上限（可配；R-4/US2）。仅 ohos 生效多并发，非 ohos 回填固定串行。
  int thumbBackfillMaxInflight = _thumbBackfillDefaultMaxInflight;

  /// 回填批大小（可配；R-4/US2）。
  int thumbBackfillBatchSize = _thumbBackfillDefaultBatchSize;

  /// 通知出口：交互期（滚动/过渡/浮层/队列）把高频数据通知去重聚合，
  /// 交互结束补投一次（最终一致），避免数据通知在动画帧内造成整屏行级重建。
  ///
  /// 直接调用 [super.notifyListeners]（而非 [notifyListeners]）用于补投，
  /// 避免递归进门控。
  @override
  void notifyListeners() {
    final gate = _interactionGate;
    if (gate != null && gate.isInteracting) {
      gate.scheduleNotify(_emit);
      return;
    }
    _emit();
  }

  void _emit() => super.notifyListeners();

  /// 扫描/元数据回填变更后：校准歌手身份映射并唤醒后台解析（幂等、静默）。
  /// 映射写完才自增 [artistsVersion]：歌手页计数改由身份映射驱动，提前通知会
  /// 让列表先按旧映射算一遍数（详情页读实时数据，两处对不上）。
  void _reconcileArtists() {
    unawaited(index.reconcileArtists().then((_) {
      _artistsVersion++;
      notifyListeners();
      artistResolver?.wake();
    }));
  }

  ApiClient? _api;

  /// 敏感凭据统一存储（WebDAV 密码 / 配对密钥，问题.md B1/B2 收敛）。
  SecretStore secrets = SecretStore();

  /// 源凭据 v2 信封：能力/配对密钥/设备身份均运行时读取，源实例共享同一份。
  late final OriginEnvelope originEnvelope = OriginEnvelope(
    pairingToken: () => secrets.pairingKey(),
    clientId: () async => await _api?.getClientId(),
    serverMeta: () async => await _api?.fetchServerMeta(),
    baseUrl: () => _api?.dio.options.baseUrl ?? '',
    allowInsecureHttp: () => settings.allowInsecureHttp,
  );

  /// 各源 WebDAV 密码的内存镜像（编辑预填 / 源重建用；持久化在 [SecretStore]）。
  final Map<String, String> _webdavPwds = {};

  /// 各源 SFTP 三件套的内存镜像（密码/私钥文本/passphrase；持久化在 [SecretStore]）。
  final Map<String, _SftpSecrets> _sftpSecrets = {};

  /// 各源 SMB 密码的内存镜像（持久化在 [SecretStore]；用户名与密码双空即匿名）。
  final Map<String, String> _smbPwds = {};

  /// 备用源凭据内存镜像（key → slot → 凭据；持久化在 SecretStore `#fb*` 槽位）。
  final Map<String, Map<int, String>> _webdavFbPwds = {};
  final Map<String, Map<int, _SftpSecrets>> _sftpFbSecrets = {};
  final Map<String, Map<int, String>> _smbFbPwds = {};

  int _favoriteVersion = 0;

  /// 收藏列表版本号：全局收藏面板监听该值刷新（避免全量 rebuild）。
  int get favoriteVersion => _favoriteVersion;

  /// 歌曲元数据版本号：扫描/补读/编辑后自增，[LibraryProvider] 监听它就地重建。
  int _metaVersion = 0;
  int get metaVersion => _metaVersion;

  /// 歌手身份映射版本号：reconcile（扫描/补读/编辑后重建歌曲↔身份映射）写完自增，
  /// [LibraryProvider] 监听它只重算歌手列表（不动歌曲列表）。
  int _artistsVersion = 0;
  int get artistsVersion => _artistsVersion;

  /// 「忽略音频（时长/大小）」等会影响列表内容的设置变更版本号：列表类 UI
  /// 监听它重查（改进.txt 功能6：设置变更后已入库歌曲也按新规则过滤）。
  int _settingsVersion = 0;
  int get settingsVersion => _settingsVersion;

  /// 播放源配置版本号：增删改源后自增，供分组缓存（文件夹/前缀解析）失效重算。
  int _sourcesRevision = 0;
  int get sourcesRevision => _sourcesRevision;

  /// 播放源被删除的统一出口（本机删除与「其它设备同步删除」共用）：
  /// 播放器据此清掉队列/深层历史里属于该源的死引用（见
  /// [PlayerProvider.onSourceRemoved]）。main 装配期注入；未注入（单测/无播放器）
  /// 时静默跳过。
  Future<void> Function(String key)? onSourceRemoved;

  /// 扫描发现某些歌曲从源上消失（missing）后的统一出口：播放器剔除运行时
  /// 队列/深层历史里的死引用；库侧 play_state/deep_lists 由
  /// [LocalIndex.pruneUnavailable] 清理。main 装配期注入；未注入时只清库。
  Future<void> Function(String sourceKey, Set<String> refs)? onSongsMissing;

  /// 单曲硬删后受影响的歌单 uuid（[deleteSong] 触发）：UI 据此增量刷新歌单计数。
  /// main 装配期注入；未注入（单测/无歌单 UI）时静默跳过。
  void Function(Set<String> playlistUuids)? onPlaylistsChanged;

  /// 上次与库对账时存在的源 key（**含未启用的行**）。
  ///
  /// 识别「其它设备同步删除」只能靠它：未启用的源本就不在 [_sources] 里，
  /// 拿内存列表和库比会漏掉「禁用期间被别机删掉」的源。
  Set<String> _knownSourceKeys = {};

  /// 设置变更后调用：通知列表类页面重查（歌曲/专辑/歌手/喜欢/源浏览 + 计数）。
  void settingsChanged() {
    _settingsVersion++;
    notifyListeners();
  }

  /// 仅 UI 形态（列表/卡片）变更时调用：只通知，不推进设置版本，
  /// 避免列表被当成「内容过滤规则变化」重查；内容壳靠它重算分栏。
  void viewModeChanged() {
    notifyListeners();
  }

  /// 歌曲信息页「表格/卡片」「冻结首列」两个开关的轻量通知通道。
  ///
  /// 这两个开关只改渲染形态，**不涉及任何数据**。走 [notifyListeners] 会让
  /// 四个子页的 `didChangeDependencies` 重新调度全库后台查询（元数据页是
  /// 14 列 JOIN 歌词表的全表扫描），一次切换就卡住主线程——这是
  /// 「切卡片/表格很卡」的直接原因。
  ///
  /// 因此这里只翻一个计数：订阅者（开关按钮 + 五个子页）各取所需重绘，
  /// provider 的其它监听者完全不受影响。
  final ValueNotifier<int> libraryInfoViewRevision = ValueNotifier<int>(0);

  void libraryInfoViewChanged() {
    libraryInfoViewRevision.value++;
  }

  // ---------- 扫描：进度 / 取消 / 自动触发 ----------

  final Map<String, ScanToken> _scanTokens = {};
  final StreamController<ScanProgress> _scanProgress =
      StreamController<ScanProgress>.broadcast();
  ScanProgress? _lastProgress;
  DateTime _lastProgressNotify = DateTime.fromMillisecondsSinceEpoch(0);
  bool _scanningNow = false;

  /// 扫描进度事件（内存广播；UI 监听即可，无需轮询）。
  Stream<ScanProgress> get scanProgressStream => _scanProgress.stream;

  /// 最近一次进度（UI 直接读取，避免全量 rebuild 丢帧）。
  ScanProgress? get currentScanProgress => _lastProgress;

  /// 是否有源正在扫描。
  bool get scanningNow => _scanningNow;

  /// 指定源是否正在扫描。
  bool isScanning(String key) => _scanTokens.containsKey(key);

  /// 取消指定源的扫描（worker 收到后尽快停止并返回已完成的增量）。
  void cancelScan(String key) => _scanTokens[key]?.cancel();

  /// 打开源时触发的自动扫描时间（毫秒，sourceKey → 上次触发时刻）。
  ///
  /// 分栏里来回点源会反复重建 `SourceBrowseView`（每次 initState 都想扫一遍），
  /// 这里按源节流；手动「扫描」按钮不经过 [claimAutoScan]，不受影响。
  final Map<String, int> _autoScannedAt = {};

  /// 自动扫描冷却窗口。
  static const Duration autoScanMinInterval = Duration(seconds: 60);

  /// 领取一次自动扫描名额：距上次自动扫描不足 [autoScanMinInterval] 时返回
  /// false（调用方跳过自动扫描）。
  bool claimAutoScan(String sourceKey) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = _autoScannedAt[sourceKey];
    if (last != null && now - last < autoScanMinInterval.inMilliseconds) {
      return false;
    }
    _autoScannedAt[sourceKey] = now;
    return true;
  }

  // ---------- 自动扫描 ----------

  Timer? _autoScanTimer;
  final List<DirectoryWatcher> _watchers = [];

  /// 按设置重启周期自动扫描定时器 + 本地目录监视（检测到变化即增量扫描）。
  void restartAutoScan() {
    _sourcesRevision++;
    _autoScanTimer?.cancel();
    _autoScanTimer = null;
    final minutes = settings.scanAutoIntervalMin;
    if (minutes > 0) {
      _autoScanTimer = Timer.periodic(Duration(minutes: minutes), (_) {
        unawaited(autoScanAll());
      });
    }
    // 重建本地目录监视（路径/模式变更后生效）。
    for (final w in _watchers) {
      w.dispose();
    }
    _watchers.clear();
    for (final s in _sources) {
      if (s is LocalDirectSource) _registerWatcher(s);
    }
  }

  void _registerWatcher(LocalDirectSource src) {
    if (_watchers.any((w) => w.key == src.key)) return;
    if (isOhos) {
      // ohos 用户存储层（类 FUSE）会合成目录事件洪水：真机 VM service
      // timeline 取证 ~7800 条 dart:io 事件/秒、应用全程 1.5-2 核自旋、
      // 内存压力周期性触发系统 GpuReclaim（2026-10-07）。ohos 放弃目录
      // 监听，自动扫描仍由周期定时器覆盖；其余平台行为不变。
      return;
    }
    try {
      final dir = Directory(src.rootPath);
      if (!dir.existsSync()) return;
      late final DirectoryWatcher entry;
      final sub = dir.watch(recursive: true).listen((_) {
        // 去抖 2s：批量改动只触发一次。
        entry.debounce?.cancel();
        entry.debounce = Timer(const Duration(seconds: 2), () {
          unawaited(TrafficContext.root('watch', trigger: TrafficTrigger.automatic)
              .run(() => scanSource(src.key)));
        });
      }, onError: (_) {});
      entry = DirectoryWatcher(src.key, src.rootPath, sub);
      _watchers.add(entry);
    } catch (_) {
      // 目录不可监听（如 Android FUSE 存储）时静默降级给周期定时器。
    }
  }

  /// 对所有直连源依次增量扫描（自动触发用；并发保护在 scanSource 内）。
  Future<void> autoScanAll() async {
    for (final s in _sources) {
      if (!s.supportsDirect) continue;
      try {
        await TrafficContext.root('autoScan', trigger: TrafficTrigger.scheduled)
            .run(() => scanSource(s.key));
      } catch (_) {
        // 自动扫描失败静默，不影响其余源。
      }
    }
  }

  /// 关联后端接入点（同步/配对用；未配置时同步全跳）。
  ApiClient? get api => _api;

  void attachApi(ApiClient api) {
    _api = api;
    unawaited(_bootstrapSourceSync());
  }

  /// 老版本升级的存量源补 uuid + source.create（补录标记：服务端只建行、
  /// 不赢现行同址行）。
  ///
  /// 判据是「还没有源身份」（`client_uuid` 为 NULL）——那只会出现在升级前的
  /// 老库里：添加源时就已经生成 uuid 的新源不属于这里。
  ///
  /// 这条路径**不是**通用的「补齐未上报源」：用户在配对弹窗选过「不推送」后，
  /// 新源必须真的不推，靠源菜单的「推送到服务端」显式补（[pushSourceToServer]）。
  /// 若这里改按 `sourceNeedsSync` 遍历，每次冷启动都会把用户明确拒推的源
  /// 又推上去，那个选择就形同虚设。
  ///
  /// 单飞：`attachApi` 是 unawaited 启动的，可能被重复调用。
  Future<void>? _bootstrapInFlight;

  Future<void> _bootstrapSourceSync() {
    final running = _bootstrapInFlight;
    if (running != null) return running;
    final f = _doBootstrapSourceSync()
        .whenComplete(() => _bootstrapInFlight = null);
    _bootstrapInFlight = f;
    return f;
  }

  Future<void> _doBootstrapSourceSync() async {
    if (!isServerAvailable) return;
    for (final r in index.listSources()) {
      if (!isSyncableKind(r.kind)) continue;
      // 已有身份 = 不是升级存量，不自动上报。
      if (index.sourceUuidOf(r.key) != null) continue;
      await index.ensureSourceUuid(r.key);
      await _emitSource(SyncEventTypes.sourceCreate, r.key, backfill: true);
    }
  }

  /// 手动推送单个源到服务端（源菜单「推送到服务端」）。
  ///
  /// 与自动补推刻意分开：配对弹窗里选「不推送」就是**真的不推**——源配置
  /// 属于连接信息，用户说不要就不要。这条手动出口只做用户明确要求的推送。
  ///
  /// 返回是否真的入队了事件；未配对/本地源/已是最新返回 false。
  Future<bool> pushSourceToServer(String key) async {
    if (!isServerAvailable) return false;
    final row = index.getSource(key);
    if (row == null || !isSyncableKind(row.kind)) return false;
    if (!index.sourceNeedsSync(key)) return false;
    await index.ensureSourceUuid(key);
    // 首次上报走补录 create（服务端只建行，不覆盖同名同址的现行行）；
    // 已上报过又改了配置走 update（LWW，远端以本次为准）。
    final type = index.sourceSyncedSig(key) == null
        ? SyncEventTypes.sourceCreate
        : SyncEventTypes.sourceUpdate;
    await _emitSource(type, key, backfill: type == SyncEventTypes.sourceCreate);
    return true;
  }

  /// 该源是否需要（且可以）推送到服务端——菜单项可用性/文案用。
  bool canPushSourceToServer(String key) {
    if (!isServerAvailable) return false;
    final row = index.getSource(key);
    if (row == null || !isSyncableKind(row.kind)) return false;
    return index.sourceNeedsSync(key);
  }

  /// 远端类型源的同步事件（本地文件夹源各机独立；未连服务器不发）。
  Future<void> _emitSource(String type, String key,
      {bool backfill = false}) async {
    if (!isServerAvailable) return;
    final row = index.getSource(key);
    if (row == null || !isSyncableKind(row.kind)) return;
    // uuid 必须先落库，[LocalIndex.sourceSyncPayload] 才带得出 client_uuid。
    await index.ensureSourceUuid(key);
    final payload = index.sourceSyncPayload(key);
    if (payload.isEmpty) return;
    // 入队成功才记签名：失败下轮还要补（payload 与签名同源，见 sourceSyncPayload）。
    await index.enqueueOutbox(type, {
      if (backfill) 'backfill': true,
      ...payload,
    });
    await index.setSourceSyncedSig(key, sourceSyncSignature(payload));
  }

  /// 该源是否等待本机补输密码（同步到的 WebDAV 源密码不落地服务端）。
  bool sourceNeedsPassword(String key) {
    final s = sourceByKey(key);
    if (s == null) return false;
    if (s.kind == SourceKind.webdav) return (_webdavPwds[key] ?? '').isEmpty;
    // SMB：有用户名无密码才算待补（双空=匿名，不等待）。
    if (s is SmbDirectSource) {
      return s.username.isNotEmpty && (_smbPwds[key] ?? '').isEmpty;
    }
    return false;
  }

  /// 该源是否等待本机补输凭据（含 SFTP：按认证方式看密码或私钥；SMB 同上）。
  bool sourceNeedsSecrets(String key) {
    final s = sourceByKey(key);
    if (s == null) return false;
    if (s.kind == SourceKind.webdav) return sourceNeedsPassword(key);
    if (s is SmbDirectSource) return sourceNeedsPassword(key);
    if (s is SftpDirectSource) {
      final m = _sftpSecrets[key];
      if (s.authMethod == SftpAuthMethod.key) {
        return (m?.keyPem ?? '').isEmpty;
      }
      return (m?.password ?? '').isEmpty;
    }
    return false;
  }

  /// SSH 主机指纹存取（TOFU 钉，`ssh_known_hosts`，不参与同步）。
  String? sshFingerprintOf(String hostPort) => index.sshFingerprint(hostPort);

  Future<void> pinSshHost(String hostPort, String fingerprint) =>
      index.sshPin(hostPort, fingerprint);

  Future<void> forgetSshHost(String hostPort) => index.sshForget(hostPort);

  /// 同步落库后重建内存源列表（源集合可能新增/改名/删除/改配置）。
  /// 存量补推（歌单 + 权重绝对态）：把配对前建的数据补进 outbox，
  /// 由 SyncEngine 下个 tick 上推。配对成功后由用户弹窗确认触发，
  /// 每台设备只问一次，内容幂等（服务端 LWW，重跑安全）。
  /// 返回 {playlists, items, songs}。
  Future<Map<String, int>> backfillNow() async {
    final pl = await playlists.backfill();
    final songs = await weight.backfill();
    return {
      'playlists': pl['playlists']!,
      'items': pl['items']!,
      'songs': songs
    };
  }

  Future<void> reloadSourcesFromIndex() async {
    // 先完整重建新列表再整体替换：_sources 全程非空，避免「先 clear 再逐个 await
    // 重建」留下的空窗被并发读取（如启动断点恢复的 sourceByKey）命中，误报
    // 「找不到该歌曲的播放源」。webdav 源重建含 SecretStore 异步读，空隙真实存在。
    final oldSig = _watcherSignature(_sources);
    final rows = index.listSources();
    // 与上次对账：库里已消失的源 = 其它设备同步删除的源（含禁用状态下被删的），
    // 通知播放器清队列/深层历史里的死引用。
    final alive = {for (final r in rows) r.key};
    final removedKeys = _knownSourceKeys.difference(alive).toList();
    _knownSourceKeys = alive;
    final rebuilt = <MusicSource>[];
    // 凭据若尚未铺满（运行期新增源 / 首帧前未走过 init），这里补一次，
    // 否则逐源读取会退化成一轮轮通道往返。
    await secrets.primeAll();
    rebuilt.addAll(await _buildSourcesOrdered(rows));
    _sources
      ..clear()
      ..addAll(rebuilt);
    // 已删除的主源：其备用实例不会再被使用，直接关会话（worker/直连都会释放）。
    final aliveKeys = _sources.map((s) => s.key).toSet();
    for (final k in _fallbackCache.keys.toList()) {
      if (!aliveKeys.contains(k)) _dropFallbackCache(k, close: true);
    }
    // watcher 重建只在「本地源的 key/路径」真变化时做：同步每次落库重载都
    // 取消+重挂目录监听是纯浪费，还会丢掉去抖状态与新事件窗口。
    if (_watcherSignature(_sources) != oldSig) restartAutoScan();
    notifyListeners();
    final notify = onSourceRemoved;
    for (final k in removedKeys) {
      // 同步删除：凭据与队列/深层历史一并清（与本机 removeSource 同口径）。
      await _purgeSourceSecrets(k);
      await notify?.call(k);
    }
  }

  /// 目录监听的关注面：本地源的 key + rootPath（其余源不挂 watcher）。
  String _watcherSignature(List<MusicSource> sources) => [
        for (final s in sources)
          if (s is LocalDirectSource) '${s.key}|${s.rootPath}' else s.key
      ].join('\n');

  Future<void> _loadFallbackSecrets(
      String key, Map<String, dynamic> cfg) async {
    final fbs = parseFallbackConfigs(cfg['fallbacks']);
    if (fbs.isEmpty) {
      _webdavFbPwds.remove(key);
      _sftpFbSecrets.remove(key);
      _smbFbPwds.remove(key);
      return;
    }
    // 槽位之间互不依赖：并发取，避免 N 个备用源串成 N 轮通道往返
    // （SecretStore 已 primeAll 后是内存命中，此处主要省的是首次冷读）。
    final w = <int, String>{};
    final s = <int, _SftpSecrets>{};
    final m = <int, String>{};
    await Future.wait([
      for (var i = 0; i < fbs.length; i++) _loadFallbackSlot(key, fbs[i], i, w, s, m),
    ]);
    if (w.isEmpty) {
      _webdavFbPwds.remove(key);
    } else {
      _webdavFbPwds[key] = w;
    }
    if (s.isEmpty) {
      _sftpFbSecrets.remove(key);
    } else {
      _sftpFbSecrets[key] = s;
    }
    if (m.isEmpty) {
      _smbFbPwds.remove(key);
    } else {
      _smbFbPwds[key] = m;
    }
  }

  /// 单个备用槽位的凭据读取（[i] 为槽位序号，结果按槽位号写回，与并发顺序无关）。
  Future<void> _loadFallbackSlot(String key, Map<String, dynamic> fb, int i,
      Map<int, String> w, Map<int, _SftpSecrets> s, Map<int, String> m) async {
    final kind = (fb['kind'] as String? ?? '').trim();
    if (kind == 'webdav') {
      w[i] = await secrets.webdavPasswordFb(key, i) ?? '';
    } else if (kind == 'sftp') {
      s[i] = _SftpSecrets(
        password: await secrets.sftpPasswordFb(key, i) ?? '',
        keyPem: await secrets.sftpKeyPemFb(key, i) ?? '',
        passphrase: await secrets.sftpKeyPassphraseFb(key, i) ?? '',
      );
    } else if (kind == 'smb') {
      m[i] = await secrets.smbPasswordFb(key, i) ?? '';
    }
  }

  /// 按 [rows] 顺序构建源实例（保序 + 有界并发）。
  ///
  /// 为什么并发：每个源一次凭据读（primeAll 后是内存命中，但运行期新增源、
  /// 或 primeAll 失败回退单 key 时仍是通道往返），串行会把 N 个源叠成 N 段延迟。
  /// 为什么有界：`_buildRowFromRow` 内还有同步 DB 写（清 legacy 明文密码），
  /// 不能一次性全部打出去。为什么保序：源列表顺序影响侧边栏展示与
  /// [_watcherSignature]，并发完成顺序不同不能改变结果顺序。
  Future<List<MusicSource>> _buildSourcesOrdered(List<DirectSourceRow> rows) async {
    const pool = 6;
    final out = List<MusicSource?>.filled(rows.length, null);
    var next = 0;
    Future<void> worker() async {
      while (true) {
        final i = next++;
        if (i >= rows.length) return;
        final r = rows[i];
        if (!r.enabled) continue;
        out[i] = await _buildRowFromRow(r);
      }
    }

    await Future.wait([for (var k = 0; k < pool; k++) worker()]);
    return [for (final s in out) if (s != null) s];
  }

  Future<MusicSource?> _buildRowFromRow(DirectSourceRow r) async {
    try {
      if (r.kind == 'webdav') {
        var cfg = jsonDecode(r.config) as Map<String, dynamic>;
        final name = (cfg['name'] as String? ?? r.name).toString();
        var pwd = await secrets.webdavPassword(r.key);
        final legacy = (cfg['password'] as String? ?? '');
        if ((pwd == null || pwd.isEmpty) && legacy.isNotEmpty) {
          await secrets.setWebdavPassword(r.key, legacy);
          pwd = legacy;
        }
        if (cfg.containsKey('password')) {
          cfg = Map<String, dynamic>.of(cfg)..remove('password');
          await index.upsertSource(r.key, r.kind, r.name, jsonEncode(cfg));
        }
        _webdavPwds[r.key] = pwd ?? '';
        cfg['password'] = pwd ?? '';
        // 诊断：源实例构建时实际拿到什么凭据（只打长度/指纹，不含明文）。
        // 与 [webdav:scan]/[webdav:probe]/[webdav:directStream] 的指纹对照，
        // 指纹不同即说明某条链路拿到了另一份（空/旧）凭据。
        debugPrint('[direct:build] key=${r.key} '
            'user=${(cfg['username'] as String? ?? '').length} '
            'pwd=${(pwd ?? '').length} '
            'secretSource=${pwd == null || pwd.isEmpty ? (legacy.isNotEmpty ? 'legacy-config' : 'EMPTY') : 'secret-store'} '
            'baseUrl=${cfg['baseUrl']}');
        await _loadFallbackSecrets(r.key, cfg);
        return _buildDirect(kind: r.kind, key: r.key, name: name, cfg: cfg);
      }
      if (r.kind == 'local') {
        final cfg = jsonDecode(r.config) as Map<String, dynamic>;
        final name = cfg['name'] as String? ?? r.name;
        await _loadFallbackSecrets(r.key, cfg);
        return _buildDirect(kind: r.kind, key: r.key, name: name, cfg: cfg);
      }
      if (r.kind == 'sftp') {
        final cfg = jsonDecode(r.config) as Map<String, dynamic>;
        final name = (cfg['name'] as String? ?? r.name).toString();
        _sftpSecrets[r.key] = _SftpSecrets(
          password: await secrets.sftpPassword(r.key) ?? '',
          keyPem: await secrets.sftpKeyPem(r.key) ?? '',
          passphrase: await secrets.sftpKeyPassphrase(r.key) ?? '',
        );
        await _loadFallbackSecrets(r.key, cfg);
        return _buildDirect(kind: r.kind, key: r.key, name: name, cfg: cfg);
      }
      if (r.kind == 'smb') {
        var cfg = jsonDecode(r.config) as Map<String, dynamic>;
        final name = (cfg['name'] as String? ?? r.name).toString();
        var pwd = await secrets.smbPassword(r.key);
        final legacy = (cfg['password'] as String? ?? '');
        if ((pwd == null || pwd.isEmpty) && legacy.isNotEmpty) {
          await secrets.setSmbPassword(r.key, legacy);
          pwd = legacy;
        }
        if (cfg.containsKey('password')) {
          cfg = Map<String, dynamic>.of(cfg)..remove('password');
          await index.upsertSource(r.key, r.kind, r.name, jsonEncode(cfg));
        }
        _smbPwds[r.key] = pwd ?? '';
        await _loadFallbackSecrets(r.key, cfg);
        return _buildDirect(kind: r.kind, key: r.key, name: name, cfg: cfg);
      }
    } catch (e) {
      // 损坏的源配置：记日志再丢行。曾出现"源在安卓可见、鸿蒙不可见"的
      // 线上 case，静默丢行零线索难定位，故此处必须带 kind+key 落日志。
      debugPrint('[direct] 忽略损坏的源配置 ${r.kind}:${r.key}: $e');
    }
    return null;
  }

  /// 服务器是否可达（配了后端地址）：直连歌曲同步事件的进队门控
  ///（SongWeightStore/PlaylistStore/PlayerProvider 共用；SyncEngine 用
  ///同一信号决定是否上推，未配对时跳过）。读实时值，attach 先后无碍。
  bool get isServerAvailable => _api?.baseUrl.isNotEmpty ?? false;

  bool get ready => _ready;
  List<MusicSource> get sources => List.unmodifiable(_sources);

  /// 轻量刷新：通知监听者重建（如切换动画设置即时生效）。
  void refresh() => notifyListeners();

  /// 「信任自签名」开关已写入 [settings] 后调用：按新策略重建 WebDAV 直连源
  /// （dart:io `badCertificateCallback`），本地源无需重建。
  /// 播放器侧（AVPlayer/Media Kit）不校验证书，无需镜像该开关。
  void applySecuritySettings() {
    final rebuilt = <MusicSource>[];
    for (final s in _sources) {
      final row = index.getSource(s.key);
      if (row == null) {
        rebuilt.add(s);
        continue;
      }
      Map<String, dynamic> cfg = {};
      try {
        cfg.addAll(jsonDecode(row.config) as Map<String, dynamic>);
      } catch (_) {}
      rebuilt.add(_buildDirect(
          kind: row.kind,
          key: row.key,
          name: (cfg['name'] as String? ?? row.name).toString(),
          cfg: cfg));
    }
    _sources
      ..clear()
      ..addAll(rebuilt);
    notifyListeners();
  }

  Future<void> init() async {
    perfLog('boot.directInit indexOpen before');
    await index.open();
    // 明细、行为和兼容日桶由写隔离在一个事务内提交。
    TrafficStats.instance.setPersistence(index.trafficUpsert);
    // 保留策略：只保留最近 kTrafficRetentionDays 天（旁路队列，不阻塞启动）。
    final today = DateTime.now();
    String cutoff(int days) => TrafficStats.dayOf(
        DateTime(today.year, today.month, today.day - days + 1));
    unawaited(index.trafficTrimBefore(cutoff(kTrafficRetentionDays),
        detailCutoff: cutoff(kTrafficDetailDays)).catchError((Object e) {
      perfLog('traffic.trimFail', '$e');
    }));
    perfLog('boot.directInit indexOpen done');
    if (isOhos && index.customCacheDir != null) {
      final uri = index.customCacheDirUri;
      var activated = true;
      if (uri != null) {
        activated = await OhosPlatformBridge.ensureDirectoryActivated(uri,
                write: true)
            .timeout(const Duration(seconds: 3), onTimeout: () => false);
      }
      if (!activated || !index.customCacheDirWritable) {
        index.markCacheDirUnavailable();
        debugPrint('[direct] 自定义缓存目录不可用，本会话回退默认目录');
      }
    }
    settings = AppSettings(index);
    // 简繁显示（默认原文）：非原文时在首帧前加载 OpenCC 词库，避免先显示原文
    // 再跳变；加载失败自动回退原文，不阻塞启动。
    await applyZhVariant(settings.zhVariant);
    // 搜索折叠与显示设置解耦：原文模式也后台预热词库，保证默认设置下可简繁互搜。
    // 不 await：不参与冷启动首帧；加载完成后再通知列表重算搜索缓存。
    // 测试环境不自动预热（避免全局词库状态跨用例泄漏），需要时显式调 warmZhSearch。
    if (!Platform.environment.containsKey('FLUTTER_TEST')) {
      unawaited(warmZhSearch());
    }
    // 自签策略只影响 dart:io（扫描/探测/API）；播放器（Media Kit）不校验 TLS。
    // 压缩图像画质开关（默认关）：同步给 cover_thumb 全局闸（显示+生成共用）。
    setCoverThumbCompressionEnabled(settings.compressCoverImage);
    cache = CacheManager(index, settings);
    weight = SongWeightStore(index, serverAvailable: () => isServerAvailable);
    playlists = PlaylistStore(index, serverAvailable: () => isServerAvailable);
    // 凭据一次性读全量：每个源都要问密码/私钥/备用槽位，逐次读是一轮
    // 平台通道 + KeyStore 解密（冷启动 1~2s）。primeAll 后逐源读取全是内存命中。
    perfLog('boot.directInit secretsPrime before');
    await secrets.primeAll();
    perfLog('boot.directInit secretsPrime done');
    final rows = index.listSources();
    perfLog('boot.directInit listSources done', 'rows=${rows.length}');
    final built = await _buildSourcesOrdered(rows);
    _sources.addAll(built);
    _knownSourceKeys = {for (final r in rows) r.key};
    perfLog('boot.directInit buildRows done', 'sources=${_sources.length}');
    _ready = true;
    restartAutoScan();
    perfLog('boot.directInit restartAutoScan done');
    notifyListeners();
    // 一次性回填与封面清理不阻塞启动链：首启可能重置大量行（旧解析缺陷兜底），
    // 原先是 await 在 main() 的 init 链上。重置只改 meta_read 标记，随后播放/
    // 后台补读会重读；清理完成有变化再通知列表刷新。
    unawaited(_runOneTimeBackfills());
  }

  /// 等到「首帧已出且当前不是交互/动画期」，供启动后的一次性重活错峰。
  ///
  /// 之所以不用固定延时：不同机型首帧耗时差异大；也不直接开跑——回填链在
  /// `init()` 尾部就触发，此刻往往正好是首屏构建最忙的时候。
  Future<void> _whenUiIdle() async {
    if (WidgetsBinding.instance.schedulerPhase == SchedulerPhase.idle) return;
    final completer = Completer<void>();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!completer.isCompleted) completer.complete();
    });
    return completer.future;
  }

  /// 一次性回填（封面/元数据/RIFF 尾块）+ 历史无效封面清理（版本标记保证只跑一次）。
  Future<void> _runOneTimeBackfills() async {
    try {
      perfPhase('direct.backfills'); // TEMP-PROBE
      // 一次性回填：旧版封面读取受头部采样截断（大内嵌封面丢失）且已标已读的行，
      // 重置为未读，交给后台补读用加深的封面读取重取。仅本机一次（不进 knownKeys）。
      if (!settings.coverReenrichV1Done) {
        perfPhase('direct.backfills.resetMissingCovers'); // TEMP-PROBE
        final reset = await index.resetMetaReadForMissingCovers();
        settings.coverReenrichV1Done = true;
        if (reset > 0) debugPrint('封面回填补读：已重置 $reset 首待重读');
      }
      // 一次性回填：旧版 ID3 帧长统一按 v2.4 syncsafe 解，v2.3 大 APIC
      // （如 BE=53178/syncsafe=10170）被截成半图丢弃、其后 USLT 也对不上，
      // 已标已读但无封面的 mp3/aac 行重置为未读，交给后台补读重取。
      // 仅本机一次（不进 knownKeys）。
      if (!settings.coverReenrichV2Done) {
        perfPhase('direct.backfills.resetMissingId3Covers'); // TEMP-PROBE
        final reset = await index.resetMetaReadForMissingId3Covers();
        settings.coverReenrichV2Done = true;
        if (reset > 0) debugPrint('ID3v2.3封面回填补读：已重置 $reset 首待重读');
      }
      // 一次性回填：旧版解析在块序异常（如 FLAC 的 PICTURE 在 VORBIS_COMMENT
      // 之前）的文件上提前中断，已标已读却读不出歌手。重置这些行，交给后台
      // 补读用「从头完整读取」重取。仅本机一次（不进 knownKeys）。
      if (!settings.metaReenrichV2Done) {
        perfPhase('direct.backfills.resetMissingArtist'); // TEMP-PROBE
        final keys = _sources.map((s) => s.key).toList();
        final reset = await index.resetMetaReadForMissingArtist(keys);
        settings.metaReenrichV2Done = true;
        if (reset > 0) debugPrint('元数据回填补读：已重置 $reset 首待重读');
      }
      // 一次性回填：wav/aiff 的标签/封面常写在音频块之后的 `id3 ` 块里，旧版解析
      // 遇到 `data`/`SSND` 就 break，读不到却又标了已读。重置这些行交给后台补读。
      if (!settings.riffTailMetaV1Done) {
        perfPhase('direct.backfills.resetRiffTail'); // TEMP-PROBE
        final reset = await index.resetMetaReadForRiffTailTags();
        settings.riffTailMetaV1Done = true;
        if (reset > 0) debugPrint('wav/aiFF 尾块标签回填：已重置 $reset 首待重读');
      }
      // 一次性回填：旧版 FLAC 解析要求 `fLaC` 在 offset 0，带前置 ID3v2 的文件
      // （部分老工具写入）会读空却已标已读（artist 为空）；重置交给后台补读按
      // TagLib/MusicPlayer2 口径重取。仅本机一次（不进 knownKeys）。
      if (!settings.flacId3PrefixMetaV1Done) {
        perfPhase('direct.backfills.resetFlacId3Prefix'); // TEMP-PROBE
        final reset = await index.resetMetaReadForFlacId3Prefix();
        settings.flacId3PrefixMetaV1Done = true;
        if (reset > 0) {
          debugPrint('FLAC 前置 ID3v2 回填补读：已重置 $reset 首待重读');
        }
      }
      // 一次性回填：旧版只在文件尾找 moov，moov 在文件头且大于首采的 m4a
      // （带高清封面/歌词）会读空却已标已读（artist 为空）；重置交给后台补读。
      // 仅本机一次（不进 knownKeys）。
      if (!settings.m4aHeadMoovMetaV1Done) {
        perfPhase('direct.backfills.resetM4aHeadMoov'); // TEMP-PROBE
        final reset = await index.resetMetaReadForM4aHeadMoov();
        settings.m4aHeadMoovMetaV1Done = true;
        if (reset > 0) {
          debugPrint('m4a 头部 moov 回填补读：已重置 $reset 首待重读');
        }
      }
      // 后台清理历史无效封面（旧解析缺陷可能写脏数据），清理到的歌标未读待补读。
      //
      // 延后到「首帧已出 + 事件循环空闲」再跑：目录遍历虽已在后台 isolate，
      // 但落库与缩略图删除仍会占用写队列/主 isolate（真机日志首帧后 1.1s
      // stall）。首屏不需要这一步的结果——它只影响封面是否立刻消失。
      await _whenUiIdle();
      perfPhase('direct.backfills.cleanupInvalidCovers'); // TEMP-PROBE
      final cleaned = await index.cleanupInvalidCovers();
      if (cleaned > 0) {
        _metaVersion++;
        notifyListeners();
      }
      // 存量封面补齐缩略图（老版本只存了全尺寸原图）：一次性后台补齐，
      // 新增封面在补读持久化时即时生成（meta_enrich），无需再扫。
      // 开关关闭时跳过且不标记：日后打开仍会补齐（打开时见 applyCoverThumbSetting）。
      if (!settings.coverThumbsV1Done) {
        if (settings.compressCoverImage) {
          perfPhase('direct.backfills.coverThumbs'); // TEMP-PROBE
          await _backfillCoverThumbs();
          settings.coverThumbsV1Done = true;
        }
      }
    } catch (e) {
      debugPrint('[direct] 一次性回填失败（忽略）：$e');
    }
  }

  /// 为存量封面生成列表用缩略图（滑动性能）：线程下沉后放宽逐张固定间隔，
  /// 改为**有界并发 + 批驱动**（[runThumbBackfill]），交互期错峰让位、结束时续跑；
  /// 失败忽略（展示自动退回原图）。新补读的封面在 [ensureCoverThumb] 即时生成。
  /// 开关关闭时直接返回（[ensureCoverThumb] 本身也有闸，此处避免空跑一批）。
  Future<void> _backfillCoverThumbs() async {
    if (!settings.compressCoverImage) return;
    final sw = Stopwatch()..start(); // TEMP-PROBE
    try {
      perfPhase('direct.backfillCoverThumbs'); // TEMP-PROBE
      ThumbGenStats.startBatch();
      final made = await runThumbBackfill(
        covers: index.allCoverPaths(),
        generate: (cover) async {
          perfPhase('direct.backfillCoverThumbs.one'); // TEMP-PROBE
          final before = coverDisplayPath(cover);
          await ensureCoverThumb(cover);
          return coverDisplayPath(cover) != before;
        },
        isInteracting: () => _interactionGate?.isInteracting ?? false,
        // 非 ohos 固定串行线程路径（R-9 零回退）；ohos 才有界并发提速（US2）。
        maxInflight: isOhos ? thumbBackfillMaxInflight : 1,
        batchSize: thumbBackfillBatchSize,
        gap: _thumbBackfillGap,
      );
      if (made > 0) debugPrint('[direct] 封面缩略图回填 $made 张');
    } catch (e) {
      debugPrint('[direct] 封面缩略图回填失败（忽略）：$e');
    } finally {
      perfLog('direct.backfillCoverThumbs',
          '${sw.elapsedMilliseconds}ms'); // TEMP-PROBE
    }
  }

  /// 后台预热搜索词库：搜索折叠不依赖显示设置，「原文」模式也可简繁互搜。
  ///
  /// 加载完成通知一次，让已按搜索词过滤/缓存的页面（歌曲/喜欢/专辑/歌手/
  /// 队列/源浏览）按新词库重算；失败静默，搜索暂时退回原字面匹配。
  Future<void> warmZhSearch() async {
    if (await ensureZhSearchEngine()) notifyListeners();
  }

  /// 设置页切换「简繁显示」后调用：加载词库并让所有展示层重建。
  ///
  /// 词库加载后常驻（搜索折叠始终需要），切回「原文」只关闭展示转换。
  /// 走 [settingsChanged] 而非只 [notifyListeners]：自增 settingsVersion 能同时
  /// 失效行级视图缓存、喜欢/源浏览页缓存与列表排序缓存（切换是低频操作，
  /// 多一次全库快照重读可接受）。词库加载失败时回退「原文」并返回 false。
  Future<bool> applyZhVariantSetting() async {
    final ok = await applyZhVariant(settings.zhVariant);
    if (!ok) settings.zhVariant = ZhVariant.original;
    settingsChanged();
    return ok;
  }

  /// 设置页切换「压缩图像画质」后调用：同步全局开关并刷新列表；
  /// 由关→开且存量未补齐时，后台补触发一次回填（关→开不删文件，开→关不删文件）。
  Future<void> applyCoverThumbSetting() async {
    setCoverThumbCompressionEnabled(settings.compressCoverImage);
    notifyListeners();
    if (settings.compressCoverImage && !settings.coverThumbsV1Done) {
      await _backfillCoverThumbs();
      // 回填成功与否都标记，避免每次切换重复全扫；
      // 新封面后续由补读即时生成。
      settings.coverThumbsV1Done = true;
    }
  }

  /// 起播关键窗口：2 秒内后台全库补读/歌手解析让路，避免远端元数据读取、
  /// 解析落库与起播争抢主线程和网络；只延后、不丢失工作。
  bool _playbackQuiet = false;
  Timer? _playbackQuietTimer;
  static const Duration playbackQuietWindow = Duration(seconds: 2);
  bool get isPlaybackQuiet => _playbackQuiet;

  /// 交互期错峰等待：滚动/过渡等交互进行时逐小步让出，结束后立即返回继续
  /// 后台补读（幂等、最终一致，不改变补读结果，只是措开动画窗口）。
  Future<void> _awaitInteractionIdle() async {
    final gate = _interactionGate;
    if (gate == null) return;
    while (gate.isInteracting) {
      await Future<void>.delayed(_interactionWaitStep);
    }
  }

  /// 起播关键窗口等待：窗口结束后返回（期间每 100ms 复查，兼容连续切歌续期）。
  Future<void> _awaitPlaybackQuiet() async {
    while (_playbackQuiet) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  @override
  void dispose() {
    _autoScanTimer?.cancel();
    _preloadRetryTimer?.cancel();
    _preloadRetryTimer = null;
    _playbackQuietTimer?.cancel();
    _playbackQuietTimer = null;
    _playbackQuiet = false;
    for (final w in _watchers) {
      w.dispose();
    }
    _watchers.clear();
    for (final t in _scanTokens.values) {
      t.cancel();
    }
    _scanTokens.clear();
    for (final src in _sources) {
      unawaited(src.close());
    }
    for (final list in _fallbackCache.values) {
      for (final src in list) {
        unawaited(src.close());
      }
    }
    _fallbackCache.clear();
    _fallbackSignature.clear();
    _scanProgress.close();
    libraryInfoViewRevision.dispose();
    super.dispose();
  }

  String _webdavKey(String name) => 'webdav:$name';

  String _localKey(String name) => 'local:$name';

  String _sftpKey(String name) => 'sftp:$name';

  String _smbKey(String name) => 'smb:$name';

  /// 按源类型构建直连源实例（webdav / local）。WebDAV 密码取内存镜像
  /// （持久化在 SecretStore，config 不落地明文）；[allowSelfSigned] 随直连构建生效。
  MusicSource _buildDirect({
    required String kind,
    required String key,
    required String name,
    required Map<String, dynamic> cfg,
  }) {
    if (kind == 'local') {
      if (cfg['mode'] == 'files') {
        return LocalFileDirectSource(
          name: name,
          files: parseLocalFileEntries(cfg),
          index: index,
        );
      }
      return LocalDirectSource(
        name: name,
        rootPath: cfg['path'] as String? ?? '',
        index: index,
      );
    }
    if (kind == 'sftp') {
      final m = _sftpSecrets[key];
      return SftpDirectSource(
        name: name,
        host: cfg['host'] as String? ?? '',
        port: (cfg['port'] as num?)?.toInt() ?? 22,
        username: cfg['username'] as String? ?? '',
        authMethod: parseSftpAuthMethod(cfg['authMethod']),
        password: m?.password ?? '',
        keyPem: m?.keyPem ?? '',
        keyPassphrase: m?.passphrase ?? '',
        index: index,
        envelope: originEnvelope,
        rootPath: cfg['path'] as String? ?? '',
        route: parseSourceRoute(cfg['route']),
      );
    }
    if (kind == 'smb') {
      return SmbDirectSource(
        name: name,
        host: cfg['host'] as String? ?? '',
        share: cfg['share'] as String? ?? '',
        username: cfg['username'] as String? ?? '',
        password: _smbPwds[key] ?? '',
        index: index,
        envelope: originEnvelope,
        rootPath: cfg['path'] as String? ?? '',
        useSmbConnect: false,
        route: parseSourceRoute(cfg['route']),
      );
    }
    return WebdavDirectSource(
      name: name,
      baseUrl: cfg['baseUrl'] as String? ?? '',
      username: cfg['username'] as String? ?? '',
      password: _webdavPwds[key] ?? (cfg['password'] as String? ?? ''),
      index: index,
      envelope: originEnvelope,
      allowSelfSigned: settings.allowSelfSigned,
      route: parseSourceRoute(cfg['route']),
    );
  }

  /// 读取某源的可编辑配置（含 kind/name/path/baseUrl/username/password + fallbacks）。
  Map<String, dynamic> editableConfig(String key) {
    final row = index.getSource(key);
    if (row == null) return const {};
    final cfg = <String, dynamic>{'kind': row.kind, 'key': row.key};
    try {
      cfg.addAll(jsonDecode(row.config) as Map<String, dynamic>);
    } catch (_) {}
    // WebDAV 密码从内存镜像（SecretStore）回填，供编辑弹窗预填。
    cfg['password'] = _webdavPwds[key] ?? '';
    // SFTP 三件套同样回填（弹窗按认证方式取用）。
    final sm = _sftpSecrets[key];
    cfg['sftpPassword'] = sm?.password ?? '';
    cfg['sftpKeyPem'] = sm?.keyPem ?? '';
    cfg['sftpPassphrase'] = sm?.passphrase ?? '';
    // SMB 密码从内存镜像（SecretStore）回填，供编辑弹窗预填。
    cfg['smbPassword'] = _smbPwds[key] ?? '';
    // 备用：每个槽位回填敏感字段供编辑弹窗预填（含各类型密码/密钥）。
    final fbs = parseFallbackConfigs(cfg['fallbacks']);
    final outFbs = <Map<String, dynamic>>[];
    for (var i = 0; i < fbs.length; i++) {
      final fb = Map<String, dynamic>.of(fbs[i]);
      final kind = (fb['kind'] as String? ?? '').trim();
      if (kind == 'webdav') {
        fb['password'] = _webdavFbPwds[key]?[i] ?? '';
      } else if (kind == 'sftp') {
        final m = _sftpFbSecrets[key]?[i];
        fb['password'] = m?.password ?? '';
        fb['keyPem'] = m?.keyPem ?? '';
        fb['passphrase'] = m?.passphrase ?? '';
      } else if (kind == 'smb') {
        fb['password'] = _smbFbPwds[key]?[i] ?? '';
      }
      outFbs.add(fb);
    }
    cfg['fallbacks'] = outFbs;
    return cfg;
  }

  void setActive(String key) {
    notifyListeners();
  }

  MusicSource? sourceByKey(String key) =>
      _sources.where((x) => x.key == key).firstOrNull;

  /// 该直连歌是否已有用户缓存（`cache.kind=user`）。
  ///
  /// 播放页缓存按钮据此显示强调色；只认用户缓存，预载原文件/转码变体不算，
  /// 与 [CacheManager] 的「已缓存」口径一致。同步查询（build 内使用）。
  bool isUserCached(Song s) {
    if (!s.isDirect) return false;
    final src = sourceByKey(s.sourceKey);
    if (src == null) return false;
    final key = cache.cacheKeyOf(src, s);
    if (key == null) return false;
    return index.cachedPath(key, kind: CacheEntryKind.user) != null;
  }

  // ---------- 备用源 ----------

  /// 该逻辑源的备用配置（已 sanitize 的持久化形态，不含敏感明文）。
  List<Map<String, dynamic>> fallbacksOf(String key) {
    final row = index.getSource(key);
    if (row == null) return const [];
    try {
      final cfg = jsonDecode(row.config) as Map<String, dynamic>;
      return parseFallbackConfigs(cfg['fallbacks']);
    } catch (_) {
      return const [];
    }
  }

  int fallbackCountOf(String key) => fallbacksOf(key).length;

  MusicSource? _buildFallbackDirect({
    required String primaryKey,
    required String primaryName,
    required int slot,
    required Map<String, dynamic> fb,
  }) {
    final kind = (fb['kind'] as String? ?? '').trim();
    if (kind.isEmpty || kind == 'local') return null;
    if (kind == 'webdav') {
      final pwd = _webdavFbPwds[primaryKey]?[slot] ?? '';
      return WebdavDirectSource(
        name: primaryName,
        baseUrl: fb['baseUrl'] as String? ?? '',
        username: fb['username'] as String? ?? '',
        password: pwd,
        index: index,
        envelope: originEnvelope,
        allowSelfSigned: settings.allowSelfSigned,
        route: parseSourceRoute(fb['route']),
        ignoreSongSourceUrl: true,
      );
    }
    if (kind == 'sftp') {
      final m = _sftpFbSecrets[primaryKey]?[slot];
      return SftpDirectSource(
        name: primaryName,
        host: fb['host'] as String? ?? '',
        port: (fb['port'] as num?)?.toInt() ?? 22,
        username: fb['username'] as String? ?? '',
        authMethod: parseSftpAuthMethod(fb['authMethod']),
        password: m?.password ?? '',
        keyPem: m?.keyPem ?? '',
        keyPassphrase: m?.passphrase ?? '',
        index: index,
        envelope: originEnvelope,
        rootPath: fb['path'] as String? ?? '',
        route: parseSourceRoute(fb['route']),
      );
    }
    if (kind == 'smb') {
      final pwd = _smbFbPwds[primaryKey]?[slot] ?? '';
      return SmbDirectSource(
        name: primaryName,
        host: fb['host'] as String? ?? '',
        share: fb['share'] as String? ?? '',
        username: fb['username'] as String? ?? '',
        password: pwd,
        index: index,
        envelope: originEnvelope,
        rootPath: fb['path'] as String? ?? '',
        useSmbConnect: false,
        route: parseSourceRoute(fb['route']),
      );
    }
    return null;
  }

  /// 该逻辑源的备用实例（瞬态，不进 [_sources]，不索引不扫描）。
  /// 相对路径对应：调用方用主源的 `song.sourceRef` 直接在备源上 open。
  ///
  /// 实例按 [key] 缓存：`lineCandidates` 每次播放都会调用，旧实现每次新建实例，
  /// SFTP worker 化后会按播放次数泄漏 isolate/SSH 会话。缓存签名含持久化备用
  /// 配置与内存密钥表身份；配置/密钥变化时旧实例不主动 close（可能正在播放），
  /// 交给 worker 空闲回收，避免打断当前流。
  List<MusicSource> fallbackSourcesOf(String key) {
    final row = index.getSource(key);
    if (row == null) return const [];
    final fbs = fallbacksOf(key);
    if (fbs.isEmpty) {
      _fallbackCache.remove(key);
      _fallbackSignature.remove(key);
      return const [];
    }
    final signature = _fallbackSignatureOf(key, fbs);
    final cached = _fallbackCache[key];
    if (cached != null && _fallbackSignature[key] == signature) return cached;
    final out = <MusicSource>[];
    for (var i = 0; i < fbs.length; i++) {
      final src = _buildFallbackDirect(
        primaryKey: key,
        primaryName: row.name,
        slot: i,
        fb: fbs[i],
      );
      if (src != null) out.add(src);
    }
    _fallbackCache[key] = out;
    _fallbackSignature[key] = signature;
    return out;
  }

  /// 备用缓存签名：配置 JSON + 三个内存密钥表对象身份（重新加载会换新 Map）。
  String _fallbackSignatureOf(String key, List<Map<String, dynamic>> fbs) {
    final w = identityHashCode(_webdavFbPwds[key]);
    final s = identityHashCode(_sftpFbSecrets[key]);
    final m = identityHashCode(_smbFbPwds[key]);
    return '${jsonEncode(fbs)}|$w|$s|$m';
  }

  /// 移除某主源的备用缓存。源被删除时 [close] 为 true（会话确定不再使用）；
  /// 仅配置变化时保持 false，避免打断正在播放的旧实例。
  void _dropFallbackCache(String key, {bool close = false}) {
    final old = _fallbackCache.remove(key);
    _fallbackSignature.remove(key);
    if (close && old != null) {
      for (final src in old) {
        unawaited(src.close());
      }
    }
  }

  /// 手动线路偏好（auto/primary/fb0/fb1）。
  SourceLine linePrefOf(String key) =>
      parseSourceLine(settings.getSourceLine(key));
  Future<void> setLinePref(String key, SourceLine line) async {
    settings.setSourceLine(key, line.name);
    notifyListeners();
  }

  /// 播放候选排序：锁定线路只返回该路；auto 返回 [主, 备0, 备1] 中存在者。
  /// 返回 `(source, lineIndex)`，lineIndex: 0=主, 1=备1, 2=备2。
  List<(MusicSource, int)> lineCandidates(String key) {
    final primary = sourceByKey(key);
    if (primary == null) return const [];
    final fbs = fallbackSourcesOf(key);
    final pref = linePrefOf(key);
    switch (pref) {
      case SourceLine.primary:
        return [(primary, 0)];
      case SourceLine.fb0:
        if (fbs.isEmpty) {
          debugPrint('[play] 线路偏好备用1不存在，回落主源（$key）');
          return [(primary, 0)];
        }
        return [(fbs[0], 1)];
      case SourceLine.fb1:
        if (fbs.length < 2) {
          debugPrint('[play] 线路偏好备用2不存在，回落主源（$key）');
          return [(primary, 0)];
        }
        return [(fbs[1], 2)];
      case SourceLine.auto:
        final out = <(MusicSource, int)>[(primary, 0)];
        for (var i = 0; i < fbs.length; i++) {
          out.add((fbs[i], i + 1));
        }
        return out;
    }
  }

  /// 备用是否待配凭据（供卡片提示）。
  bool fallbackNeedsSecrets(String key) {
    final fbs = fallbacksOf(key);
    for (var i = 0; i < fbs.length; i++) {
      final kind = (fbs[i]['kind'] as String? ?? '').trim();
      if (kind == 'webdav' && ((_webdavFbPwds[key]?[i] ?? '').isEmpty)) {
        // WebDAV 允许空密码（匿名），仅同步来源且有用户名才算待补？与主源口径
        // 对齐：主源空密码即待补提示，此处同样提示空密码，避免静默失败。
        // 匿名需求可在弹窗留空保存，播放时仍可尝试。
        return true;
      }
      if (kind == 'smb') {
        final u = (fbs[i]['username'] as String? ?? '').trim();
        if (u.isNotEmpty && ((_smbFbPwds[key]?[i] ?? '').isEmpty)) return true;
      }
      if (kind == 'sftp') {
        final m = _sftpFbSecrets[key]?[i];
        final am = parseSftpAuthMethod(fbs[i]['authMethod']);
        if (am == SftpAuthMethod.key) {
          if ((m?.keyPem ?? '').isEmpty) return true;
        } else {
          if ((m?.password ?? '').isEmpty) return true;
        }
      }
    }
    return false;
  }

  /// 校验备用列表（UI 保存前调用）：返回错误文案，null=通过。
  /// 规则：至多2个、禁 local、地址必填且与主/彼此不重复。
  String? validateFallbacks(String primaryKind, Map<String, dynamic> primaryCfg,
      List<Map<String, dynamic>> fbs) {
    if (fbs.length > kMaxFallbacks) return '至多可设置两个备用源';
    final seen = <String>{};
    final primaryAddr = sourceAddressOf(primaryKind, primaryCfg);
    if (primaryAddr.isNotEmpty) seen.add('$primaryKind|$primaryAddr');
    for (var i = 0; i < fbs.length; i++) {
      final fb = fbs[i];
      final kind = (fb['kind'] as String? ?? '').trim();
      if (kind.isEmpty) return '${fallbackLabel(i)}请选择类型';
      if (kind == 'local') return '本地只可做主源，不可做备用源';
      final addr = fallbackAddressOf(fb);
      if (addr.isEmpty) return '${fallbackLabel(i)}地址不完整';
      final fp = '$kind|$addr';
      if (seen.contains(fp)) return '${fallbackLabel(i)}与主源/其他备用重复';
      seen.add(fp);
    }
    return null;
  }

  /// 持久化备用（含敏感收敛）：[rawFbs] 可携带 password/keyPem 等明文，
  /// 返回 sanitize 后的可存形态。调用方负责落库 + [_emitSource]。
  Future<List<Map<String, dynamic>>> _persistFallbackSecrets(
      String key, List<Map<String, dynamic>> rawFbs) async {
    final out = <Map<String, dynamic>>[];
    // 先清旧槽位内存（删除备用即删凭据，避免残留）。
    _webdavFbPwds.remove(key);
    _sftpFbSecrets.remove(key);
    _smbFbPwds.remove(key);
    final w = <int, String>{};
    final s = <int, _SftpSecrets>{};
    final m = <int, String>{};
    for (var i = 0; i < rawFbs.length && i < kMaxFallbacks; i++) {
      final fb = Map<String, dynamic>.of(rawFbs[i]);
      final kind = (fb['kind'] as String? ?? '').trim();
      if (kind == 'webdav') {
        final pwd = (fb['password'] as String? ?? '').toString();
        w[i] = pwd;
        await secrets.setWebdavPasswordFb(key, i, pwd);
      } else if (kind == 'sftp') {
        final entry = _SftpSecrets(
          password: (fb['password'] as String? ?? '').toString(),
          keyPem: (fb['keyPem'] as String? ?? '').toString(),
          passphrase: (fb['passphrase'] as String? ?? '').toString(),
        );
        s[i] = entry;
        await secrets.setSftpSecretsFb(key, i,
            password: entry.password,
            keyPem: entry.keyPem,
            passphrase: entry.passphrase);
      } else if (kind == 'smb') {
        final pwd = (fb['password'] as String? ?? '').toString();
        m[i] = pwd;
        await secrets.setSmbPasswordFb(key, i, pwd);
      }
      out.add(sanitizeFallbackConfig(fb));
    }
    // 清掉超出新长度的旧槽位（缩减/删除备用时）。
    for (var i = out.length; i < kMaxFallbacks; i++) {
      await secrets.deleteWebdavFb(key, i);
      await secrets.deleteSftpFb(key, i);
      await secrets.deleteSmbFb(key, i);
    }
    if (w.isNotEmpty) _webdavFbPwds[key] = w;
    if (s.isNotEmpty) _sftpFbSecrets[key] = s;
    if (m.isNotEmpty) _smbFbPwds[key] = m;
    return out;
  }

  /// 主源播放成功后的单首按需补齐：按设置模式决定是否/由谁执行。
  /// - 关闭：不补；
  /// - WiFi时：Wi-Fi/有线才补（探测失败跳过），仍由本机复制；
  /// - 随时：本机复制（原行为）；
  /// - 由服务端：提交服务端备份作业，目标存在探测由服务端完成。
  Future<void> maybeRepairFallback(Song song) async {
    final mode = settings.fallbackBackupMode;
    if (mode == FallbackBackupMode.off) return;
    if (!song.isDirect) return;
    final primary = sourceByKey(song.sourceKey);
    if (primary == null) return;
    final fbs = fallbackSourcesOf(song.sourceKey);
    if (fbs.isEmpty) return;
    if (mode == FallbackBackupMode.wifi &&
        !await fallbackBackupWifiProbe()) {
      perfLog('fallback.skip', '非Wi-Fi/有线网络（或探测失败）');
      return;
    }
    if (mode == FallbackBackupMode.server) {
      await _requestServerFallbackBackup(song, primary, fbs);
      return;
    }
    for (final fb in fbs) {
      if (!fb.supportsWrite) continue;
      try {
        // 1 字节探针：存在即跳过，避免整曲搬运。
        try {
          await fb
              .open(song,
                  range: const IntRange(0, 1),
                  scene: TrafficScene.probe)
              .then((o) async {
            await for (final _ in o.stream) {
              break;
            }
          });
          continue;
        } catch (_) {
          // 不存在才继续复制；探针异常同样按缺失处理（404/无权限都会抛）。
        }
        final opened = await primary.open(song,
            scene: TrafficScene.fallbackRepair);
        final total = opened.totalLength ?? song.fileSize;
        final ref = song.sourceRef;
        final parent = refParent(ref);
        final filename = refLeaf(ref);
        if (filename.isEmpty || filename.contains('..')) continue;
        await fb.uploadFile(parent, filename, fb.kind == SourceKind.local
            ? opened.stream : countTrafficStream(opened.stream,
                TrafficScene.fallbackRepair, direction: TrafficDirection.up,
                sourceKey: fb.key, songKey: song.uid), total);
      } catch (_) {
        // 单备失败不影响其他备。
      }
    }
  }

  bool? _serverBackupAvailable;
  DateTime? _serverBackupCheckedAt;

  Future<bool> _serverBackupSupported() async {
    final api = _api;
    if (api == null || api.baseUrl.isEmpty) return false;
    final now = DateTime.now();
    final checkedAt = _serverBackupCheckedAt;
    if (_serverBackupAvailable != null &&
        checkedAt != null &&
        now.difference(checkedAt) < const Duration(minutes: 5)) {
      return _serverBackupAvailable!;
    }
    try {
      final meta = await api.fetchServerMeta();
      final cap = meta?['fallbackBackup'];
      final ok = cap is Map && cap['available'] == true;
      _serverBackupAvailable = ok;
      _serverBackupCheckedAt = now;
      return ok;
    } catch (_) {
      // 服务端不可达/未配对：跳过（不回退本机复制）；不缓存失败，恢复后可立即重试。
      return false;
    }
  }

  Future<void> _requestServerFallbackBackup(
      Song song, MusicSource primary, List<MusicSource> fbs) async {
    final api = _api;
    if (api == null || api.baseUrl.isEmpty) return;
    if (!await _serverBackupSupported()) {
      perfLog('fallback.serverSkip', '服务端不可达/不支持');
      return;
    }
    final sourceOrigin = primary.proxyOrigin(song);
    if (sourceOrigin == null || sourceOrigin.isEmpty) {
      perfLog('fallback.serverSkip', '主源无代理 origin key=${song.sourceKey}');
      return;
    }
    Map<String, String> sourceHeaders;
    try {
      sourceHeaders = await primary.proxyAuthHeaders(song, method: 'POST');
    } catch (e) {
      perfLog('fallback.serverSkip', '主源凭据失败: $e');
      return;
    }
    for (final fb in fbs) {
      if (!fb.supportsWrite) continue;
      final targetOrigin = fb.proxyOrigin(song);
      if (targetOrigin == null || targetOrigin.isEmpty) continue;
      try {
        final targetHeaders = await fb.proxyAuthHeaders(song, method: 'POST');
        final headers = <String, String>{
          ...sourceHeaders,
          ...backupTargetHeaders(targetHeaders),
        };
        await api.createBackupJob(
          body: {
            'source_origin': sourceOrigin,
            'target_origin': targetOrigin,
            if (song.fileSize > 0) 'expected_size': song.fileSize,
          },
          headers: headers,
        );
        perfLog('fallback.serverJob', 'ref=${song.sourceRef} target=${fb.key}');
      } catch (e) {
        perfLog('fallback.serverFail', 'target=${fb.key} $e');
      }
    }
  }

  Future<void> addWebdav({
    required String name,
    required String baseUrl,
    String username = '',
    String password = '',
    SourceRoute route = SourceRoute.direct,
    List<Map<String, dynamic>> fallbacks = const [],
  }) async {
    final key = _webdavKey(name);
    if (_sources.any((s) => s.key == key)) {
      throw StateError('已存在同名播放源');
    }
    _webdavPwds[key] = password;
    await secrets.setWebdavPassword(key, password);
    final sanitizedFbs = await _persistFallbackSecrets(key, fallbacks);
    // config 不含密码（明文收敛到 SecretStore）；route 随配置持久化并同步。
    final cfg = <String, dynamic>{
      'name': name,
      'baseUrl': baseUrl,
      'username': username,
      'route': route.name,
      if (sanitizedFbs.isNotEmpty) 'fallbacks': sanitizedFbs,
    };
    _sources.add(_buildDirect(kind: 'webdav', key: key, name: name, cfg: cfg));
    await index.upsertSource(key, 'webdav', name, jsonEncode(cfg));
    await index.ensureSourceUuid(key);
    await _emitSource(SyncEventTypes.sourceCreate, key);
    restartAutoScan();
    notifyListeners();
  }

  /// 新增本地文件夹源（本地只做主源，仍可配远端备用）。
  Future<void> addLocal({
    required String name,
    required String path,
    List<Map<String, dynamic>> fallbacks = const [],
  }) async {
    final key = _localKey(name);
    if (_sources.any((s) => s.key == key)) {
      throw StateError('已存在同名播放源');
    }
    final sanitizedFbs = await _persistFallbackSecrets(key, fallbacks);
    final cfg = <String, dynamic>{
      'name': name,
      'path': path,
      if (sanitizedFbs.isNotEmpty) 'fallbacks': sanitizedFbs,
    };
    _sources.add(_buildDirect(kind: 'local', key: key, name: name, cfg: cfg));
    await index.upsertSource(key, 'local', name, jsonEncode(cfg));
    restartAutoScan();
    notifyListeners();
  }

  /// 新增文件级本地源（鸿蒙 6 手机/平板无系统文件夹选择能力时的降级形态）。
  ///
  /// 配置为 `{"mode":"files","files":[...]}`；不写 path、不参与跨设备同步、
  /// 不可做备用源。已持久化授权的文件 URI 存配置，进程重启后扫描/播放前
  /// 由 [OhosPlatformBridge.ensureUrisActivated] 激活。
  Future<void> addLocalFiles({
    required String name,
    required List<LocalFileEntry> files,
    List<Map<String, dynamic>> fallbacks = const [],
  }) async {
    final key = _localKey(name);
    if (_sources.any((s) => s.key == key)) {
      throw StateError('已存在同名播放源');
    }
    if (files.isEmpty) throw StateError('请至少选择一个音频文件');
    final sanitizedFbs = await _persistFallbackSecrets(key, fallbacks);
    final cfg = <String, dynamic>{
      'name': name,
      ...localFilesConfig(files),
      if (sanitizedFbs.isNotEmpty) 'fallbacks': sanitizedFbs,
    };
    _sources.add(_buildDirect(kind: 'local', key: key, name: name, cfg: cfg));
    await index.upsertSource(key, 'local', name, jsonEncode(cfg));
    restartAutoScan();
    notifyListeners();
  }

  /// 新增 SFTP 源（阶段 7）：密码与私钥文本只存 SecretStore，配置持久化
  /// 非敏感部分（host/port/username/authMethod/path/route）并参与同步。
  Future<void> addSftp({
    required String name,
    required String host,
    int port = 22,
    String username = '',
    SftpAuthMethod authMethod = SftpAuthMethod.password,
    String password = '',
    String keyPem = '',
    String passphrase = '',
    String rootPath = '',
    SourceRoute route = SourceRoute.direct,
    List<Map<String, dynamic>> fallbacks = const [],
  }) async {
    final key = _sftpKey(name);
    if (_sources.any((s) => s.key == key)) {
      throw StateError('已存在同名播放源');
    }
    _sftpSecrets[key] = _SftpSecrets(
        password: password, keyPem: keyPem, passphrase: passphrase);
    await secrets.setSftpSecrets(key,
        password: password, keyPem: keyPem, passphrase: passphrase);
    final sanitizedFbs = await _persistFallbackSecrets(key, fallbacks);
    final cfg = <String, dynamic>{
      'name': name,
      'host': host.trim(),
      'port': port,
      'username': username.trim(),
      'authMethod': authMethod.name,
      'path': rootPath.trim(),
      'route': route.name,
      if (sanitizedFbs.isNotEmpty) 'fallbacks': sanitizedFbs,
    };
    _sources.add(_buildDirect(kind: 'sftp', key: key, name: name, cfg: cfg));
    await index.upsertSource(key, 'sftp', name, jsonEncode(cfg));
    await index.ensureSourceUuid(key);
    await _emitSource(SyncEventTypes.sourceCreate, key);
    restartAutoScan();
    notifyListeners();
  }

  /// 新增 SMB 源（阶段 4）：密码只存 SecretStore，配置持久化非敏感部分
  /// （host/share/username/path/route）并参与同步；用户名与密码双空即匿名。
  Future<void> addSmb({
    required String name,
    required String host,
    required String share,
    String username = '',
    String password = '',
    String rootPath = '',
    SourceRoute route = SourceRoute.direct,
    List<Map<String, dynamic>> fallbacks = const [],
  }) async {
    final key = _smbKey(name);
    if (_sources.any((s) => s.key == key)) {
      throw StateError('已存在同名播放源');
    }
    _smbPwds[key] = password;
    await secrets.setSmbPassword(key, password);
    final sanitizedFbs = await _persistFallbackSecrets(key, fallbacks);
    final cfg = <String, dynamic>{
      'name': name,
      'host': host.trim(),
      'share': share.trim(),
      'username': username.trim(),
      'path': rootPath.trim(),
      'route': route.name,
      if (sanitizedFbs.isNotEmpty) 'fallbacks': sanitizedFbs,
    };
    _sources.add(_buildDirect(kind: 'smb', key: key, name: name, cfg: cfg));
    await index.upsertSource(key, 'smb', name, jsonEncode(cfg));
    await index.ensureSourceUuid(key);
    await _emitSource(SyncEventTypes.sourceCreate, key);
    restartAutoScan();
    notifyListeners();
    // 排查"鸿蒙建后即失踪"：此行出现=内存+落库+通知全成功，之后若列表仍无
    // 该行，必是后续 reload 丢行（看 [direct] 忽略损坏的源配置 日志）。
    debugPrint('[direct] 新增SMB源 $key（host=$host share=$share）');
  }

  /// 编辑源：可改 名称（含 key 迁移）/ 地址或目录 / 账号 / 密码·密钥 / 播放链路。
  ///
  /// 改名会派生新的 key，[LocalIndex.renameSource] 同步迁移已索引歌曲、
  /// 收藏与歌单条目；与已有源重名时抛 [StateError]。
  Future<void> updateSource(
    String key, {
    String? name,
    String? path,
    List<LocalFileEntry>? localFiles,
    String? baseUrl,
    String? username,
    String? password,
    SourceRoute? route,
    String? host,
    String? share,
    int? port,
    SftpAuthMethod? authMethod,
    String? keyPem,
    String? passphrase,
    List<Map<String, dynamic>>? fallbacks,
  }) async {
    final row = index.getSource(key);
    if (row == null) return;
    final cfg = <String, dynamic>{};
    try {
      cfg.addAll(jsonDecode(row.config) as Map<String, dynamic>);
    } catch (_) {}
    final newName = (name ?? cfg['name'] ?? row.name).toString().trim();
    if (newName.isEmpty) throw StateError('源名称不能为空');
    cfg['name'] = newName;
    if (path != null) cfg['path'] = path;
    if (localFiles != null) {
      if (localFiles.isEmpty) throw StateError('请至少选择一个音频文件');
      cfg['mode'] = 'files';
      cfg['files'] = [for (final f in localFiles) f.toJson()];
      cfg.remove('path');
    }
    if (baseUrl != null) cfg['baseUrl'] = baseUrl;
    if (username != null) cfg['username'] = username;
    if (route != null) cfg['route'] = route.name;
    if (host != null) cfg['host'] = host;
    if (share != null) cfg['share'] = share;
    if (port != null) cfg['port'] = port;
    if (authMethod != null) cfg['authMethod'] = authMethod.name;

    final newKey = '${row.kind}:$newName';
    if (newKey != key && _sources.any((s) => s.key == newKey)) {
      throw StateError('已存在同名播放源');
    }

    // WebDAV 密码：持久化收敛到 SecretStore，config 不落地明文。
    // （仅 webdav 行；sftp 走下方三件套，避免杂散键。）
    //
    // 空串语义 = 「保留已有凭据」而非「清空」：编辑弹窗的密码框由
    // `_webdavPwds[key]` 回填，Windows/鸿蒙上 SecretStore 读取偶发失败时
    // 弹窗是空的；用户只改个名字保存，就会把可用凭据删掉，随后播放 401
    // 而扫描（旧实例）仍正常。
    if (row.kind == 'webdav' && password != null) {
      cfg.remove('password');
      final keepExisting =
          password.isEmpty && (_webdavPwds[key] ?? '').isNotEmpty;
      final effective = keepExisting ? _webdavPwds[key]! : password;
      if (keepExisting) {
        debugPrint('[direct] 编辑源保留原 WebDAV 密码（$key，提交为空串）');
      }
      if (newKey != key) {
        // 改名：先迁移旧键到新 key，再用有效密码覆盖/清理目标键。
        await secrets.migrateWebdav(key, newKey);
        _webdavPwds.remove(key);
      }
      await secrets.setWebdavPassword(newKey, effective);
      _webdavPwds[newKey] = effective;
    } else if (row.kind == 'webdav' &&
        newKey != key &&
        _webdavPwds.containsKey(key)) {
      // 仅改名未传密码：迁移内存镜像 + SecretStore 键。
      await secrets.migrateWebdav(key, newKey);
      _webdavPwds[newKey] = _webdavPwds[key]!;
      _webdavPwds.remove(key);
    }

    // SFTP 三件套：同上收敛；改名迁移三键。
    if (row.kind == 'sftp' &&
        (password != null || keyPem != null || passphrase != null)) {
      if (newKey != key) {
        await secrets.migrateSftp(key, newKey);
        _sftpSecrets.remove(key);
      }
      final cur = _sftpSecrets[newKey];
      final merged = _SftpSecrets(
        password: password ?? cur?.password ?? '',
        keyPem: keyPem ?? cur?.keyPem ?? '',
        passphrase: passphrase ?? cur?.passphrase ?? '',
      );
      _sftpSecrets[newKey] = merged;
      await secrets.setSftpSecrets(newKey,
          password: merged.password,
          keyPem: merged.keyPem,
          passphrase: merged.passphrase);
    } else if (newKey != key && _sftpSecrets.containsKey(key)) {
      await secrets.migrateSftp(key, newKey);
      _sftpSecrets[newKey] = _sftpSecrets[key]!;
      _sftpSecrets.remove(key);
    }

    // SMB 密码：同上收敛；改名迁移密码键（匿名源密码恒空，迁移即清理旧键）。
    if (row.kind == 'smb' && password != null) {
      cfg.remove('password');
      if (newKey != key) {
        await secrets.migrateSmb(key, newKey);
        _smbPwds.remove(key);
      }
      await secrets.setSmbPassword(newKey, password);
      _smbPwds[newKey] = password;
    } else if (newKey != key && _smbPwds.containsKey(key)) {
      await secrets.migrateSmb(key, newKey);
      _smbPwds[newKey] = _smbPwds[key]!;
      _smbPwds.remove(key);
    }

    // 备用源：全量替换（null=不动，用于仅改主字段的旧调用）。
    if (fallbacks != null) {
      // 改名先迁移旧槽位，再按新 key 重存（_persist 会清旧内存并写新键）。
      if (newKey != key) {
        for (var i = 0; i < kMaxFallbacks; i++) {
          await secrets.migrateWebdavFb(key, newKey, i);
          await secrets.migrateSftpFb(key, newKey, i);
          await secrets.migrateSmbFb(key, newKey, i);
        }
        _webdavFbPwds.remove(key);
        _sftpFbSecrets.remove(key);
        _smbFbPwds.remove(key);
      }
      final sanitized = await _persistFallbackSecrets(newKey, fallbacks);
      if (sanitized.isEmpty) {
        cfg.remove('fallbacks');
      } else {
        cfg['fallbacks'] = sanitized;
      }
    } else if (newKey != key) {
      // 仅改名：迁移备用槽位 + 配置内 fallbacks 原样保留。
      for (var i = 0; i < kMaxFallbacks; i++) {
        await secrets.migrateWebdavFb(key, newKey, i);
        await secrets.migrateSftpFb(key, newKey, i);
        await secrets.migrateSmbFb(key, newKey, i);
      }
      if (_webdavFbPwds.containsKey(key)) {
        _webdavFbPwds[newKey] = _webdavFbPwds[key]!;
        _webdavFbPwds.remove(key);
      }
      if (_sftpFbSecrets.containsKey(key)) {
        _sftpFbSecrets[newKey] = _sftpFbSecrets[key]!;
        _sftpFbSecrets.remove(key);
      }
      if (_smbFbPwds.containsKey(key)) {
        _smbFbPwds[newKey] = _smbFbPwds[key]!;
        _smbFbPwds.remove(key);
      }
    }

    final rebuilt = <MusicSource>[];
    for (final s in _sources) {
      if (s.key == key) {
        rebuilt.add(
            _buildDirect(kind: row.kind, key: newKey, name: newName, cfg: cfg));
      } else {
        rebuilt.add(s);
      }
    }
    _sources
      ..clear()
      ..addAll(rebuilt);
    // 配置可能变化（含备用槽）：丢掉旧缓存签名，下次播放重建实例；旧实例
    // 不主动 close，避免打断正在播放的备用线路。
    _dropFallbackCache(key);
    if (newKey != key) _dropFallbackCache(newKey);
    if (newKey != key) {
      await index.renameSource(key, newKey);
    }
    await index.upsertSource(newKey, row.kind, newName, jsonEncode(cfg));
    await _emitSource(SyncEventTypes.sourceUpdate, newKey);
    restartAutoScan();
    notifyListeners();
  }

  /// 统一保存入口（弹窗使用）：按 [kind] 与是否编辑分发到既有 add*/update。
  ///
  /// 只是一层分发，**不改任何落库语义**——SecretStore 收敛、改名 key 迁移、
  /// 备用槽位持久化仍由下面这些方法各自负责。弹窗侧因此不必再写 8 个
  /// `_isEdit × 协议` 的参数分支。
  ///
  /// [raw] 是表单的原始 Map（可含密码/密钥明文），字段口径与
  /// `SourceFormModel.toRawMap()` 一致。
  Future<void> saveSource({
    String? editKey,
    required SourceKind kind,
    required Map<String, dynamic> raw,
    required List<Map<String, dynamic>> fallbacks,
  }) async {
    String str(String k) => (raw[k] as String? ?? '').toString();
    int port() => (raw['port'] as num?)?.toInt() ?? 22;
    final route = parseSourceRoute(raw['route']);
    final authMethod = parseSftpAuthMethod(raw['authMethod']);
    final password = str('password');
    final keyPem = str('keyPem');
    final passphrase = str('passphrase');

    if (editKey != null) {
      // 编辑：name 用于改名迁移；各协议只传自己关心的字段（与旧弹窗一致）。
      final name = str('name');
      switch (kind) {
        case SourceKind.local:
          if (str('path').isNotEmpty) {
            await updateSource(editKey, name: name, path: str('path'),
                fallbacks: fallbacks);
          } else {
            await updateSource(editKey, name: name,
                localFiles: parseLocalFileEntries(raw), fallbacks: fallbacks);
          }
        case SourceKind.webdav:
          await updateSource(editKey,
              name: name,
              baseUrl: str('baseUrl'),
              username: str('username'),
              password: password,
              route: route,
              fallbacks: fallbacks);
        case SourceKind.smb:
          await updateSource(editKey,
              name: name,
              host: str('host'),
              share: str('share'),
              username: str('username'),
              password: password,
              path: str('path'),
              route: route,
              fallbacks: fallbacks);
        case SourceKind.sftp:
          await updateSource(editKey,
              name: name,
              host: str('host'),
              port: port(),
              username: str('username'),
              authMethod: authMethod,
              password: authMethod == SftpAuthMethod.password ? password : '',
              keyPem: authMethod == SftpAuthMethod.key ? keyPem : '',
              passphrase: authMethod == SftpAuthMethod.key ? passphrase : '',
              path: str('path'),
              route: route,
              fallbacks: fallbacks);
      }
      return;
    }

    // 新增：名称用于派生 key（重名会抛 StateError，与旧行为一致）。
    final name = str('name');
    switch (kind) {
      case SourceKind.local:
        if (str('path').isNotEmpty) {
          await addLocal(name: name, path: str('path'), fallbacks: fallbacks);
        } else {
          await addLocalFiles(name: name,
              files: parseLocalFileEntries(raw), fallbacks: fallbacks);
        }
      case SourceKind.webdav:
        await addWebdav(name: name,
            baseUrl: str('baseUrl'),
            username: str('username'),
            password: password,
            route: route,
            fallbacks: fallbacks);
      case SourceKind.smb:
        await addSmb(name: name,
            host: str('host'),
            share: str('share'),
            username: str('username'),
            password: password,
            rootPath: str('path'),
            route: route,
            fallbacks: fallbacks);
      case SourceKind.sftp:
        await addSftp(name: name,
            host: str('host'),
            port: port(),
            username: str('username'),
            authMethod: authMethod,
            password: authMethod == SftpAuthMethod.password ? password : '',
            keyPem: authMethod == SftpAuthMethod.key ? keyPem : '',
            passphrase: authMethod == SftpAuthMethod.key ? passphrase : '',
            rootPath: str('path'),
            route: route,
            fallbacks: fallbacks);
    }
  }

  Future<void> removeSource(String key) async {
    // 删除事件必须在删行前发：载荷里的 client_uuid / kind / address 都读自行。
    // 原先是不 await 的 fire-and-forget，与下面的 deleteSource 并行——行先没
    // 了就让 ensureSourceUuid 抛 StateError，变成未捕获的异步异常。
    try {
      await _emitSource(SyncEventTypes.sourceDelete, key);
    } catch (e) {
      // 上报失败不挡本机删除：源行删掉后服务端那条只能靠对账留墓碑。
      debugPrint('[direct] 删源同步事件入队失败（忽略）：$e');
    }
    _scanTokens[key]?.cancel();
    final gone = _watchers.where((w) => w.key == key).toList();
    for (final w in gone) {
      w.dispose();
    }
    _watchers.removeWhere((w) => gone.contains(w));
    final removedSources = _sources.where((s) => s.key == key).toList();
    _sources.removeWhere((s) => s.key == key);
    _sourcesRevision++;
    // 同名源重建后不该继承上一次的自动扫描冷却。
    _autoScannedAt.remove(key);
    for (final src in removedSources) {
      unawaited(src.close());
    }
    _dropFallbackCache(key, close: true);
    await _purgeSourceSecrets(key);
    // 源已不可播放：歌单里属于它的条目一并移除（在线时补发 item_remove，
    // 由 PlaylistStore.removeItemsOfSource 收口）。
    await playlists.removeItemsOfSource(key);
    await index.deleteSource(key);
    // 已删的源不该再出现在对账基准里（否则下次 reload 会重复通知一次）。
    _knownSourceKeys.remove(key);
    // 队列/深层历史里的死引用由播放器收口（与「其它设备同步删除」同一出口）。
    await onSourceRemoved?.call(key);
    // 曲库（歌曲/专辑/歌手/喜欢）靠 metaVersion / favoriteVersion 失效重查，
    // sourcesRevision 只服务源页的分组缓存。不递增这两个版本，删源后列表仍
    // 列着已删源的歌，点播直接抛「找不到该歌曲的播放源」。
    weight.notifyExternalWrite();
    _metaVersion++;
    _favoriteVersion++;
    notifyListeners();
  }

  /// 清掉某源在 SecretStore 的全部凭据（主源 + 每个备用槽）。
  ///
  /// 本机删除与「其它设备同步删除」共用：源行都没了，凭据留着只会变成谁也
  /// 读不到、谁也不会清的孤儿明文（WebDAV 密码 / SFTP 私钥与 passphrase /
  /// SMB 密码）。
  Future<void> _purgeSourceSecrets(String key) async {
    _webdavPwds.remove(key);
    await secrets.deleteWebdav(key);
    _sftpSecrets.remove(key);
    await secrets.deleteSftp(key);
    _smbPwds.remove(key);
    await secrets.deleteSmb(key);
    for (var i = 0; i < kMaxFallbacks; i++) {
      await secrets.deleteWebdavFb(key, i);
      await secrets.deleteSftpFb(key, i);
      await secrets.deleteSmbFb(key, i);
    }
    _webdavFbPwds.remove(key);
    _sftpFbSecrets.remove(key);
    _smbFbPwds.remove(key);
  }

  /// 硬删一首歌曲（阶段6：删除全删 + 二次确认由 UI 完成）：
  /// 先删远端/本地文件，再清本地全部痕迹（索引/权重/歌词/歌单条目/歌手映射）
  /// 与离线缓存（文件+行）。任一步失败即抛错，调用方 toast。
  Future<void> deleteSong(Song song) async {
    final src = sourceByKey(song.sourceKey);
    if (src == null) throw StateError('源不存在：${song.sourceKey}');
    if (!src.supportsWrite) throw StateError('该源不支持删除');
    await src.deleteSong(song);
    // 离线缓存：原文件行 + 转码变体行对称清理（见 CacheManager）。
    try {
      await cache.deleteSongCache(src, song);
    } catch (_) {
      // 无缓存或删文件失败不挡主流程（DB 痕迹仍要清）。
    }
    // 同步收口：为含该歌的歌单补发 item_remove（须在删行前，行还在才能查）。
    final affected = await playlists.removeSongFromAllPlaylists(song);
    await index.deleteSong(song.sourceKey, song.sourceRef);
    weight.notifyExternalWrite();
    _metaVersion++;
    if (affected.isNotEmpty) onPlaylistsChanged?.call(affected.toSet());
    notifyListeners();
  }

  /// 上传音频文件到指定目录（[parentRef] 为源内相对路径，`''` = 源根）
  /// 并增量刷新索引。返回后调用方 toast + 局部刷新；大文件流式上传不驻留内存。
  Future<void> uploadAudio(
      String sourceKey, String filename, Stream<List<int>> bytes, int length,
      {String parentRef = ''}) async {
    final src = sourceByKey(sourceKey);
    if (src == null) throw StateError('源不存在：$sourceKey');
    if (!src.supportsWrite) throw StateError('该源不支持上传');
    final action = TrafficContext.root('upload', trigger: TrafficTrigger.user);
    await action.run(() => src.uploadFile(parentRef, filename,
        src.kind == SourceKind.local ? bytes : countTrafficStream(bytes,
            TrafficScene.uploadAudio, direction: TrafficDirection.up, sourceKey: sourceKey), length));
    // 上传后增量扫描该源（新文件指纹为 added，自动落库）。
    await action.run(() => scanSource(sourceKey));
  }

  Future<void> createFolder(String sourceKey, String name,
      {String parentRef = ''}) async {
    final src = sourceByKey(sourceKey);
    if (src == null) throw StateError('源不存在：$sourceKey');
    if (!src.supportsWrite) throw StateError('该源不支持新建文件夹');
    await src.createFolder(parentRef, name);
    // 记录「应用内新建过的文件夹」：空文件夹不在索引里，逐级浏览靠它显示。
    final path = normalizeDir(parentRef.isEmpty ? name : '$parentRef/$name');
    if (path.isNotEmpty) settings.addSourceCreatedFolder(sourceKey, path);
    notifyListeners();
  }

  Future<ScanSummary>? _inFlightScan;

  /// 扫描指定源（增量：mtime/size/etag 未变快速跳过，零音频下载）。
  /// 并发保护：同一时刻仅允许一次扫描在飞，重复触发复用同一 Future，
  /// 避免「自动扫描」与手动扫描叠加造成重复探测。
  Future<ScanSummary> scanSource(String key) {
    final existing = _inFlightScan;
    if (existing != null) return existing;
    final token = ScanToken();
    _scanTokens[key] = token;
    _scanningNow = true;
    final scan = TrafficContext.current?.child('scan', purpose: TrafficPurpose.scan) ??
        TrafficContext.root('scan', trigger: TrafficTrigger.user, purpose: TrafficPurpose.scan);
    final f = scan.run(() => _doScan(key, token));
    _inFlightScan = f;
    return f.whenComplete(() {
      _scanTokens.remove(key);
      _inFlightScan = null;
      _scanningNow = false;
      _lastProgress = null;
      notifyListeners();
    });
  }

  Future<ScanSummary> _doScan(String key, ScanToken token) async {
    final src = sourceByKey(key);
    if (src == null || !src.supportsDirect) {
      throw StateError('$key 不支持直连扫描');
    }
    // 「仅 Wi-Fi 扫描」= 只在非流量网络（Wi-Fi/有线）下扫描；移动端生效，桌面忽略。
    final mobile = Platform.isAndroid || Platform.isIOS || isOhos;
    if (settings.scanWifiOnly &&
        mobile &&
        !await NetworkInfo.isUnmetered(onUnknown: true)) {
      throw StateError('已开启「仅 Wi-Fi 扫描」，当前正在使用移动数据');
    }
    scanning = true;
    error = null;
    notifyListeners();
    try {
      await index.updateSourceScan(key, 'scanning');
      // 扫描方式写死「快速：只建索引」（原「扫描模式 / 读取音频头部 / 提取内嵌封面」
      // 三个设置项已随之删除）：PROPFIND/枚举拿到 ref/size/mtime/etag 就落库，一个
      // 字节的音频内容都不读，零读头请求。元数据与封面交给播放时补读与后台补读——
      // 那两条链路知道歌马上要放，按结构定位后精确读取（见 readAudioMeta），比在
      // 首扫里对整库盲目读头划算。代价：首扫没有时长，故时长过滤要等补读到时长后
      // 才生效（见设置项文案）。
      final summary = await src.scan(
        options: ScanOptions(
          minSizeBytes: settings.scanIgnoreMinSizeBytes,
          minDurationSec: settings.scanIgnoreMinDurationSec,
        ),
        token: token,
        onProgress: (p) {
          // 节流：距上次通知 >250ms 或进度比例/阶段发生变化时才通知 UI。
          final now = DateTime.now();
          final prevValue = _lastProgress?.value;
          final pv = p.value;
          final changed =
              p.listing != (_lastProgress?.listing ?? false) || pv != prevValue;
          if (now.difference(_lastProgressNotify).inMilliseconds >= 250 ||
              changed) {
            _lastProgressNotify = now;
            _lastProgress = p;
            _scanProgress.add(p);
            notifyListeners();
          }
        },
      );
      await index.updateSourceScan(key, token.cancelled ? 'cancelled' : 'done');
      // 取消的半途扫描不产生 missing（commitScan 已保证），这里再兜一层。
      final missing = token.cancelled ? const <String>[] : summary.missingRefs;
      if (missing.isNotEmpty) {
        final refs = missing.toSet();
        try {
          // 先清库里的断点/深历史死引用，再让播放器清运行时队列。
          await index.pruneUnavailable(key, refs);
          await onSongsMissing?.call(key, refs);
        } catch (e) {
          debugPrint('[direct] missing 队列收口失败（忽略）：$e');
        }
      }
      // 扫描有增/改/删/missing → 元数据版本自增（全局库/LibraryProvider 就地刷新）。
      // 只删不增也要刷新：否则被剔除的曲目会留在列表里直到下次整库重载。
      if (summary.added > 0 ||
          summary.updated > 0 ||
          summary.removed > 0 ||
          missing.isNotEmpty) {
        _metaVersion++;
        _reconcileArtists();
      }
      if (summary.updated > 0) {
        // 快速扫描只更新指纹；变动行已标 meta_read=0，立即排队重读，
        // 不再等下一次切歌/播放。
        enrichUnreadInBackground();
      }
      return ScanSummary(
        added: summary.added,
        removed: summary.removed,
        updated: summary.updated,
        unchanged: summary.unchanged,
        total: summary.total,
        cancelled: token.cancelled,
        missingRefs: missing,
      );
    } catch (e) {
      error = e.toString();
      await index.updateSourceScan(key, 'failed');
      rethrow;
    } finally {
      scanning = false;
      notifyListeners();
    }
  }

  /// 「忽略音频（时长/大小）」读取期过滤（改进.txt 功能6）：已入库歌曲
  /// 按当前设置即时过滤；设置本身就是阈值，0=关。
  ({int minDurationSec, int minSizeBytes}) get _ignoreFilters => (
        minDurationSec: settings.scanIgnoreMinDurationSec,
        minSizeBytes: settings.scanIgnoreMinSizeBytes,
      );

  /// 检索某源索引的歌（本地索引）。
  List<Song> songsOf(String? sourceKey, {String? query}) {
    if (sourceKey == null) return const [];
    final f = _ignoreFilters;
    return index.searchSongs(
        sourceKey: sourceKey,
        query: query,
        minDurationSec: f.minDurationSec,
        minSizeBytes: f.minSizeBytes);
  }

  int countOf(String sourceKey) {
    final f = _ignoreFilters;
    return index.countSongs(sourceKey,
        minDurationSec: f.minDurationSec, minSizeBytes: f.minSizeBytes);
  }

  /// 所有直连源本地索引歌曲的总和（供全局图库合并）。
  List<Song> allSongs({String? query}) {
    final f = _ignoreFilters;
    final out = <Song>[];
    for (final s in _sources) {
      out.addAll(index.searchSongs(
          sourceKey: s.key,
          query: query,
          minDurationSec: f.minDurationSec,
          minSizeBytes: f.minSizeBytes));
    }
    return out;
  }

  /// 启动/刷新用的后台快照读：歌曲 + 专辑 + 歌手分组在后台 isolate 完成，
  /// UI isolate 不做 SELECT/映射/分组（消除启动两秒卡顿的来源）。
  Future<LibrarySnapshot> librarySnapshotInBackground({String? query}) {
    final f = _ignoreFilters;
    return index.librarySnapshotInBackground(
      sourceKeys: [for (final s in _sources) s.key],
      query: query,
      artistSort: settings.sortArtists,
      minDurationSec: f.minDurationSec,
      minSizeBytes: f.minSizeBytes,
    );
  }

  /// 身份解析完成后的轻量刷新：只重算歌手分组（同样在后台 isolate）。
  Future<ArtistSnapshot> artistGroupsInBackground({String? query}) {
    final f = _ignoreFilters;
    return index.artistGroupsInBackground(
      query: query,
      sort: settings.sortArtists,
      minDurationSec: f.minDurationSec,
      minSizeBytes: f.minSizeBytes,
    );
  }

  /// 所有直连源歌曲总数。
  int get allSongsCount {
    final f = _ignoreFilters;
    var n = 0;
    for (final s in _sources) {
      n += index.countSongs(s.key,
          minDurationSec: f.minDurationSec, minSizeBytes: f.minSizeBytes);
    }
    return n;
  }

  /// 收藏统一收口到 play_meta；收藏直连歌自动后台缓存。
  Future<void> setFavorite(Song s, bool fav) async {
    if (fav) {
      await weight.setLiked(s);
    } else {
      await weight.setUnliked(s);
    }
    _favoriteVersion++;
    _emit();
    // 自动缓存喜欢的直连歌（LRU 淘汰见 CacheManager，stage2.md §6）。
    if (fav && s.isDirect) {
      unawaited(cache.autoCacheIfNeeded(sourceByKey(s.sourceKey), s,
          becameFavorite: true));
    }
  }

  /// 全部已收藏歌曲（统一来自 play_meta 快照，忽略音频规则仅作用于直连歌）。
  List<Song> favoriteSongs() {
    final f = _ignoreFilters;
    return index.likedSongs(
        minDurationSec: f.minDurationSec, minSizeBytes: f.minSizeBytes);
  }

  /// 是否处于「不喜欢」态（权重锁定 [SongWeightStore.dislikedFactor] = 0.1）。
  bool isDisliked(Song s) => weight.isDisliked(s);

  /// 手动「不喜欢」开关：开 → 权重降到 0.1（低于自动调权下限的特殊档）并锁定；
  /// 关 → 解锁回到 1.0。
  Future<void> setDisliked(Song s, bool disliked) async {
    await weight.setDisliked(s, disliked);
    _favoriteVersion++;
    _emit();
  }

  /// 用户手动修改歌曲元数据（标题/歌手/专辑/专辑歌手/年份）。
  ///
  /// 落库并标记扫描保护；字段语义：null=不修改，''=清空为未知，其余=新值；
  /// 年份用 [year]/[clearYear]（null 且不清=不修改）。
  /// 返回刷新后的歌曲（供播放队列/当前歌曲同步），失败返回 null。
  Future<Song?> updateSongMeta(Song s,
      {String? title,
      String? artist,
      String? album,
      String? albumArtist,
      int? year,
      bool clearYear = false}) async {
    await index.updateSongUserMeta(s.sourceKey, s.sourceRef,
        title: title,
        artist: artist,
        album: album,
        albumArtist: albumArtist,
        year: year,
        clearYear: clearYear);
    _metaVersion++;
    _favoriteVersion++;
    // 改了歌手名 → 身份映射要跟着校准，否则歌手页/计数还挂在旧身份上。
    if (artist != null) {
      _reconcileArtists();
    }
    notifyListeners();
    return index.songByRef(s.sourceKey, s.sourceRef);
  }

  /// 手动缓存（列表菜单/播放页）：只缓存**原文件**（离线兜底），不碰转码
  /// 变体——变体是预载路径按当前设置取用的行为（见 [preloadSong]），两条路
  /// 有意分开。失败抛给调用方（UI 提示），与其他两条路静默的语义不同。
  Future<void> cacheSong(MusicSource src, Song s) async {
    await TrafficContext.root('cache', trigger: TrafficTrigger.user,
        songKey: s.uid, purpose: TrafficPurpose.cache)
        .run(() => src.cacheSong(s, kind: CacheEntryKind.user));
    final key = cache.cacheKeyOf(src, s);
    if (key != null) {
      // 已有预载原文件时源侧 isCached 会短路：把它升级为真正的用户缓存。
      await index.setCacheKind(key, CacheEntryKind.user);
    }
    // 已缓存的歌（源侧 isCached 短路）在此刷新访问时间；新下载的 commit 已写
    // now——两条都保证它排 LRU 队尾。**不要动 currentCacheKey**：那是「正在
    // 播放」的豁免槽，手动缓存不是当前播放，顶掉它会让真正在播的歌失去保护
    //（预载同理，见 preloadSong）。本轮淘汰保护这份刚缓存的歌：按歌曲数据
    // 排序时它可能很弱，不能被用户操作刚写完就删掉。
    cache.touch(src, s);
    await cache.deleteVariantsOf(src, s);
    await cache.evictIfNeeded(protectKey: key);
    notifyListeners();
  }

  /// 预载指定歌曲（完整下载整曲）：
  /// 开关关闭/非直连歌/已缓存直接返回；下载后按歌曲数据淘汰（预载条目受保护）。
  /// 由 [_scheduleNextTrack] 以 [DirectTaskPriority.nextAudio] 排队调用
  /// （原先是切歌时直接并发开跑，会跟当前曲的补读抢同一条链路）。
  ///
  /// 已经用户缓存的下一首无需预载：只刷新访问时间并登记 LRU 保护。
  /// 转码开时预载与**当前设置一致的转码变体**；失败不回退原文件，只对
  /// 429/502/网络类瞬态错误做有界延迟重试（见 [_schedulePreloadRetry]）。
  /// 转码关时预载原文件（标记 [CacheEntryKind.preloadOrigin]，不算“已缓存”）。
  Future<void> preloadSong(Song s,
      {bool Function()? shouldAbort, int attempt = 0}) async {
    if (!settings.preloadNext) return;
    if (!s.isDirect) return;
    final src = sourceByKey(s.sourceKey);
    if (src == null) return;
    final baseKey = cache.cacheKeyOf(src, s);

    // 缓存是缓存，预载是预载：用户缓存命中即视为预载完成，不再下载。
    final userCached = await src.userCachedFilePath(s);
    if (userCached != null) {
      if (baseKey != null) {
        index.touchCache(baseKey);
        cache.preloadCacheKey = baseKey;
      }
      return;
    }

    if (await _shouldPreloadTranscode(src)) {
      final vkey = await _transcodeKeyOf(src, s);
      if (vkey != null) {
        try {
          final existing = index.cachedPath(vkey);
          if (existing != null) {
            // 变体已缓存：只刷新访问时间并登记保护，不再下载。
            // key 打后 8 位：与播放侧“无变体缓存”行对照，排查预载/播放 key 不一致。
            debugPrint('[preload] 变体命中《${s.title}》'
                ' key=…${vkey.substring(vkey.length - 8)}');
            index.touchCache(vkey);
            cache.preloadCacheKey = vkey;
            return;
          }
          final q = settings.transcodeQuality;
          final stored = await _downloadTranscodeVariant(s, src, vkey,
              bitrate: q.bitrate,
              format: q.codec,
              loudnorm: settings.transcodeLoudnorm,
              shouldAbort: shouldAbort);
          if (!stored) {
            // 下载期间用户缓存了同一首：变体已丢弃，改保护用户缓存。
            final nowUser = await src.userCachedFilePath(s);
            if (nowUser != null && baseKey != null) {
              index.touchCache(baseKey);
              cache.preloadCacheKey = baseKey;
            }
            return;
          }
          index.touchCache(vkey);
          cache.preloadCacheKey = vkey;
          await cache.evictIfNeeded(protectKey: vkey);
          return;
        } on PreloadAbortedException {
          // 下一首变了，这份预载作废：不提示、不重试。
          debugPrint('[preload] 放弃预载《${s.title}》（下一首已变）');
          return;
        } catch (e) {
          // 变体预载失败不回退原文件（避免偷偷把歌变成原文件缓存）。
          // 原因必须带上（状态码/网络错，否则 429/502/401 全一个样没法查）。
          debugPrint('[preload] 变体预载失败《${s.title}》'
              '（第 ${attempt + 1} 次）: $e');
          if (attempt < _kPreloadMaxRetries && _isRetryablePreloadError(e)) {
            _schedulePreloadRetry(s, attempt + 1, _retryDelayFor(e, attempt));
          }
          return;
        }
      }
    }

    // 转码关（或条件不满足）：预载原文件；它是预载产物，不计入用户缓存。
    try {
      final existing = await src.cachedFilePath(s);
      if (existing != null) {
        cache.touch(src, s);
        cache.preloadCacheKey = baseKey;
        return;
      }
      await src.cacheSong(s,
          shouldAbort: shouldAbort, kind: CacheEntryKind.preloadOrigin);
      if (baseKey != null) index.touchCache(baseKey);
      cache.preloadCacheKey = baseKey;
      await cache.evictIfNeeded(protectKey: baseKey);
    } on PreloadAbortedException {
      // 下一首变了，这份预载作废：不提示、不重试（缓存目录里的半截临时文件
      // 已由 cacheSong 自己清掉）。
      debugPrint('[preload] 放弃预载《${s.title}》（下一首已变）');
    } catch (_) {
      // 预载失败静默，不影响当前播放。
    }
  }

  /// 变体预载最大重试次数（不含首轮）。
  static const int _kPreloadMaxRetries = 2;

  Timer? _preloadRetryTimer;

  /// 只重试瞬态失败：429 并发满、502 回源失败、客户端网络错误。
  /// 503 无 ffmpeg、401/403/400 配置/权限问题重试没有意义。
  bool _isRetryablePreloadError(Object e) {
    if (e is TranscodePreloadException) {
      return e.statusCode == 429 ||
          (e.statusCode >= 500 && e.statusCode != 503);
    }
    return e is SocketException || e is HttpException || e is TimeoutException;
  }

  /// 429 优先用服务端的 Retry-After；其余按 5s/10s 退避。
  Duration _retryDelayFor(Object e, int attempt) {
    if (e is TranscodePreloadException &&
        e.statusCode == 429 &&
        e.retryAfter != null) {
      final d = e.retryAfter!;
      if (d < const Duration(seconds: 1)) return const Duration(seconds: 1);
      if (d > const Duration(seconds: 30)) return const Duration(seconds: 30);
      return d;
    }
    return attempt <= 0
        ? const Duration(seconds: 5)
        : const Duration(seconds: 10);
  }

  /// 延迟重投，不在串行队列任务里 sleep（否则会堵住下一首元数据/全库补读）。
  /// 到点后按票据校验：换歌或重新调度的预载会让本次重试自动失效。
  void _schedulePreloadRetry(Song s, int attempt, Duration delay) {
    if (_preloadAborted) return;
    final ticket = _preloadTicket;
    _preloadRetryTimer?.cancel();
    _preloadRetryTimer = Timer(delay, () {
      _preloadRetryTimer = null;
      if (_preloadAborted || ticket != _preloadTicket) return;
      if (!settings.preloadNext) return;
      final key = s.uid;
      tasks.submit(DirectTaskPriority.nextAudio,
          key: 'nextAudio/$key',
          body: () => (TrafficContext.current?.child('retry') ??
              TrafficContext.root('retry', songKey: s.uid, trigger: TrafficTrigger.automatic))
              .run(() => _runPreloadRetry(s, ticket, attempt)));
    });
  }

  Future<void> _runPreloadRetry(Song s, int ticket, int attempt) async {
    if (_preloadAborted || ticket != _preloadTicket) return;
    await preloadSong(s,
        shouldAbort: () => _preloadAborted || ticket != _preloadTicket,
        attempt: attempt);
  }

  /// 该源当前是否应走转码变体预载（与播放侧 [shouldUseTranscode] 同口径）。
  Future<bool> _shouldPreloadTranscode(MusicSource src) async {
    final api = _api;
    if (api == null) return false;
    return shouldUseTranscode(
      enabled: await settings.resolveTranscodeEnabled(),
      apiBaseUrl: api.baseUrl,
      src: src,
    );
  }

  /// 当前设置下该歌的转码变体缓存 key（条件不满足返回 null）。
  Future<String?> _transcodeKeyOf(MusicSource src, Song s) async {
    if (!await _shouldPreloadTranscode(src)) return null;
    final q = settings.transcodeQuality;
    return cache.transcodeCacheKeyOf(src, s,
        bitrate: q.bitrate,
        loudnorm: settings.transcodeLoudnorm,
        format: q.codec);
  }

  /// 仅按开关/源类型算变体 key（不看实时 Wi-Fi 状态）：同步路径（[onTrackPlaying]）
  /// 判断当前播放是否可能是转码变体，用于缓存保护。
  String? _transcodeVariantKeyStatic(MusicSource src, Song s) {
    final api = _api;
    if (api == null) return null;
    if (!shouldUseTranscode(
      enabled: settings.transcodeEnabled,
      apiBaseUrl: api.baseUrl,
      src: src,
    )) {
      return null;
    }
    final q = settings.transcodeQuality;
    return cache.transcodeCacheKeyOf(src, s,
        bitrate: q.bitrate,
        loudnorm: settings.transcodeLoudnorm,
        format: q.codec);
  }

  /// 与当前转码设置一致的变体缓存路径（无则 null，供播放侧装载秒开）。
  Future<String?> cachedTranscodePath(MusicSource src, Song s) async {
    final k = await _transcodeKeyOf(src, s);
    if (k == null) return null;
    return index.cachedPath(k);
  }

  /// 后台下载转码变体（Bearer + 回源鉴权头直调转码端点，流式落盘）：
  /// 块粒度轮询 [shouldAbort]（换歌作废，半截文件自清）；非 200 抛
  /// [TranscodePreloadException]（带状态码与 Retry-After 供有界重试）。
  /// 返回 false 表示下载期间用户已缓存同一首，变体被丢弃。
  Future<bool> _downloadTranscodeVariant(
      Song s, MusicSource src, String variantKey,
      {required int bitrate,
      required String format,
      required String loudnorm,
      bool Function()? shouldAbort}) async {
    final api = _api;
    if (api == null || api.baseUrl.isEmpty) {
      throw StateError('transcode api 不可用');
    }
    final origin = src.proxyOrigin(s);
    if (origin == null) throw StateError('该源无代理 origin');
    final turl = api.transcodeStreamUrl(origin, bitrate,
        format: format, loudnorm: loudnorm);
    if (turl == null) throw StateError('转码 URL 构造失败');
    if (index.isCached(variantKey)) return true;
    final headers = <String, String>{};
    try {
      final token = await api.getAccessToken();
      if (token != null && token.isNotEmpty) {
        headers['Authorization'] = 'Bearer $token';
      }
    } catch (_) {}
    headers.addAll(await src.proxyAuthHeaders(s));
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    final tmp = File(p.join(index.cacheDir, '.tmp-$variantKey'));
    var committed = false;
    try {
      final req = await client.getUrl(Uri.parse(turl));
      headers.forEach(req.headers.set);
      final resp = await req.close();
      if (resp.statusCode != 200) {
        final retryAfter = parseRetryAfter(resp.headers.value('retry-after'));
        try {
          await countTrafficStream(resp, TrafficScene.preload, sourceKey: 'server',
              songKey: s.uid, route: TrafficRoute.transcode,
              completed: TrafficStatus.failed).drain<void>();
        } catch (_) {}
        throw TranscodePreloadException(resp.statusCode,
            retryAfter: retryAfter);
      }
      // 大缓冲顺序写（同 WebDAV cacheSong 口径：攒够 1MB 再落盘）。
      final sink = tmp.openSync(mode: FileMode.write);
      final buf = BytesBuilder(copy: false);
      var total = 0;
      try {
        await for (final chunk in countTrafficStream(resp, TrafficScene.preload,
            sourceKey: 'server', songKey: s.uid, route: TrafficRoute.transcode)) {
          if (shouldAbort?.call() == true) {
            throw const PreloadAbortedException();
          }
          buf.add(chunk);
          total += chunk.length;
          if (buf.length >= (1 << 20)) {
            sink.writeFromSync(buf.takeBytes());
          }
        }
        if (buf.isNotEmpty) sink.writeFromSync(buf.takeBytes());
      } finally {
        sink.closeSync();
      }
      final baseKey = cache.cacheKeyOf(src, s);
      // 下载期间用户手动缓存了同一首：用户缓存优先，变体不再需要。
      if (baseKey != null &&
          index.cachedPath(baseKey, kind: CacheEntryKind.user) != null) {
        return false;
      }
      await index.cacheCommit(variantKey, tmp.path, total,
          sourceKey: src.key,
          songRef: s.sourceRef,
          kind: CacheEntryKind.preloadVariant,
          variantOf: baseKey);
      committed = true;
      debugPrint('[preload] 变体已缓存《${s.title}》$format'
          '${bitrate > 0 ? ' ${bitrate}k' : ''}/$loudnorm'
          ' key=…${variantKey.substring(variantKey.length - 8)}');
      return true;
    } finally {
      client.close(force: true);
      if (!committed && tmp.existsSync()) {
        try {
          tmp.deleteSync();
        } catch (_) {}
      }
    }
  }

  /// 预载票据：换歌时作废在途的那一份（见 [_scheduleNextTrack]）。
  /// 用自增票据而不是一个布尔位——新预载开始时会清位，若只靠布尔位，
  /// 老预载下一轮轮询就会看到「已恢复」而继续下载，白占连接。
  int _preloadTicket = 0;
  bool _preloadAborted = false;

  Future<void> _runPreloadTask(Song s) async {
    final ticket = ++_preloadTicket;
    _preloadAborted = false;
    await preloadSong(s,
        shouldAbort: () => _preloadAborted || ticket != _preloadTicket);
  }

  String? cachedPathOf(MusicSource src, Song s) {
    final k = cache.cacheKeyOf(src, s);
    return k == null ? null : index.cachedPath(k);
  }

  // ---------- 歌词时间轴平移（桌面歌词工具栏 / 切歌写回） ----------

  /// 待按保存方式写回的歌曲（`sourceKey\u0000sourceRef`）。
  ///
  /// 桌面歌词工具栏只先写应用缓存，保证播放页/悬浮层立即对齐；真正的
  /// `.lrc` / 内嵌写回留到切歌后执行（不在播放中触碰源文件）。
  final Set<String> _pendingLyricWrites = {};

  /// 写回串行链：内嵌可能很慢，连切多首时按顺序处理，避免并发改写文件。
  Future<void> _lyricWriteChain = Future<void>.value();

  static String _lyricWriteKey(Song s) => '${s.sourceKey}\u0000${s.sourceRef}';

  /// 整体平移歌词时间轴：delta 为正推迟、为负提前。
  ///
  /// 只写应用缓存并登记待写回；返回是否实际发生变化（无歌词、纯文本、
  /// 已到最早时间戳时返回 false）。
  Future<bool> shiftLyricsTimeline(Song song, Duration delta) async {
    final raw = index.lyricsOf(song.sourceKey, song.sourceRef);
    if (raw == null || raw.isEmpty) return false;
    final shifted = shiftLyricTimeline(raw, delta);
    if (shifted == raw) return false;
    await index.setLyrics(song.sourceKey, song.sourceRef, shifted);
    // 逐字数据必须同步平移，否则调完时间轴后逐字会整体错位。
    final tokens = index.tokensOf(song.sourceKey, song.sourceRef);
    if (tokens != null) {
      await index.setTokens(
          song.sourceKey, song.sourceRef, shiftEnhancedLrcTimeline(tokens, delta));
    }
    // 罗马音同样是按行时间对齐的独立 LRC：漏掉它会让罗马音整体错位。
    final romaji = index.romajiOf(song.sourceKey, song.sourceRef);
    if (romaji != null) {
      await index.setRomaji(
          song.sourceKey, song.sourceRef, shiftLyricTimeline(romaji, delta));
    }
    _pendingLyricWrites.add(_lyricWriteKey(song));
    notifySongMetaChanged();
    return true;
  }

  /// 切歌后触发一次待写回队列；不阻塞切歌本身。
  void _scheduleLyricWriteback() {
    if (_pendingLyricWrites.isEmpty) return;
    _lyricWriteChain = _lyricWriteChain.then((_) => _flushPendingLyricWrites());
    // 兜底：队列本身异常也不能卡死后续切歌的写回。
    _lyricWriteChain = _lyricWriteChain.catchError((Object e) {
      debugPrint('[lyrics] 切歌写回队列异常（忽略）: $e');
    });
  }

  /// 按当前保存方式写回：sidecar 写 `.lrc`，embed 内嵌到音频文件。
  ///
  /// 正在播放的歌曲跳过（留到下次切歌）；失败保留待写回，下次再试。
  Future<void> _flushPendingLyricWrites() async {
    if (_pendingLyricWrites.isEmpty) return;
    final keys = _pendingLyricWrites.toList(growable: false);
    for (final key in keys) {
      final sep = key.indexOf('\u0000');
      if (sep <= 0) {
        _pendingLyricWrites.remove(key);
        continue;
      }
      final sourceKey = key.substring(0, sep);
      final ref = key.substring(sep + 1);
      if (sourceKey == _playingSourceKey && ref == _playingRef) continue;

      _pendingLyricWrites.remove(key);
      final song = index.songByRef(sourceKey, ref);
      final content = index.lyricsOf(sourceKey, ref);
      if (song == null || content == null || content.isEmpty) continue;
      final src = sourceByKey(sourceKey);
      if (src == null) continue;

      try {
        switch (settings.onlineMetaSaveMode) {
          case OnlineMetaSaveMode.appCache:
            break;
          case OnlineMetaSaveMode.sidecar:
            await OnlineMetaService(index: index, settings: settings)
                .applyLyrics(
              song,
              content,
              src: src,
              romaji: index.romajiOf(sourceKey, ref),
              replaceRomaji: true,
              tokens: index.tokensOf(sourceKey, ref),
              replaceTokens: true,
            );
          case OnlineMetaSaveMode.embed:
            if (!song.isDirect ||
                !src.supportsWrite ||
                !TagEmbedService.supportsFormat(song)) {
              break;
            }
            await TagEmbedService(
                    index: index,
                    settings: settings,
                    api: api,
                    cache: cache)
                .embedSong(
              song,
              src,
              // 下载/改标签期间用户切回本曲：写盘前放弃，避免改正在播放的文件。
              beforeWrite: () async {
                if (_playingSourceKey == song.sourceKey &&
                    _playingRef == song.sourceRef) {
                  throw StateError('歌曲重新开始播放');
                }
              },
            );
            notifySongMetaChanged();
        }
      } catch (e) {
        // 网络/源站临时失败：留到下一次切歌再试。
        _pendingLyricWrites.add(key);
        debugPrint('[lyrics] 切歌写回失败（稍后重试）《${song.title}》: $e');
      }
    }
  }

  /// 播放某直连歌时登记其缓存访问时间与当前 key（LRU 保留当前播放），
  /// 并按优先级重排「下一首」与全库后台补读（[DirectTaskQueue]）。
  ///
  /// [next] 是当前模式下接下来会播的那首（单曲循环为 null）：它要排在当前曲
  /// 元数据之后、全库后台补读之前。接线见 main.dart，由播放器算出后传入。
  void onTrackPlaying(MusicSource src, Song s, {Song? next}) {
    // 起播关键窗口：远端元数据/歌词补读已在 PlayerProvider 内部延后，这里再让
    // 全库后台补读与歌手解析暂停片刻，避免和起播/齐播时间线撞在一起。
    _playbackQuiet = true;
    _playbackQuietTimer?.cancel();
    _playbackQuietTimer = Timer(playbackQuietWindow, () {
      _playbackQuiet = false;
      _playbackQuietTimer = null;
    });
    _playingTraffic = TrafficContext.current ?? TrafficContext.root('play', songKey: s.uid);
    // 新曲起播：把上一首待写回的歌词按当前保存方式落到源上（异步，不阻塞）。
    _scheduleLyricWriteback();
    // 按播放装载顺序确定实际在用的缓存 key：用户缓存 → 当前设置变体 →
    // 预载原文件/无缓存（base）。正在播放的变体也必须由 currentCacheKey 保护，
    // 否则下一首预载完成、preloadCacheKey 移走后它会被 LRU 清掉。
    final baseKey = cache.cacheKeyOf(src, s);
    final userPath = baseKey == null
        ? null
        : index.cachedPath(baseKey, kind: CacheEntryKind.user);
    final vk = _transcodeVariantKeyStatic(src, s);
    final variantPath = vk == null ? null : index.cachedPath(vk);
    final playingKey = userPath != null
        ? baseKey
        : (variantPath != null ? vk : baseKey);
    cache.currentCacheKey = playingKey;
    // 预载曲开始播放：解除预载保护（它现在由 currentCacheKey 保护）。
    final pk = cache.preloadCacheKey;
    if (pk != null && (pk == playingKey || pk == baseKey || pk == vk)) {
      cache.preloadCacheKey = null;
    }
    cache.touch(src, s);
    // 实际用变体时同步刷新它的访问时间；用户缓存命中时变体不再参与播放，
    // 不再 touch（避免无用变体保持年轻挤占 LRU）。
    if (vk != null && playingKey == vk) index.touchCache(vk);
    _playingSourceKey = s.sourceKey;
    _playingRef = s.sourceRef;
    _scheduleNextTrack(next);
    // 主源播放成功才触发备用补齐（备用成功的 key 与 song.sourceKey 对不上，
    // 天然跳过；避免“主挂了还从主读”做无用功）。
    if (src.key == s.sourceKey) {
      unawaited(_playingTraffic!.child('repair', purpose: TrafficPurpose.repair)
          .run(() => maybeRepairFallback(s)));
    }
  }

  /// 下一首变了（插队/删曲/切模式）：作废过期的预载与预读，排新的。
  void onNextChanged(Song? next) {
    if (_playingSourceKey == null) return;
    _scheduleNextTrack(next);
  }

  void _scheduleNextTrack(Song? next) {
    // 换歌后旧任务已无意义（预载到不再会播的那首、给它补的封面也用不上）。
    _preloadRetryTimer?.cancel();
    _preloadRetryTimer = null;
    cache.preloadCacheKey = null;
    tasks.dropPending((p, _) =>
        p == DirectTaskPriority.nextAudio || p == DirectTaskPriority.nextMeta);
    // 队列只能作废「还没开始」的任务；在途的整曲下载还在占连接，让它跑完会把
    // 当前曲的元数据/封面（最高优先级）堵到几分钟后。通知源放弃。
    _preloadAborted = true;
    final sameSong = next != null &&
        next.sourceKey == _playingSourceKey &&
        next.sourceRef == _playingRef;
    if (next != null && !sameSong) {
      final key = next.uid;
      final preload = (_playingTraffic ?? TrafficContext.root('play'))
          .child('preload', songKey: key, purpose: TrafficPurpose.preload);
      if (settings.preloadNext && next.isDirect) {
        tasks.submit(DirectTaskPriority.nextAudio,
            key: 'nextAudio/$key', body: () => preload.run(() => _runPreloadTask(next)));
      }
      tasks.submit(DirectTaskPriority.nextMeta,
          key: 'nextMeta/$key', body: () => preload.child('nextMeta').run(() => enrichNextSongMeta(next)));
    }
    enrichUnreadInBackground();
  }

  /// 下一首的元数据/封面补读：已读过的不重复（当前曲才每次强制重读）。
  Future<void> enrichNextSongMeta(Song s) async {
    final src = sourceByKey(s.sourceKey);
    if (src == null || !src.supportsDirect) return;
    final row = index.songByRef(s.sourceKey, s.sourceRef);
    if (row == null || row.metaRead) return;
    if (row.sourceKey == _playingSourceKey && row.sourceRef == _playingRef) {
      return;
    }
    final coverBefore = coverStampOf(row.coverPath);
    try {
      await enrichSongMeta(index, src, row);
    } catch (_) {
      return; // 失败不标已读：下次切到它时再试。
    }
    final updated = index.songByRef(row.sourceKey, row.sourceRef);
    if (coverStampOf(updated?.coverPath) != coverBefore) {
      PaintingBinding.instance.imageCache
        ..clear()
        ..clearLiveImages();
    }
    _metaVersion++;
    notifyListeners();
  }

  /// 供 PlayerProvider 把「当前曲元数据/封面」排到队列最前（接线见 main.dart）。
  void submitCurrentMeta(String key, Future<void> Function() body) {
    tasks.submit(DirectTaskPriority.currentMeta,
        key: 'currentMeta/$key', body: body);
  }

  bool _enrichRunning = false;
  TrafficContext? _playingTraffic;
  String? _playingSourceKey;
  String? _playingRef;

  /// 后台补读：各直连源未读取过元数据的歌曲逐个补齐，分批循环直到读完。
  /// 播放开始后触发；单例运行；跳过正在播放的歌（播放链路自己会重读）；
  /// 解析失败不标已读，靠 id 游标跳过继续处理后面的歌（不整批卡死）。
  ///
  /// 每一首都是一个独立的 [DirectTaskPriority.background] 任务：整批先排队，
  /// 再等这一批跑完才取下一批。这样切歌插进来的当前曲/下一首任务总能插到两首之间，
  /// 而不会等全库读完（原先是一个长循环，中途插进来的东西只能等它跑完整库）。
  bool _enrichAgain = false;

  void enrichUnreadInBackground() {
    if (_enrichRunning) {
      _enrichAgain = true;
      return;
    }
    _enrichRunning = true;
    unawaited(_pumpUnread());
  }

  /// 元数据写入后调用（播放链路懒补读、在线标签/封面/歌词回填、手动封面编辑）：
  /// 版本号 +1，驱动全局库/列表与存活的「歌曲信息」窗口就地刷新。
  void notifySongMetaChanged() {
    _metaVersion++;
    notifyListeners();
  }

  /// 同步拉到歌曲快照后当前曲需要立即重读时的回调（由 UI 层挂播放器）。
  void Function()? onSyncMetaRefresh;

  /// 同步拉取歌曲快照后的统一收口：刷新权重视图 + 后台补读 + 当前曲立即重读。
  void handleSyncSongStatesApplied() {
    notifyPlayMetaChanged();
    enrichUnreadInBackground();
    onSyncMetaRefresh?.call();
  }

  /// play_meta 由外部路径写入后调用（如同步引擎 pull 落库歌曲权重快照）：
  /// 失效行缓存并刷新 [favoriteVersion]，喜欢页与列表行即时反映远端结果。
  /// 不推进 [metaVersion]：歌曲标题/封面等内容未变，避免触发全库快照重建与预热。
  void notifyPlayMetaChanged() {
    weight.notifyExternalWrite();
    _favoriteVersion++;
    notifyListeners();
  }

  Future<void> _pumpUnread() async {
    try {
      for (final s in _sources) {
        if (!s.supportsDirect) continue;
        var afterId = 0;
        while (true) {
          await _awaitPlaybackQuiet();
          final skipRef = _playingSourceKey == s.key ? _playingRef : null;
          perfPhase('direct.pumpUnread.query:${s.key}'); // TEMP-PROBE
          final unread = index.unreadSongs(s.key, 100,
              excludeRef: skipRef, afterId: afterId > 0 ? afterId : null);
          if (unread.isEmpty) break;
          perfLog('direct.pumpUnread.batch',
              'src=${s.key} n=${unread.length} afterId=$afterId'); // TEMP-PROBE
          var enriched = 0;
          // 分片提交：每 [kEnrichSubmitChunk] 首让出事件循环一次（FR-001/T007），
          // 保证「游标推进 + 入队」的同步块 ≪ 50ms。游标仍逐首前进。
          await runChunked(
            length: unread.length,
            chunkSize: kEnrichSubmitChunk,
            process: (i) {
              final song = unread[i];
              // 游标始终前进：不可解析/失败的歌本轮跳过，下次播放再重试。
              if (song.id > afterId) afterId = song.id;
              _submitBackgroundSong(s, song, onEnriched: () => enriched++);
            },
          );
          // 等这批真正跑完再取下一批：保持游标语义，也避免一次性排几百个任务。
          perfPhase('direct.pumpUnread.idle:${s.key}'); // TEMP-PROBE
          await tasks.idle();
          // 交互期（滚动/过渡）或起播关键窗口暂停推进下一批，结束后补跑（幂等）。
          await _awaitInteractionIdle();
          await _awaitPlaybackQuiet();
          // 每批通知一次（不是每首一次）：一批 100 首逐首通知会让整库页重建 100 次。
          if (enriched > 0) {
            PaintingBinding.instance.imageCache
              ..clear()
              ..clearLiveImages();
            _metaVersion++;
            notifyListeners();
          }
        }
        perfPhase('direct.pumpUnread.reconcile:${s.key}'); // TEMP-PROBE
        _reconcileArtists();
      }
    } finally {
      _enrichRunning = false;
      if (_enrichAgain) {
        _enrichAgain = false;
        enrichUnreadInBackground();
      }
    }
  }

  void _submitBackgroundSong(MusicSource src, Song song,
      {required void Function() onEnriched}) {
    // 正在播放的那首由播放链路自己重读（还排在最高优先级），这里不重复排。
    if (song.sourceKey == _playingSourceKey && song.sourceRef == _playingRef) {
      return;
    }
    tasks.submit(DirectTaskPriority.background,
        key: 'background/${song.uid}',
        body: () async {
      await _awaitPlaybackQuiet();
      try {
        await TrafficContext.root('backgroundMeta', trigger: TrafficTrigger.automatic,
            songKey: song.uid, purpose: TrafficPurpose.metadata)
            .run(() => enrichSongMeta(index, src, song));
      } catch (_) {
        return; // 单首失败跳过，不标已读。
      }
      onEnriched();
    });
  }
}

/// 转码变体预载的 HTTP 失败：保留状态码与 Retry-After 供有界重试判断。
class TranscodePreloadException implements Exception {
  final int statusCode;
  final Duration? retryAfter;
  const TranscodePreloadException(this.statusCode, {this.retryAfter});

  @override
  String toString() => '转码变体下载失败: $statusCode'
      '${retryAfter == null ? '' : '（Retry-After ${retryAfter!.inSeconds}s）'}';
}

/// SFTP 三件套内存镜像（密码/私钥文本/passphrase；持久化在 [SecretStore]）。
class _SftpSecrets {
  String password;
  String keyPem;
  String passphrase;
  _SftpSecrets({this.password = '', this.keyPem = '', this.passphrase = ''});
}

/// 本地目录监视句柄（变化去抖后触发增量扫描）。
class DirectoryWatcher {
  final String key;
  final String path;
  final StreamSubscription<FileSystemEvent> sub;
  Timer? debounce;
  DirectoryWatcher(this.key, this.path, this.sub);

  void dispose() {
    debounce?.cancel();
    sub.cancel();
  }
}
