import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter_overlay_window/flutter_overlay_window.dart';

import 'lyrics_style.dart';
import 'render/lyrics_render.dart';

/// 悬浮层距屏幕底部的整体偏移（原生窗口 y 偏移，逻辑像素）。
///
/// 让开系统手势条与常见桌面 Dock；属**定位量**而非内部间距，因此不进
/// 4pt 网格（同 app_toast 的底部安全区，见 DEVELOPER.md 允许清单约定）。
/// 不能做成 Flutter 侧的 Padding：那会把这段空白也算进原生窗口高度，
/// 形成一条位于面板下方、可拖拽却透明的死区。
const double kOverlayBottomInset = 96;

/// Android 悬浮歌词的独立引擎入口。
///
/// 由 `flutter_overlay_window` 在单独引擎中调用，**拿不到主应用的 provider**，
/// 所有数据靠主引擎经 `shareData` 单向推送；交互（工具栏点击）由本页反向
/// `shareData` 回传 `{type: 'action', action: '<id>'}`。
///
/// 消息协议（与 `AndroidLyricsPlatform` 对应）：
/// - 主 → 悬浮层：`{type: 'frame', ...}` / `{type: 'style', ...}`
/// - 悬浮层 → 主：`{type: 'action', action: 'playPause'}` 等
///
/// 渲染与桌面端**共用** `render/lyrics_render.dart`：这里只负责把布局贴到
/// 屏幕上、处理点击与工具栏显隐，不重复实现任何样式逻辑。
/// 启动悬浮层 UI。
///
/// 真正的 `overlayMain` 入口必须定义在根库 `main.dart`（见那里的注释）。
void runOverlayApp() {
  WidgetsFlutterBinding.ensureInitialized();
  debugPrint('[dl-overlay] overlayMain start');
  runApp(const MaterialApp(
    debugShowCheckedModeBanner: false,
    home: _OverlayLyrics(),
  ));
}

class _OverlayLyrics extends StatefulWidget {
  const _OverlayLyrics();

  @override
  State<_OverlayLyrics> createState() => _OverlayLyricsState();
}

