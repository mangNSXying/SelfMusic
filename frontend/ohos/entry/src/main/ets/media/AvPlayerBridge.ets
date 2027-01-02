
import {
  Any,
  EventChannel,
  EventSink,
  FlutterEngine,
  Log,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
  StreamHandler
} from '@ohos/flutter_ohos';
import { media } from '@kit.MediaKit';
import { audio } from '@kit.AudioKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';

const TAG = 'SelfMusicAvPlayer';
/** 与 Dart 侧（just_audio_avplayer.dart）约定的方法通道。 */
const METHOD_CHANNEL = 'selfmusic/avplayer';
/** 与 Dart 侧约定的事件通道（100ms 位置上报等）。 */
const EVENT_CHANNEL = 'selfmusic/avplayer/events';

/**
 * 单个 AVPlayer 实例的桥内状态。
 *
 * load 的完成信号来自 stateChange（prepared / error），因此把 resolve/reject
 * 暂存在 entry 上。just_audio 不保证同一实例的 load 串行；用 loadSeq 让迟到
 * 的旧装载立即作废，避免旧曲在新曲之后重新占回播放器。
 */
class PlayerEntry {
  readonly id: string;
  player: media.AVPlayer | null = null;
  /** 本地文件 fd（-1=无）；由本桥负责关闭（AVFileDescriptor 文档口径）。 */
  fd: number = -1;
  /**
   * 装载代次：每来一次 load 自增。旧装载（含 reset/prepare 的 await）在恢复
   * 执行前必须核对代次，否则迟到的旧装载会把新曲音源重新置回旧曲。
   * just_audio 的 setAudioSource 并不会串行化同一实例的 platform.load。
   */
  loadSeq: number = 0;
  /** 本次 load 已置源，等待 initialized 后触发 prepare。 */
  preparing: boolean = false;
  onPrepared: ((durationMs: number) => void) | null = null;
  onLoadError: ((message: string) => void) | null = null;
  /** error 事件与 error 状态可能先后到达，只上报一次。 */
  errorReported: boolean = false;
  /**
   * 「状态已进 error 但真实错误码还没到」的兜底定时器（-1 = 无）。
   * AVPlayer 先发 stateChange('error')、随后才发 on('error')，后者才带真实码。
   * 若 3s 内等不到，用 -1 兜底上报一次，避免上层完全收不到错误。
   */
  errorFallbackTimer: number = -1;

  /** seek 看门狗的定时器（-1 = 无）与目标位置（-1 = 无）。 */
  seekWatchdog: number = -1;
  pendingSeekMs: number = -1;
  /** 连续倍率（API 20+ setPlaybackRate）；prepared 前先暂存，就绪后补发。 */
  pendingRate: number = -1;
  /** error 态 reset 不可靠，下次 load 直接 release + 重建。 */
  needsRecreate: boolean = false;
  released: boolean = false;
  /** prepared 前收到的音量（AVPlayer 仅在 prepared 后允许 setVolume）。 */
  pendingVolume: number = -1;
  /** 最近一次下发的音量（仅用于诊断日志降噪）。 */
  lastDiagVolume: number = -1;
  /** prepared 前收到的 play（just_audio 激活平台时会先 play 再 load）。 */
  pendingPlay: boolean = false;
  /**
   * 播放意图：play 已请求（含 pendingPlay）。判焦点中断 wasPlaying 用——
   * 系统强制暂停不会改 AVPlayer.state，装载中/play 挂起时 state 也不是 playing，
   * 只看 state 会漏判「正在播」。
   */
  playingIntent: boolean = false;
  /** pause 执行中：期间的 play 先排队，pause 完成后补发（快速暂停→恢复竞态）。 */
  pausing: boolean = false;

  constructor(id: string) {
    this.id = id;
  }
}

/**
 * 鸿蒙系统 AVPlayer 播放桥（just_audio 的 ohos 播放后端）。
 *
 * 通道协议：
 * - 方法 selfmusic/avplayer：
 *   createPlayer{playerId} / load{playerId,url|filePath,headersJson,initialPositionMs}
 *   play / pause / stop / seek{positionMs} / setVolume{volume} /
 *   setPlaybackRate{rate} / reset / dispose / disposeAll（后三者均带 playerId 或空）/
 *   getPlaybackPositionProbe{playerId}（只读位置探针，不改变播放状态）
 * - 事件 selfmusic/avplayer/events：Map 负载，均带 type + playerId：
 *   state / position / duration / buffered / seekDone / ended / error /
 *   audioInterrupt（hint/forced/wasPlaying/positionMs）
 *
 * 关键约定：
 * - 监听必须先于置源注册（官方要求，否则丢 stateChange）；
 * - 文件走 fdSrc（fd 由桥持有到 reset/dispose 再关）；
 * - 带请求头走 createMediaSourceWithUrl + setMediaSource（API 12+）；
 * - play 在 prepared 之前到达时挂起，prepared 后补发；pause/stop/reset/装载
 *   失败会取消挂起，避免“先点播放再点暂停”在装载完成后又自己响起来；
 * - error 态只上报并标记重建，不在错误回调里 reset（错误回调内 reset 可能再次抛错）。
 */
export default class AvPlayerBridge implements MethodCallHandler, StreamHandler {
  private methodChannel: MethodChannel | null = null;
  private eventChannel: EventChannel | null = null;
  private sink: EventSink | null = null;
  private players: Map<string, PlayerEntry> = new Map();

  /** EntryAbility.configureFlutterEngine 中调用：注册方法/事件双通道。 */
  setup(flutterEngine: FlutterEngine): void {
    const messenger = flutterEngine.getDartExecutor().getBinaryMessenger();
    this.methodChannel = new MethodChannel(messenger, METHOD_CHANNEL);
    this.methodChannel.setMethodCallHandler(this);
    this.eventChannel = new EventChannel(messenger, EVENT_CHANNEL);
    this.eventChannel.setStreamHandler(this);
    Log.w(TAG, 'AVPlayer 桥就绪');
  }

  /** EntryAbility.onDestroy 中调用：释放所有播放器。 */
  shutdown(): void {
    const entries: PlayerEntry[] = [];
    this.players.forEach((entry: PlayerEntry): void => {
      entries.push(entry);
    });
    this.players.clear();
    for (let i = 0; i < entries.length; i++) {
      entries[i].pendingPlay = false;
      this.releaseEntry(entries[i]);
    }
    this.sink = null;
  }

