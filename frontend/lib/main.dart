import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:audio_service/audio_service.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:provider/provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'platform/app_background.dart';
import 'platform/desktop_lyrics/desktop_lyrics_factory.dart';
import 'platform/desktop_lyrics/lyrics_controller.dart';
import 'platform/desktop_lyrics/lyrics_overlay_entry.dart';
import 'platform/desktop_lyrics/lyrics_platform.dart';
import 'platform/desktop_lyrics/ohos_lyrics_platform.dart';
import 'platform/desktop_tray.dart';
import 'platform/desktop_window_state.dart';
import 'platform/harmonyos/ohos_bootstrap.dart';
import 'platform/harmonyos/ohos_media_session.dart';
import 'platform/windows_ime_guard.dart';
import 'services/api_client.dart';
import 'services/audio_focus_monitor.dart';
import 'services/custom_font_service.dart';
import 'services/haptics.dart';
import 'services/log_buffer.dart';
import 'services/server_settings.dart';
import 'services/traffic_stats.dart';
import 'services/selfmusic_audio_handler.dart';
import 'services/playback_guard.dart';
import 'services/sync_engine.dart';
import 'services/artist_resolver.dart';
import 'services/update_checker.dart';
import 'data/local/app_settings.dart';
import 'data/local/syncable_settings.dart';
import 'control/playback_control_provider.dart';
import 'providers/auth_provider.dart';
import 'providers/library_provider.dart';
import 'providers/direct_source_manager.dart';
import 'services/tag_embed_service.dart';
import 'providers/playlists_provider.dart';
import 'providers/player_provider.dart';
import 'providers/navigation_provider.dart';
import 'shortcuts/shortcut_settings.dart';
import 'theme/theme_provider.dart';
import 'theme/app_theme.dart';
import 'screens/content/app_content.dart';
import 'screens/player/player_screen.dart';
import 'screens/settings/settings_focus.dart';
import 'screens/sources/source_dialog/source_dialog.dart';
import 'layout/app_shell.dart';
import 'layout/screen_metrics.dart';
import 'widgets/app_dialog_actions.dart';
import 'widgets/app_shortcuts.dart';
import 'widgets/app_toast.dart';
import 'widgets/draggable_sheet.dart';
import 'utils/perf_log.dart';
import 'utils/main_thread_probe.dart';
import 'widgets/player_sheet_anim.dart';
import 'utils/frame_scheduler.dart';
import 'utils/interaction_gate.dart';

/// 图片解码缓存上限（R-6 / T016）。
///
/// 口径复核结论：**列表缩略图**（落盘 768 长边、行内按 DPR 降解码，工作集约
/// 百 MB）与**播放页全尺寸封面**（单张可达十余 MB）共用同一 ImageCache。上限
/// 过大 → 内存压力 → GC 暂停 UI 线程（官方指南）；过小 → 大图挤出列表缓存，
/// 长会话反复重解码「越用越卡」（既有注释）。二者需真机实测平衡。
///
/// 现状保持既有经验值（不引入回退）；抽为常量便于 Phase 5 真机实测后统一调整。
/// **待 Phase 5 真机验证**：在目标机型上对比峰值内存 / GC 停顿 / 重解码次数。
const int kImageCacheMaxBytes = 512 << 20;
const int kImageCacheMaxCount = 4096;

/// 桌面歌词悬浮层的独立引擎入口。
///
/// **必须定义在根库 `main.dart` 里**：插件按入口名 `overlayMain` 启动引擎，
/// 不传 libraryUri；debug/JIT 下只在根库解析该名字，放在别的库会报
/// `Could not resolve main entrypoint function.`，悬浮层只剩透明窗口。
/// 另外根库真实调用 [runOverlayApp] 也能保证入口库不被 AOT 裁掉。
@pragma('vm:entry-point')
void overlayMain() => runOverlayApp();

