import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../data/local/app_settings.dart';
import '../../models/song.dart';
import '../../providers/player_provider.dart';
import '../../utils/lrc_parser.dart';
import '../../utils/song_key.dart';
import '../../utils/zh_variant.dart';
import 'lyrics_frame.dart';
import 'lyrics_platform.dart';
import 'lyrics_platform_stub.dart';

/// 桌面悬浮歌词统一控制器（帧泵）。
///
/// 职责：把 [PlayerProvider] 的歌词数据与播放位置，换算成 [LyricsFrame]
/// 并推给当前平台的 [DesktopLyricsPlatform]。
///
/// 设计要点：
/// - **只订阅 [PlayerProvider.lyricPositionStream]**，不用 `positionStream`：
///   后者缺少直播转码偏移补偿，会导致转码播放时歌词整体偏移（见
///   `player_provider.dart` 的 `lyricPositionStream` 注释）。
/// - **节流**：行号变化立即下发；行内进度按阈值合并。位置事件频率可达
///   68 次/秒（见 `lyrics_view.dart` 的实测注释），绝不能每个事件都过平台通道。
/// - **阈值随高亮模式变化**：伪逐字要看进度做像素级填充（delta 0.005），
///   整行高亮只需检测换行（delta 0.05）。
/// - 切换高亮模式**不重算数据**，只重推一帧（帧里带模式，渲染层分叉）。
class DesktopLyricsController extends ChangeNotifier {
  DesktopLyricsController({
    required DesktopLyricsPlatform platform,
    AppSettings? settings,
  })  : _platform = platform,
        _settings = settings {
    _instance = this;
  }

  /// 全局单例：`main.dart` 在 runApp 前创建，设置页/快捷键/托盘直接取用。
  ///
  /// 未创建时返回一个「无能力」占位实例，避免调用点判空
  /// （设置页据此隐藏相关项）。
  static DesktopLyricsController? _instance;

  static DesktopLyricsController get instance =>
      _instance ??= DesktopLyricsController(platform: const LyricsPlatformStub());

  final DesktopLyricsPlatform _platform;
  final AppSettings? _settings;

  PlayerProvider? _player;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<LyricsPlatformEvent>? _eventSub;

  /// 已下发的最后一帧（去重基准）。
  LyricsFrame? _lastFrame;

  /// 当前高亮行号（-1 = 首句之前，-2 = 无时间轴/空态）。
  int _lastIndex = -2;

  /// 已回填的曲目键，用于切歌时清零进度去重。
  String? _lastSongKey;

  bool _enabled = false;
  bool _visible = true;
  bool _locked = false;

  LyricsStyle _style = const LyricsStyle();

  /// 节流：最小下发间隔（约 30fps）。
  static const Duration _minInterval = Duration(milliseconds: 33);

  DateTime _lastPush = DateTime.fromMillisecondsSinceEpoch(0);

  bool _disposed = false;

  bool get isSupported => _platform.isSupported;
  bool get supportsHighlightSetting => _platform.supportsHighlightSetting;
  bool get enabled => _enabled;
  bool get visible => _visible;
  bool get locked => _locked;
  LyricsStyle get style => _style;

  /// 恢复持久化状态。应在 [attach] 之前或之后调用均可。
  Future<void> restore() async {
    final s = _settings;
    if (s == null) return;
    _enabled = s.desktopLyricsEnabled;
    _visible = s.desktopLyricsVisible;
    _locked = s.desktopLyricsLocked;
    _style = s.desktopLyricsStyle;
    await _applyConfig();
    notifyListeners();
  }

  /// 绑定播放器：订阅位置流并在设置变化时重推。
  void attach(PlayerProvider player) {
    _player = player;
    _posSub?.cancel();
    _lastIndex = -2;
    _lastFrame = null;
    _lastSongKey = null;
    _posSub = player.lyricPositionStream.listen(
      _onPosition,
      onError: (Object e) => debugPrint('[desktop-lyrics] 位置流错误: $e'),
    );
    unawaited(_push());
  }