  onListen(args: Any, events: EventSink): void {
    this.sink = events;
    Log.i(TAG, '事件通道已订阅');
  }

  onCancel(args: Any): void {
    this.sink = null;
    Log.i(TAG, '事件通道已取消');
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    this.dispatch(call, result).catch((e: Error): void => {
      Log.e(TAG, `${call.method} 异常: ${e.message}`);
      result.error('avplayer', e.message, null);
    });
  }

  private async dispatch(call: MethodCall, result: MethodResult): Promise<void> {
    switch (call.method) {
      case 'createPlayer':
        await this.handleCreate(call, result);
        return;
      case 'load':
        await this.handleLoad(call, result);
        return;
      case 'play':
        await this.handlePlay(call, result);
        return;
      case 'pause':
        await this.handlePause(call, result);
        return;
      case 'stop':
        await this.handleStop(call, result);
        return;
      case 'seek':
        this.handleSeek(call, result);
        return;
      case 'setVolume':
        this.handleSetVolume(call, result);
        return;
      case 'setPlaybackRate':
        this.handleSetPlaybackRate(call, result);
        return;
      case 'getPlaybackPositionProbe':
        this.handleGetPlaybackPositionProbe(call, result);
        return;
      case 'reset':
        await this.handleReset(call, result);
        return;
      case 'dispose':
        await this.handleDispose(call, result, false);
        return;
      case 'disposeAll':
        await this.handleDispose(call, result, true);
        return;
      default:
        result.notImplemented();
        return;
    }
  }

  // ---------- 方法实现 ----------

  private async handleCreate(call: MethodCall, result: MethodResult): Promise<void> {
    const id = this.stringArg(call, 'playerId');
    if (id === null) {
      result.error('400', '缺少 playerId', null);
      return;
    }
    // 先同步摘表再异步释放：释放（AVPlayer.release）期间晚到的 dispose 按 id
    // 找不到旧实例，不会把随后新建的同 id 播放器误删。真机 2026-10-28：原生
    // 错误触发 just_audio 自动降级 dispose，与回退重建交错，新实例被迟到
    // 的 delete 清掉，之后所有 load/play/setVolume 全是 404 播放器不存在。
    const old = this.detachEntry(id);
    if (old !== undefined) {
      await this.releaseEntry(old);
    }
    const entry = new PlayerEntry(id);
    await this.createNative(entry);
    this.players.set(id, entry);
    result.success(null);
  }

  private async handleLoad(call: MethodCall, result: MethodResult): Promise<void> {
    const id = this.stringArg(call, 'playerId');
    if (id === null) {
      result.error('400', '缺少 playerId', null);
      return;
    }
    const entry = this.players.get(id);
    if (entry === undefined) {
      result.error('404', `播放器不存在: ${id}`, null);
      return;
    }
    const url = this.stringArg(call, 'url');
    const filePath = this.stringArg(call, 'filePath');
    if (url === null && filePath === null) {
      result.error('400', 'url/filePath 至少一个', null);
      return;
    }
    const headers = this.parseHeaders(this.stringArg(call, 'headersJson'));
    const initialMs = this.numberArg(call, 'initialPositionMs') ?? 0;
    const seq = this.beginLoad(entry);
    Log.w(TAG, `load ${id} seq=${seq} file=${filePath !== null} headerCount=${Object.keys(headers).length} initialMs=${initialMs}`);
    try {
      const durationMs = await this.loadInternal(entry, seq, url, filePath, headers, initialMs);
      this.ensureCurrentLoad(entry, seq);
      Log.w(TAG, `load ${id} ok durationMs=${durationMs}`);
      const out: Map<string, string | number> = new Map();
      out.set('durationMs', durationMs);
      result.success(out);
    } catch (e) {
      const msg = (e as Error).message;
      Log.e(TAG, `load 失败 ${id} seq=${seq}: ${msg}`);
      result.error('load', msg, null);
    }
  }

  private async handlePlay(call: MethodCall, result: MethodResult): Promise<void> {
    const entry = this.entryOf(call);
    const player = entry !== null ? entry.player : null;
    if (entry === null || player === null) {
      result.error('404', '播放器不存在', null);
      return;
    }
    entry.playingIntent = true;
    this.emitDiag(entry.id, `play enter state=${player.state} pausing=${entry.pausing} ` +
      `pendingPlay=${entry.pendingPlay} intent=${entry.playingIntent} pos=${this.readCurrentTime(player)}`);
    // 焦点 PAUSE 的 pause() 尚未落地：先排队，pause 完成后由 pauseEntry 补发。
    // 否则 handlePlay 看到旧 state='playing' 直接返回，随后 pause 生效会卡死。
    if (entry.pausing) {
      entry.pendingPlay = true;
      Log.w(TAG, `play 排队：pause 在途`);
      this.emitDiag(entry.id, `play queued pausing=true state=${player.state}`);
      result.success(null);
      return;
    }
    const state = player.state;
    if (state === 'playing') {
      this.emitDiag(entry.id, `play ignored already playing pos=${this.readCurrentTime(player)}`);
      result.success(null);
      return;
    }
    if (state !== 'prepared' && state !== 'paused' && state !== 'completed') {
      if (state === 'idle' || state === 'initialized' || state === 'stopped') {
        // just_audio 激活平台时会先下发 play、再 load：此刻原生还没有可播
        // 音源，不能丢意图。load 完成（prepared + 初始 seek）后补发一次。
        entry.pendingPlay = true;
        Log.w(TAG, `play 挂起：state=${state}，prepared 后补发`);
        this.emitDiag(entry.id, `play pending state=${state}`);
      } else {
        entry.pendingPlay = false;
        entry.playingIntent = false;
        Log.w(TAG, `play 忽略：state=${state}`);
        this.emitDiag(entry.id, `play ignored state=${state}`);
      }
      result.success(null);
      return;
    }
    const startedAt = Date.now();
    this.emitDiag(entry.id, `play invoke state=${state} pos=${this.readCurrentTime(player)}`);
    try {
      const playPromise = player.play();
      setTimeout((): void => {
        const current = entry.player;
        if (current === null) {
          this.emitDiag(entry.id, `play +300ms player=null released=${entry.released}`);
          return;
        }
        this.emitDiag(entry.id, `play +300ms state=${current.state} ` +
          `pos=${this.readCurrentTime(current)} released=${entry.released}`);
      }, 300);
      await playPromise;
      this.emitDiag(entry.id, `play resolved after=${Date.now() - startedAt}ms ` +
        `state=${this.safeState(player)} intent=${entry.playingIntent} ` +
        `pos=${this.readCurrentTime(player)}`);
      // play 期间被焦点/用户暂停打断：补一次 pause，避免抢音。
      if (!entry.playingIntent) {
        await this.pauseEntry(entry);
      }
      result.success(null);
    } catch (e) {
      entry.playingIntent = false;
      Log.w(TAG, `play 忽略异常 ${entry.id}: ${(e as BusinessError).code}`);
      this.emitDiag(entry.id, `play rejected after=${Date.now() - startedAt}ms ` +
        `code=${(e as BusinessError).code} message=${(e as BusinessError).message} ` +
        `state=${this.safeState(player)} pos=${this.readCurrentTime(player)}`);
      result.success(null);
    }
  }

