import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../models/song.dart';
import '../../providers/direct_source_manager.dart';
import '../../providers/player_provider.dart';
import '../../utils/cover_thumb.dart';
import '../desktop_lyrics/lyrics_style.dart';

/// 鸿蒙 AVSession 媒体播控桥（Dart 侧，2026-09-29 设计）。
///
/// 与 [SelfMusicAudioHandler] 同构的**非劫持**薄转发层（settings.md §3.6）：
/// - 状态变化 → [sync]：读 [PlayerProvider] 全量状态，经 `selfmusic/avsession`
///   通道推给 ArkTS 侧 AvSessionBridge（系统通知栏/锁屏/播控中心随之展示）；
/// - 系统播控卡按钮 → 通道方法名直传 → provider 方法（play/pause/stop/
///   playNext/playPrevious/seek/setLoopMode/toggleFavorite）。
///
/// 快速连切防抖（2026-10-08，ANR 根因修复）：合并平台/UI 线程架构下，每次
/// updateMetadata 都会在主线程触发封面解码 + PixelMap IPC + av_session 服务
/// 推送；实测快速连切（30 次/45s）会打爆 av_session 服务（syncExecutor 超时）
/// 与 JPEG 硬解池，最终主线程 FUTEX 死锁（AppDfr THREAD_BLOCK 持续触发）。
/// 策略：距上次元数据推送超过 [_churnGuard] 的首次切歌立即推（正常切歌体验
/// 不变）；[_churnGuard] 窗口内的后续切歌判定为连切，全部合并为静默
/// [_churnSettle] 后的一次终态推送（元数据+播放态+封面一并携带）。防抖挂起
/// 期间的同曲状态变化（暂停/收藏等）由终态推送携带，不单独推送，避免向已
/// 拥塞的 av_session 服务追加请求。封面一律走 768px 缩略图（播控卡渲染尺寸
/// 仅数百 px，无需原图解码与 IPC）。
///
/// 接线（main.dart）：`OhosMediaSessionBridge(direct)` → `attach(player)` →
/// provider 状态变化经 `PlayerProvider._syncSystemMedia` 钩子自动回推；
/// 收藏/歌词晚到经 `DirectSourceManager` 的 notifyListeners 补推。
///
/// 枚举 int 约定（与 ArkTS 侧 AvSessionBridge 一致）：
/// - 播放态：2=PLAY，3=PAUSE（AVSession PlaybackState）；
/// - 循环模式：0=sequence，1=loopOne，2=loopList，3=weighted
///   （AVSession LoopMode：SEQUENCE/SINGLE/LIST/SHUFFLE）。
///
/// 播控中心「冷启动续播/历史歌单」（Intents Kit PlayMusicList 意图）：
/// ArkTS 侧意图执行器经 AvSessionBridge 静态投递转 'insightPlay' 命令到本桥
/// （playlistId 为 null 表示续播最近队列）→ PlayerProvider.insightPlayFromSystem；
/// 元数据里的 queueId/queueName 上报为 AVMetadata.avQueueId/avQueueName
/// （播控中心历史歌单归属与显示名，avQueueImage 由 ArkTS 侧封面补推段
/// 复用曲目封面 PixelMap 一并下发）。
class OhosMediaSessionBridge {
  static const _channel = MethodChannel('selfmusic/avsession');

  /// LRC 字节上限（AVSession 规范 40960，留余量按 40000 截断）。
  static const _lyricMaxBytes = 40000;

  final DirectSourceManager _direct;

  /// 是否渲染系统播控卡（通知栏/锁屏/播控中心）。为 false 时不建 AVSession
  /// （无播控卡），但 AUDIO_PLAYBACK 长时任务照常申请——后台播放的进程保活
  /// 与按钮开关解耦（与 Android 前台服务恒注册同一语义，重启生效）。
  final bool showControls;

  PlayerProvider? _player;
  bool _suppressedForControl = false;

  /// 控制端遥控/齐播期间清空本机系统媒体会话，避免系统媒体键误控被暂停的本机播放器。
  void setSuppressedForControl(bool suppressed) {
    if (_suppressedForControl == suppressed) return;
    _suppressedForControl = suppressed;
    debugPrint('[ohos_media_session] suppressForControl=$suppressed '
        'started=$_started current=${_player?.current?.title ?? ''}');
    if (suppressed) {
      _metaTimer?.cancel();
      _metaTimer = null;
      _destroy('control_suppress');
    }
    // 恢复时的同步由 PlayerProvider.resyncSystemMediaAfterControlModeChange
    // 统一触发一次（_syncSystemMedia -> sync），这里不要再重复推。
  }

