import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_overlay_window/flutter_overlay_window.dart';

import 'lyrics_style.dart';
import 'render/lyrics_render.dart';

/// 悬浮层距屏幕底部的整体偏移。
///
/// 让开系统手势条与常见桌面 Dock；属**定位量**而非内部间距，因此不进
/// 4pt 网格（同 app_toast 的底部安全区，见 DEVELOPER.md 允许清单约定）。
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
@pragma('vm:entry-point')
void overlayMain() {
  WidgetsFlutterBinding.ensureInitialized();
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

class _OverlayLyricsState extends State<_OverlayLyrics> {
  StreamSubscription<dynamic>? _sub;
  Timer? _hideTimer;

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
    _sub = FlutterOverlayWindow.overlayListener.listen((event) {
      if (event is! Map) return;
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

  /// 主引擎传过来的字体家族名（独立引擎不共享主引擎的字体设置）。
  String? _fontFamily;

  void _applyStyle(Map event) {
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
      if (paused) _toolbarVisible = false;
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
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _sub?.cancel();
    super.dispose();
  }

  /// 上次回报给主引擎的窗口高度（逻辑像素，含贴底偏移）。
  ///
  /// 独立引擎才知道真实排版高度（字号、译文、工具栏显隐都影响它），
  /// 原生窗口必须跟着变，否则要么裁掉文字、要么留一大块透明死区
  /// （那正是「全屏吞触摸」的由来）。
  double? _reportedHeight;

  /// 排版后把「需要多高」回报给主引擎，由它调 `resizeOverlay`。
  ///
  /// 只在变化超过 1px 时上报，避免每帧抖动引起频繁 resize。
  void _reportWindowHeight(double height) {
    final target = height + kOverlayBottomInset;
    final last = _reportedHeight;
    if (last != null && (target - last).abs() < 1) return;
    _reportedHeight = target;
    // fire-and-forget：窗口尺寸变化不影响绘制，失败也没关系。
    unawaited(FlutterOverlayWindow.shareData({
      'type': 'resize',
      'height': target,
    }).catchError((_) => null));
  }

  void _showToolbar() {
    // 锁定 = 整层不响应交互（插件只支持整窗级 FLAG_NOT_TOUCHABLE），
    // 所以锁定态下工具栏出不来，解锁要回设置页。
    if (_locked) return;
    setState(() => _toolbarVisible = true);
    _armHideTimer();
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
    } catch (_) {
      // 主引擎不在（进程被回收）时忽略。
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

    // 布局算完才知道窗口该多高：放到帧末上报，避免在 build 里做副作用。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _reportWindowHeight(layout.height);
    });

    return Align(
      alignment: Alignment.bottomCenter,
      child: Padding(
        // 距屏幕底部的整体偏移（让开系统手势条与常见 Dock）。
        // 属定位量而非内部间距，故不由 4pt 网格推导，见 DEVELOPER.md
        // 「间距与圆角 token」的孤例约定。
        padding: const EdgeInsets.only(bottom: kOverlayBottomInset),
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
                _showToolbar();
              }
            },
            child: CustomPaint(
              size: Size(width, layout.height),
              painter: _OverlayPainter(layout),
            ),
          ),
        ),
      ),
    );
  }
}

class _OverlayPainter extends CustomPainter {
  _OverlayPainter(this.layout);

  final LyricsLayout layout;

  @override
  void paint(Canvas canvas, Size size) => paintLyricsLayout(canvas, layout);

  @override
  bool shouldRepaint(covariant _OverlayPainter oldDelegate) =>
      oldDelegate.layout != layout;
}