  /**
   * 统一暂停一次原生播放器：取消挂起 play、清播放意图；pause 在途时收到的
   * play 会排队并在 pause 完成后补发（实体设备上快速 PAUSE→RESUME 的竞态）。
   */
  private async pauseEntry(entry: PlayerEntry): Promise<void> {
    entry.pendingPlay = false;
    entry.playingIntent = false;
    const player = entry.player;
    if (player === null || entry.released || player.state !== 'playing') {
      return;
    }
    if (entry.pausing) {
      return;
    }
    entry.pausing = true;
    try {
      await player.pause();
    } catch (e) {
      Log.w(TAG, `${entry.id} pause 忽略异常: ${(e as BusinessError).code}`);
    } finally {
      entry.pausing = false;
    }
    const nextPlayer = entry.player;
    if (entry.pendingPlay && !entry.released && nextPlayer !== null) {
      entry.pendingPlay = false;
      entry.playingIntent = true;
      try {
        await nextPlayer.play();
      } catch (e) {
        entry.playingIntent = false;
        Log.w(TAG, `${entry.id} 补发 play 失败: ${(e as BusinessError).code}`);
      }
    } else {
      // 收口 pause 期间迟到的 state='playing' 事件，避免意图位残留。
      entry.playingIntent = false;
    }
  }

  private async handlePause(call: MethodCall, result: MethodResult): Promise<void> {
    const entry = this.entryOf(call);
    const player = entry !== null ? entry.player : null;
    if (entry === null || player === null) {
      result.error('404', '播放器不存在', null);
      return;
    }
    const hadPendingPlay = entry.pendingPlay;
    entry.pendingPlay = false;
    entry.playingIntent = false;
    this.emitDiag(entry.id, `pause enter state=${player.state} pausing=${entry.pausing} ` +
      `hadPendingPlay=${hadPendingPlay} pos=${this.readCurrentTime(player)}`);
    if (entry.pausing) {
      result.success(null);
      return;
    }
    if (player.state !== 'playing') {
      if (hadPendingPlay) {
        Log.w(TAG, `pause 取消挂起的 play：state=${player.state}`);
      }
      result.success(null);
      return;
    }
    await this.pauseEntry(entry);
    this.emitDiag(entry.id, `pause done state=${player.state} pos=${this.readCurrentTime(player)}`);
    result.success(null);
  }

  private async handleStop(call: MethodCall, result: MethodResult): Promise<void> {
    const entry = this.entryOf(call);
    const player = entry !== null ? entry.player : null;
    if (entry === null || player === null) {
      result.error('404', '播放器不存在', null);
      return;
    }
    entry.pendingPlay = false;
    entry.playingIntent = false;
    if (entry.pausing) {
      // pause 在途：停止意图已清，等 pause 收口即可，避免并发状态操作。
      result.success(null);
      return;
    }
    const state = player.state;
    if (state !== 'prepared' && state !== 'playing' && state !== 'paused' && state !== 'completed') {
      result.success(null);
      return;
    }
    try {
      await player.stop();
      result.success(null);
    } catch (e) {
      Log.w(TAG, `stop 忽略异常 ${entry.id}: ${(e as BusinessError).code}`);
      result.success(null);
    }
  }

  private handleSeek(call: MethodCall, result: MethodResult): void {
    const entry = this.entryOf(call);
    const player = entry !== null ? entry.player : null;
    const ms = this.numberArg(call, 'positionMs');
    if (entry === null || player === null) {
      result.error('404', '播放器不存在', null);
      return;
    }
    if (ms === null || ms < 0) {
      result.error('400', 'positionMs 非法', null);
      return;
    }
    const state = player.state;
    if (state !== 'prepared' && state !== 'playing' && state !== 'paused' && state !== 'completed') {
      Log.w(TAG, `seek 忽略：state=${state}`);
      this.emitDiag(entry.id, `seek ignored target=${ms} state=${state}`);
      result.success(null);
      return;
    }
    try {
      this.emitDiag(entry.id, `seek invoke target=${ms} state=${state} ` +
        `pos=${this.readCurrentTime(player)}`);
      player.seek(ms, media.SeekMode.SEEK_CLOSEST);
      // seek 看门狗：AVPlayer 对远程源（尤其大 FLAC）的 seek 可能永不回调
      // seekDone 且不报错。没有这个看门狗，Dart 侧只能靠位置是否前进猜，
      // 真机表现为「恢复重载后 16s 没有任何事件」（2026-12-03）。
      this.armSeekWatchdog(entry, ms);
      result.success(null);
    } catch (e) {
      this.emitDiag(entry.id, `seek rejected target=${ms} state=${state} ` +
        `code=${(e as BusinessError).code} message=${(e as BusinessError).message}`);
      result.error(`${(e as BusinessError).code}`, (e as BusinessError).message, null);
    }
  }

  /**
   * 布防 seek 看门狗：3s 内没收到 seekDone 就上报 seekTimeout，
   * Dart 侧据此把本次 seek/恢复判为失败并强制重建原生实例。
   *
   * 幂等：重复 seek 会重置目标并重排定时器（只保留最新一次）；齐播/恢复
   * 现在会等待 seek Future 完成，不会再每 3s 重发把看门狗无限续命。
   */
  private armSeekWatchdog(entry: PlayerEntry, targetMs: number): void {
    this.clearSeekWatchdog(entry);
    entry.pendingSeekMs = targetMs;
    entry.seekWatchdog =
        setTimeout((): void => {
          entry.seekWatchdog = -1;
          const pending = entry.pendingSeekMs;
          entry.pendingSeekMs = -1;
          if (pending < 0 || entry.released) {
            return;
          }
          Log.w(TAG, `${entry.id} seek 超时 target=${pending}ms`);
          this.emitSeekTimeout(entry.id, pending);
        }, 3000);
  }

