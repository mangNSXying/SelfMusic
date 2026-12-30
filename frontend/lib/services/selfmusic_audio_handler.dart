import 'package:audio_service/audio_service.dart';

import '../models/song.dart';
import '../platform/app_background.dart';
import '../providers/player_provider.dart';

/// audio_service 通知栏/媒体会话处理器（settings.md §3.6）。
///
/// 不**劫持** just_audio 平台实例，而是在 [PlayerProvider] 上做薄转发：
/// - 通知栏按钮（播放/暂停/上一首/下一首/播放模式/退出软件）→ provider 方法；
/// - provider 状态变化时调用 [sync] 回推 mediaItem / playbackState，
///   通知栏与系统媒体控件因此展示当前歌曲与播放态。
///
/// 通知栏为自研 5 键（改进.txt UI5）：上一首 / 播放·暂停 / 下一首 / 播放模式 /
/// 退出软件，收起(compact)视图取前三个；图标为品牌色矢量（ic_np_*）。
///
/// 处理器**始终注册**（前台服务 + 播放期 wake lock 是后台播放的根基，与用户是否
/// 想看通知栏按钮无关——此前用 notificationControls 一起 gate 掉，用户一关开关
/// 就没有前台服务也没有 wake lock，息屏/Doze 下必然被回收）。[showControls] 只
/// 控制通知里渲不渲染那 5 个按钮：关掉时仍照常起前台服务、发媒体通知、持锁，
/// 只是通知变成无按钮的纯信息条。
class SelfMusicAudioHandler extends BaseAudioHandler {
  PlayerProvider? _player;

  /// 控制端遥控/齐播期间清空本机媒体会话，避免系统媒体键误控本地播放器。
  bool _suppressedForControl = false;

  /// 通知栏是否渲染控制按钮。为 false 时仍注册前台服务，仅隐藏按钮。
  bool showControls;

  SelfMusicAudioHandler({this.showControls = true});

  void setSuppressedForControl(bool suppressed) {
    if (_suppressedForControl == suppressed) return;
    _suppressedForControl = suppressed;
    if (suppressed) {
      mediaItem.add(null);
      playbackState.add(PlaybackState(
        controls: const [],
        systemActions: const {},
        processingState: AudioProcessingState.idle,
        playing: false,
      ));
    }
    // 恢复时的同步由 PlayerProvider.resyncSystemMediaAfterControlModeChange
    // 统一触发一次（_syncSystemMedia -> sync），这里不要再重复推。
  }

  void attach(PlayerProvider player) {
    _player = player;
    sync();
  }

  PlayerProvider? get player => _player;

  static const MediaControl _prev = MediaControl(
    androidIcon: 'drawable/ic_np_previous',
    label: '上一首',
    action: MediaAction.skipToPrevious,
  );

  static const MediaControl _play = MediaControl(
    androidIcon: 'drawable/ic_np_play',
    label: '播放',
    action: MediaAction.play,
  );

  static const MediaControl _pause = MediaControl(
    androidIcon: 'drawable/ic_np_pause',
    label: '暂停',
    action: MediaAction.pause,
  );

  static const MediaControl _next = MediaControl(
    androidIcon: 'drawable/ic_np_next',
    label: '下一首',
    action: MediaAction.skipToNext,
  );

  /// 「播放模式」按钮按当前 [PlayMode] 出对应图标/文案（图标与播放页一致）：
  /// 顺序/列表循环/单曲循环/随机。图标随模式变化 → 通知每次重发不同的
  /// CustomAction 图标资源，Android 端据此重建按钮（MediaControl.equals
  /// 比较 icon，setState 检测到变化即 updateNotification 换图标）。
  static MediaControl _modeControl(PlayMode m) => MediaControl(
        androidIcon: switch (m) {
          PlayMode.sequence => 'drawable/ic_np_mode_sequence',
          PlayMode.loopList => 'drawable/ic_np_mode_loop_list',
          PlayMode.loopOne => 'drawable/ic_np_mode_loop_one',
          PlayMode.weighted => 'drawable/ic_np_mode_weighted',
        },
        label: switch (m) {
          PlayMode.sequence => '顺序播放',
          PlayMode.loopList => '列表循环',
          PlayMode.loopOne => '单曲循环',
          PlayMode.weighted => '随机播放',
        },
        action: MediaAction.custom,
        customAction: const CustomMediaAction(name: 'play_mode'),
      );