  /// 会话是否已启动（首次播放 start，停止 destroy 后复位）。
  bool _started = false;

  /// 已实际推送到系统播控卡的曲目 id（连切防抖期间滞后于当前曲目）。
  String? _lastPushedAssetId;

  /// 已推送元数据的去重键（曲目 id + 标题/歌手/专辑 + 封面展示路径）：
  /// 同曲晚到封面（后台补读/播放补读在切歌后才落盘）与编辑标题/歌手/专辑
  /// 都靠它检出变化并补推 `updateMetadata`，否则播控卡停在旧值（问题2）。
  String? _lastPushedMetaKey;

  /// 上次元数据推送时刻（前沿立即推的判定基准）。
  DateTime _lastMetaPush = DateTime.fromMillisecondsSinceEpoch(0);

  /// 连切尾沿推送定时器（每次切歌重置，静默 [_churnSettle] 后触发）。
  Timer? _metaTimer;

  /// 前沿推送守卫：距上次元数据推送小于该窗口的切歌判定为连切。
  static const _churnGuard = Duration(seconds: 5);

  /// 连切静默期：窗口内无新切歌才推终态。
  static const _churnSettle = Duration(seconds: 2);

  /// destroy 往返超时封顶：退出收口不允许被通道异常卡住。
  static const _destroyTimeout = Duration(milliseconds: 300);

  /// attach 前到达的意图播放暂存（冷启动竞态：boot ready 的 flush 可能快于
  /// 首帧 attach——markBootReady 在 runApp 后立即发，首帧在定时器上跑）。
  /// [_pendingInsightSeen] 区分「暂存了 null playlistId」与「无暂存」。
  bool _pendingInsightSeen = false;
  String? _pendingInsightPlaylist;

  OhosMediaSessionBridge(this._direct, {this.showControls = true}) {
    _channel.setMethodCallHandler(_onCommand);
  }

  /// main.dart 的 SelfMusicApp.build 中调用（player 创建后）。
  void attach(PlayerProvider player) {
    _player = player;
    player.attachSystemMediaSync(sync);
    // 收藏变化 / 内嵌歌词补读晚到（notifySongMetaChanged）都经 direct 广播，
    // 低频事件，无条件全量补推一次。
    _direct.addListener(_onDirectChanged);
    // 冷启动竞态兜底：attach 前暂存的播控中心意图播放在此补投（微任务
    // 延迟出 build 期，避免恢复/播放在 build 期内同步展开）。
    if (_pendingInsightSeen) {
      _pendingInsightSeen = false;
      final pid = _pendingInsightPlaylist;
      _pendingInsightPlaylist = null;
      scheduleMicrotask(() {
        final p = _player;
        if (p != null) p.insightPlayFromSystem(pid);
      });
    }
  }

  void _onDirectChanged() {
    if (_started) {
      sync();
    }
  }

  /// 从 provider 当前状态同步系统播控（挂接自 _syncSystemMedia，全部
  /// 播放/暂停/切歌/seek/模式变化时机自动触发）。切歌走连切防抖（见类注释）。
  ///
  /// [force]：元数据刚被用户修改（标题/歌手/专辑、封面原地重写）——跳过
  /// 连切防抖与去重，立即推元数据（文案/封面要马上变，不能等状态变化）。
  void sync({bool force = false}) {
    if (_suppressedForControl) return;
    final p = _player;
    if (p == null) return;
    final s = p.current;
    if (s == null) {
      _destroy('no_current');
      return;
    }
    final item = PlayerProvider.mediaItemOf(s,
        title: p.displayTitle(s), duration: p.duration);
    if (!_started) {
      _started = true;
      _lastPushedAssetId = item.id;
      _lastPushedMetaKey = _metaKeyOf(s, item);
      _lastMetaPush = DateTime.now();
      debugPrint('[ohos_media_session] start current=${s.title} '
          'showControls=$showControls');
      _invoke('start', {..._metadataMap(p, s, item), ..._stateMap(p, s), 'showControls': showControls});
      return;
    }
    if (force) {
      _metaTimer?.cancel();
      _metaTimer = null;
      _pushMetadata(p, s, item);
      return;
    }
    if (item.id == _lastPushedAssetId) {
      // 同曲状态变化：封面晚到（补读在切歌后才落盘）或文案被编辑时需补推
      // 元数据换图/改字（问题2：否则无图歌曲永不刷新，残留上一首图）。
      // 防抖挂起时由尾沿终态推送携带（它重读当前曲，含最新封面），不单独推送，
      // 避免向已拥塞的 av_session 服务追加请求。
      final metaKey = _metaKeyOf(s, item);
      if (metaKey != _lastPushedMetaKey) {
        if (_metaTimer == null) {
          _pushMetadata(p, s, item);
        }
        // _metaTimer 非空时不更新 _lastPushedMetaKey：留给尾沿终态推送时
        // 经 _pushMetadata 统一记录，避免终态判定误以为已推送而只推 state。
      } else if (_metaTimer == null) {
        _invoke('updateState', _stateMap(p, s));
      }
      return;
    }
    if (_metaTimer == null &&
        DateTime.now().difference(_lastMetaPush) >= _churnGuard) {
      // 非连切：前沿立即推，正常单次切歌体验与原先一致。
      _pushMetadata(p, s, item);
      return;
    }
    // 连切中：重置尾沿定时器，静默期后一次性推终曲（元数据+封面+播放态）。
    _metaTimer?.cancel();
    _metaTimer = Timer(_churnSettle, () {
      _metaTimer = null;
      final pp = _player;
      final ss = pp?.current;
      if (pp == null || ss == null) return;
      final it = PlayerProvider.mediaItemOf(ss,
          title: pp.displayTitle(ss), duration: pp.duration);
      if (it.id != _lastPushedAssetId ||
          _metaKeyOf(ss, it) != _lastPushedMetaKey) {
        _pushMetadata(pp, ss, it);
      } else {
        _invoke('updateState', _stateMap(pp, ss));
      }
    });
  }