  private clearSeekWatchdog(entry: PlayerEntry): void {
    if (entry.seekWatchdog !== -1) {
      clearTimeout(entry.seekWatchdog);
      entry.seekWatchdog = -1;
    }
    entry.pendingSeekMs = -1;
  }

  /** 原生确认 seek 完成：撤看门狗。 */
  private onSeekDone(entry: PlayerEntry, positionMs: number): void {
    this.clearSeekWatchdog(entry);
    this.emitEvent(entry.id, 'seekDone', positionMs);
  }

  private emitSeekTimeout(playerId: string, targetMs: number): void {
    const event: Map<string, string | number> = new Map();
    event.set('type', 'seekTimeout');
    event.set('playerId', playerId);
    event.set('targetMs', targetMs);
    this.sink?.success(event);
  }

  private handleSetPlaybackRate(call: MethodCall, result: MethodResult): void {
    const entry = this.entryOf(call);
    const player = entry !== null ? entry.player : null;
    const rate = this.numberArg(call, 'rate');
    if (entry === null || player === null) {
      result.error('404', '播放器不存在', null);
      return;
    }
    if (rate === null || !Number.isFinite(rate) || rate < 0.125 || rate > 4.0) {
      result.error('400', 'rate 非法', null);
      return;
    }
    const state = player.state;
    if (state !== 'prepared' && state !== 'playing' && state !== 'paused' && state !== 'completed') {
      // just_audio 激活平台时会先 setSpeed(1.0) 再 load：暂存到 prepared 后补发。
      entry.pendingRate = rate;
      result.success(null);
      return;
    }
    try {
      // API 20+ 连续倍率；旧系统没有该方法时调用抛错，由 Dart 侧回退硬定位。
      player.setPlaybackRate(rate);
      result.success(null);
    } catch (e) {
      Log.w(TAG, `${entry.id} setPlaybackRate 失败 rate=${rate}: ${(e as BusinessError).code}`);
      result.error('setPlaybackRate', 'AVPlayer 不支持连续倍率', null);
    }
  }

  /**
   * 位置探针：只读取原生位置，不参与播放控制。
   *
   * 优先 API 23 的 getCurrentPresentationTimestamp（微秒），再回退 API 18
   * getPlaybackPosition（毫秒），最后 currentTime。AVPlayer 不暴露输出缓冲
   * 时间戳，因此这里只能作为诊断位置快照，不能推导 outLatMs。
   */
  private handleGetPlaybackPositionProbe(call: MethodCall, result: MethodResult): void {
    const entry = this.entryOf(call);
    const player = entry !== null ? entry.player : null;
    if (entry === null || player === null) {
      result.success(this.positionProbeUnknown('player_missing', ''));
      return;
    }
    let state = '';
    try {
      state = player.state;
    } catch (e) {
      result.success(this.positionProbeUnknown('state_error', ''));
      return;
    }
    if (state !== 'prepared' && state !== 'playing' && state !== 'paused' && state !== 'completed') {
      result.success(this.positionProbeUnknown('invalid_state', state));
      return;
    }
    const api = deviceInfo.sdkApiVersion;
    // getCurrentPresentationTimestamp 仅 playing/paused/completed 可用。
    if (api >= 23 && state !== 'prepared') {
      try {
        const positionUs = player.getCurrentPresentationTimestamp();
        if (typeof positionUs === 'number' && Number.isFinite(positionUs) && positionUs >= 0) {
          result.success(this.positionProbeOk(
            'ohos_avplayer_presentation_us', positionUs / 1000.0, state));
          return;
        }
      } catch (e) {
        // 版本判断仍可能遇到运行时不可用/瞬时状态错误，继续回退毫秒接口。
      }
    }
    if (api >= 18) {
      try {
        const positionMs = player.getPlaybackPosition();
        if (typeof positionMs === 'number' && Number.isFinite(positionMs) && positionMs >= 0) {
          result.success(this.positionProbeOk('ohos_avplayer_position_ms', positionMs, state));
          return;
        }
      } catch (e) {
        // 继续回退 currentTime。
      }
    }
    try {
      const positionMs = player.currentTime;
      if (typeof positionMs === 'number' && Number.isFinite(positionMs) && positionMs >= 0) {
        result.success(this.positionProbeOk('ohos_avplayer_current_time_ms', positionMs, state));
        return;
      }
    } catch (e) {
      // 统一走 query_failed。
    }
    result.success(this.positionProbeUnknown('query_failed', state));
  }

  private positionProbeOk(method: string, positionMs: number, state: string): Record<string, Object> {
    const out: Record<string, Object> = {
      'valid': true,
      'method': method,
      'positionMs': positionMs,
      'state': state
    };
    return out;
  }

  private positionProbeUnknown(reason: string, state: string): Record<string, Object> {
    const out: Record<string, Object> = {
      'valid': false,
      'method': 'ohos_avplayer_position',
      'reason': reason
    };
    if (state.length > 0) {
      out['state'] = state;
    }
    return out;
  }

  private handleSetVolume(call: MethodCall, result: MethodResult): void {
    const entry = this.entryOf(call);
    const player = entry !== null ? entry.player : null;
    const volume = this.numberArg(call, 'volume');
    if (entry === null || player === null) {
      result.error('404', '播放器不存在', null);
      return;
    }
    if (volume === null) {
      result.error('400', 'volume 非法', null);
      return;
    }
    const v = volume < 0 ? 0 : (volume > 1 ? 1 : volume);
    const state = player.state;
    const prevVolume = entry.lastDiagVolume;
    if (state !== 'prepared' && state !== 'playing' && state !== 'paused' && state !== 'completed') {
      // 装载期 just_audio 会先下发音量：暂存，prepared 后补发
      // （AVPlayer 在 idle/initialized 调 setVolume 会报 5400102）。
      entry.pendingVolume = v;
      entry.lastDiagVolume = v;
      this.emitDiag(entry.id, `setVolume pending v=${v.toFixed(3)} state=${state}`);
      result.success(null);
      return;
    }
    try {
      player.setVolume(v);
      if (v === 0 || prevVolume <= 0 || Math.abs(v - prevVolume) >= 0.25) {
        this.emitDiag(entry.id, `setVolume v=${v.toFixed(3)} prev=${prevVolume.toFixed(3)} state=${state}`);
      }
      entry.lastDiagVolume = v;
      result.success(null);
    } catch (e) {
      Log.w(TAG, `setVolume 忽略异常 ${entry.id}: ${(e as BusinessError).code}`);
      this.emitDiag(entry.id, `setVolume rejected v=${v.toFixed(3)} state=${state} ` +
        `code=${(e as BusinessError).code} message=${(e as BusinessError).message}`);
      result.success(null);
    }
  }