  static const MediaControl _exit = MediaControl(
    androidIcon: 'drawable/ic_np_exit',
    label: '退出软件',
    action: MediaAction.custom,
    customAction: CustomMediaAction(name: 'exit_app'),
  );

  /// 从 provider 当前状态同步通知栏 / 媒体会话。
  ///
  /// 问题2修复：同曲晚到封面（补读在切歌后才落盘）也要重推 mediaItem，
  /// 否则无图→有图不换图；`mediaItemOf` 已把悬空路径归一为 null，
  /// 此处按 artUri/标题等变化检出，变化即重推，原生侧无图时走清图分支。
  ///
  /// [force]：跳过上面的去重直接重推（封面原地重写时 artUri 字符串不变，
  /// 去重看不出来；原生解码缓存键按 path|size|mtime 能拿到新图）。
  void sync({bool force = false}) {
    final p = _player;
    if (p == null || _suppressedForControl) return;
    final s = p.current;
    if (s != null) {
      final id = _songId(s);
      final next = PlayerProvider.mediaItemOf(s,
          title: p.displayTitle(s), duration: p.duration);
      final cur = mediaItem.valueOrNull;
      if (force ||
          cur == null ||
          cur.id != id ||
          cur.artUri?.toString() != next.artUri?.toString() ||
          cur.title != next.title ||
          cur.album != next.album ||
          cur.artist != next.artist ||
          cur.duration != next.duration) {
        mediaItem.add(next);
      }
    }
    final duration = p.duration;
    playbackState.add(PlaybackState(
      // 通知栏按钮按设置开关：关掉时给空列表——前台服务/唤醒锁由 playing 驱动
      // （AudioService.enterPlayingState），与按钮无关，后台播放不受影响。
      controls: showControls
          ? [
              _prev,
              if (p.playing) _pause else _play,
              _next,
              _modeControl(p.mode),
              _exit,
            ]
          : const [],
      systemActions: showControls ? const {MediaAction.seek} : const {},
      androidCompactActionIndices: showControls ? const [0, 1, 2] : const [],
      processingState: AudioProcessingState.ready,
      playing: p.playing,
      updatePosition: p.position,
      bufferedPosition: duration ?? p.position,
    ));
  }

  static String _songId(Song s) => '${s.sourceKey}:${s.sourceRef}';

  // ---------- 通知栏 / 系统媒体控件回调 → provider ----------

  @override
  Future<void> play() async => _player?.resumeFromNotifier();

  @override
  Future<void> pause() async => _player?.pauseFromNotifier();

  @override
  Future<void> seek(Duration position) async => _player?.seek(position);

  @override
  Future<void> skipToNext() async => _player?.next();

  @override
  Future<void> skipToPrevious() async => _player?.prev();

  /// 通知栏「停止」（已不再出现在 5 键通知栏，保留供系统指令调用时的兜底）：
  /// 真正停止播放并把系统状态置 idle（收起通知/前台服务）。
  @override
  Future<void> stop() async {
    await _player?.stopFromNotifier();
    await super.stop();
  }

  /// 自研 5 键中的自定义按钮。
  @override
  Future<void> customAction(String name, [Map<String, dynamic>? extras]) async {
    switch (name) {
      case 'play_mode':
        // 播放模式：与播放页模式按钮一致的循环切换（经过播控入口门）。
        await _player?.requestCycleMode();
        break;
      case 'exit_app':
        // 退出软件：落盘断点/队列并补推同步事件后结束进程（与「退出软件」
        // （侧栏/睡眠定时）同语义，统一走 exitAppGracefully 收口）。
        await _player?.shutdown();
        await super.stop();
        await exitAppGracefully();
    }
  }

  /// 手动杀后台（最近任务划掉）：停止播放，但保留断点/队列（下次启动续播）。
  @override
  Future<void> onTaskRemoved() async {
    await _player?.stopFromNotifier(clearResume: false);
    await super.stop();
  }
}