  /// 高亮模式（来自设置，随时可变）。
  DesktopLyricHighlight get highlight =>
      _settings?.desktopLyricHighlight ?? DesktopLyricHighlight.line;

  /// 高亮模式对应的原生编号（0=整行，1=伪逐字）。
  int get _highlightModeInt =>
      highlight == DesktopLyricHighlight.karaoke ? 1 : 0;

  /// 进度合并阈值：随高亮模式变化。
  double get _progressEpsilon =>
      highlight == DesktopLyricHighlight.karaoke ? 0.005 : 0.05;

  void _onPosition(Duration pos) {
    if (_disposed) return;
    final player = _player;
    if (player == null) return;

    final lines = player.lyricLines;
    final song = player.current;
    final songKey = song?.uid;

    // 切歌：立刻下发（不留上一首的残帧）。
    if (songKey != _lastSongKey) {
      _lastSongKey = songKey;
      _lastIndex = -2;
      _lastFrame = null;
      unawaited(_push(pos: pos));
      return;
    }

    if (lines.isEmpty) {
      // 空态/纯文本：只在状态变化时下发（无进度可跟）。
      if (_lastIndex != -2 || _lastFrame == null) {
        _lastIndex = -2;
        unawaited(_push(pos: pos));
      }
      return;
    }

    final idx = lyricIndexAt(lines, pos);
    if (idx != _lastIndex) {
      // 换行：立即下发（用户可感知）。
      _lastIndex = idx;
      unawaited(_push(pos: pos));
      return;
    }
    // 同一行内：按节流窗口 + 进度阈值合并。
    if (DateTime.now().difference(_lastPush) < _minInterval) return;
    unawaited(_push(pos: pos, progressOnly: true));
  }

  /// 计算并下发一帧。
  ///
  /// [progressOnly] 为 true 时，若内容与上一帧相同（按当前阈值）则跳过。
  Future<void> _push({Duration? pos, bool progressOnly = false}) async {
    if (_disposed) return;
    final player = _player;
    if (player == null) return;
    if (!_enabled) return;

    final lines = player.lyricLines;
    final frame = _buildFrame(player, lines, pos ?? player.position);

    final last = _lastFrame;
    if (last != null && last.sameAs(frame, progressEpsilon: _progressEpsilon)) {
      return;
    }
    if (progressOnly &&
        last != null &&
        last.current == frame.current &&
        last.next == frame.next &&
        last.playing == frame.playing &&
        last.highlight == frame.highlight &&
        (last.lineProgress - frame.lineProgress).abs() < _progressEpsilon) {
      return;
    }

    _lastFrame = frame;
    _lastPush = DateTime.now();
    try {
      await _platform.renderFrame(frame);
    } catch (e) {
      debugPrint('[desktop-lyrics] 下发帧失败（忽略）: $e');
    }
  }

  /// 纯函数：由播放器状态算出帧。单独抽出来便于单测。
  @visibleForTesting
  LyricsFrame buildFrameFor({
    required List<LyricLine> lines,
    required String? plain,
    required Duration pos,
    required bool playing,
    required String fallbackTitle,
  }) {
    if (lines.isEmpty) {
      final text = plain?.trim();
      return LyricsFrame(
        current: (text == null || text.isEmpty) ? fallbackTitle : text,
        lineProgress: 0,
        playing: playing,
        highlight: highlight,
      );
    }
    final idx = lyricIndexAt(lines, pos);
    if (idx < 0) {
      // 首句之前：显示第一句作为「即将唱」，进度 0。
      final first = lines.first;
      return LyricsFrame(
        current: first.text,
        translation: first.translation,
        next: lines.length > 1 ? lines[1].text : null,
        nextTranslation: lines.length > 1 ? lines[1].translation : null,
        lineProgress: 0,
        playing: playing,
        highlight: highlight,
      );
    }
    final cur = lines[idx];
    final hasNext = idx + 1 < lines.length;
    final next = hasNext ? lines[idx + 1] : null;
    return LyricsFrame(
      current: cur.text,
      translation: cur.translation,
      next: next?.text,
      nextTranslation: next?.translation,
      lineProgress: _progressOf(cur, next, pos),
      playing: playing,
      highlight: highlight,
    );
  }