  private async handleReset(call: MethodCall, result: MethodResult): Promise<void> {
    const entry = this.entryOf(call);
    if (entry === null || entry.player === null) {
      result.success(null);
      return;
    }
    await this.resetEntry(entry);
    result.success(null);
  }

  private async handleDispose(call: MethodCall, result: MethodResult, all: boolean): Promise<void> {
    if (all) {
      const entries: PlayerEntry[] = [];
      this.players.forEach((entry: PlayerEntry): void => {
        entries.push(entry);
      });
      this.players.clear();
      for (let i = 0; i < entries.length; i++) {
        entries[i].pendingPlay = false;
        await this.releaseEntry(entries[i]);
      }
      result.success(null);
      return;
    }
    const id = this.stringArg(call, 'playerId');
    if (id === null) {
      result.error('400', '缺少 playerId', null);
      return;
    }
    // 同步摘表后再 await 释放：与 handleCreate 同一竞态防线（见该处注释）。
    const entry = this.detachEntry(id);
    if (entry !== undefined) {
      entry.pendingPlay = false;
      await this.releaseEntry(entry);
    }
    result.success(null);
  }

  /**
   * 同步摘除 id 对应实例：其后按 id 到达的消息（play/seek/setVolume/load）
   * 立即按“不存在”处理，释放过程不再影响同名新实例。
   */
  private detachEntry(id: string): PlayerEntry | undefined {
    const entry = this.players.get(id);
    this.players.delete(id);
    return entry;
  }

  // ---------- 原生实现 ----------

  private async createNative(entry: PlayerEntry): Promise<void> {
    const player = await media.createAVPlayer();
    entry.player = player;
    entry.released = false;
    this.attachListeners(entry);
  }

  private attachListeners(entry: PlayerEntry): void {
    const player = entry.player;
    if (player === null) {
      return;
    }
    player.on('stateChange', (state: media.AVPlayerState, reason: media.StateChangeReason): void => {
      this.onStateChange(entry, state, reason);
    });
    player.on('error', (err: BusinessError): void => {
      this.onError(entry, err);
    });
    player.on('timeUpdate', (time: number): void => {
      this.emitEvent(entry.id, 'position', time);
    });
    player.on('durationUpdate', (duration: number): void => {
      this.emitEvent(entry.id, 'duration', duration);
    });
    player.on('bufferingUpdate', (infoType: media.BufferingInfoType, value: number): void => {
      this.emitBuffered(entry.id, infoType, value);
    });
    player.on('seekDone', (time: number): void => {
      this.onSeekDone(entry, time);
    });
    player.on('endOfStream', (): void => {
      this.emitEvent(entry.id, 'ended', 0);
    });
    player.on('audioInterrupt', (event: audio.InterruptEvent): void => {
      this.onAudioInterrupt(entry, event);
    });
  }

  private onStateChange(entry: PlayerEntry, state: media.AVPlayerState, reason: media.StateChangeReason): void {
    Log.w(TAG, `${entry.id} state=${state} reason=${reason}`);
    this.emitDiag(entry.id, `state=${state} reason=${reason} ` +
      `pos=${this.readCurrentTime(entry.player)}`);
    if (state === 'initialized') {
      if (entry.preparing) {
        const player = entry.player;
        if (player !== null) {
          const seq = entry.loadSeq;
          player.prepare().catch((e: BusinessError): void => {
            this.failLoad(entry, `prepare 失败 ${e.code}: ${e.message}`, seq);
          });
        }
      }
      return;
    }
    if (state === 'prepared') {
      const duration = entry.player !== null ? entry.player.duration : -1;
      const resolve = entry.onPrepared;
      entry.onPrepared = null;
      entry.onLoadError = null;
      entry.preparing = false;
      this.emitStateEvent(entry.id, 'prepared');
      if (entry.pendingVolume >= 0 && entry.player !== null) {
        try {
          entry.player.setVolume(entry.pendingVolume);
          entry.lastDiagVolume = entry.pendingVolume;
          this.emitDiag(entry.id, `prepared apply pendingVolume=${entry.pendingVolume.toFixed(3)}`);
        } catch (e) {
          Log.w(TAG, `${entry.id} 补发音量失败: ${(e as BusinessError).code}`);
          this.emitDiag(entry.id, `prepared apply pendingVolume failed ` +
            `v=${entry.pendingVolume.toFixed(3)} code=${(e as BusinessError).code}`);
        }
        entry.pendingVolume = -1;
      }
      if (entry.pendingRate >= 0 && entry.player !== null) {
        try {
          entry.player.setPlaybackRate(entry.pendingRate);
        } catch (e) {
          Log.w(TAG, `${entry.id} 补发倍率失败: ${(e as BusinessError).code}`);
        }
        entry.pendingRate = -1;
      }
      if (resolve !== null) {
        resolve(duration);
      }
      return;
    }
    if (state === 'playing') {
      entry.playingIntent = true;
      this.emitStateEvent(entry.id, 'playing');
      return;
    }
    if (state === 'paused') {
      // 手动暂停时 just_audio 已先翻 playing=false 并冻结在墙钟插值位置；
      // 这里把原生真实停顿位置一并带回，适配层在 _emit 前刷新 _position，
      // 避免进度条回跳到上一次 timeUpdate（最多 100ms）。
      if (!entry.pausing && !entry.pendingPlay) {
        entry.playingIntent = false;
      }
      this.emitStateEvent(entry.id, 'paused', this.readCurrentTime(entry.player));
      return;
    }
    if (state === 'completed') {
      entry.playingIntent = false;
      this.emitStateEvent(entry.id, 'completed');
      return;
    }
    if (state === 'stopped') {
      this.emitStateEvent(entry.id, 'stopped');
      return;
    }
    if (state === 'idle') {
      this.emitStateEvent(entry.id, 'idle');
      return;
    }
    if (state === 'error') {
      entry.playingIntent = false;
      // 不在这里 emitError：AVPlayer 进 error 态时，紧随其后的 on('error')
      // 才带着真实错误码（5400103 IO / 5400104 超时 / 5400106 格式不支持）。
      // 旧实现抢先上报 code=-1「AVPlayer 进入 error 状态」，把 errorReported
      // 置位，真实错误码因此永远到不了 Dart——分类只能看到 -1，网络类故障
      // 被判成「不可恢复」直接跳歌（2026-12-03 真机）。
      //
      // 现在改为：本回调只标记需要重建 + 让在途装载失败；真实错误码由
      // onError 上报。若 3s 内 on('error') 没来（部分机型/场景只发状态），
      // 再用 -1 兜底一次，保证上层至少能触发恢复。
      if (!entry.errorReported) {
        entry.needsRecreate = true;
        if (entry.errorFallbackTimer === -1) {
          entry.errorFallbackTimer = setTimeout((): void => {
            entry.errorFallbackTimer = -1;
            if (!entry.errorReported && !entry.released) {
              entry.errorReported = true;
              this.emitError(entry.id, -1, 'AVPlayer 进入 error 状态（无详细错误码）');
            }
          }, 3000);
        }
      }
      this.failLoad(entry, 'AVPlayer 进入 error 状态', entry.loadSeq);
      return;
    }
    // released 不上报（dispose 路径无需驱动 Dart 状态机）。
  }