  /// 推送切歌元数据+播放态（前沿/尾沿/同曲封面晚到共用），并记录推送时刻。
  void _pushMetadata(PlayerProvider p, Song s, MediaItem item) {
    _lastPushedAssetId = item.id;
    _lastPushedMetaKey = _metaKeyOf(s, item);
    _lastMetaPush = DateTime.now();
    _invoke('updateMetadata', _metadataMap(p, s, item));
    _invoke('updateState', _stateMap(p, s));
  }

  /// 同曲元数据去重键：曲目 id + 文案 + 封面展示路径 + 歌词。
  /// 只比封面会让「编辑标题/歌手/专辑」被吞（`_syncSystemMedia` 已触发也不推）；
  /// 歌词晚到/编辑/平移也要重推 metadata.lyric（鸿蒙桌面歌词靠它显示），
  /// 否则同曲歌词变化会被去重吞掉。
  String _metaKeyOf(Song s, MediaItem item) => <String>[
        item.id,
        item.title,
        item.artist ?? '',
        item.album ?? '',
        _coverKey(s),
        _lyricKey(s),
      ].join('\u0000');

  /// 歌词去重口径：索引中的原始歌词（与 [_metadataMap] 的 `lyric` 同源）。
  /// 用长度 + 哈希避免每次同步拼接整段长歌词。
  String _lyricKey(Song s) {
    final lyric = _direct.index.lyricsOf(s.sourceKey, s.sourceRef);
    if (lyric == null || lyric.isEmpty) return '';
    return '${lyric.length}:${lyric.hashCode}';
  }

  /// 封面去重/变化检出口径（与 [_metadataMap] 的 coverPath 一致）：
  /// 用展示路径（缩略图优先）比较，空表示无图。注意 [mediaItemOf] 的 artUri
  /// 可能因悬空路径校验为 null，而此处按源 coverPath 判定，两者都为空即一致。
  static String _coverKey(Song s) {
    final c = s.coverPath;
    if (c == null || c.isEmpty) return '';
    return coverDisplayPath(c);
  }

  /// 展示封面文件的内容指纹（size|mtime）：`applyCover` 原地重写
  /// `covers/<md5>.jpg` 时路径不变，ArkTS 侧靠它检出"图换了"重新解码。
  static String _coverStamp(String? coverPath) {
    if (coverPath == null || coverPath.isEmpty) return '';
    try {
      final f = File(coverDisplayPath(coverPath));
      if (!f.existsSync()) return '';
      final st = f.statSync();
      return '${st.size}|${st.modified.millisecondsSinceEpoch}';
    } catch (_) {
      return '';
    }
  }