Future<void> main() async {
  // 初始化应用内日志缓冲（先于其他初始化，确保能捕获全部启动日志）。
  LogBuffer.instance.init();
  // 首帧前未捕获异常/启动卡死时必须退出进程：GTK 主循环会继续存活但窗口
  // 永不显示，形成隐形僵尸进程（每次启动再新建一个，PID 越积越多）。
  var bootReady = false;
  Timer? bootWatchdog;
  // 流量统计聚合输出：每 30s 把新增字节按分类写一行日志（同步/播放等
  // 关键节点另有事件驱动 flush）。
  Timer.periodic(
      const Duration(seconds: 30), (_) => TrafficStats.instance.flush());
  runZonedGuarded(() async {
    // 临时诊断：主线程停滞探针（必须最先起，见 main_thread_probe）。
    startMainThreadStallProbe();
    // 启动看门狗：首帧未出前若 main 链卡死（如平台通道永不回包），有界退出，
    // 避免留下无窗口进程。原生工作线程 + Dart 超时已经处理了已知的 keyring
    // 阻塞；这里是任意未来阻塞的最后兜底。
    bootWatchdog = Timer(const Duration(seconds: 15), () {
      if (bootReady) return;
      const msg = '[boot] watchdog: 首帧 15s 未完成，退出进程避免僵尸实例';
      LogBuffer.instance.append('ERROR', msg);
      debugPrint(msg);
      exit(2);
    });
    // 冷启动定位：首个 perf 点同时是相对时间零点（见 perf_log），必须在最前。
    perfLog('boot.entry');
    WidgetsFlutterBinding.ensureInitialized();
    perfLog('boot.ensureInitialized');
    // 帧阶段归因：主线程卡顿多数发生在 build/layout/paint。若只靠业务代码
    // 手动 perfPhase，未埋点的帧重建会一直归因到上一个业务阶段（日志里大量
    // 误报 `weight.warmMetaOf.done`）。每帧标记 frame，帧末回到 idle；停滞
    // 探针即可区分「帧内阻塞」与「空闲期事件循环同步块」。
    SchedulerBinding.instance.addPersistentFrameCallback((_) {
      perfPhase('frame');
      SchedulerBinding.instance.addPostFrameCallback((_) {
        perfPhase('idle');
      });
    });
    // 帧耗时归因：区分 UI build 慢还是 raster 慢（与 isolate stall 探针互补）。
    // 只记录明显慢帧，避免日志本身制造负担。
    SchedulerBinding.instance.addTimingsCallback((timings) {
      for (final t in timings) {
        final buildMs = t.buildDuration.inMilliseconds;
        final rasterMs = t.rasterDuration.inMilliseconds;
        if (buildMs >= 80 || t.totalSpan.inMilliseconds >= 160) {
          perfLog('frame.slow',
              'build=${buildMs}ms raster=${rasterMs}ms total=${t.totalSpan.inMilliseconds}ms');
        }
      }
    });
    // 桌面端窗口关闭拦截：须在首帧前后尽早接管原生关闭事件（托盘图标在
    // 设置加载后创建，见下方 boot.desktopTray）。非桌面平台内部直接返回。
    await DesktopTray.instance.initWindow();
    perfLog('boot.desktopTray window done');
    // 图片解码缓存扩容：默认 100MB/1000 张。播放页用的是全尺寸封面（单张解码
    // 内存可达十余 MB），连播几十首就会把列表缩略图全部挤出缓存，此后每次切页
    // 都要重新解码 → 长会话「越用越卡」。512MB 是上限而非预分配，LRU 照常淘汰；
    // 六个分区的缩略图工作集约百 MB，余量足够。上限取值与复核见 [kImageCacheMaxBytes]。
    PaintingBinding.instance.imageCache.maximumSizeBytes = kImageCacheMaxBytes;
    PaintingBinding.instance.imageCache.maximumSize = kImageCacheMaxCount;
    // 鸿蒙引导（sqlite3 系统库 / secure storage 文件实现 / just_audio→AVPlayer 适配）：
    // 必须先于任何存储访问与播放器创建；其它平台内部直接返回。
    await setupOhos();
    perfLog('boot.setupOhos done');
    // 桌面端（Windows/Linux）音频后端统一 media_kit（底层 libmpv）：默认参数即
    // Windows/Linux 启用、Android 关闭（Android 继续走 ExoPlayer），无需平台判断。
    // ohos 上其内部 UniversalPlatform 判断为 no-op，由上面的 AvPlayerJustAudio 接管。
    //
    // pitch 关闭：just_audio 每次装载都会 setSpeed/setPitch(1.0)，media_kit 的
    // pitch 模式会写 `af=scaletempo`，把桌面均衡器的 af 链覆盖掉；本应用无变调
    // 需求，关闭后 setRate 走 mpv `speed` 属性，不碰 af。
    JustAudioMediaKit.pitch = false;
    JustAudioMediaKit.ensureInitialized();
    perfLog('boot.mediaKit done');
    // 系统音量混合器 / 进程列表里显示的名字（默认 'JustAudioMediaKit'）。
    JustAudioMediaKit.title = 'SelfMusic';
    // 先加载「服务端」设置（后端地址）与本地索引（含直连源配置恢复），
    // 避免 UI 首次访问时的初始化竞态。
    //
    // 安全存储顶格预热（B）：首个 EncryptedSharedPreferences 读含通道预热
    // （实测首读 1~1.7s）。`loadFast` 已不碰安全存储，此处预热与后续
    // `direct.init()`（源密码读）/ 首帧后 `loadSlowSecrets` 重叠；
    // `_readToken` 自带单飞去重，AuthProvider / SyncEngine 后续读命中缓存。
    final api = ApiClient();
    unawaited(api.getClientId());
    unawaited(api.getAccessToken());
    final serverSettings = ServerSettings();
    await serverSettings.loadFast();
    perfLog('boot.serverSettings fast done');
    if (serverSettings.baseUrl.isNotEmpty) {
      api.setBaseUrl(serverSettings.baseUrl);
    }
    debugPrint('[boot] 服务端设置加载完成');

    final direct = DirectSourceManager();
    await direct.init();
    // 触感反馈（设置→界面→交互）：开关值与马达能力在首帧前就位，
    // 避免首个点击晚于异步探测；无马达/桌面由 Haptics 内部静默降级。
    Haptics.enabled = direct.settings.hapticFeedback;
    unawaited(Haptics.probe());
    // 桌面端窗口几何记忆：首帧前恢复上次的尺寸/位置（首次启动居中），避免
    // 每次冷启动都以窗口化状态落在左上角；Windows 的最大化推迟到首帧后
    //（见首帧后启动块与 DesktopWindowState.restore 的说明）。
    await DesktopWindowState.instance.restore(direct.settings);
    perfLog('boot.windowState done');
    final shortcutSettings = ShortcutSettings(direct.settings);
    // 托盘图标/菜单：读「关闭窗口时驻留托盘」开关；创建失败自动退回
    // 「关闭即退出」，不会出现窗口藏起来却无法找回的死角。
    await DesktopTray.instance
        .initTray(closeToTray: direct.settings.closeToTray);
    perfLog('boot.desktopTray tray done');
    debugPrint('[boot] 直连源管理器就绪');
    // 自定义界面字体（设置 → 界面 → 文字）：必须在 runApp 前注册，否则首帧
    // 先按系统字体排版、加载完成后再跳字，歌名/歌词会有明显闪动。未配置时
    // 仅两次内存设置读取，不触发文件 IO。
    final customFont = CustomFontService(direct.settings);
    final initialFontFamily = await customFont.loadSaved();
    perfLog('boot.customFont done',
        initialFontFamily == null ? 'system' : 'custom');
    // 主题容器提前到 runApp 前：设置同步桥接要赶在首轮 pull 前就位。
    final themeProvider = ThemeProvider(initialFontFamily: initialFontFamily);
    // 源补推（attachApi 内部 _bootstrapSourceSync）不参与首帧：见文末首帧后启动块。
    // 信任自签名证书开关（settings.md §3.3）：按 AppSettings 配置 dio 一次。
    api.setSelfSignedPolicy(direct.settings.allowSelfSigned);

    // 歌手身份解析（歌手处理.txt）：后台循环向 MusicBrainz 解析歌手身份；
    // 与 direct 互绑（扫描/补读后校准映射并唤醒），随应用生命周期运行。
    // 启动时机同同步引擎：首帧后（启动即解析会挤占启动帧且与首帧无关）。
    final artistResolver = ArtistResolver(direct.index)
      ..attachSettings(direct.settings)
      ..attachPlaybackQuietGate(() => direct.isPlaybackQuiet);
    direct.attachArtistResolver(artistResolver);

    // 通知栏播放控制 / 后台播放（settings.md §3.6）：Android 恒注册。
    //
    // Android 走 audio_service 自研处理器 [SelfMusicAudioHandler]（改进.txt UI5：
    // 通知栏重写为 5 键——上一首/播放·暂停/下一首/播放模式/退出软件，收起视图取
    // 前三个，图标全部为品牌色矢量 ic_np_*）。它不劫持 just_audio 平台实例，播放
    // 命令经 PlayerProvider 转发，状态变化由 sync() 回推通知栏与系统媒体控件。
    //
    // 「通知栏播放控制」开关只控制通知里渲不渲染那 5 个按钮，**不再决定要不要注册**
    // （先前一并 gate 掉，用户一关开关就同时失去前台服务与播放期 wake lock——而
    // just_audio 的 ExoPlayer 不设 setWakeMode，息屏/Doze 下必然被系统回收，
    // 表现为「后台放一会儿就没声了」）。开关语义是「按钮」，不是「后台播放」。
    //
    // 其余平台：桌面 / Web 保持原样（此前也没有通知栏）；鸿蒙走
    // OhosMediaSessionBridge，同款恒注册语义（开关只控制播控卡，长时任务保活
    // 恒在，见下方鸿蒙段）。自研 handler 与 media_kit / 鸿蒙 FVP 的
    // 自定义平台互不干扰，哪天要给这些平台开通知栏直接接上。
    //
    // 失败时降级为无通知栏（audioHandler=null），不允许任何通知服务异常拖垮启动（曾致白屏）。
    SelfMusicAudioHandler? audioHandler;
    if (!kIsWeb && Platform.isAndroid) {
      try {
        audioHandler = SelfMusicAudioHandler(
            showControls: direct.settings.notificationControls);
        perfLog('boot.audioService before');
        await AudioService.init(
          builder: () => audioHandler!,
          config: const AudioServiceConfig(
            androidNotificationChannelId: 'com.shamiko.selfmusic.channel.audio',
            androidNotificationChannelName: 'SelfMusic 播放',
            androidNotificationChannelDescription: '播放控制与后台播放',
            // 暂停不退出前台服务：回到桌面/锁屏后系统不会回收服务，再次恢复
            // 播放也不会受 Android 12+ 后台启动前台服务限制。（audio_service 中
            // 与 androidNotificationOngoing 互斥——ongoing 通知并不阻止进程
            // 回收，前台服务才是保活根基，故不用 ongoing。）
            androidStopForegroundOnPause: false,
            // 状态栏小图标：白色剪影矢量（通知图标仅取 alpha 通道染色），
            // 默认 mipmap 应用图标在浅色状态栏上会糊成灰色方块。
            androidNotificationIcon: 'drawable/ic_stat_selfmusic',
            // 通知强调色：品牌 teal（与 App 主题 defaultAccent 一致）。
            notificationColor: Color(0xFF00A098),
          ),
        );
        // 开关按设置页既定语义「重启生效」（见 settings_screen 的提示文案），
        // 不做运行时热切——按钮的增删还要走 MediaSession 通知重建，重启更稳。
        perfLog('boot.audioService done');
      } catch (e) {
        audioHandler = null;
        perfLog('boot.audioService failed');
        debugPrint('audio_service 初始化失败，通知栏控制降级关闭：$e');
      }
      // Android 13+（API 33）不授予 POST_NOTIFICATIONS 就不显示任何通知，
      // 前台服务照跑但通知栏里空空如也——播放控制、锁屏播控全部消失，只剩任务管理
      // 里一行灰字。随播放能力一起申请最自然（用户此刻正要听歌），而不是冷启动
      // 就弹权限框。33 以下 Permission.notification 直接 granted，不会打扰。
      unawaited(_ensureNotificationPermission());
    }

    // 鸿蒙 AVSession 媒体播控（通知栏/锁屏/播控中心 + 后台长时任务）：
    // 桥与自研 handler 同模式不劫持播放器；ArkTS 侧 AvSessionBridge 挂系统
    // 会话。构造仅注册通道回调，通道调用异常由桥内部兜底，不影响播放主流程。
    //
    // 与 Android 同语义（恒注册）：**不再按 notificationControls gate 整个桥**——
    // 桥还承担 AUDIO_PLAYBACK 长时任务（息屏保活的根基），一并 gate 掉后关开关
    // = 无长时任务，息屏即被系统挂起、播放自动终止（与安卓修复前的旧 bug 同型，
    // 设置文案「关闭只隐藏按钮」在鸿蒙侧曾不成立）。开关现在只经 [showControls]
    // 控制建不建 AVSession（播控卡渲不渲染），长时任务恒随播放申请；重启生效。
    OhosMediaSessionBridge? ohosMediaSession;
    if (!kIsWeb && isOhos) {
      ohosMediaSession = OhosMediaSessionBridge(direct,
          showControls: direct.settings.notificationControls);
      // 退出收口钩子：exit(0) 前先销毁播控卡/停长时任务（await 封顶 300ms，
      // 见 app_background.exitAppGracefully / 桥 destroy）。
      beforeExitHook = () => ohosMediaSession!.destroy();
    }

    // 桌面悬浮歌词：控制器在此创建（runApp 前），attach(player) 在
    // SelfMusicApp.build 里 player 就绪后调用。未创建的端走 stub，不影响启动。
    //
    // 鸿蒙：系统 AVSession 桌面歌词组件（API 23+），能力与开关都由播控桥
    // 承载（不新建通道）。探测结果是异步的，设置页按 isSupported 条件显示。
    DesktopLyricsPlatform lyricsPlatform;
    OhosLyricsPlatform? ohosLyricsPlatform;
    if (!kIsWeb && isOhos && ohosMediaSession != null) {
      final bridge = ohosMediaSession;
      ohosLyricsPlatform = OhosLyricsPlatform(
        probeSupport: bridge.probeDesktopLyricSupport,
        applyToSession: (enabled, visible, locked) => bridge.setDesktopLyric(
          enabled: enabled,
          visible: visible,
          locked: locked,
        ),
        eventSource: bridge.desktopLyricEvents.stream,
      );
      lyricsPlatform = ohosLyricsPlatform;
    } else {
      lyricsPlatform = createDesktopLyricsPlatform();
    }
    final desktopLyrics = DesktopLyricsController(
      platform: lyricsPlatform,
      settings: direct.settings,
    );
    // 探测结果是异步的：完成后通知控制器监听者（设置页/按钮据此显隐）。
    ohosLyricsPlatform?.onSupportChanged =
        desktopLyrics.notifyPlatformCapabilityChanged;
    if (ohosLyricsPlatform != null) {
      unawaited(ohosLyricsPlatform.probe());
    }
    // 恢复持久化状态（开关/锁定/样式）；失败仅记日志，不影响启动。
    unawaited(desktopLyrics.restore());

    // 阶段5 多设备同步引擎：首帧后启动（见下方首帧后启动块），回前台追一次。
    // 落库回调一律经 [scheduleAfterFrame] 推迟到帧末：拉取完成当帧不做整库
    // 重建/源重载，避免同步与渲染抢同一轮事件循环（同步后台化）。
    final sync =
        SyncEngine(api: api, index: direct.index, settings: direct.settings);
    // 退出收口：shutdown() 刚落的最终断点/播放时长还在 outbox 里，退进程前补推
    // 一轮（钩子自带 5s 封顶，失败静默）——睡眠定时「播放结束退出软件」、侧栏
    // 退出、通知栏退出都经 exitAppGracefully 走这一处。
    beforeExitSyncHook = sync.syncBeforeExit;
    sync.onSourcesApplied = () {
      scheduleAfterFrame(() {
        unawaited(direct.reloadSourcesFromIndex());
      });
    };
    // 远端拉回的收藏/权重落库后刷新行缓存与版本，否则喜欢页与列表行仍显示旧态。
    sync.onSongStatesApplied = () {
      scheduleAfterFrame(direct.handleSyncSongStatesApplied);
    };
    // 本地设置变更 → outbox（SyncEngine 内部再按同步开关/类目过滤）。
    direct.settings.onLocalSettingChanged = sync.onLocalSettingChanged;
    // 主题存 secure storage，走外部桥：读当前值 / 应用远端值 / 本地变更回推。
    themeProvider.onSettingChanged = sync.onLocalSettingChanged;
    sync.readExternalSetting = themeProvider.syncValue;
    sync.applyExternalSetting = themeProvider.applyRemoteSyncValue;
    WidgetsBinding.instance.addObserver(_SyncLifecycleObserver(sync));

    // 设备号必须在 runApp 前落地：断点恢复在 Root.initState 的同步前缀里
    // 就要按设备过滤深层列表的 local 条目，那时只能读同步缓存（见 attachApi）。
    await api.getClientId();
    debugPrint('[boot] 进入 runApp');
    perfLog('boot.preRunApp');
    // 交互门控（R-2）：聚合滚动/过渡/浮层/队列状态，交互期合帧投递数据通知；
    // 在 runApp 前创建并注入 DirectSourceManager，保证后续所有通知都经门控。
    final interactionGate = InteractionGate();
    direct.attachInteractionGate(interactionGate);
    runApp(SelfMusicApp(
        direct: direct,
        settings: serverSettings,
        api: api,
        audioHandler: audioHandler,
        ohosMediaSession: ohosMediaSession,
        artistResolver: artistResolver,
        sync: sync,
        interactionGate: interactionGate,
        shortcutSettings: shortcutSettings,
        settingsFocus: SettingsFocusController(),
        themeProvider: themeProvider,
        desktopLyrics: desktopLyrics));
    perfLog('boot.runApp dispatched');
    // 首帧轻量化：源补推 / 歌手解析 / 同步引擎都不参与首帧渲染，统一推迟到
    // 首帧渲染完成后启动——此前它们在 runApp 前就发起网络请求与同步 DB 读，
    // 与首帧渲染抢事件循环（启动期掉帧的根因之一）。Root 只 `awaitFirstPull`
    // 等在飞行的首轮收尾，不会重复发起新一轮。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // 首帧已出：启动看门狗解除，此后运行期异步异常只记日志不退出进程。
      bootReady = true;
      bootWatchdog?.cancel();
      bootWatchdog = null;
      perfLog('boot.postFrame start');
      // Windows 冷启动恢复最大化：必须等首帧（详见 DesktopWindowState.restore）。
      unawaited(DesktopWindowState.instance.applyDeferredMaximize());
      direct.attachApi(api); // 内部补发存量 source.create（有服务器才发）
      unawaited(TagEmbedService.cleanupTempFiles());
      artistResolver.start();
      sync.start();
      // 服务端设置慢阶段（A）：配对密钥安全存储读 + 明文迁移。此时插件已预热，
      // 且首帧已出，不再阻塞启动链；配对页/设置页是深层页，读不到密钥不受影响。
      unawaited(serverSettings
          .loadSlowSecrets()
          .then((_) => perfLog('boot.serverSettings slow done')));
      perfLog('boot.postFrame done');
    });
    // main() 全链（含所有 await）走完的最终信号：ArkTS 启动看门狗据此解除
    // （超时未收到则向 Dart 发消息唤醒可能停滞的事件循环，见 ohos_bootstrap）。
    markBootReady();
  }, (Object error, StackTrace stack) {
    LogBuffer.instance.recordError(error, stack);
    debugPrint('Uncaught zone error: $error\n$stack');
    // 首帧前异常 = 启动失败：退出进程，不留下「进程活着但没窗口」的实例。
    // 首帧后的异常保持原有容错语义（后台任务偶发错误不应中断播放）。
    if (!bootReady) {
      bootWatchdog?.cancel();
      exit(1);
    }
  });
}