  /**
   * 音频焦点中断（系统强制暂停/恢复）。
   *
   * 关键：鸿蒙系统抢占焦点时会直接暂停音频流，但 AVPlayer.state 仍保持
   * 'playing'，且不会自动恢复。这里必须：
   * - 在 pause/stop hint 时主动 player.pause()，让 stateChange 驱动 Dart 同步；
   * - 把中断时刻的 currentTime 一并上报，Dart 侧据此把进度从墙钟插值回退到
   *   真实停顿点；
   * - RESUME 只通知 Dart，由 PlayerProvider 按 audio_focus_enabled 决定是否
   *   play()，避免“忽略音频焦点”开关失效。
   */
  private onAudioInterrupt(entry: PlayerEntry, event: audio.InterruptEvent): void {
    const player = entry.player;
    if (player === null || entry.released) {
      return;
    }
    // 播放意图优先：系统强制暂停不改 AVPlayer.state，装载中/play 挂起时
    // state 甚至还不是 playing；只看 state 会把有效打断误判成“本来没在播”。
    const wasPlaying = entry.playingIntent || entry.pendingPlay || player.state === 'playing';
    const forced = event.forceType === audio.InterruptForceType.INTERRUPT_FORCE;
    let positionMs = -1;
    try {
      positionMs = player.currentTime;
    } catch (e) {
      // 极端状态下 currentTime 不可读：位置交给 Dart 侧最后一次上报。
      positionMs = -1;
    }
    Log.w(TAG, `${entry.id} audioInterrupt hint=${event.hintType} force=${event.forceType} wasPlaying=${wasPlaying} pos=${positionMs}`);
    this.emitDiag(entry.id, `audioInterrupt hint=${event.hintType} forced=${forced} ` +
      `wasPlaying=${wasPlaying} pos=${positionMs} state=${this.safeState(player)}`);

    if (event.hintType === audio.InterruptHint.INTERRUPT_HINT_PAUSE) {
      this.emitInterrupt(entry.id, 'pause', forced, wasPlaying, positionMs);
      if (wasPlaying) {
        // 取消尚未起播的 play，并同步 AVPlayer 状态（系统不改 state）。
        this.pauseEntry(entry).catch((e: BusinessError): void => {
          Log.w(TAG, `${entry.id} 焦点暂停同步失败: ${e.code}`);
        });
      }
      return;
    }
    if (event.hintType === audio.InterruptHint.INTERRUPT_HINT_STOP) {
      this.emitInterrupt(entry.id, 'stop', forced, wasPlaying, positionMs);
      if (wasPlaying) {
        // 用 pause 而非 stop：保留当前进度，用户可手动继续。
        this.pauseEntry(entry).catch((e: BusinessError): void => {
          Log.w(TAG, `${entry.id} 焦点停止同步失败: ${e.code}`);
        });
      }
      return;
    }
    if (event.hintType === audio.InterruptHint.INTERRUPT_HINT_RESUME) {
      this.emitInterrupt(entry.id, 'resume', forced, wasPlaying, positionMs);
      return;
    }
    // DUCK/UNDUCK 由系统调音量，播放状态不变；只记录日志。
  }

  /**
   * 撤掉「error 状态已到、真实错误码未到」的兜底定时器。
   *
   * 在装载/复位/释放时调用：旧场景的兜底若残留下来，会对着新场景的上报一次
   * 过期错误，把刚装载成功的曲目误判成故障。
   */
  private clearErrorFallback(entry: PlayerEntry): void {
    if (entry.errorFallbackTimer !== -1) {
      clearTimeout(entry.errorFallbackTimer);
      entry.errorFallbackTimer = -1;
    }
  }

  private onError(entry: PlayerEntry, err: BusinessError): void {
    Log.e(TAG, `${entry.id} error ${err.code}: ${err.message}`);
    this.emitDiag(entry.id, `error code=${err.code} message=${err.message} ` +
      `state=${this.safeState(entry.player)}`);
    // 5400102 = Operate Not Permit（如装载期 setVolume / 非法状态操作）。
    // 不是源/网络错误，不能打断装载或触发重建。
    if (err.code === 5400102) {
      return;
    }
    // 真实错误码到了：撤掉 stateChange 那边的兜底定时器，避免重复上报。
    this.clearErrorFallback(entry);
    entry.playingIntent = false;
    if (!entry.errorReported) {
      entry.errorReported = true;
      entry.needsRecreate = true;
      this.emitError(entry.id, err.code, err.message);
    }
    this.failLoad(entry, `AVPlayer 错误 ${err.code}: ${err.message}`, entry.loadSeq);
  }

