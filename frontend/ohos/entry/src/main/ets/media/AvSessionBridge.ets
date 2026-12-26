
import {
  FlutterEngine,
  Log,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult
} from '@ohos/flutter_ohos';
import { avSession } from '@kit.AVSessionKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { common, Want, wantAgent, WantAgent } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { image } from '@kit.ImageKit';
import { fileIo } from '@kit.CoreFileKit';

const TAG = 'SelfMusicAVSession';
/** 与 Dart 侧（ohos_media_session.dart）约定的媒体播控通道。 */
const AV_CHANNEL = 'selfmusic/avsession';
/** 点通知/播控卡拉回应用（与启动命令一致）。 */
const BUNDLE_NAME = 'com.shamiko.selfmusic';
const ABILITY_NAME = 'EntryAbility';

/** 桌面歌词最新目标状态（Dart 侧最近一次下发的三态）。 */
interface DesktopLyricTarget {
  enabled: boolean;
  visible: boolean;
  locked: boolean;
}

/** 自己下发的桌面歌词状态期望回声（带登记时间，过期丢弃）。 */
interface DesktopLyricEcho {
  value: boolean;
  at: number;
}

/** 自己下发后等待系统回声的有效窗口：超时视为回调丢失，避免残留误吞外部操作。 */
const DESKTOP_LYRIC_ECHO_TTL_MS = 1000;

/**
 * AVSession 媒体播控桥（2026-09-29 定稿设计）：
 *
 * 职责：把 Dart 侧的播放状态镜像到系统 AVSession，使通知栏/锁屏/播控中心
 * 出现媒体播控卡（收藏/上一首/播放暂停/下一首/循环模式），并在播放期间
 * 申请 AUDIO_PLAYBACK 长时任务兜底进程保活。
 *
 * 通道协议（selfmusic/avsession）：
 * - Dart → ArkTS：
 *   - start：首次播放时创建会话。参数=元数据+播放态全集（见 buildMetadata/
 *     buildPlaybackState）+ showControls（false=播控卡隐藏模式：不建会话，
 *     仅申请长时任务保活）；幂等——会话已存在时降级为 updateMetadata+updateState。
 *   - updateMetadata：切歌时推元数据（assetId/title/artist/album/duration/
 *     coverPath/lyric）。
 *   - updateState：播放/暂停/进度/收藏/循环模式变化时推播放态。
 *   - destroy：主动收卡（销毁会话+停长时任务）。
 * - ArkTS → Dart（系统播控卡按钮 → 方法名直传）：
 *   play / pause / stop / playNext / playPrevious / seek(time) /
 *   setLoopMode(mode) / toggleFavorite(assetId)；
 *   insightPlay(playlistId)（播控中心 PlayMusicList 意图调用，非会话命令，
 *   由意图执行器经静态投递段转投，冷启动 Dart 未就绪时先暂存）。
 *
 * 会话生命周期（AVSession 规范）：create → setAVMetadata + setAVPlaybackState
 * + on(命令) → activate；元数据与命令注册必须先于 activate。
 * 长时任务：activate 成功后申请；API 20+ 接入 AVSession 后通知由 AVSession
 * 统一接管，不会与长时任务通知重复。
 * 进度：系统按 position{elapsedTime, updateTime} 自算，仅在状态变化时推送。
 * 歌词：标准 LRC 文本经 AVMetadata.lyric 下发（上限 40960 字节由 Dart 侧
 * 按 UTF-8 截断保证，ArkTS 侧信任传入）。
 * 封面（两段式，2026-09-30 定稿）：元数据先行（卡片秒出，缺封面显示应用
 * 图标），封面异步解码后经第二次 setAVMetadata 补推。coverPath 为本应用
 * 沙箱绝对路径，走 fd→ImageSource→PixelMap 进 IPC 共享内存——string uri
 * 形式要求 av_session 服务进程能访问该路径，沙箱路径它读不了（实测
 * isImageValid 判非法，980000502 阻断整卡）；PixelMap 保持引用至替换完成
 * 才 release（过早释放疑似首轮 GetMediaImageTopic checkFail 死因）。
 */
export default class AvSessionBridge implements MethodCallHandler {
  private context: common.UIAbilityContext;
  private channel: MethodChannel | null = null;
  private session: avSession.AVSession | null = null;
  private backgroundRunning: boolean = false;
  /** 当前已生效封面（保持引用防送显失败，替换完成后才 release）。 */
  private currentCover: image.PixelMap | null = null;
  /** 无封面曲目的占位图（应用图标 icon.png，惰性解码一次并常驻；
   *  不参与 currentCover 的替换释放）。 */
  private placeholderCover: image.PixelMap | null = null;
  /** 上次封面路径+内容指纹（去重：同曲重复 updateMetadata 不重解码；
   *  同一路径被原地重写时指纹变化，仍会重新解码换图）。 */
  private lastCoverKey: string | null = null;
  /** 封面任务票据（快速切歌竞态：仅最新任务可生效）。 */
  private coverJob: number = 0;