class _OverlayLyricsState extends State<_OverlayLyrics>
    with SingleTickerProviderStateMixin {
  StreamSubscription<dynamic>? _sub;
  Timer? _hideTimer;

  /// 本地 60fps 时钟：只驱动一对进度 ValueNotifier，不触发 build/排版。
  late final Ticker _scrollTicker;
  final _OverlayTiming _timing = _OverlayTiming();
  bool _layoutScrollable = false;
  bool _reportedScrollActive = false;
  bool _scrollReportPending = true;
  double _targetProgress = 0;
  double _targetCharProgress = 0;
  double _targetRate = 0; // 行进度/秒，由相邻目标帧估算
  double _targetCharRate = 0; // 字进度/秒，由相邻目标帧估算
  DateTime _targetAt = DateTime.fromMillisecondsSinceEpoch(0);
  Duration _lastTick = Duration.zero;

  String _current = '';
  String? _translation;
  String? _next;
  String? _nextTranslation;
  double _progress = 0;
  double _charProgress = 0;
  bool _perChar = false;
  int _highlightMode = 0;
  bool _playing = false;
  bool _locked = false;

  /// 样式（由主引擎下发；默认值与 [LyricsStyle] 一致，保证首帧正确）。
  LyricsStyle _style = const LyricsStyle();

  List<LyricsToolbarAction> _toolbarActions =
      LyricsToolbarAction.defaultActions;
  int _autoHideSec = 1;

  bool _toolbarVisible = false;

  /// 「暂停时隐藏」是否生效（由主引擎随样式消息下发）。
  ///
  /// 只影响本层是否绘制，不销毁引擎——恢复播放时要能立刻回来。
  bool _pausedHidden = false;

  /// 本帧的当前句侧（主引擎按句计算后随帧下发）。
  bool _currentOnLeft = true;

  @override
  void initState() {
    super.initState();
    _scrollTicker = createTicker(_onScrollTick);
    _sub = FlutterOverlayWindow.overlayListener.listen((event) {
      if (event is! Map) return;
      if (event['type'] == 'frame') {
        final text = (event['current'] as String?) ?? '';
        final sameLine = text == _current;
        final playing = (event['playing'] as bool?) ?? _playing;
        final target =
            ((event['lineProgress'] as num?)?.toDouble() ?? 0).clamp(0.0, 1.0);
        final charTarget = (event['charProgress'] as num?)?.toDouble() ?? 0;
        _updateScrollTarget(
          target: target,
          charTarget: charTarget,
          sameLine: sameLine && playing,
          playing: playing,
        );
      }
      setState(() {
        if (event['type'] == 'frame') {
          _current = (event['current'] as String?) ?? '';
          _translation = event['translation'] as String?;
          _next = event['next'] as String?;
          _nextTranslation = event['nextTranslation'] as String?;
          _progress = (event['lineProgress'] as num?)?.toDouble() ?? 0;
          _charProgress = (event['charProgress'] as num?)?.toDouble() ?? 0;
          _perChar = (event['perChar'] as bool?) ?? false;
          _playing = (event['playing'] as bool?) ?? _playing;
          _currentOnLeft = (event['currentOnLeft'] as bool?) ?? true;
          final mode = (event['highlight'] as String?) ?? 'line';
          _highlightMode = mode == 'karaoke' ? 1 : 0;
        } else if (event['type'] == 'style') {
          _applyStyle(event);
        }
      });
    });
  }

  /// 主引擎帧到达：更新滚动目标并估算真实进度速率。
  ///
  /// 主引擎仍约 30fps 推帧；相邻目标帧之间估算出 rate，本地 Ticker 用
  /// 「目标 + rate × 经过时间」外推，得到连续的 60fps 显示进度。
  void _updateScrollTarget({
    required double target,
    required double charTarget,
    required bool sameLine,
    required bool playing,
  }) {
    final now = DateTime.now();
    if (!playing) {
      _targetProgress = target;
      _targetCharProgress = charTarget;
      _targetRate = 0;
      _targetCharRate = 0;
      _targetAt = now;
      _snapTiming(target, charTarget);
      return;
    }
    final delta = target - _targetProgress;
    final charDelta = charTarget - _targetCharProgress;
    final dtMs = now.difference(_targetAt).inMicroseconds / 1000.0;
    // 切句 / 明显回跳 / 大幅跳转（seek）：直接对齐，不从旧位置滑过来。
    final snap = !sameLine ||
        delta < -0.02 ||
        delta > 0.12 ||
        charDelta < -0.5 ||
        charDelta > 2.0;
    if (snap) {
      _targetRate = 0;
      _targetCharRate = 0;
      _snapTiming(target, charTarget);
    } else if (dtMs >= 8 && dtMs <= 500 && delta >= 0 && charDelta >= 0) {
      final seconds = dtMs / 1000.0;
      final instant = delta / seconds;
      final charInstant = charDelta / seconds;
      _targetRate =
          _targetRate == 0 ? instant : _targetRate * 0.65 + instant * 0.35;
      _targetCharRate = _targetCharRate == 0
          ? charInstant
          : _targetCharRate * 0.65 + charInstant * 0.35;
    }
    _targetProgress = target;
    _targetCharProgress = charTarget;
    _targetAt = now;
    if (!_scrollTicker.isActive) {
      _timing.value = _OverlayProgress(target, charTarget);
    }
  }

  void _snapTiming(double line, double charProgress) {
    if ((_timing.value.line - line).abs() > 0.00001 ||
        (_timing.value.charProgress - charProgress).abs() > 0.00001) {
      _timing.value = _OverlayProgress(line, charProgress);
    }
  }

  void _onScrollTick(Duration elapsed) {
    final dtUs = _lastTick == Duration.zero
        ? 16000
        : (elapsed - _lastTick).inMicroseconds;
    _lastTick = elapsed;
    if (!_playing || !_layoutScrollable || _pausedHidden) return;
    final sinceTarget =
        DateTime.now().difference(_targetAt).inMicroseconds / 1000000.0;
    final desiredLine =
        (_targetProgress + _targetRate * math.max(0, sinceTarget))
            .clamp(0.0, 1.0);
    final desiredChar =
        math.max(0.0, _targetCharProgress + _targetCharRate * math.max(0, sinceTarget));
    final dt = (dtUs / 1000000.0).clamp(0.0, 0.05);
    // 轻量平滑：目标帧之间按速率线性外推，新目标到达时的小抖动被低通掉。
    final alpha = 1 - math.exp(-dt / 0.035);
    final current = _timing.value;
    var line = current.line + (desiredLine - current.line) * alpha;
    if ((line - desiredLine).abs() < 0.0004) line = desiredLine;
    var charProgress =
        current.charProgress + (desiredChar - current.charProgress) * alpha;
    if ((charProgress - desiredChar).abs() < 0.004) charProgress = desiredChar;
    if ((line - current.line).abs() > 0.00001 ||
        (charProgress - current.charProgress).abs() > 0.00001) {
      _timing.value = _OverlayProgress(line.clamp(0.0, 1.0), charProgress);
    }
  }

  /// 根据当前布局/播放态启停 Ticker，并在溢出状态变化时通知主引擎。
  void _syncScrollRuntime() {
    if (!mounted) return;
    if (_scrollReportPending || _layoutScrollable != _reportedScrollActive) {
      _reportedScrollActive = _layoutScrollable;
      _scrollReportPending = false;
      unawaited(FlutterOverlayWindow.shareData({
        'type': 'scroll',
        'active': _reportedScrollActive,
      }).catchError((_) => null));
      if (!_reportedScrollActive) {
        _snapTiming(_targetProgress, _targetCharProgress);
      }
    }
    // 锁定只影响窗口交互与工具栏，不影响歌词自己的镜头推进。
    final shouldRun = _layoutScrollable && _playing && !_pausedHidden;
    if (shouldRun) {
      if (!_scrollTicker.isActive) {
        _lastTick = Duration.zero;
        _scrollTicker.start();
      }
    } else {
      if (_scrollTicker.isActive) _scrollTicker.stop();
      _lastTick = Duration.zero;
      if (!_playing || !_layoutScrollable || _pausedHidden) {
        _snapTiming(_targetProgress, _targetCharProgress);
      }
    }
  }

  /// 主引擎传过来的字体家族名（独立引擎不共享主引擎的字体设置）。
  String? _fontFamily;

  void _applyStyle(Map event) {
    final wasLocked = _locked;
    _style = _style.copyWith(
      fontSize: (event['fontSize'] as num?)?.toDouble(),
      fontWeight: (event['fontWeight'] as num?)?.toInt(),
      textColor: (event['textColorArgb'] as num?)?.toInt(),
      inactiveColor: (event['inactiveColorArgb'] as num?)?.toInt(),
      backgroundColor: (event['backgroundColorArgb'] as num?)?.toInt(),
      opacity: (event['opacity'] as num?)?.toDouble(),
      backgroundRadius: (event['backgroundRadius'] as num?)?.toDouble(),
      backgroundPadding: (event['backgroundPadding'] as num?)?.toDouble(),
      lineGap: (event['lineGap'] as num?)?.toDouble(),
      nextLineGap: (event['nextLineGap'] as num?)?.toDouble(),
      translationScale: (event['translationScale'] as num?)?.toDouble(),
      nextLineOpacity: (event['nextLineOpacity'] as num?)?.toDouble(),
      showTranslation: event['showTranslation'] as bool?,
      showNextLine: event['showNextLine'] as bool?,
      widthPercent: (event['widthPercent'] as num?)?.toDouble(),
      highlightMode: (event['highlightMode'] as num?)?.toInt(),
    );
    _autoHideSec =
        (event['toolbarAutoHideSec'] as num?)?.toInt() ?? _autoHideSec;
    _fontFamily = (event['fontFamily'] as String?) ?? _fontFamily;
    // 暂停隐藏：只收起自身，不销毁引擎（恢复时立刻回来）。
    final paused = event['pausedHidden'] as bool?;
    if (paused != null) {
      _pausedHidden = paused;
      if (paused) {
        _toolbarVisible = false;
        if (_scrollTicker.isActive) _scrollTicker.stop();
        _lastTick = Duration.zero;
      }
    }
    _locked = (event['locked'] as bool?) ?? _locked;
    // 锁定 = 整窗不接收触摸（插件只有整窗级 FLAG_NOT_TOUCHABLE），
    // 工具栏留着就是死 UI（点了没反应），所以跟着收起。
    if (_locked) {
      _hideTimer?.cancel();
      _toolbarVisible = false;
    }
    final actions = event['toolbarActions'];
    if (actions is String) {
      _toolbarActions = LyricsToolbarAction.parseList(actions);
    }
    // 重新显示：插件缓存悬浮层引擎，上次成功的高度/重试次数不能沿用，
    // 否则第二次打开会跳过 resize，窗口又回到初始的矮条带。
    final session = (event['session'] as num?)?.toInt();
    if (session != null && session != _session) {
      _session = session;
      _beginDisplaySession();
    }
    // 锁定态变化必须真正改原生窗口 flag：只改 Dart 侧只会让工具栏消失，
    // 透明条带仍会拦住下层应用的触摸（或解锁后永远点不到）。
    if (_locked != wasLocked) {
      unawaited(_syncNativeFlag());
      // resizeOverlay 同时负责把 enableDrag 改回新锁态；高度没变也要再调
      // 一次，否则「以锁定态开启、之后再解锁」时窗口仍拖不动。
      if (_desiredHeight > 0) {
        _heightDirty = true;
        _startHeightSync();
      }
    }
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _heightRetryTimer?.cancel();
    _scrollTicker.dispose();
    _timing.dispose();
    _sub?.cancel();
    super.dispose();
  }

  /// 上次**成功应用**到原生窗口的高度（逻辑像素，含贴底偏移）。
  ///
  /// 独立引擎才知道真实排版高度（字号、译文、工具栏显隐都影响它），
  /// 原生窗口必须跟着变，否则要么裁掉文字、要么留一大块透明死区
  /// （那正是「全屏吞触摸」的由来）。
  ///
  /// 必须在悬浮层引擎里直接调 `resizeOverlay`：插件只把这个方法接在
  /// 悬浮层引擎的通道上，主引擎调用会 `MissingPluginException`。
  double? _appliedHeight;

  /// 当前排版期望的窗口高度。
  double _desiredHeight = 0;

  bool _resizeInFlight = false;

  /// 当前一次 resize 尚未返回时又来了新的高度。
  bool _heightDirty = false;

  int _heightRetryCount = 0;
  Timer? _heightRetryTimer;

  /// 每次重新显示递增；在途 resize 返回时据此丢弃旧会话结果。
  int _session = -1;
  int _resizeGeneration = 0;

  /// 新的显示会话：清空上轮高度缓存并允许重新上报。
  void _beginDisplaySession() {
    _resizeGeneration++;
    _appliedHeight = null;
    _heightDirty = true;
    _heightRetryCount = 0;
    _heightRetryTimer?.cancel();
    _heightRetryTimer = null;
    // 新会话必须重新向主引擎报告一次滚动状态（引擎缓存，不能只靠变化）。
    _scrollReportPending = true;
  }

  /// 把当前锁定态同步到原生窗口 flag（交互 / 完全穿透）。
  ///
  /// `defaultFlag`（本地插件补丁：FLAG_NOT_FOCUSABLE | FLAG_NOT_TOUCH_MODAL）
  /// 不抢输入焦点，但窗口内仍可点；窗口只有歌词条带高，条带外触摸照常透传。
  Future<void> _syncNativeFlag() async {
    final flag = _locked ? OverlayFlag.clickThrough : OverlayFlag.defaultFlag;
    try {
      await FlutterOverlayWindow.updateFlag(flag);
    } catch (e) {
      debugPrint('[dl-overlay] updateFlag ${flag.name} 失败（忽略）: $e');
    }
  }

  /// 排版后把「需要多高」应用到原生窗口。
  ///
  /// 只在变化超过 1px 时上报，避免每帧抖动引起频繁 resize。失败时
  /// （服务刚起来/尚未 attach）短延迟重试，不能静默丢弃——否则窗口会
  /// 永远停在初始高度，歌词被底部留白挤出可视区。
  void _reportWindowHeight(double height) {
    // 窗口本身只包内容（含预留的工具栏行）；离屏幕底部的 96dp 交给原生
    // 窗口 y 偏移（showOverlay.startPosition），不再用 Padding 塞在窗口内，
    // 否则窗口会多出一整条透明死区（且向面板下方延伸）。
    final target = height;
    _desiredHeight = target;
    final applied = _appliedHeight;
    if (!_heightDirty && applied != null && (target - applied).abs() < 1) {
      return;
    }
    _startHeightSync();
  }

  void _startHeightSync() {
    if (!mounted) return;
    if (_resizeInFlight) {
      _heightDirty = true;
      return;
    }
    _heightRetryTimer?.cancel();
    _heightRetryTimer = null;
    final target = _desiredHeight;
    final generation = _resizeGeneration;
    _resizeInFlight = true;
    _heightDirty = false;
    unawaited(_syncHeight(target, generation));
  }

  Future<void> _syncHeight(double target, int generation) async {
    bool ok = false;
    try {
      ok = await FlutterOverlayWindow.resizeOverlay(
            WindowSize.matchParent,
            target.round(),
            !_locked,
          ) ??
          false;
    } catch (e) {
      debugPrint('[dl-overlay] resizeOverlay 失败（将重试）: $e');
      ok = false;
    }
    _resizeInFlight = false;
    if (!mounted) return;

    // 会话已切换：这次结果是旧窗口的，按最新期望重新来。
    if (generation != _resizeGeneration) {
      if (_heightDirty || _appliedHeight == null) _startHeightSync();
      return;
    }
    if (ok) {
      _appliedHeight = target;
      _heightRetryCount = 0;
      // 此时能 resize 说明 Service 已就绪，顺手把原生 flag 对齐到当前锁态。
      unawaited(_syncNativeFlag());
      if (_heightDirty || (_desiredHeight - target).abs() >= 1) {
        _startHeightSync();
      }
      return;
    }
    if (_heightRetryCount >= 6) return;
    _heightRetryCount++;
    _heightRetryTimer?.cancel();
    _heightRetryTimer = Timer(const Duration(milliseconds: 80), () {
      if (mounted) _startHeightSync();
    });
  }

  void _showToolbar() {
    // 锁定 = 整层不响应交互（插件只支持整窗级 FLAG_NOT_TOUCHABLE），
    // 所以锁定态下工具栏出不来，解锁要回设置页。
    if (_locked) return;
    _hideTimer?.cancel();
    setState(() => _toolbarVisible = true);
    // 点歌词唤出的工具栏先保持显示，等用户操作或再点歌词收起；
    // 「工具栏隐藏」计时从点击某个按钮（_onAction）后才开始，否则默认
    // 1 秒在手机上来不及看清（桌面端有悬停，不依赖这个计时唤出）。
  }

  void _toggleToolbar() {
    if (_toolbarVisible) {
      _hideTimer?.cancel();
      setState(() => _toolbarVisible = false);
    } else {
      _showToolbar();
    }
  }

  void _armHideTimer() {
    _hideTimer?.cancel();
    if (_autoHideSec <= 0) return; // 0 = 不自动隐藏
    _hideTimer = Timer(Duration(seconds: _autoHideSec), () {
      if (mounted) setState(() => _toolbarVisible = false);
    });
  }

  Future<void> _onAction(LyricsToolbarAction action) async {
    // 回传主引擎执行（独立引擎拿不到 provider）。
    try {
      await FlutterOverlayWindow.shareData(
          {'type': 'action', 'action': action.id});
      debugPrint('[dl-overlay] action ${action.id} 已回传主引擎');
    } catch (e) {
      // 主引擎不在（进程被回收）时忽略。
      debugPrint('[dl-overlay] action ${action.id} 回传失败: $e');
    }
    _armHideTimer();
  }

  @override
  Widget build(BuildContext context) {
    // 暂停隐藏：整层置空（引擎仍在，恢复播放立即回来）。
    if (_pausedHidden) return const SizedBox.shrink();

    final fullWidth = MediaQuery.sizeOf(context).width;
    final width = fullWidth * _style.widthPercent.clamp(0.3, 1.0);
    final layout = buildLyricsLayout(
      LyricsRenderSpec(
        style: _style,
        current: _current,
        translation: _translation,
        next: _next,
        nextTranslation: _nextTranslation,
        lineProgress: _progress,
        charProgress: _charProgress,
        perChar: _perChar,
        playing: _playing,
        karaoke: _highlightMode == 1,
        // 真实 Canvas 绘制：超长句按进度横向滚动，不截断。
        textScroll: true,
        currentOnLeft: _currentOnLeft,
        fontFamily: _fontFamily,
        toolbarVisible: _toolbarVisible,
        toolbarActions: _toolbarActions,
        locked: _locked,
      ),
      width: width,
    );

    _layoutScrollable = layout.hasScrollOverflow;
    // 布局算完才知道窗口该多高、是否需要滚动 Ticker：放到帧末处理。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _reportWindowHeight(layout.height);
      _syncScrollRuntime();
    });

    return Align(
      alignment: Alignment.bottomCenter,
      // 原生窗口高度跟随排版结果（见 [_reportWindowHeight]）。这里再裁
      // 一层兜底：窗口还没 resize 完的那一帧可能比内容矮。
      child: ClipRect(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: (details) {
            // 命中已显示的工具栏按钮则执行动作，否则展开工具栏。
            // 命中矩形在隐藏时也会生成（桌面端复用布局），这里按可见性门控，
            // 避免点歌词本体时误触发看不见的按钮。
            final action = _toolbarVisible
                ? layout.hitTestToolbar(details.localPosition)
                : null;
            if (action != null) {
              _onAction(action);
            } else {
              _toggleToolbar();
            }
          },
          child: CustomPaint(
            size: Size(width, layout.height),
            painter: _OverlayPainter(layout, _timing),
          ),
        ),
      ),
    );
  }
}