/// 回前台触发同步（阶段5）：无 connectivity 依赖，切后台期间的变更在恢复后追上。
class _SyncLifecycleObserver extends WidgetsBindingObserver {
  final SyncEngine sync;
  _SyncLifecycleObserver(this.sync);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 停滞探针只在可交互前台计时：后台冻结定时器会被误算成主线程卡顿。
    setStallProbeForeground(state == AppLifecycleState.resumed);
    switch (state) {
      case AppLifecycleState.resumed:
        // 后台期间定时器是停的（见 [SyncEngine.pause]），恢复时补一轮：
        // 积压的 outbox 与已过期的拉取间隔都在 [_onTick] 里判，够不到就不发请求。
        sync.resume();
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
      case AppLifecycleState.hidden:
        sync.pause();
      case AppLifecycleState.inactive:
        // 短暂失去焦点（通知栏下拉、来电、多任务切换）不暂停：继续播的关键是
        // 后台音频，此时停表反而会漏掉 outbox 上传。
        break;
    }
  }
}

/// 申请 Android 13+ 通知权限。
///
/// 已授予 / 不需要 / 系统弹过「不再询问」三种情况都在这里静默返回——权限框只弹
/// 一次，用户拒了不该每次启动再纠缠。拒绝也不影响播放：前台服务照常注册，只是
/// 通知栏里不显示。
Future<void> _ensureNotificationPermission() async {
  try {
    if (await Permission.notification.isGranted) return;
    final st = await Permission.notification.request();
    debugPrint('[boot] POST_NOTIFICATIONS：$st');
  } catch (e) {
    // 权限通道异常不许影响启动与播放。
    debugPrint('通知权限申请失败（忽略）：$e');
  }
}