  /**
   * 桌面歌词最新目标状态（会话未建/重建期间也常驻；每次 Dart 下发覆盖旧值，
   * 所有 apply 走串行队列，start 成功后按最新值补应用——取代旧的 pending*
   * 三字段：旧实现补应用后不清除、且与后续 Dart 下发并发乱序）。
   */
  private desktopLyricTarget: DesktopLyricTarget = {
    enabled: false,
    visible: true,
    locked: false
  };
  /** 是否收到过桌面歌词目标状态（首次下发前无需补应用）。 */
  private hasDesktopLyricTarget: boolean = false;
  /** 当前会话已应用的系统状态（同值去重；会话销毁/重建时清空）。 */
  private appliedDesktopLyricEnabled: boolean | null = null;
  private appliedDesktopLyricVisible: boolean | null = null;
  private appliedDesktopLyricLocked: boolean | null = null;
  /** 桌面歌词系统调用串行链：所有 apply 排队，避免快速「暂停→播放」乱序。 */
  private desktopLyricChain: Promise<void> = Promise.resolve();
  /** 自己下发的可见性/锁定值待系统回声队列（识别并过滤自身调用回调）。 */
  private expectedDesktopLyricVisibleEchoes: Array<DesktopLyricEcho> = [];
  private expectedDesktopLyricLockedEchoes: Array<DesktopLyricEcho> = [];

  constructor(context: common.UIAbilityContext) {
    this.context = context;
    AvSessionBridge.instance = this;
  }

  /** 全局单例引用：意图执行器（PlayMusicListExecutor）无构造入参注入路径，
   * 经静态入口投递（见 handleInsightPlay）。 */
  private static instance: AvSessionBridge | null = null;

  /** Dart 侧就绪标志（boot 通道 ready 上报）：就绪前到达的意图调用暂存。 */
  private static dartReady: boolean = false;

  /** 暂存的意图播放请求（undefined=无暂存，null=续播语义，字符串=歌单标识）。 */
  private static pendingInsightPlaylist: string | null | undefined = undefined;

  /**
   * 播控中心 PlayMusicList 意图调用静态入口（意图执行器调用）：
   * Dart 未就绪（冷启动意图先于 main() 完成）时暂存请求，由
   * [notifyDartReady] 放行——投递不进冷启动关键路径；Dart 侧
   * （ohos_media_session.dart）以 'insightPlay' 命令接收，
   * playlistId 为 null 表示续播最近队列（历史歌单兜底语义）。
   */
  static handleInsightPlay(playlistId: string | null): void {
    const inst = AvSessionBridge.instance;
    if (!AvSessionBridge.dartReady || inst == null || inst.channel == null) {
      AvSessionBridge.pendingInsightPlaylist = playlistId;
      return;
    }
    inst.channel.invokeMethod('insightPlay', playlistId);
  }

  /** Dart main() 完成（EntryAbility.onBootReady）后调用：放行暂存的意图请求。 */
  static notifyDartReady(): void {
    AvSessionBridge.dartReady = true;
    const pending = AvSessionBridge.pendingInsightPlaylist;
    AvSessionBridge.pendingInsightPlaylist = undefined;
    if (pending === undefined) {
      return;
    }
    const inst = AvSessionBridge.instance;
    inst?.channel?.invokeMethod('insightPlay', pending);
  }

  /** EntryAbility.configureFlutterEngine 中调用。 */
  setup(flutterEngine: FlutterEngine): void {
    const messenger = flutterEngine.getDartExecutor().getBinaryMessenger();
    this.channel = new MethodChannel(messenger, AV_CHANNEL);
    this.channel.setMethodCallHandler(this);
    Log.i(TAG, 'AVSession 桥就绪');
  }