class _OverlayProgress {
  const _OverlayProgress(this.line, this.charProgress);

  final double line;
  final double charProgress;
}

/// 本地帧时钟驱动的显示进度；变化时只通知重绘，不触发 build。
class _OverlayTiming extends ChangeNotifier {
  _OverlayProgress _value = const _OverlayProgress(0, 0);

  _OverlayProgress get value => _value;

  set value(_OverlayProgress next) {
    _value = next;
    notifyListeners();
  }
}

class _OverlayPainter extends CustomPainter {
  _OverlayPainter(this.layout, this.timing) : super(repaint: timing);

  final LyricsLayout layout;

  /// 本地 Ticker 驱动的 60fps 显示进度；变化时只触发重绘，不触发 build。
  final _OverlayTiming timing;

  @override
  void paint(Canvas canvas, Size size) {
    // 复用 layout 里已排版的 TextPainter，只按显示进度重算镜头与高亮。
    final progress = timing.value;
    paintLyricsLayout(
      canvas,
      layout.withProgress(
        lineProgress: progress.line,
        charProgress: progress.charProgress,
      ),
    );
  }

  @override
  bool shouldRepaint(covariant _OverlayPainter oldDelegate) =>
      oldDelegate.layout != layout || oldDelegate.timing != timing;
}