  /**
   * 开始一次新装载：自增代次并让上一次仍在等待的装载立即失败。
   * 旧装载之后的 `result.error` 由 Dart 侧按切歌令牌静默丢弃；这里若继续
   * 共用 onPrepared/onLoadError，旧装载的 15s 超时还会误伤新装载。
   */
  private beginLoad(entry: PlayerEntry): number {
    const seq = ++entry.loadSeq;
    const reject = entry.onLoadError;
    entry.onPrepared = null;
    entry.onLoadError = null;
    entry.preparing = false;
    entry.pendingPlay = false;
    if (reject !== null) {
      reject('装载已被新请求取代');
    }
    return seq;
  }

  /** 旧装载在任意 await 之后恢复执行前核对：不是最新代次立即退出。 */
  private ensureCurrentLoad(entry: PlayerEntry, seq: number): void {
    if (entry.loadSeq !== seq) {
      throw new Error('装载已被新请求取代');
    }
  }

  private failLoad(entry: PlayerEntry, message: string, seq: number): void {
    if (entry.loadSeq !== seq) {
      return;
    }
    const reject = entry.onLoadError;
    entry.onLoadError = null;
    entry.onPrepared = null;
    entry.preparing = false;
    entry.pendingPlay = false;
    if (reject !== null) {
      reject(message);
    }
  }

  private async loadInternal(entry: PlayerEntry, seq: number, url: string | null, filePath: string | null,
    headers: Record<string, string>, initialMs: number): Promise<number> {
    this.ensureCurrentLoad(entry, seq);
    if (entry.player === null || entry.needsRecreate || entry.released) {
      if (entry.player !== null) {
        await this.releaseEntry(entry);
      }
      await this.createNative(entry);
      this.ensureCurrentLoad(entry, seq);
    }
    const player = entry.player;
    if (player === null) {
      throw new Error('AVPlayer 创建失败');
    }
    // 上一个源先复位：just_audio 可能对同一实例连续 load。
    if (player.state !== 'idle') {
      try {
        await player.reset();
        this.ensureCurrentLoad(entry, seq);
      } catch (e) {
        if (entry.loadSeq !== seq) {
          throw new Error('装载已被新请求取代');
        }
        Log.w(TAG, `${entry.id} reset 失败，重建播放器: ${(e as BusinessError).code}`);
        await this.releaseEntry(entry);
        await this.createNative(entry);
        this.ensureCurrentLoad(entry, seq);
      }
    }
    const active = entry.player;
    if (active === null) {
      throw new Error('AVPlayer 重建失败');
    }
    this.ensureCurrentLoad(entry, seq);
    Log.w(TAG, `loadInternal ${entry.id} seq=${seq} state=${active.state} file=${filePath !== null} headerCount=${Object.keys(headers).length}`);
    this.closeFd(entry);
    this.clearErrorFallback(entry);
    // reset 会取消在途 seek：旧看门狗留着会对新装载误报 seekTimeout。
    this.clearSeekWatchdog(entry);
    entry.errorReported = false;
    entry.needsRecreate = false;
    entry.preparing = true;

    const prepared = new Promise<number>((resolve: (durationMs: number) => void,
      reject: (message: string) => void): void => {
      if (entry.loadSeq !== seq) {
        reject('装载已被新请求取代');
        return;
      }
      entry.onPrepared = resolve;
      entry.onLoadError = reject;
    });

    try {
      if (filePath !== null) {
        const file = fs.openSync(filePath, fs.OpenMode.READ_ONLY);
        entry.fd = file.fd;
        const stat = fs.statSync(filePath);
        active.fdSrc = {
          fd: file.fd,
          offset: 0,
          length: stat.size
        };
        Log.w(TAG, `load ${entry.id} fdSrc fd=${file.fd} size=${stat.size}`);
      } else if (url !== null && Object.keys(headers).length > 0) {
        const source = media.createMediaSourceWithUrl(url, headers);
        Log.w(TAG, `load ${entry.id} setMediaSource headerCount=${Object.keys(headers).length}`);
        // 注意：部分系统版本 setMediaSource 同步返回 void（非 Promise），
        // 不能 .then；进度由 stateChange（initialized→prepared）与 15s
        // 兜底定时器驱动，失败由 error 回调收口。
        try {
          active.setMediaSource(source);
        } catch (e) {
          this.failLoad(entry, `setMediaSource 失败 ${(e as BusinessError).code}: ${(e as BusinessError).message}`, seq);
          throw new Error('setMediaSource 失败');
        }
      } else if (url !== null) {
        active.url = url;
        Log.w(TAG, `load ${entry.id} url set state=${active.state}`);
      } else {
        throw new Error('url/filePath 均为空');
      }
    } catch (e) {
      throw new Error(`置源失败: ${(e as BusinessError).message}`);
    }

    const timer = setTimeout((): void => {
      this.failLoad(entry, 'load 超时（15s 未 prepared）', seq);
    }, 15000);
    try {
      const duration = await prepared;
      this.ensureCurrentLoad(entry, seq);
      if (initialMs > 0) {
        try {
          active.seek(initialMs, media.SeekMode.SEEK_CLOSEST);
        } catch (e) {
          Log.w(TAG, `${entry.id} 初始 seek 失败: ${(e as BusinessError).code}`);
        }
      }
      // just_audio 激活平台时可能先 play 再 load：在 prepared + 初始 seek
      // 都完成后再补发，避免从 0 起播闪一下再跳到断点。
      const pendingPlayer = entry.player;
      if (entry.pendingPlay && pendingPlayer !== null && !entry.released) {
        entry.pendingPlay = false;
        entry.playingIntent = true;
        Log.w(TAG, `${entry.id} load 完成，补发挂起的 play`);
        this.emitDiag(entry.id, `load pendingPlay invoke state=${this.safeState(pendingPlayer)} ` +
          `pos=${this.readCurrentTime(pendingPlayer)}`);
        pendingPlayer.play().then((): void => {
          this.emitDiag(entry.id, `load pendingPlay resolved state=${this.safeState(entry.player)}`);
          // 补发期间又来了焦点抢占/用户暂停：补一次 pause，避免装载完成后抢音。
          if (!entry.playingIntent) {
            this.pauseEntry(entry).catch((e: BusinessError): void => {
              Log.w(TAG, `${entry.id} 补发后暂停失败: ${e.code}`);
            });
          }
        }).catch((e: BusinessError): void => {
          entry.playingIntent = false;
          Log.w(TAG, `${entry.id} 补发 play 失败: ${e.code}`);
          this.emitDiag(entry.id, `load pendingPlay rejected code=${e.code} message=${e.message}`);
        });
      }
      return duration;
    } finally {
      clearTimeout(timer);
    }
  }

