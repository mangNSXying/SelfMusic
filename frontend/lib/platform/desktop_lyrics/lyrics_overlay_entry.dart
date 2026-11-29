import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_overlay_window/flutter_overlay_window.dart';

import '../../theme/app_spacing.dart';
import 'lyrics_style.dart';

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
/// 交互（与桌面端原生实现对齐）：手指单击歌词 → 工具栏淡入；无操作 N 秒
/// 自动淡出；锁定态不响应点击（与桌面端「点击穿透」同语义）。
@pragma('vm:entry-point')
void overlayMain() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MaterialApp(
    debugShowCheckedModeBanner: false,
    home: _OverlayLyrics(),
  ));
}

/// 工具栏定义：id（与 `LyricsToolbarAction.id` 对齐）/ 图标 / 提示。
///
/// 独立引擎不 import 主工程库（避免把整棵依赖树打进悬浮层），故此处
/// 重复一份 id 字符串；两侧一致性由 `desktop_lyrics_style_test.dart` 兜底。
const List<(String, IconData, String)> _toolbarDefs = [
  ('prev', Icons.skip_previous_rounded, '上一首'),
  ('playPause', Icons.play_arrow_rounded, '播放/暂停'),
  ('next', Icons.skip_next_rounded, '下一首'),
  ('favorite', Icons.favorite_border_rounded, '喜欢'),
  ('settings', Icons.tune_rounded, '歌词设置'),
  ('close', Icons.close_rounded, '关闭'),
  ('lock', Icons.lock_outline_rounded, '锁定'),
];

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
  double _progress = 0;
  String _highlight = 'line';
  bool _playing = false;
  bool _locked = false;

  // ---- 样式（由主引擎下发，默认值与 LyricsStyle 一致）----
  double _fontSize = 30;
  Color _textColor = const Color(0xFFF6F7FF);
  Color _inactiveColor = const Color(0x88F6F7FF);
  Color _background = const Color(0x7A220A35);
  double _opacity = 0.96;
  // 与 LyricsStyle 默认值保持一致（首帧在主引擎配置到达前就要正确）。
  double _radius = kRadius16;
  double _padding = kSpace16;
  double _lineGap = kSpace4;
  double _nextLineGap = kSpace8;
  double _translationScale = 0.60;
  double _nextLineScale = 0.58;
  double _nextLineOpacity = 0.45;
  bool _showTranslation = true;
  bool _showNextLine = true;
  List<String> _toolbarIds = const [
    'prev',
    'playPause',
    'next',
    'settings',
    'close',
  ];
  int _autoHideSec = 3;

  bool _toolbarVisible = false;

  /// 主句字重（100–900，与 LyricsStyle.fontWeight 同口径）。
  int _fontWeight = 600;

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
          _progress = (event['lineProgress'] as num?)?.toDouble() ?? 0;
          _playing = (event['playing'] as bool?) ?? _playing;
          _highlight = (event['highlight'] as String?) ?? 'line';
        } else if (event['type'] == 'style') {
          _applyStyle(event);
        }
      });
    });
  }

  void _applyStyle(Map event) {
    _fontSize = (event['fontSize'] as num?)?.toDouble() ?? _fontSize;
    _fontWeight = (event['fontWeightValue'] as num?)?.toInt() ?? _fontWeight;
    final t = (event['textColorArgb'] as num?)?.toInt();
    if (t != null) _textColor = Color(t);
    final i = (event['inactiveColorArgb'] as num?)?.toInt();
    if (i != null) _inactiveColor = Color(i);
    final b = (event['backgroundColorArgb'] as num?)?.toInt();
    if (b != null) _background = Color(b);
    _opacity = (event['opacity'] as num?)?.toDouble() ?? _opacity;
    _radius = (event['backgroundRadius'] as num?)?.toDouble() ?? _radius;
    _padding = (event['backgroundPadding'] as num?)?.toDouble() ?? _padding;
    _lineGap = (event['lineGap'] as num?)?.toDouble() ?? _lineGap;
    _nextLineGap = (event['nextLineGap'] as num?)?.toDouble() ?? _nextLineGap;
    _translationScale =
        (event['translationScale'] as num?)?.toDouble() ?? _translationScale;
    _nextLineScale =
        (event['nextLineScale'] as num?)?.toDouble() ?? _nextLineScale;
    _nextLineOpacity =
        (event['nextLineOpacity'] as num?)?.toDouble() ?? _nextLineOpacity;
    _showTranslation = (event['showTranslation'] as bool?) ?? _showTranslation;
    _showNextLine = (event['showNextLine'] as bool?) ?? _showNextLine;
    _autoHideSec =
        (event['toolbarAutoHideSec'] as num?)?.toInt() ?? _autoHideSec;
    _locked = (event['locked'] as bool?) ?? _locked;
    // highlightMode（0=整行/1=伪逐字）优先于帧里的枚举名：只切样式、帧未变
    // 时也要立刻换渲染分支。
    final mode = (event['highlightMode'] as num?)?.toInt();
    if (mode != null) _highlight = mode == 1 ? 'karaoke' : 'line';
    final actions = event['toolbarActions'];
    if (actions is String && actions.isNotEmpty) {
      _toolbarIds = actions.split(',').where((e) => e.isNotEmpty).toList();
    }
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _sub?.cancel();
    super.dispose();
  }

  void _showToolbar() {
    // 锁定 = 不响应任何交互（与桌面端「点击穿透」同语义）。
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

  Future<void> _onAction(String id) async {
    // 回传主引擎执行（独立引擎拿不到 provider）。
    try {
      await FlutterOverlayWindow.shareData({'type': 'action', 'action': id});
    } catch (_) {
      // 主引擎不在（进程被回收）时忽略。
    }
    _armHideTimer();
  }

  @override
  Widget build(BuildContext context) {
    final karaoke = _highlight == 'karaoke';
    final main = _current.isEmpty ? '♪' : _current;
    final entries = [
      for (final def in _toolbarDefs)
        if (_toolbarIds.contains(def.$1)) def,
    ];

    return Directionality(
      textDirection: TextDirection.ltr,
      child: Align(
        alignment: Alignment.bottomCenter,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _showToolbar,
          child: Container(
            // 距屏幕底部的整体偏移（让开系统手势条与常见 Dock）。
            // 属定位量而非内部间距，故不由 4pt 网格推导，见 DEVELOPER.md
            // 「间距与圆角 token」的孤例约定。
            margin: const EdgeInsets.only(bottom: kOverlayBottomInset),
            padding: EdgeInsets.symmetric(
                horizontal: kSpace24, vertical: _padding),
            decoration: BoxDecoration(
              color: _background.withValues(alpha: _opacity),
              borderRadius: BorderRadius.circular(_radius),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _line(main, karaoke: karaoke),
                if (_showTranslation &&
                    _translation != null &&
                    _translation!.isNotEmpty)
                  Padding(
                    padding: EdgeInsets.only(top: _lineGap),
                    child: Text(
                      _translation!,
                      style: TextStyle(
                        fontSize: _fontSize * _translationScale,
                        color: _inactiveColor,
                      ),
                    ),
                  ),
                if (_showNextLine && _next != null && _next!.isNotEmpty)
                  Padding(
                    padding: EdgeInsets.only(
                        top: _showTranslation ? _nextLineGap : _lineGap),
                    child: Text(
                      _next!,
                      style: TextStyle(
                        fontSize: _fontSize * _nextLineScale,
                        color:
                            _inactiveColor.withValues(alpha: _nextLineOpacity),
                      ),
                    ),
                  ),
                // 工具栏：出现时高度平滑展开，隐藏时收敛为 0 不占位。
                AnimatedSize(
                  duration: const Duration(milliseconds: 160),
                  curve: Curves.easeOut,
                  child: _toolbarVisible && entries.isNotEmpty
                      ? _buildToolbar(entries)
                      : const SizedBox(width: double.infinity, height: 0),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildToolbar(List<(String, IconData, String)> entries) {
    return Padding(
      padding: const EdgeInsets.only(top: kSpace8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < entries.length; i++) ...[
            if (i > 0) const SizedBox(width: kSpace4),
            IconButton(
              // 播放/暂停图标跟随播放态。
              icon: Icon(
                entries[i].$1 == 'playPause'
                    ? (_playing
                        ? Icons.pause_rounded
                        : Icons.play_arrow_rounded)
                    : entries[i].$2,
                size: 22,
              ),
              color: _textColor,
              tooltip: entries[i].$3,
              visualDensity: VisualDensity.compact,
              onPressed: () => _onAction(entries[i].$1),
            ),
          ],
        ],
      ),
    );
  }

  /// 主句：整行高亮用纯色；伪逐字用 ShaderMask 按进度切分。
  Widget _line(String text, {required bool karaoke}) {
    final style = TextStyle(
      fontSize: _fontSize,
      // 与原生侧同口径：字重只作用于主句（译文/下一句靠字号与透明度分层）。
      fontWeight: FontWeight.values[(_fontWeight ~/ 100 - 1).clamp(0, 8)],
      color: _textColor,
    );
    if (!karaoke) {
      return Text(text, style: style, textAlign: TextAlign.center);
    }
    final p = _progress.clamp(0.0, 1.0);
    return ShaderMask(
      blendMode: BlendMode.srcIn,
      shaderCallback: (bounds) => ui.Gradient.linear(
        Offset.zero,
        Offset(bounds.width, 0),
        [_textColor, _textColor, _inactiveColor, _inactiveColor],
        [0.0, p, p, 1.0],
      ),
      child: Text(text, style: style, textAlign: TextAlign.center),
    );
  }
}