  /** EntryAbility.onDestroy / Dart destroy 后的资源回收。 */
  shutdown(): void {
    this.lastCoverKey = null;
    this.coverJob++;
    this.releaseCover();
    this.resetAppliedDesktopLyric();
    if (this.backgroundRunning) {
      this.backgroundRunning = false;
      backgroundTaskManager.stopBackgroundRunning(this.context)
        .then((): void => {
          Log.i(TAG, '长时任务已停止');
        })
        .catch((err: BusinessError): void => {
          Log.w(TAG, `停止长时任务失败：${err.code} ${err.message}`);
        });
    }
    if (this.session) {
      const session = this.session;
      this.session = null;
      session.destroy()
        .then((): void => {
          Log.i(TAG, 'AVSession 已销毁，播控卡收起');
        })
        .catch((err: BusinessError): void => {
          Log.w(TAG, `销毁 AVSession 失败：${err.code} ${err.message}`);
        });
    }
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    switch (call.method) {
      case 'start':
        this.handleStart(call, result);
        break;
      case 'updateMetadata':
        this.handleUpdateMetadata(call, result);
        break;
      case 'updateState':
        this.handleUpdateState(call, result);
        break;
      case 'destroy':
        this.shutdown();
        result.success(null);
        break;
      case 'isDesktopLyricSupported':
        this.handleIsDesktopLyricSupported(result);
        break;
      case 'setDesktopLyric':
        this.handleSetDesktopLyric(call, result);
        break;
      default:
        result.notImplemented();
        break;
    }
  }

  private handleStart(call: MethodCall, result: MethodResult): void {
    if (this.session) {
      // 幂等：会话已存在时等价于全量刷新。
      this.handleUpdateMetadata(call, result);
      return;
    }
    // 播控卡隐藏模式（Dart 侧 showControls=false，设置开关关）：不建 AVSession
    // （通知栏/锁屏/播控中心无卡片），仅申请 AUDIO_PLAYBACK 长时任务保活——
    // 后台播放与按钮开关解耦（与 Android 前台服务恒注册同一语义）。
    if (AvSessionBridge.argBool(call, 'showControls') === false) {
      this.startBackgroundTask()
        .then((): void => {
          Log.i(TAG, '播控卡隐藏模式：仅长时任务保活');
          result.success(null);
        })
        .catch((): void => {
          // startBackgroundTask 内部已记录失败不阻断，此处仅为满足 Promise 必须处理。
        });
      return;
    }
    avSession.createAVSession(this.context, 'SelfMusic', 'audio')
      .then(async (session: avSession.AVSession): Promise<void> => {
        this.session = session;
        this.resetAppliedDesktopLyric();
        this.registerCommands(session);
        await session.setAVMetadata(this.buildMetadata(call));
        await session.setAVPlaybackState(this.buildPlaybackState(call));
        await session.activate();
        // 显式声明支持后台播放（audio 会话默认即 ENABLE_BACKGROUND_PLAY，
        // 显式声明防默认值变化；API 24+，失败仅记录不影响卡片）。
        try {
          await session.setBackgroundPlayMode(avSession.BackgroundPlayMode.ENABLE_BACKGROUND_PLAY);
        } catch (err) {
          const e = err as BusinessError;
          Log.w(TAG, `设置后台播放模式失败（忽略）：${e.code} ${e.message}`);
        }
        await this.startBackgroundTask();
        Log.i(TAG, `AVSession 已激活（assetId=${AvSessionBridge.argString(call, 'assetId') ?? ''}）`);
        // 桌面歌词：注册系统侧状态回调，并按最新目标状态补应用（会话重建后
        // 也重新下发最新值；串行队列保证后续 Dart 下发不会与补应用乱序）。
        this.registerDesktopLyricCallbacks(session);
        if (this.hasDesktopLyricTarget) {
          this.enqueueApplyDesktopLyric().catch((): void => {
            // applyDesktopLyricNow 内部已记录失败，此处仅为满足 Promise 必须处理。
          });
        }
        result.success(null);
        this.updateCover(call).catch((): void => {
          // updateCover 内部全量兜底，此处仅为满足 Promise 必须处理。
        });
      })
      .catch((err: BusinessError): void => {
        Log.e(TAG, `启动 AVSession 失败：${err.code} ${err.message}`);
        this.shutdown();
        result.error(`${err.code}`, err.message, null);
      });
  }

  private handleUpdateMetadata(call: MethodCall, result: MethodResult): void {
    const session = this.session;
    if (!session) {
      // 竞态保护：会话未建（或已销毁）时静默丢弃。
      result.success(null);
      return;
    }
    session.setAVMetadata(this.buildMetadata(call))
      .then((): void => {
        result.success(null);
        this.updateCover(call).catch((): void => {
          // updateCover 内部全量兜底，此处仅为满足 Promise 必须处理。
        });
      })
      .catch((err: BusinessError): void => {
        Log.w(TAG, `更新元数据失败：${err.code} ${err.message}`);
        result.error(`${err.code}`, err.message, null);
      });
  }