  private async resetEntry(entry: PlayerEntry): Promise<void> {
    const player = entry.player;
    this.closeFd(entry);
    entry.preparing = false;
    entry.onPrepared = null;
    entry.onLoadError = null;
    entry.pendingPlay = false;
    entry.pendingRate = -1;
    if (player === null) {
      return;
    }
    try {
      if (player.state !== 'idle' && player.state !== 'released') {
        await player.reset();
      }
      this.clearErrorFallback(entry);
      entry.errorReported = false;
      entry.needsRecreate = false;
    } catch (e) {
      Log.w(TAG, `${entry.id} reset 失败，标记重建: ${(e as BusinessError).code}`);
      entry.needsRecreate = true;
    }
  }

  private async releaseEntry(entry: PlayerEntry): Promise<void> {
    this.closeFd(entry);
    // 释放后兜底定时器再触发只会产生幽灵错误，必须先撤。
    this.clearErrorFallback(entry);
    this.clearSeekWatchdog(entry);
    const player = entry.player;
    const startedAt = Date.now();
    entry.player = null;
    entry.released = true;
    this.emitDiag(entry.id, `release begin state=${this.safeState(player)}`);
    entry.preparing = false;
    entry.onPrepared = null;
    entry.pendingRate = -1;
    if (entry.onLoadError !== null) {
      const reject = entry.onLoadError;
      entry.onLoadError = null;
      reject('播放器已释放');
    }
    if (player === null) {
      this.emitDiag(entry.id, `release done player=null ms=${Date.now() - startedAt}`);
      return;
    }
    try {
      player.off('stateChange');
      player.off('error');
      player.off('timeUpdate');
      player.off('durationUpdate');
      player.off('bufferingUpdate');
      player.off('seekDone');
      player.off('endOfStream');
      player.off('audioInterrupt');
      await player.release();
      this.emitDiag(entry.id, `release done ms=${Date.now() - startedAt}`);
    } catch (e) {
      Log.w(TAG, `${entry.id} release 失败: ${(e as BusinessError).code}`);
      this.emitDiag(entry.id, `release failed ms=${Date.now() - startedAt} ` +
        `code=${(e as BusinessError).code} message=${(e as BusinessError).message}`);
    }
  }

  private closeFd(entry: PlayerEntry): void {
    if (entry.fd < 0) {
      return;
    }
    try {
      fs.closeSync(entry.fd);
    } catch (e) {
      Log.w(TAG, `${entry.id} 关闭 fd 失败: ${(e as BusinessError).code}`);
    }
    entry.fd = -1;
  }

  // ---------- 事件 ----------

  private emitEvent(playerId: string, type: string, value: number): void {
    const event: Map<string, string | number> = new Map();
    event.set('type', type);
    event.set('playerId', playerId);
    event.set('value', value);
    this.sink?.success(event);
  }

  private emitStateEvent(playerId: string, state: string, positionMs: number = -1): void {
    const event: Map<string, string | number> = new Map();
    event.set('type', 'state');
    event.set('playerId', playerId);
    event.set('state', state);
    if (positionMs >= 0) {
      event.set('positionMs', positionMs);
    }
    this.sink?.success(event);
  }

  /** 读原生当前播放位置（ms）；不可读时返回 -1，由 Dart 沿用最后一次上报。 */
  private readCurrentTime(player: media.AVPlayer | null): number {
    if (player === null) {
      return -1;
    }
    try {
      return player.currentTime;
    } catch (e) {
      return -1;
    }
  }

  private emitInterrupt(playerId: string, hint: string, forced: boolean,
    wasPlaying: boolean, positionMs: number): void {
    const event: Map<string, string | number> = new Map();
    event.set('type', 'audioInterrupt');
    event.set('playerId', playerId);
    event.set('hint', hint);
    event.set('forced', forced ? 1 : 0);
    event.set('wasPlaying', wasPlaying ? 1 : 0);
    event.set('positionMs', positionMs);
    this.sink?.success(event);
  }

  private emitBuffered(playerId: string, infoType: media.BufferingInfoType, value: number): void {
    const event: Map<string, string | number> = new Map();
    event.set('type', 'buffered');
    event.set('playerId', playerId);
    event.set('infoType', infoType);
    event.set('value', value);
    this.sink?.success(event);
  }

  private emitError(playerId: string, code: number, message: string): void {
    const event: Map<string, string | number> = new Map();
    event.set('type', 'error');
    event.set('playerId', playerId);
    event.set('code', code);
    event.set('message', message);
    this.sink?.success(event);
  }

  /** 原生诊断日志：经同一事件通道回传 Dart，进入应用导出日志。 */
  private emitDiag(playerId: string, message: string): void {
    const event: Map<string, string | number> = new Map();
    event.set('type', 'diag');
    event.set('playerId', playerId);
    event.set('message', message);
    this.sink?.success(event);
  }

  private safeState(player: media.AVPlayer | null): string {
    if (player === null) {
      return 'null';
    }
    try {
      return player.state;
    } catch (e) {
      return 'unknown';
    }
  }

  // ---------- 参数工具 ----------

  private stringArg(call: MethodCall, key: string): string | null {
    const v = call.argument(key) as string | null;
    return v ?? null;
  }

  private numberArg(call: MethodCall, key: string): number | null {
    const v = call.argument(key) as number | null;
    return v ?? null;
  }

  private parseHeaders(json: string | null): Record<string, string> {
    const out: Record<string, string> = {};
    if (json === null || json.length === 0) {
      return out;
    }
    try {
      const parsed = JSON.parse(json) as Record<string, string>;
      const keys: string[] = Object.keys(parsed);
      for (const k of keys) {
        out[k] = parsed[k];
      }
    } catch (e) {
      Log.w(TAG, `headersJson 解析失败: ${(e as Error).message}`);
    }
    return out;
  }

  private entryOf(call: MethodCall): PlayerEntry | null {
    const id = this.stringArg(call, 'playerId');
    if (id === null) {
      return null;
    }
    const entry = this.players.get(id);
    return entry !== undefined ? entry : null;
  }
}