  /// 行内进度：本行起点 → 下一行起点之间归一化。末行/无下一行视为 1.0。
  static double _progressOf(LyricLine cur, LyricLine? next, Duration pos) {
    if (next == null) return 1.0;
    final span = next.time.inMilliseconds - cur.time.inMilliseconds;
    if (span <= 0) return 1.0;
    final elapsed = pos.inMilliseconds - cur.time.inMilliseconds;
    final p = elapsed / span;
    return p.clamp(0.0, 1.0);
  }

  LyricsFrame _buildFrame(PlayerProvider player, List<LyricLine> lines, Duration pos) {
    final song = player.current;
    final title = song == null
        ? ''
        : [player.displayTitle(song), song.artist]
            .where((e) => e != null && e.trim().isNotEmpty)
            .join(' - ');
    final frame = buildFrameFor(
      lines: lines,
      plain: player.plainLyrics,
      pos: pos,
      playing: player.playing,
      fallbackTitle: title,
    );
    // 简繁转换与播放页歌词口径一致（lyrics_view 每处都套 zhDisplay）。
    // 存储侧永远是原文，只在展示时转换；不做这一步悬浮层会与播放页不一致。
    return frame.copyWith(
      current: zhDisplay(frame.current),
      translation:
          frame.translation == null ? null : zhDisplay(frame.translation!),
      next: frame.next == null ? null : zhDisplay(frame.next!),
    );
  }

  /// 用户开关桌面歌词。
  Future<void> setEnabled(bool value) async {
    if (value == _enabled) return;
    _enabled = value;
    _settings?.desktopLyricsEnabled = value;
    if (value) {
      _lastFrame = null;
      _lastIndex = -2;
      await _push();
    }
    await _applyConfig();
    notifyListeners();
  }

  /// 切换高亮模式后调用：立即重推一帧，让原生层换渲染分支。
  ///
  /// 数据无需重算（帧里带模式），只是把当前帧再送一次。
  Future<void> refreshFrame() async {
    if (!_enabled) return;
    // 高亮模式变了：先重发配置（原生层据此换分支），再重推当前帧。
    await _applyConfig();
    _lastFrame = null;
    await _push();
  }

  Future<void> setVisible(bool value) async {
    if (value == _visible) return;
    _visible = value;
    _settings?.desktopLyricsVisible = value;
    await _applyConfig();
    notifyListeners();
  }

  Future<void> setLocked(bool value) async {
    if (value == _locked) return;
    _locked = value;
    _settings?.desktopLyricsLocked = value;
    await _applyConfig();
    notifyListeners();
  }

  Future<void> applyStyle(LyricsStyle style) async {
    _style = style;
    _settings?.desktopLyricsStyle = style;
    await _applyConfig();
    notifyListeners();
  }

  /// 请求悬浮权限（Android 需要；其余端直接 true）。
  Future<bool> ensurePermission() => _platform.requestPermission();

  /// 原生字体的缓存（路径 + 文件内真实家族名）。
  ///
  /// `nativeFontSource()` 要读字体文件+解析 name 表，不能每次 apply 都做；
  /// 缓存到设置变化时再失效（见 [refreshFont]）。
  ({String path, String family})? _nativeFont;
  bool _nativeFontLoaded = false;

  /// 读取并缓存原生字体信息。自定义字体变更后调用一次。
  Future<void> refreshFont() async {
    _nativeFontLoaded = true;
    _nativeFont = await _fontSourceReader?.call();
    await _applyConfig();
  }

  /// 注入字体解析（由 main.dart 提供，避免平台层依赖 CustomFontService）。
  Future<({String path, String family})?> Function()? _fontSourceReader;

  set fontSourceReader(
      Future<({String path, String family})?> Function()? reader) {
    _fontSourceReader = reader;
    _nativeFontLoaded = false;
  }