  private handleUpdateState(call: MethodCall, result: MethodResult): void {
    const session = this.session;
    if (!session) {
      result.success(null);
      return;
    }
    session.setAVPlaybackState(this.buildPlaybackState(call))
      .then((): void => {
        result.success(null);
      })
      .catch((err: BusinessError): void => {
        Log.w(TAG, `更新播放态失败：${err.code} ${err.message}`);
        result.error(`${err.code}`, err.message, null);
      });
  }

  /**
   * 探测系统是否支持桌面歌词组件（API 23+）。
   *
   * 必须用运行时接口判断，不能用版本号硬编码：低版本设备上调
   * `enableDesktopLyric` 会直接抛错甚至崩溃。失败一律回 false，
   * 让 Dart 侧隐藏相关设置（不影响播放）。
   */
  private handleIsDesktopLyricSupported(result: MethodResult): void {
    try {
      avSession.isDesktopLyricSupported()
        .then((supported: boolean): void => {
          Log.i(TAG, `桌面歌词支持：${supported}`);
          result.success(supported);
        })
        .catch((err: BusinessError): void => {
          Log.w(TAG, `探测桌面歌词失败：${err.code} ${err.message}`);
          result.success(false);
        });
    } catch (err) {
      const e = err as BusinessError;
      Log.w(TAG, `探测桌面歌词异常：${e.code} ${e.message}`);
      result.success(false);
    }
  }

  /**
   * 桌面歌词三态下发（开关/可见性/锁定）。
   *
   * 系统自己承载悬浮窗并解析 metadata.lyric（已在 buildMetadata 中下发），
   * 应用侧只控制使能与显示，不做任何渲染。
   *
   * 无论会话是否已建都先覆盖「最新目标状态」：会话未建时由 start 补应用；
   * 已建时经串行队列下发，快速连点时后续目标会覆盖前值且不会乱序。
   */
  private handleSetDesktopLyric(call: MethodCall, result: MethodResult): void {
    this.desktopLyricTarget = {
      enabled: AvSessionBridge.argBool(call, 'enabled') ?? false,
      visible: AvSessionBridge.argBool(call, 'visible') ?? true,
      locked: AvSessionBridge.argBool(call, 'locked') ?? false
    };
    this.hasDesktopLyricTarget = true;
    if (!this.session) {
      result.success(null);
      return;
    }
    this.enqueueApplyDesktopLyric()
      .then((): void => {
        result.success(null);
      })
      .catch((err: BusinessError): void => {
        // applyDesktopLyricNow 内部已吞掉系统接口异常，这里仅兜底 Promise。
        Log.w(TAG, `设置桌面歌词失败：${err.code} ${err.message}`);
        result.success(null);
      });
  }

  /** 串行队列入口：按入队顺序逐个应用「执行时刻的最新目标状态」。 */
  private enqueueApplyDesktopLyric(): Promise<void> {
    const next = this.desktopLyricChain.then((): Promise<void> => {
      return this.applyDesktopLyricNow();
    });
    this.desktopLyricChain = next.then((): void => {
    }, (): void => {
    });
    return next;
  }

  /** 实际调用系统接口；任何一步失败都只记日志（歌词不应影响播放）。 */
  private async applyDesktopLyricNow(): Promise<void> {
    const session = this.session;
    if (session == null || !this.hasDesktopLyricTarget) {
      return;
    }
    const target = this.desktopLyricTarget;
    if (this.appliedDesktopLyricEnabled !== target.enabled) {
      try {
        // 使能返回 Promise；失败（低版本 6600111）后后续可见性调用也会失败，
        // 因此这里失败即返回。
        await session.enableDesktopLyric(target.enabled);
      } catch (err) {
        const e = err as BusinessError;
        Log.w(TAG, `enableDesktopLyric 失败：${e.code} ${e.message}`);
        return;
      }
      if (this.session !== session) {
        return;
      }
      this.appliedDesktopLyricEnabled = target.enabled;
      // 使能切换后可见性/锁定子状态不保留：禁用期间系统会拒绝
      // setDesktopLyricVisible/State（6600110），旧记录若沿用会让重新启用时
      // 被同值去重跳过，悬浮窗再也发不出 true。清空后启用时重新下发。
      this.appliedDesktopLyricVisible = null;
      this.appliedDesktopLyricLocked = null;
    }
    if (!target.enabled) {
      // 未启用时无需且不能下发可见性/锁定（系统直接报功能未启用）。
      return;
    }
    const effectiveVisible = target.enabled && target.visible;
    if (this.appliedDesktopLyricVisible !== effectiveVisible) {
      // 先登记期望回声再调用：系统回调可能早于 Promise 完成。
      const echo: DesktopLyricEcho = { value: effectiveVisible, at: Date.now() };
      this.expectedDesktopLyricVisibleEchoes.push(echo);
      try {
        await session.setDesktopLyricVisible(effectiveVisible);
        if (this.session === session) {
          this.appliedDesktopLyricVisible = effectiveVisible;
        }
      } catch (err) {
        this.removePendingEcho(this.expectedDesktopLyricVisibleEchoes, echo);
        const e = err as BusinessError;
        Log.w(TAG, `setDesktopLyricVisible 失败：${e.code} ${e.message}`);
      }
      if (this.session !== session) {
        return;
      }
    }
    if (this.appliedDesktopLyricLocked !== target.locked) {
      const echo: DesktopLyricEcho = { value: target.locked, at: Date.now() };
      this.expectedDesktopLyricLockedEchoes.push(echo);
      try {
        await session.setDesktopLyricState({ isLocked: target.locked });
        if (this.session === session) {
          this.appliedDesktopLyricLocked = target.locked;
        }
      } catch (err) {
        this.removePendingEcho(this.expectedDesktopLyricLockedEchoes, echo);
        const e = err as BusinessError;
        Log.w(TAG, `setDesktopLyricState 失败：${e.code} ${e.message}`);
      }
    }
  }