  /// 元数据字典（封面走 768px 缩略图：播控卡渲染仅数百 px，原图解码+IPC
  /// 是主线程负担；缩略图缺失时 coverDisplayPath 自动回退原图）。
  Map<String, Object?> _metadataMap(PlayerProvider p, Song s, MediaItem item) =>
      <String, Object?>{
        'assetId': item.id,
        'title': item.title,
        'artist': item.artist ?? '',
        'album': item.album ?? '',
        'duration': p.duration?.inMilliseconds ?? 0,
        'coverPath': s.coverPath == null || s.coverPath!.isEmpty
            ? ''
            : coverDisplayPath(s.coverPath!),
        // 同路径封面重写时路径不变，ArkTS 侧靠该指纹重新解码（见 updateCover）。
        'coverStamp': _coverStamp(s.coverPath),
        'lyric': _clipLyric(_direct.index.lyricsOf(s.sourceKey, s.sourceRef)),
        // 播控中心历史歌单（avQueueId/avQueueName 口径）：同一队列播放期间
        // （含切歌）必须恒定，否则历史歌单按曲目碎片化。
        'queueId': _queueId(p),
        'queueName': _queueName(p),
      };

  /// 歌单稳定标识：歌单 uuid 优先（跨会话/跨设备稳定，恢复链会还原它）；
  /// 非歌单上下文（专辑/搜索/外部点歌）用队列内容指纹——队列内容不变则
  /// 标识不变（切歌不影响），内容变化（增删/换列）才换新条目。
  String? _queueId(PlayerProvider p) {
    final uuid = p.syncPlaylistUuid;
    if (uuid != null && uuid.isNotEmpty) return uuid;
    final q = p.queue;
    if (q.isEmpty) return null;
    var h = q.length;
    for (final s in q) {
      h = Object.hash(h, s.sourceKey, s.sourceRef);
    }
    return 'q-$h';
  }

  /// 歌单显示名：歌单名（uuid → name），非歌单上下文兜底「正在播放」。
  String _queueName(PlayerProvider p) {
    final uuid = p.syncPlaylistUuid;
    if (uuid != null && uuid.isNotEmpty) {
      final name = _direct.index.playlistNameOfUuid(uuid);
      if (name != null && name.isNotEmpty) return name;
    }
    return '正在播放';
  }

  /// 播放态 int 约定：2=PLAY / 3=PAUSE（sync 的触发时机均为稳定态，
  /// 缓冲/完结等瞬态不单独上报）。
  Map<String, Object?> _stateMap(PlayerProvider p, Song s) => <String, Object?>{
        'state': p.playing ? 2 : 3,
        'position': p.position.inMilliseconds,
        'speed': 1.0,
        'isFavorite': _direct.weight.isFavorite(s),
        'loopMode': _loopModeInt(p.mode),
      };

  static int _loopModeInt(PlayMode m) => switch (m) {
        PlayMode.sequence => 0,
        PlayMode.loopOne => 1,
        PlayMode.loopList => 2,
        PlayMode.weighted => 3,
      };

  static PlayMode _playModeOf(int v) => switch (v) {
        1 => PlayMode.loopOne,
        2 => PlayMode.loopList,
        3 => PlayMode.weighted,
        _ => PlayMode.sequence,
      };

  /// LRC 按 UTF-8 字节截断（不切断多字节序列），null/空返回 null。
  static String? _clipLyric(String? lrc) {
    if (lrc == null || lrc.isEmpty) return null;
    final bytes = utf8.encode(lrc);
    if (bytes.length <= _lyricMaxBytes) return lrc;
    var cut = _lyricMaxBytes;
    while (cut > 0 && (bytes[cut] & 0xC0) == 0x80) {
      cut--;
    }
    return utf8.decode(bytes.sublist(0, cut), allowMalformed: true);
  }