  Future<void> _applyConfig() async {
    // 首次下发前先解析一次字体（懒加载，避免构造期做文件 IO）。
    if (!_nativeFontLoaded && _fontSourceReader != null) {
      _nativeFontLoaded = true;
      _nativeFont = await _fontSourceReader!();
    }
    // 高亮模式属于渲染配置，随样式一起下发（切换后原生层才能换渲染分支）。
    // 工具栏按钮/隐藏时长有独立设置键（设置页可单独改），读取时以键为准。
    final s = _settings;
    final effectiveStyle = _style.copyWith(
      highlightMode: _highlightModeInt,
      toolbarActions: s?.desktopLyricsToolbarActions ?? _style.toolbarActions,
      toolbarAutoHideSec:
          s?.desktopLyricsToolbarAutoHideSec ?? _style.toolbarAutoHideSec,
      // 字体：原生自绘层不继承 Flutter 主题。没自定义字体时传 null 回退
      // 系统默认；有自定义字体则连同文件路径下发（家族名是 FontLoader 的
      // 虚拟名，原生认不出，必须让它自己按路径加载）。
      fontFamily: _nativeFont?.family ?? _style.fontFamily,
      fontFilePath: _nativeFont?.path ?? _style.fontFilePath,
    );
    try {
      await _platform.apply(
        enabled: _enabled,
        visible: _visible,
        locked: _locked,
        style: effectiveStyle,
      );
    } catch (e) {
      debugPrint('[desktop-lyrics] 应用配置失败（忽略）: $e');
    }
  }

  /// 订阅平台事件（位置回传、系统侧开关变化、工具栏点击）。
  ///
  /// 在 [attach] 之后调用一次即可。位置回传落库为设备本地设置，
  /// 系统侧可见性变化同步回应用内 UI，工具栏动作转发给播放器/设置。
  void listenPlatformEvents() {
    _eventSub = _platform.events.listen((e) {
      if (e.x != null && e.y != null) {
        _settings?.desktopLyricsBounds =
            '${e.x},${e.y},${e.width ?? 0}';
      }
      if (e.visible != null && e.visible != _visible) {
        _visible = e.visible!;
        _settings?.desktopLyricsVisible = _visible;
        notifyListeners();
      }
      if (e.locked != null && e.locked != _locked) {
        _locked = e.locked!;
        _settings?.desktopLyricsLocked = _locked;
        notifyListeners();
      }
      final action = e.action;
      if (action != null) handleToolbarAction(action);
    });
  }

  /// 打开「歌词设置」的回调（由 main.dart 注入，避免平台层依赖导航/托盘）。
  Future<void> Function()? settingsOpener;

  /// 执行悬浮层工具栏上的动作。
  ///
  /// 原生层只回传「点了哪个」，业务全部在这里收口：
  /// 播控转发给 [PlayerProvider]，开关/锁定走本控制器，设置交给注入的回调。
  ///
  /// 任何一步失败都只记日志——歌词层的误操作不该影响播放。
  Future<void> handleToolbarAction(LyricsToolbarAction action) async {
    final player = _player;
    try {
      switch (action) {
        case LyricsToolbarAction.playPause:
          await player?.toggle();
        case LyricsToolbarAction.previous:
          await player?.prev();
        case LyricsToolbarAction.next:
          await player?.next();
        case LyricsToolbarAction.favorite:
          final s = player?.current;
          final fav = favoriteToggler;
          if (s != null && fav != null) await fav(s);
        case LyricsToolbarAction.settings:
          final open = settingsOpener;
          if (open != null) await open();
        case LyricsToolbarAction.close:
          await setEnabled(false);
        case LyricsToolbarAction.lock:
          await setLocked(true);
      }
    } catch (e) {
      debugPrint('[desktop-lyrics] 工具栏动作 ${action.id} 失败（忽略）: $e');
    }
  }

  /// 收藏切换回调（由 main.dart 注入 `direct.setFavorite` 的包装）。
  ///
  /// 平台层不能直接依赖 `DirectSourceManager`（那会把业务层拖进平台层），
  /// 所以用回调注入。
  Future<void> Function(Song song)? favoriteToggler;

  @override
  void dispose() {
    _disposed = true;
    _posSub?.cancel();
    _eventSub?.cancel();
    unawaited(_platform.dispose());
    super.dispose();
  }
}