  /** 会话更换/销毁后清空已应用记录，保证新会话按最新目标重新下发。 */
  private resetAppliedDesktopLyric(): void {
    this.appliedDesktopLyricEnabled = null;
    this.appliedDesktopLyricVisible = null;
    this.appliedDesktopLyricLocked = null;
  }

  private removePendingEcho(queue: Array<DesktopLyricEcho>,
      echo: DesktopLyricEcho): void {
    const index = queue.indexOf(echo);
    if (index >= 0) {
      queue.splice(index, 1);
    }
  }

  /**
   * 识别并消费自己调用 setDesktopLyricVisible/State 触发的系统回声。
   *
   * 系统对应用自身的设置调用也会回调 onDesktopLyricVisibilityChanged/
   * StateChanged：若当作用户操作转发给 Dart，会把「暂停时隐藏」下发的 false
   * 写回持久化可见性意图，导致恢复播放后再也发不出 true。记录每次下发的
   * 期望值（FIFO + 过期），匹配到就丢弃；不匹配才是用户在系统侧的真实操作。
   */
  private consumeDesktopLyricEcho(queue: Array<DesktopLyricEcho>,
      value: boolean): boolean {
    const now = Date.now();
    while (queue.length > 0 &&
        now - queue[0].at > DESKTOP_LYRIC_ECHO_TTL_MS) {
      queue.shift();
    }
    for (let i = 0; i < queue.length; i++) {
      if (queue[i].value === value) {
        queue.splice(i, 1);
        return true;
      }
    }
    return false;
  }

  /**
   * 注册系统侧桌面歌词状态回调。
   *
   * 必须响应：用户在系统设置/歌词组件里关掉或锁定歌词时，应用内开关要
   * 跟着变，否则两边状态不一致（方案硬性要求）。自身下发的回声先过滤掉。
   */
  private registerDesktopLyricCallbacks(session: avSession.AVSession): void {
    try {
      session.onDesktopLyricVisibilityChanged((isVisible: boolean): void => {
        if (this.session !== session) {
          return;
        }
        if (this.consumeDesktopLyricEcho(
            this.expectedDesktopLyricVisibleEchoes, isVisible)) {
          Log.i(TAG, `忽略桌面歌词可见性回声：${isVisible}`);
          return;
        }
        // 系统侧真实改变：同步当前系统值，确保外部隐藏后应用再点开启
        // 不会被同值去重跳过。
        this.appliedDesktopLyricVisible = isVisible;
        Log.i(TAG, `桌面歌词可见性变化：${isVisible}`);
        this.channel?.invokeMethod('desktopLyricVisibilityChanged', isVisible);
      });
    } catch (err) {
      const e = err as BusinessError;
      Log.w(TAG, `注册可见性回调失败：${e.code} ${e.message}`);
    }
    try {
      session.onDesktopLyricStateChanged((state: avSession.DesktopLyricState): void => {
        if (this.session !== session) {
          return;
        }
        if (this.consumeDesktopLyricEcho(
            this.expectedDesktopLyricLockedEchoes, state.isLocked)) {
          Log.i(TAG, `忽略桌面歌词锁定状态回声：${state.isLocked}`);
          return;
        }
        this.appliedDesktopLyricLocked = state.isLocked;
        Log.i(TAG, `桌面歌词锁定状态变化：${state.isLocked}`);
        this.channel?.invokeMethod('desktopLyricStateChanged', state.isLocked);
      });
    } catch (err) {
      const e = err as BusinessError;
      Log.w(TAG, `注册锁定回调失败：${e.code} ${e.message}`);
    }
  }