class SelfMusicApp extends StatelessWidget {
  final DirectSourceManager direct;
  final ServerSettings settings;
  final ApiClient api;
  final SelfMusicAudioHandler? audioHandler;
  final OhosMediaSessionBridge? ohosMediaSession;
  final SyncEngine sync;
  final ArtistResolver artistResolver;
  final InteractionGate interactionGate;
  final ShortcutSettings shortcutSettings;
  final SettingsFocusController settingsFocus;
  final ThemeProvider themeProvider;
  final DesktopLyricsController desktopLyrics;
  const SelfMusicApp({
    super.key,
    required this.direct,
    required this.settings,
    required this.api,
    this.audioHandler,
    this.ohosMediaSession,
    required this.sync,
    required this.artistResolver,
    required this.interactionGate,
    required this.shortcutSettings,
    required this.settingsFocus,
    required this.themeProvider,
    required this.desktopLyrics,
  });

  @override
  Widget build(BuildContext context) {
    perfLog('boot.firstBuild SelfMusicApp');
    final auth = AuthProvider(api);
    // 播放流式取 token 依赖 Auth（懒读）。
    final lib = LibraryProvider()
      ..attachDirectManager(direct)
      // 歌手解析/成员展开落库后就地重算歌手列表（停在旧计数的问题，见 library_provider）。
      ..attachArtistResolver(artistResolver);
    // 内容页状态记忆（设备本地）：冷启动仍从播放页首屏进入，下滑后露出的
    // 分组 / 歌单 / 源内目录按上次退出时的状态恢复。
    final nav = NavigationProvider(
      readState: () => direct.settings.navigationState,
      writeState: (state) => direct.settings.navigationState = state,
    );
    final player = PlayerProvider()
      ..attachSourceResolver((key) => direct.sourceByKey(key))
      ..attachLineCandidates((key) => direct.lineCandidates(key))
      ..attachAppSettings(direct.settings)
      ..attachApi(api)
      ..attachServerAvailable(() => direct.isServerAvailable)
      // 播放保护统一入口：焦点/静音/断连三路共用一套自动暂停。
      // 鸿蒙 AVPlayer 音频焦点走 AudioFocusPlatform；Android 由 just_audio 内部处理。
      ..attachPlaybackGuard(
        AudioGuardPlatform.forCurrentPlatform(),
        AudioFocusPlatform.forCurrentPlatform(),
      )
      // 同步引擎钩子：实际播放态驱动后台同步门控（播放中后台仍同步），
      // 播放/暂停/切歌后即时推一轮（单飞合并；未注入不影响播放）。
      ..attachSyncHooks(
        onPlayingChanged: sync.setPlaying,
        onSyncPoke: sync.poke,
      );
    // 播放期间让后台歌手身份解析让路：解析项里的同步 DB 读与落库通知曾与
    // 齐播漂移检测同时出现（日志中多个 250~440ms stall 归因 artist._runBatch）。
    // 暂停/停止后自动恢复，不丢工作集；起播缓冲窗口也一并避让。
    artistResolver.attachPlaybackQuietGate(
        () => direct.isPlaybackQuiet || player.playing);
    player
      ..attachPersistence(
        index: direct.index,
        weight: direct.weight,
        onTrackStarted: (src, s) {
          // 切歌后由直连任务队列重排：当前曲元数据（最高）→ 下一首完整音频预载
          // → 下一首元数据/封面 → 全库后台补读。
          direct.onTrackPlaying(src, s, next: player.nextUpSong);
        },
        onSongMetaRefreshed: (s) => direct.notifySongMetaChanged(),
        onNextChanged: (next) => direct.onNextChanged(next),
        submitCurrentMeta: direct.submitCurrentMeta,
        resolveTranscodeCache: direct.cachedTranscodePath,
      )
      ..attachAudioHandlerIfAny(audioHandler);
    direct.onSyncMetaRefresh =
        () => unawaited(player.refreshCurrentMetaIfStale());
    // 删源（本机删除 / 其它设备同步删除）统一出口：播放器清掉队列、融合基座、
    // 深层历史里属于该源的死引用——否则播到即抛「找不到该歌曲的播放源」，
    // 断点快照还会把死引用写回库。库侧清理由 LocalIndex.deleteSource 收口。
    direct.onSourceRemoved = player.onSourceRemoved;
    // 扫描判定 missing（文件从源上消失）按“删除”口径处理：播放器剔除队列/
    // 深层历史/下一首槽里的死引用；库侧 play_state/deep_lists 由
    // LocalIndex.pruneUnavailable 在扫描收口内清理。
    direct.onSongsMissing = player.onSongsMissing;
    // 桌面托盘「退出」与未驻留时的窗口关闭共用同一收口：先停播放器
    //（落库断点/释放 mpv），再由 DesktopTray 退进程。
    DesktopTray.instance.setBeforeQuit(player.shutdown);
    // 多设备播控代理：与 PlayerProvider 共用同一套底层播放方法；这里构造后
    // 立即接上入口门，首帧后启动独立控制流（不阻塞启动）。
    final control = PlaybackControlProvider(
      api: api,
      serverSettings: settings,
      direct: direct,
      player: player,
      syncBaseline: () => sync.syncNow(force: true),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      control.start();
    });
    // 鸿蒙 AVSession 桥接线：attach 注册回推钩子与 direct 监听，
    // 此后播放/暂停/切歌/seek/模式/收藏变化自动同步系统播控卡。
    ohosMediaSession?.attach(player);
    player.attachSystemMediaSuppressionSink(
        ohosMediaSession?.setSuppressedForControl);
    // 桌面悬浮歌词：订阅位置流 + 平台事件（拖动位置/系统侧开关变化）。
    // 这里在 player 就绪后接入，与播控卡桥同一时机。
    desktopLyrics.attach(player);
    // 悬浮层工具栏的动作回调：平台层不能依赖 DirectSourceManager / 导航，
    // 在这里注入具体实现（收藏、打开歌词设置）。
    desktopLyrics.favoriteToggler = (song) async {
      await direct.setFavorite(song, !direct.weight.isFavorite(song));
    };
    // 悬浮层「快退/快进」：先写应用缓存并立即刷新显示的歌词；
    // sidecar/内嵌由 DirectSourceManager 在切歌后按当时保存方式写回。
    desktopLyrics.lyricsShifter = (delta) async {
      final song = player.current;
      if (song == null) return false;
      final changed = await direct.shiftLyricsTimeline(song, delta);
      if (changed) player.reloadLyricsIfCurrent(song);
      return changed;
    };
    // 悬浮层字体：由 Dart 绘制后直接用 Flutter 侧家族名（主题里已注册），
    // 不再需要给原生传「文件路径 + 文件内真实家族名」。
    desktopLyrics.fontFamilyReader = () =>
        direct.settings.customFontFamily.isEmpty
            ? null
            : direct.settings.customFontFamily;
    // 强调色：主句/未唱色未手动指定时跟随它（手动指定后不再被覆盖）。
    desktopLyrics.accentReader = () => themeProvider.accent;
    themeProvider.addListener(desktopLyrics.onAccentChanged);
    desktopLyrics.settingsOpener = () async {
      // 桌面端先把主窗口拉回前台（悬浮层可能盖在别的应用上）。
      await DesktopTray.instance.showWindow();
      nav.openSettings(SettingsItem.appearance);
      // 跳到「显示 → 桌面歌词」首个样式项（锚点口径与设置页一致）。
      settingsFocus
          .request(settingsAnchorId(SettingsItem.appearance, '桌面歌词字号'));
    };
    desktopLyrics.listenPlatformEvents();