  /// 系统播控卡按钮 / 播控中心意图 → provider。方法名与 ArkTS 侧转发一致。
  Future<Object?> _onCommand(MethodCall call) async {
    final p = _player;
    if (p == null) {
      // attach 前仅播控中心意图调用可能到达（冷启动竞态，见 attach 兜底）：
      // 暂存待 attach 补投；其余命令无接收方，丢弃。
      if (call.method == 'insightPlay') {
        _pendingInsightSeen = true;
        _pendingInsightPlaylist = call.arguments is String
            ? call.arguments as String?
            : null;
      }
      return null;
    }
    switch (call.method) {
      case 'play':
        await p.resumeFromNotifier();
        break;
      case 'pause':
        await p.pauseFromNotifier();
        break;
      case 'stop':
        await p.stopFromNotifier();
        // stopFromNotifier 不清当前曲，桥侧显式收卡（销毁会话+停长时任务）。
        _destroy('system_stop');
        break;
      case 'insightPlay':
        // 播控中心 PlayMusicList 意图调用（冷启动续播/历史歌单）：
        // playlistId 缺失/null 表示续播最近队列。
        final pid = call.arguments;
        await p.insightPlayFromSystem(pid is String ? pid : null);
        break;
      case 'playNext':
        await p.next();
        break;
      case 'playPrevious':
        await p.prev();
        break;
      case 'seek':
        await p.seek(Duration(milliseconds: (call.arguments as num?)?.toInt() ?? 0));
        break;
      case 'setLoopMode':
        await p.requestSetMode(
            _playModeOf((call.arguments as num?)?.toInt() ?? 0));
        break;
      case 'toggleFavorite':
        final s = p.current;
        if (s != null) {
          await _direct.setFavorite(s, !_direct.weight.isFavorite(s));
        }
        break;
      case 'desktopLyricVisibilityChanged':
        // 用户在系统侧（设置/歌词组件）改变了可见性：同步应用内开关。
        // 应用自身下发触发的系统回声已在 ArkTS 侧过滤，这里只转发真实外部变化。
        desktopLyricEvents.add(
            LyricsPlatformEvent(visible: call.arguments as bool? ?? false));
        break;
      case 'desktopLyricStateChanged':
        // 系统侧锁定状态变化（组件被拖动锁定/解锁）。
        desktopLyricEvents
            .add(LyricsPlatformEvent(locked: call.arguments as bool? ?? false));
        break;
      default:
        break;
    }
    return null;
  }

  /// 桌面歌词系统状态回传（可见性/锁定变化）。
  ///
  /// 由 `platform/desktop_lyrics/ohos_lyrics_platform.dart` 订阅，用于把系统
  /// 侧的操作同步回应用内 UI（方案要求：必须响应，否则开关状态与系统不一致）。
  final StreamController<LyricsPlatformEvent> desktopLyricEvents =
      StreamController<LyricsPlatformEvent>.broadcast();

  /// 运行时探测系统是否支持桌面歌词组件（API 23+）。
  ///
  /// 结果由 ArkTS 侧回填（`desktopLyricSupported` 通道方法）。
  Future<bool> probeDesktopLyricSupport() async {
    try {
      final v = await _channel.invokeMethod<bool>('isDesktopLyricSupported');
      return v ?? false;
    } catch (e) {
      debugPrint('[ohos_media_session] 探测桌面歌词失败（忽略）：$e');
      return false;
    }
  }

  /// 启用/关闭桌面歌词（`enableDesktopLyric` + `setDesktopLyricVisible`）。
  Future<void> setDesktopLyric({
    required bool enabled,
    required bool visible,
    required bool locked,
  }) async {
    try {
      await _channel.invokeMethod<void>('setDesktopLyric', {
        'enabled': enabled,
        'visible': visible,
        'locked': locked,
      });
    } catch (e) {
      debugPrint('[ohos_media_session] 设置桌面歌词失败（忽略）：$e');
    }
  }

  /// 收卡：通知 ArkTS 销毁会话并复位本地状态（下次播放重新 start）。
  /// fire-and-forget（播控卡 stop 按钮/队列清空路径，不阻塞播放流程）。
  void _destroy([String reason = 'unknown']) {
    unawaited(_destroyAwaitable(reason));
  }

  /// 退出收口入口（awaitable，app_background.exitAppGracefully 调用）：
  /// 等待 destroy 往返（[_destroyTimeout] 超时封顶）——exit(0) 前必须确认
  /// 收卡消息已被 ArkTS 处理，否则进程即死、播控卡与长时任务悬挂
  /// （播控中心幽灵卡根因）。
  Future<void> destroy() => _destroyAwaitable('app_exit');

  Future<void> _destroyAwaitable(String reason) async {
    _metaTimer?.cancel();
    _metaTimer = null;
    if (!_started) return;
    _started = false;
    _lastPushedAssetId = null;
    _lastPushedMetaKey = null;
    debugPrint('[ohos_media_session] destroy reason=$reason '
        'current=${_player?.current?.title ?? ''}');
    try {
      await _channel
          .invokeMethod<void>('destroy', null)
          .timeout(_destroyTimeout);
      debugPrint('[ohos_media_session] destroy ok reason=$reason');
    } catch (e) {
      // 通道异常/超时：收卡失败不阻塞调用方（播放器主流程/退出流程）。
      debugPrint('[ohos_media_session] destroy failed reason=$reason: $e');
    }
  }

  /// 通道调用统一兜底：桥的任何异常都不允许影响播放器主流程。
  void _invoke(String method, Object? arguments) {
    _channel.invokeMethod(method, arguments).catchError((Object e) {
      debugPrint('[ohos_media_session] $method 失败（忽略）：$e');
    });
  }
}