  /**
   * 系统播控卡按钮 → Dart。方法名直传，Dart 侧统一在
   * ohos_media_session.dart 注册回调并转发给播放器。
   */
  private registerCommands(session: avSession.AVSession): void {
    session.on('play', (): void => {
      this.channel?.invokeMethod('play', null);
    });
    session.on('pause', (): void => {
      this.channel?.invokeMethod('pause', null);
    });
    session.on('stop', (): void => {
      this.channel?.invokeMethod('stop', null);
    });
    session.on('playNext', (): void => {
      this.channel?.invokeMethod('playNext', null);
    });
    session.on('playPrevious', (): void => {
      this.channel?.invokeMethod('playPrevious', null);
    });
    session.on('seek', (time: number): void => {
      this.channel?.invokeMethod('seek', time);
    });
    session.on('setLoopMode', (mode: avSession.LoopMode): void => {
      this.channel?.invokeMethod('setLoopMode', Number(mode));
    });
    session.on('toggleFavorite', (assetId: string): void => {
      this.channel?.invokeMethod('toggleFavorite', assetId);
    });
  }

  /** 取参 helper：argument 返回 Any，显式转换避免 arkts-no-any-unknown。 */
  private static argString(call: MethodCall, key: string): string | null {
    return call.argument(key) as string | null;
  }

  private static argNumber(call: MethodCall, key: string): number | null {
    return call.argument(key) as number | null;
  }

  private static argBool(call: MethodCall, key: string): boolean | null {
    return call.argument(key) as boolean | null;
  }

  private buildMetadata(call: MethodCall): avSession.AVMetadata {
    const assetId = AvSessionBridge.argString(call, 'assetId');
    const metadata: avSession.AVMetadata = {
      assetId: assetId != null ? assetId : ''
    };
    const title = AvSessionBridge.argString(call, 'title');
    if (title != null) {
      metadata.title = title;
    }
    const artist = AvSessionBridge.argString(call, 'artist');
    if (artist != null) {
      metadata.artist = artist;
    }
    const album = AvSessionBridge.argString(call, 'album');
    if (album != null) {
      metadata.album = album;
    }
    const duration = AvSessionBridge.argNumber(call, 'duration');
    if (duration != null) {
      metadata.duration = duration;
    }
    const lyric = AvSessionBridge.argString(call, 'lyric');
    if (lyric != null) {
      metadata.lyric = lyric;
    }
    // 歌单标识/名称（播控中心历史歌单归属，API 11/12+）：与曲目元数据同推。
    // avQueueId 是播控中心区分歌单的稳定键，需在同队列播放期间保持不变
    //（Dart 侧以歌单 uuid / 队列内容指纹保证，见 ohos_media_session.dart）。
    const queueId = AvSessionBridge.argString(call, 'queueId');
    if (queueId != null && queueId !== '') {
      metadata.avQueueId = queueId;
    }
    const queueName = AvSessionBridge.argString(call, 'queueName');
    if (queueName != null && queueName !== '') {
      metadata.avQueueName = queueName;
    }
    // 封面不走本方法（两段式，见 updateCover）：先推文字卡片，封面异步补。
    return metadata;
  }