    // 设置同步落库后的副作用：随机算法失效重算、扫描过滤重查、在线元数据刷新。
    sync.onSettingsApplied = (keys) {
      scheduleAfterFrame(() {
        const randomKeys = {
          AppSettings.kWeightedRandomEnabled,
          AppSettings.kWeightedDrawCooldown,
          AppSettings.kWeightedCountCooldownRatio,
          AppSettings.kCurveWeightEnabled,
          AppSettings.kCurveWeightPoints,
          AppSettings.kCurveWeightMaxSec,
          AppSettings.kUnplayedWeightBoost,
        };
        if (keys.any((k) => randomKeys.contains(k))) {
          player.onRandomAlgorithmChanged();
        }
        if (keys.any((k) => SyncableSettings.libraryKeys.contains(k))) {
          final filtersChanged =
              keys.contains(AppSettings.kScanIgnoreMinDurationSec) ||
                  keys.contains(AppSettings.kScanIgnoreMinSizeBytes);
          if (filtersChanged) {
            direct.settingsChanged();
          } else {
            direct.refresh();
          }
          if (keys.contains(AppSettings.kArtistResolveAuto)) {
            artistResolver.wake();
          }
        }
        if (keys.any((k) => SyncableSettings.interfaceKeys.contains(k))) {
          if (keys.contains(AppSettings.kZhVariant)) {
            unawaited(direct.applyZhVariantSetting().then((_) {
              player.refreshSystemMedia();
            }));
          } else {
            direct.refresh();
          }
        }
      });
    };

