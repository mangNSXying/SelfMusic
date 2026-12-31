/// 播放公共入口的拦截契约：位于 PlayerProvider 与上层播控之间，避免
/// PlayerProvider 反向依赖播控实现。
///
/// 本机/系统/远端/续播/齐播所有播放动作最终都必须落到同一套 PlayerProvider
/// 公开方法；本接口只决定“这次调用是否改由当前播放目标路由”，不复制任何
/// 音频或队列实现。
library;

class LocalIngressRequest {
  /// 统一动作名：toggle / next / prev / seek / playQueue / playAt /
  /// systemPause / systemResume / stop / setMode。
  final String method;
  final Map<String, Object?> args;
  const LocalIngressRequest(this.method, [this.args = const {}]);
}

abstract class PlaybackIngressGate {
  /// 返回 true 表示已被入口关卡接管（远端命令已提交或本机夺回已排队），
  /// 返回 false 表示调用方继续执行原有本地实现。
  Future<bool> interceptPlaybackCall(
      LocalIngressRequest request, Future<void> Function() runLocal);

  /// 齐播成员由服务端时间线统一推进队列：本地自然播完时不得自行切歌。
  bool get groupTimelineOwnsQueue;

  /// 齐播成员自然播完：仅通知代理上报/等待服务端时间线，绝不本地 _advance。
  void onGroupTimelineTrackCompleted();

  /// 齐播成员装载失败时同样不自行跳过，交给协调器时间线推进。
  void onGroupTimelineTrackFailed(Object error);

  /// 被控目标由控制端决定下一首/预载：本地完成或失败时不得自行推进。
  bool get remoteControlOwnsQueue;

  /// 被控目标自然播完：上报控制端，等待显式起播指令。
  void onRemoteControlTrackCompleted();

  /// 被控目标歌曲级失败：上报控制端，由控制端重新规划。
  void onRemoteControlTrackFailed(Object error);

  /// 遥控/齐播/续播活跃时暂停套用远端断点镜像：目标端仍可正常写本地断点并
  /// 同步，但绝不能被别的设备断点把当前受控队列切走。
  bool get breakpointMirrorSuspended;
}