  /**
   * 封面异步补推（两段式第二段）。同曲去重；快速切歌用票据竞态淘汰过期
   * 解码；任何失败仅记日志——封面不应当有能力影响卡片与播放。
   *
   * 问题2修复：无图/解码失败必须显式下发占位图（二次 setAVMetadata），
   * 仅靠“省略 mediaImage”系统会保留上一首；且空分支必须递增 coverJob，
   * 否则上一首在飞的解码完成后会把旧图盖到新曲上。
   */
  private async updateCover(call: MethodCall): Promise<void> {
    const path = AvSessionBridge.argString(call, 'coverPath');
    const stamp = AvSessionBridge.argString(call, 'coverStamp') ?? '';
    const session = this.session;
    if (!session) {
      return;
    }
    if (path == null || path === '') {
      // 无封面曲目：作废在飞解码、释放旧图引用，显式下发占位图。
      // 不能只把 mediaImage 清空——系统对无图元数据是合并语义，会沿用上一首。
      const job = ++this.coverJob;
      this.lastCoverKey = null;
      this.releaseCover();
      try {
        const placeholder = await this.getPlaceholderCover();
        if (job !== this.coverJob || this.session !== session) {
          return;
        }
        const metadata = this.buildMetadata(call);
        (metadata as ESObject).mediaImage = placeholder;
        await session.setAVMetadata(metadata);
        Log.i(TAG, placeholder != null ? '无封面已换占位图' : '无封面已清图（占位图不可用）');
      } catch (err) {
        const e = err as BusinessError;
        Log.w(TAG, `占位图下发失败（忽略）：${e.code} ${e.message}`);
      }
      return;
    }
    // 去重键 = 路径 + 内容指纹：applyCover 原地重写同一文件时路径不变，
    // 只比路径会把新封面吞掉（通知栏一直显示旧图）。
    const coverKey = `${path}|${stamp}`;
    if (coverKey === this.lastCoverKey && this.currentCover != null) {
      return;
    }
    const job = ++this.coverJob;
    try {
      const pixelMap = await this.decodeCover(path);
      if (job !== this.coverJob || this.session !== session) {
        pixelMap.release().catch((): void => {
        });
        return;
      }
      const metadata = this.buildMetadata(call);
      metadata.mediaImage = pixelMap;
      // 歌单封面与曲目封面同源（v1：当前曲目封面即队列封面），同一次
      // setAVMetadata 一并下发，零额外解码/IPC。省略时系统保留上一队列
      // 封面（实测 merge 语义，同 mediaImage），故仅在有图时设置、无图不清。
      metadata.avQueueImage = pixelMap;
      await session.setAVMetadata(metadata);
      // 新封面已过 IPC：释放上一张、接住新引用（保持引用直至下次替换）。
      this.releaseCover();
      this.currentCover = pixelMap;
      this.lastCoverKey = coverKey;
      Log.i(TAG, '封面已补推');
    } catch (err) {
      const e = err as BusinessError;
      Log.w(TAG, `封面补推失败（忽略）：${e.code} ${e.message}`);
      // 解码失败同样换占位图，避免残留上一首（如下一首封面文件损坏/半图残留）。
      this.lastCoverKey = null;
      this.releaseCover();
      try {
        const placeholder = await this.getPlaceholderCover();
        const fallback = this.buildMetadata(call);
        (fallback as ESObject).mediaImage = placeholder;
        const cur = this.session;
        if (job === this.coverJob && cur === session) {
          await cur.setAVMetadata(fallback);
        }
      } catch (placeholderErr) {
        const pe = placeholderErr as BusinessError;
        Log.w(TAG, `失败换占位图失败（忽略）：${pe.code} ${pe.message}`);
      }
    }
  }

  /**
   * 沙箱封面文件 → PixelMap：fd → ImageSource → 解码。PixelMap 送显序列化
   * 上限 128MB=宽*高*每像素字节（FAQ faqs-avsession-26，超限系统自动压缩，
   * 但直接拒收更稳）；封面为内嵌专辑图通常 <1500px，48MB 防线仅御异常大图
   * （DecodingOptions.sampleSize 实际仅支持 1，故解码后用 scale 等比缩）。
   */
  private async decodeCover(path: string): Promise<image.PixelMap> {
    const file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
    try {
      const source = image.createImageSource(file.fd);
      try {
        const pixelMap = await source.createPixelMap();
        const info = await pixelMap.getImageInfo();
        const w = info.size.width;
        const h = info.size.height;
        const bytes = w * h * 4;
        const maxBytes = 48 * 1024 * 1024;
        if (bytes > maxBytes) {
          const factor = Math.sqrt(maxBytes / bytes);
          await pixelMap.scale(factor, factor);
          Log.i(TAG, `封面超大已等比缩放：${w}x${h} → x${factor.toFixed(2)}`);
        }
        Log.i(TAG, `封面解码：${w}x${h} ${path}`);
        return pixelMap;
      } finally {
        await source.release();
      }
    } finally {
      fileIo.closeSync(file);
    }
  }

  /** 释放上一张封面（IPC 完成后释放己方引用，共享内存系统侧自持）。 */
  private releaseCover(): void {
    const cover = this.currentCover;
    this.currentCover = null;
    if (cover != null) {
      cover.release().catch((err: BusinessError): void => {
        Log.w(TAG, `旧封面释放失败（忽略）：${err.code} ${err.message}`);
      });
    }
  }