    return MultiProvider(
      providers: [
        Provider<ApiClient>.value(value: api),
        Provider<SyncEngine>.value(value: sync),
        ChangeNotifierProvider<ServerSettings>.value(value: settings),
        ChangeNotifierProvider<ThemeProvider>.value(value: themeProvider),
        ChangeNotifierProvider<AuthProvider>.value(value: auth),
        ChangeNotifierProvider<LibraryProvider>.value(value: lib),
        ChangeNotifierProvider<DirectSourceManager>.value(value: direct),
        ChangeNotifierProvider<ArtistResolver>.value(value: artistResolver),
        ChangeNotifierProvider<InteractionGate>.value(value: interactionGate),
        ChangeNotifierProvider<PlaylistsProvider>(
          create: (_) {
            final p = PlaylistsProvider(direct.playlists);
            // 本地歌单增删改/排序提交后统一驱动播放器队列对账。
            p.onPlaylistChanged =
                (uuid) => unawaited(player.reconcilePlaylist(uuid));
            p.onPlaylistDeleted = player.onPlaylistDeleted;
            // 单曲硬删后增量刷新受影响歌单的计数（与同步回调同一收口）。
            direct.onPlaylistsChanged =
                (uuids) => p.refresh(changedUuids: uuids);
            return p;
          },
        ),
        ChangeNotifierProvider<PlayerProvider>.value(value: player),
        ChangeNotifierProvider<PlaybackControlProvider>.value(value: control),
        ChangeNotifierProvider<NavigationProvider>.value(value: nav),
        ChangeNotifierProvider<ShortcutSettings>.value(value: shortcutSettings),
      ],
      child: SettingsFocusScope(
        controller: settingsFocus,
        child: const _ThemedApp(),
      ),
    );
  }
}

class _ThemedApp extends StatelessWidget {
  const _ThemedApp();

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    return MaterialApp(
      title: 'SelfMusic',
      debugShowCheckedModeBanner: false,
      scaffoldMessengerKey: toastMessengerKey,
      navigatorKey: appNavigatorKey,
      theme: theme.themeData,
      darkTheme: theme.darkThemeData,
      themeMode: theme.themeMode,
      home: const Root(),
    );
  }
}

class Root extends StatefulWidget {
  const Root({super.key});
  @override
  State<Root> createState() => _RootState();
}

class _RootState extends State<Root> with TickerProviderStateMixin {
  bool _expiryDialogShown = false;
  bool _bootBuildLogged = false;

  /// 首帧避让（P0-3）：播放页为首页（`playerView=true/p=0` 全覆盖不透明），
  /// 底层壳首帧不挂载，首帧后补挂。播放页收起（`playerView=false` 或跟手
  /// 移位）时按门条件即时放行，不等首帧。
  bool _contentReady = false;

  /// 播放页悬浮层动画唯一控制器（壳常驻 + 播放页悬浮层跟手共用）。
  late final PlayerSheetAnimator _sheetAnim;

  /// 统一拖拽式窗口宿主启动器（队列滑动启动的跟手过渡 + 各窗口点击启动共用）。
  late final AppSheetLauncher _sheetLauncher;
  late final NavigationProvider _nav;
  late final SyncEngine _syncEngine;
  PlayerProvider? _trayPlayer;

  /// Windows 输入法隔离：非文本输入时解绑窗口 IME，让单键快捷键在中文输入法
  /// 下也能直接触发；文本输入聚焦时恢复默认 IME（见 WindowsImeGuard）。
  final WindowsImeGuard _imeGuard = WindowsImeGuard();