  /**
   * 无封面曲目的占位图：解码 `resources/base/media/icon.png`（应用图标）并缓存。
   *
   * 与 Android 侧显式下发占位图同语义：系统对「省略 mediaImage」是合并语义，
   * 不下发新图会保留上一首封面。占位图常驻在本字段，不参与 currentCover 的
   * 换图释放；解码时按 desiredSize 直接缩到 512px 以内（卡片渲染仅数百 px，
   * 避免主线程解 1024² 原图）。
   */
  private async getPlaceholderCover(): Promise<image.PixelMap | null> {
    if (this.placeholderCover != null) {
      return this.placeholderCover;
    }
    try {
      const data = this.context.resourceManager.getMediaContentSync($r('app.media.icon').id);
      const source = image.createImageSource(data.buffer as ArrayBuffer);
      try {
        const info = await source.getImageInfo();
        const w = info.size.width;
        const h = info.size.height;
        const maxEdge = Math.max(w, h);
        const options: image.DecodingOptions = {};
        if (maxEdge > 512) {
          const factor = 512 / maxEdge;
          options.desiredSize = {
            width: Math.max(1, Math.round(w * factor)),
            height: Math.max(1, Math.round(h * factor))
          };
        }
        const pixelMap = await source.createPixelMap(options);
        this.placeholderCover = pixelMap;
        Log.i(TAG, '占位封面已解码');
        return pixelMap;
      } finally {
        await source.release();
      }
    } catch (err) {
      const e = err as BusinessError;
      Log.w(TAG, `占位封面解码失败（忽略）：${e.code} ${e.message}`);
      return null;
    }
  }

  private buildPlaybackState(call: MethodCall): avSession.AVPlaybackState {
    const state: avSession.AVPlaybackState = {};
    const playbackState = AvSessionBridge.argNumber(call, 'state');
    if (playbackState != null) {
      state.state = this.mapPlaybackState(playbackState);
    }
    const position = AvSessionBridge.argNumber(call, 'position');
    if (position != null) {
      const positionValue: avSession.PlaybackPosition = {
        elapsedTime: position,
        updateTime: Date.now()
      };
      state.position = positionValue;
    }
    const speed = AvSessionBridge.argNumber(call, 'speed');
    if (speed != null) {
      state.speed = speed;
    }
    const isFavorite = AvSessionBridge.argBool(call, 'isFavorite');
    if (isFavorite != null) {
      state.isFavorite = isFavorite;
    }
    const loopMode = AvSessionBridge.argNumber(call, 'loopMode');
    if (loopMode != null) {
      state.loopMode = this.mapLoopMode(loopMode);
    }
    return state;
  }

  /** Dart 侧统一用 int 传递枚举，此处显式映射（含非法值兜底）。 */
  private mapPlaybackState(state: number): avSession.PlaybackState {
    switch (state) {
      case 2:
        return avSession.PlaybackState.PLAYBACK_STATE_PLAY;
      case 3:
        return avSession.PlaybackState.PLAYBACK_STATE_PAUSE;
      case 6:
        return avSession.PlaybackState.PLAYBACK_STATE_STOP;
      case 7:
        return avSession.PlaybackState.PLAYBACK_STATE_COMPLETED;
      case 11:
        return avSession.PlaybackState.PLAYBACK_STATE_BUFFERING;
      default:
        return avSession.PlaybackState.PLAYBACK_STATE_INITIAL;
    }
  }

  /**
   * PlayMode → LoopMode 映射（int 约定，与 Dart 侧 ohos_media_session.dart 一致）：
   * 0=sequence→SEQUENCE，1=loopOne→SINGLE，2=loopList→LIST，3=weighted→SHUFFLE。
   */
  private mapLoopMode(mode: number): avSession.LoopMode {
    switch (mode) {
      case 0:
        return avSession.LoopMode.LOOP_MODE_SEQUENCE;
      case 1:
        return avSession.LoopMode.LOOP_MODE_SINGLE;
      case 2:
        return avSession.LoopMode.LOOP_MODE_LIST;
      case 3:
        return avSession.LoopMode.LOOP_MODE_SHUFFLE;
      default:
        return avSession.LoopMode.LOOP_MODE_SEQUENCE;
    }
  }

  /**
   * AUDIO_PLAYBACK 长时任务（进程保活兜底）。失败仅记录不阻断——AVSession
   * 本身已接管通知与播控（且实测 AVPlayer 音频路径切后台本就不停）。
   */
  private async startBackgroundTask(): Promise<void> {
    if (this.backgroundRunning) {
      return;
    }
    const wantItem: Want = {
      bundleName: BUNDLE_NAME,
      abilityName: ABILITY_NAME
    };
    const wantAgentInfo: wantAgent.WantAgentInfo = {
      wants: [wantItem],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: 0,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    };
    try {
      const wantAgentObj = await wantAgent.getWantAgent(wantAgentInfo);
      await backgroundTaskManager.startBackgroundRunning(
        this.context, backgroundTaskManager.BackgroundMode.AUDIO_PLAYBACK, wantAgentObj);
      this.backgroundRunning = true;
      Log.i(TAG, 'AUDIO_PLAYBACK 长时任务已申请');
    } catch (err) {
      const e = err as BusinessError;
      Log.w(TAG, `申请长时任务失败（不影响播控卡）：${e.code} ${e.message}`);
    }
  }
}