  /// 交互门控：播放页浮层跟手/吸附进行中标记为「交互中」。
  InteractionGate? _gate;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _gate = InteractionGate.maybeOf(context);
  }

  @override
  void initState() {
    super.initState();
    perfLog('boot.firstBuild Root.initState');
    // 尽早接管窗口 IME 关联（非 Windows 内部 no-op）：首帧前先把当前
    // 「无文本输入」状态同步给原生侧。
    _imeGuard.attach();
    _nav = context.read<NavigationProvider>();
    _syncEngine = context.read<SyncEngine>();
    // 同步拉到歌单后刷新 Provider 缓存：落库直写 SQLite，
    // 不刷则新歌单只进库不进列表（重启前不可见）。回调携带本轮变更的
    // 歌单 uuid，Provider 只对这些歌单重查计数（增量刷新）；并推迟到帧末，
    // 避免同步落库当帧整列表重建抢渲染。
    _syncEngine.onPlaylistsApplied = (uuids) {
      if (!mounted) return;
      scheduleAfterFrame(() {
        if (!mounted) return;
        context.read<PlaylistsProvider>().refresh(changedUuids: uuids);
        final player = context.read<PlayerProvider>();
        for (final uuid in uuids) {
          unawaited(player.reconcilePlaylist(uuid));
        }
      });
    };
    // 同步拉到更新的远端断点（当前曲/进度/深层列表）后，空闲时套用到播放器：
    // 启动补切 / 回前台 / 手动「立即同步」统一走此回调（刻意播放中不打断由
    // PlayerProvider.applyNewerMirrorIfAny 内部守卫）。
    _syncEngine.onBreakpointsApplied = () {
      if (!mounted) return;
      unawaited(
          context.read<PlayerProvider>().applyNewerMirrorIfAny(viaSync: true));
    };
    // push 深层列表合并回执：只并入历史/融合队列，不 seek、不打断当前播放。
    _syncEngine.onBreakpointMerged = (snapshot, sentDeepList) async {
      if (!mounted) return;
      await context
          .read<PlayerProvider>()
          .applyMergedBreakpointHistory(snapshot, sentDeepList);
    };
    // v2：push 回执按 playlist 返回权威 head/history；只应用版本，不 seek。
    _syncEngine.onBreakpointSnapshot = (snapshot, sentDeepList) async {
      if (!mounted) return;
      await context
          .read<PlayerProvider>()
          .applyV2BreakpointSnapshot(snapshot, sentDeepList);
    };
    // 服务端声明协议版本/epoch：切 v2 或重置本地 revision（DB 重建）。
    _syncEngine.onBreakpointProtocol = (v2, epoch) async {
      if (!mounted) return;
      await context
          .read<PlayerProvider>()
          .setBreakpointProtocolV2(v2, serverEpoch: epoch);
    };
    _syncEngine.onBreakpointRejected = (uuids) {
      if (!mounted) return;
      unawaited(context.read<PlayerProvider>().clearPendingHeadFor(uuids));
    };
    _syncEngine.onBreakpointAcked = (ops) async {
      if (!mounted) return;
      await context.read<PlayerProvider>().onBreakpointAckedOps(ops);
    };
    // 同步/SSE 的断网→恢复边沿：所有远端源在切网后重建旧播放实例/按当前位置
    // 重载（直播转码流仍按断网落点带 start_sec 重开），不再等 12s 停滞看门狗。
    _syncEngine.onNetworkEdge = (up) {
      if (!mounted) return;
      final p = context.read<PlayerProvider>();
      if (up) {
        unawaited(p.onSyncNetworkRecovered());
      } else {
        p.onSyncNetworkLost();
      }
    };
    _sheetAnim = PlayerSheetAnimator(
      vsync: this,
      progress: _nav.playerProgress,
    );
    _sheetLauncher = AppSheetLauncher(vsync: this);
    // 首帧避让（P0-3）：首帧只画播放页（首页），底层壳推迟一帧补挂，
    // 把 SectionPager 六分组的首帧构建移出 Davey 窗口。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _contentReady) return;
      setState(() => _contentReady = true);
    });
    _nav.addListener(_syncPlayerSheet);
    // 播放页悬浮层位移从 0/1 到中间（跟手或吸附）即视为「过渡中」。
    _nav.playerProgress.addListener(_onPlayerProgress);
    // 启动恢复上次播放队列与位置（暂停态，stage2.md §7）。
    // 受「断点续播」开关控制（settings.md §3.2 `resume_on_startup`）。
    //
    // 恢复在 initState 内同步发起：其同步前缀（取本机/镜像断点、重建队列、
    // 置当前曲与乐观位置）在首帧 build 前即完成，播放页首帧直接渲染上次
    // 断点而非「未在播放」占位；音频装载/seek 在后台异步继续。
    final direct = context.read<DirectSourceManager>();
    final player = context.read<PlayerProvider>();
    // 桌面托盘菜单：播放控制、添加歌曲、打开设置。绑定在根组件里，托盘
    // 平台层只持回调，不反向依赖 Provider。
    _trayPlayer = player;
    _bindDesktopTray();
    final Future<void> restoreFuture;
    if (direct.settings.resumeOnStartup) {
      restoreFuture = player.restorePreferRemote();
    } else {
      restoreFuture = Future<void>.value();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      if (!direct.settings.resumeOnStartup) return;
      // 先等恢复完成再首拉：保持既有「先恢复、后拉取、再补切」顺序，避免首拉
      // 回调与恢复进行中的装载竞争。
      final swRestore = Stopwatch()..start();
      await restoreFuture;
      perfLog(
          'root.boot localRestoreDone', '${swRestore.elapsedMilliseconds}ms');
      if (!mounted) return;
      // 等启动首轮 pull 收尾（在飞行则只等待，不额外发起新一轮）：拉到更新的
      // 远端断点且用户尚未接管播放时，applyNewerMirrorIfAny 再切过去（不打断
      // 用户主动操作；播放中由 PlayerProvider 内部守卫）。
      final syncedAtBefore = direct.settings.lastSyncAt;
      final engine = context.read<SyncEngine>();
      final swFirstPull = Stopwatch()..start();
      await engine.awaitFirstPull();
      perfLog('root.boot awaitFirstPullDone',
          '${swFirstPull.elapsedMilliseconds}ms lastError=${engine.lastError}');
      if (!mounted) return;
      // 启动首次同步成功 toast（周期同步与自动补推保持静默，
      // 手动同步的 toast 在设置页 _syncNow 内）。
      if (engine.lastError.isEmpty &&
          context.read<DirectSourceManager>().settings.lastSyncAt !=
              syncedAtBefore) {
        perfLog('root.boot toast');
        AppToast.show('同步完成', isError: false);
      }
      final swApply = Stopwatch()..start();
      await player.applyNewerMirrorIfAny();
      perfLog('root.boot applyDone', '${swApply.elapsedMilliseconds}ms');
    });
    // 启动自动检查更新（设置 → 系统 → 更新，默认开）：延后到首帧稳定后再请求，
    // 避免与启动恢复/首拉抢网络与渲染；无更新或被延后/忽略时全程静默。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!direct.settings.updateAutoCheck) return;
      unawaited(_autoCheckUpdate());
    });
  }

  /// 启动自动检查更新：命中新版本且未被延后/忽略时弹窗提醒。
  Future<void> _autoCheckUpdate() async {
    // 等播放页恢复动画与首拉收尾，弹窗不打断启动画面。
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    if (!mounted) return;
    final settings = context.read<DirectSourceManager>().settings;
    if (!settings.updateAutoCheck) return;
    await checkForUpdate(context, settings: settings);
  }

  /// 绑定桌面托盘菜单（Windows/Linux）。移动端无托盘，直接跳过。
  void _bindDesktopTray() {
    if (!DesktopTray.isSupported) return;
    final tray = DesktopTray.instance;
    // 窗口重获系统焦点时强制刷新一次 IME 关联：输入框仍聚焦但 TSF/IMM
    // 关联可能已陈旧（flutter/flutter#190042），重发 IACE_DEFAULT 刷新。
    tray.setOnWindowFocus(() => _imeGuard.sync(force: true));
    tray.bindPlaybackActions(
      onToggle: _trayPlayer!.toggle,
      onPrevious: _trayPlayer!.prev,
      onNext: _trayPlayer!.next,
    );
    tray.bindWindowActions(
      onAddSongs: _openAddSongsFromTray,
      onOpenSettings: () async {
        _nav.openSettings(SettingsItem.system);
      },
    );
    _trayPlayer!.addListener(_syncDesktopTray);
    _syncDesktopTray();
  }

  /// 播放状态变化 → 托盘菜单曲名与按钮状态。签名比较在 DesktopTray 内做，
  /// 播放进度等高频通知不会重复写菜单。
  void _syncDesktopTray() {
    final player = _trayPlayer;
    if (player == null) return;
    final song = player.current;
    unawaited(DesktopTray.instance.updatePlaybackState(
      hasCurrent: song != null,
      playing: player.playing,
      title: song == null ? null : player.displayTitle(song),
      artist: song?.artist,
    ));
  }

  /// 托盘「添加歌曲」：恢复窗口后打开播放源页，并直接弹出添加播放源对话框。
  /// 本地文件夹 / SMB / WebDAV / SFTP 都从这里加入，加入后自动扫描入库。
  Future<void> _openAddSongsFromTray() async {
    if (!mounted) return;
    _nav.select(NavSection.sources);
    await showDialog<void>(
      context: context,
      builder: (_) => const SourceDialog(),
    );
  }

  @override
  void dispose() {
    _imeGuard.dispose();
    _trayPlayer?.removeListener(_syncDesktopTray);
    DesktopTray.instance.clearActions();
    _nav.removeListener(_syncPlayerSheet);
    _nav.playerProgress.removeListener(_onPlayerProgress);
    _syncEngine.stop();
    _syncEngine.onPlaylistsApplied = null;
    _syncEngine.onBreakpointsApplied = null;
    _syncEngine.onBreakpointMerged = null;
    _syncEngine.onBreakpointSnapshot = null;
    _syncEngine.onBreakpointProtocol = null;
    _syncEngine.onBreakpointRejected = null;
    _syncEngine.onBreakpointAcked = null;
    _syncEngine.onNetworkEdge = null;
    _sheetAnim.dispose();
    _sheetLauncher.dispose();
    _gate?.setPlayerSheetDragging(false);
    super.dispose();
  }

  /// 播放页悬浮层进度 → 门控：位于 (0,1) 之间表示正在跟手/吸附（过渡中）。
  void _onPlayerProgress() {
    final gate = _gate;
    if (gate == null) return;
    final p = _nav.playerProgress.value;
    gate.setPlayerSheetDragging(p > 0.001 && p < 0.999);
  }

  /// 意图位（playerView）变化 → 播放页悬浮层吸附动画：
  /// 打开从底部升起（进度 1→0），离开降下（0→1）。手势跟手期间不触发。
  void _syncPlayerSheet() {
    if (_nav.playerView && _sheetAnim.value > 0.001) {
      // 临时埋点（播放页打开卡顿定位）：吸附耗时（期望 ~300ms，明显更长
      // 说明 UI 线程在动画窗口内被挂载构建等工作阻塞）+ 帧间隔汇总。
      final sw = Stopwatch()..start();
      perfLog('player.open settleStart',
          'from=${_sheetAnim.value.toStringAsFixed(3)}');
      _startPlayerOpenProbe();
      _sheetAnim.settle(0, onDone: () {
        final ms = sw.elapsedMilliseconds;
        perfLog('player.open settleDone', '${ms}ms (expected ~300ms)');
        _finishPlayerOpenProbe(ms);
      });
    } else if (!_nav.playerView && _sheetAnim.value < 0.999) {
      _sheetAnim.settle(1);
    }
  }

  /// 临时埋点（播放页打开卡顿定位，用完即删）：收集打开动画窗口内的帧时间戳。
  ///
  /// 每帧的 post-frame 回调里记一个点；链式注册直到 30 帧（≈500ms@60Hz，
  /// 覆盖 300ms 打开动画 + 定稿）。中途被新手势打断时靠代次号丢弃旧链。
  List<int>? _openProbe;
  int _openProbeGen = 0;

  void _startPlayerOpenProbe() {
    final gen = ++_openProbeGen;
    final frames = <int>[DateTime.now().millisecondsSinceEpoch];
    _openProbe = frames;
    void tick() {
      if (!mounted || gen != _openProbeGen) return;
      frames.add(DateTime.now().millisecondsSinceEpoch);
      if (frames.length < 30) {
        WidgetsBinding.instance.addPostFrameCallback((_) => tick());
      }
    }

    WidgetsBinding.instance.addPostFrameCallback((_) => tick());
  }

  void _finishPlayerOpenProbe(int settleMs) {
    final frames = _openProbe;
    _openProbe = null;
    if (frames == null || frames.length < 2) return;
    var maxGap = 0;
    var over25 = 0;
    var over50 = 0;
    for (var i = 1; i < frames.length; i++) {
      final gap = frames[i] - frames[i - 1];
      if (gap > maxGap) maxGap = gap;
      if (gap > 25) over25++;
      if (gap > 50) over50++;
    }
    // 60Hz 下正常帧间隔约 17ms；出现远大于此的 gap 即掉帧点。
    perfLog('player.open summary',
        'settle=${settleMs}ms frames=${frames.length} maxGap=${maxGap}ms over25=$over25 over50=$over50');
  }

  /// 统一返回：模态浮层 → 多选态 → 内容栈 → 首页子页 → 首页根。
  ///
  /// 窄屏队列弹层是根悬浮层（非路由），先于导航关闭；宽屏队列面板是常驻
  /// chrome，不参与返回。已在首页根时移动端转后台、桌面不退出。
  void _onPopInvoked(bool didPop, Object? result) {
    if (didPop) return;
    if (_sheetLauncher.isShowing) {
      _sheetLauncher.close();
      return;
    }
    if (context
        .read<NavigationProvider>()
        .backToPrevious(keepSearch: splitDetailActive(context))) {
      return;
    }
    if (Platform.isAndroid || isOhos) {
      // 移动端返回手势 = 移到后台（与 home 键等效）：音乐后台续播，不销毁
      // 应用。曾直接退出（Android SystemNavigator.pop 销毁 Activity；ohos
      // 误入桌面退出分支 exit(0) 杀进程），侧滑返回无法后台播放
      // （2026-09-29 用户反馈，安卓平台同样存在，一并修复）。
      final player = context.read<PlayerProvider>();
      unawaited(moveAppToBackground().then((ok) {
        if (ok) return;
        // 兜底（通道异常的极端环境）：保持旧行为。
        if (Platform.isAndroid) {
          // 只结束 Activity：audio_service 前台服务继续，后台播放不中断。
          SystemNavigator.pop();
        } else {
          // ohos 兜底退出：先收播控卡/停长时任务（beforeExitHook），再退进程。
          player.shutdown().then((_) => exitAppGracefully());
        }
      }));
      return;
    }
    // 桌面端根上不动作：退出走侧栏「退出」/ 托盘菜单，避免误触返回即杀进程。
  }

  @override
  Widget build(BuildContext context) {
    if (!_bootBuildLogged) {
      _bootBuildLogged = true;
      perfLog('boot.firstBuild Root.build');
    }
    final auth = context.watch<AuthProvider>();

    // bootstrapped 只门控过期弹窗，不门控首帧内容：直连模式无需配对即可用
    // （P0-4）。原先转圈会吞掉首帧，把 AppContent/PlayerScreen 全推迟到
    // token 读完（实测 +1264ms），还强制第二次大布局。
    if (auth.bootstrapped && auth.sessionExpired && !_expiryDialogShown) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _showExpiryDialog(context, auth);
      });
    }
    // 首次启动不再强制配对：未配对也可正常使用直连模式；
    // 配对 / 会话过期后重新配对在「设置 → 网络」进行。
    // 订阅收窄（T006）：Root 仅关注播放页可见性；悬浮层进度由 playerProgress
    // （ValueNotifier）独立逐帧驱动，区段/搜索等变更不重建 Root。
    final playerView =
        context.select<NavigationProvider, bool>((n) => n.playerView);
    // 底层壳首帧避让（P0-3）+ 播放页悬浮层（高层）按进度跟手位移。
    return MultiProvider(
      providers: [
        Provider<PlayerSheetAnimator>.value(value: _sheetAnim),
        Provider<AppSheetLauncher>.value(value: _sheetLauncher),
      ],
      child: AppShortcuts(
        child: PopScope<void>(
          canPop: false,
          onPopInvokedWithResult: _onPopInvoked,
          child: Stack(
            children: [
              ValueListenableBuilder<double>(
                valueListenable: _nav.playerProgress,
                builder: (c, p, _) {
                  // 播放页全覆盖（首页初态）且首帧未过：底层不可见，跳过挂载。
                  // 首帧后（_contentReady）或播放页收起/跟手中一律正常挂载。
                  if (!_contentReady && playerView && p <= 0.001) {
                    return const SizedBox.shrink();
                  }
                  return const AppShell(content: AppContent());
                },
              ),
              // 窄屏队列窗口由 [AppSheetLauncher] 的悬浮层承载（宿主 AppSheetHost
              // 挂在 AppShell 内，不 push 路由，见 openQueueSheet /
              // beginQueueSheetSwipe），不在本 Stack 内。
              ValueListenableBuilder<double>(
                valueListenable: _nav.playerProgress,
                builder: (c, p, _) {
                  if (!playerView && p >= 1) {
                    return const SizedBox.shrink();
                  }
                  final h = MediaQuery.of(c).size.height;
                  return Transform.translate(
                    offset: Offset(0, p * h),
                    child: const PlayerScreen(),
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showExpiryDialog(BuildContext context, AuthProvider auth) {
    _expiryDialogShown = true;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('会话已过期'),
        content: const Text('服务端登录已过期，多设备同步将暂停；本地播放不受影响。可在「设置 → 网络」重新配对。'),
        actions: appDialogActions(
          ctx,
          cancelLabel: '稍后',
          confirmLabel: '去配对',
          onCancel: () {
            auth.acceptSessionExpired();
            setState(() => _expiryDialogShown = false);
            Navigator.of(ctx).pop();
          },
          onConfirm: () {
            auth.acceptSessionExpired();
            setState(() => _expiryDialogShown = false);
            Navigator.of(ctx).pop();
            context
                .read<NavigationProvider>()
                .openSettings(SettingsItem.network);
          },
        ),
      ),
    );
  }
}
