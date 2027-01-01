import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show Color;

import '../../data/local/app_settings.dart';
import '../../models/song.dart';
import '../../providers/player_provider.dart';
import '../../utils/lrc_parser.dart';
import '../../utils/song_key.dart';
import '../../utils/zh_variant.dart';
import 'lyrics_frame.dart';
import 'lyrics_platform.dart';
import 'lyrics_platform_stub.dart';
import 'lyrics_trace.dart';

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
/// - **阈值随高亮模式变化**：逐字要看进度做像素级填充（有字级时间轴时
///   1/8 字，无则 0.005 行进度），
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

  static DesktopLyricsController get instance => _instance ??=
      DesktopLyricsController(platform: const LyricsPlatformStub());

  final DesktopLyricsPlatform _platform;
  final AppSettings? _settings;

  PlayerProvider? _player;
  StreamSubscription<Duration>? _posSub;

  StreamSubscription<LyricsPlatformEvent>? _eventSub;

  /// 已下发的最后一帧（去重基准）。
  LyricsFrame? _lastFrame;

  /// 悬浮层当前句是否溢出需要横向滚动（由平台事件更新）。
  ///
  /// 为 true 时即使整行高亮模式也要按进度推帧，否则本地 Ticker 没有
  /// 新的目标进度可以校准。
  bool _scrollProgressActive = false;

  /// 最近一次见过的歌词列表（对象身份变化即视为歌词变了）。
  List<LyricLine>? _lastLines;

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

  LyricsCapabilities get capabilities => _platform.capabilities;
  bool get isSupported => _platform.isSupported;
  bool get supportsHighlightSetting => capabilities.highlightSelection;

  /// 桌面歌词是否由本应用自绘（决定样式类设置与锁定开关是否可用）。
  bool get isSelfDrawn => capabilities.selfDrawn;

  /// 是否支持多栏排版（「显示下一句」「当前句位置」）。
  bool get supportsMultiColumn => capabilities.multiColumn;

  /// 平台能力探测晚到（如鸿蒙 `isDesktopLyricSupported` 异步返回）后通知界面。
  void notifyPlatformCapabilityChanged() {
    if (!_disposed) notifyListeners();
  }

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
    await _restoreSavedPosition();
    await _applyConfig();
    notifyListeners();
  }

  /// 冷启动时把上次拖动的窗口位置交给原生；必须在首次 apply/show 之前，
  /// 否则原生会先按默认位置显示，再跳一次。
  Future<void> _restoreSavedPosition() async {
    final platform = _platform;
    if (platform is! DesktopLyricsPositioning &&
        platform is! DesktopLyricsInitialPositioning) {
      return;
    }
    final raw = _settings?.desktopLyricsBounds ?? '';
    if (raw.isEmpty) return;
    final parts = raw.split(',');
    if (parts.length < 2) return;
    final x = double.tryParse(parts[0]);
    final y = double.tryParse(parts[1]);
    if (x == null || y == null || !x.isFinite || !y.isFinite) return;
    try {
      if (platform is DesktopLyricsPositioning) {
        await (platform as DesktopLyricsPositioning).setPosition(x, y);
      } else {
        await (platform as DesktopLyricsInitialPositioning)
            .setInitialPosition(x, y);
      }
    } catch (e) {
      debugPrint('[desktop-lyrics] 恢复窗口位置失败（忽略）: $e');
    }
  }

  /// 绑定播放器：订阅位置流并在设置变化时重推。
  void attach(PlayerProvider player) {
    _player = player;
    _posSub?.cancel();
    // 播放器状态也要听：**暂停后位置流会停发**，仅靠帧推送无法得知
    // 「刚刚暂停」，那样「暂停时隐藏」永远不触发。
    _player?.removeListener(_onPlayerChanged);
    player.addListener(_onPlayerChanged);
    _lastIndex = -2;
    _lastFrame = null;
    _lastSongKey = null;
    _lastPlaying = null;
    _scrollProgressActive = false;
    _posSub = player.lyricPositionStream.listen(
      _onPosition,
      onError: (Object e) => debugPrint('[desktop-lyrics] 位置流错误: $e'),
    );
    unawaited(_push());
  }

  /// 上帧的播放态（用于识别「暂停/继续」这个边沿）。
  bool? _lastPlaying;

  /// 播放器状态变化：只在播放态真的翻转时处理。
  ///
  /// 位置流在暂停期间不产生事件，所以这是唯一能及时感知暂停的信号。
  void _onPlayerChanged() {
    if (_disposed) return;
    final player = _player;
    if (player == null) return;
    // 歌词数据换了（重新加载/平移）：即使暂停也要按当前位置重推一帧。
    final lines = player.lyricLines;
    if (!identical(lines, _lastLines)) {
      _lastLines = lines;
      _lastFrame = null;
      unawaited(_push(pos: player.lastLyricPosition));
    }
    final playing = player.playing;
    if (playing == _lastPlaying) return;
    _lastPlaying = playing;
    if (!_enabled) return;
    // 必须先下发可见性、再推帧：反过来会让平台在窗口仍隐藏时收到帧
    // （桌面端 renderFrame 隐含 show 语义，顺序错了会出现「先显示旧帧
    // 再更新」的闪动）。
    unawaited(_handlePlaybackEdge(playing));
  }

  Future<void> _handlePlaybackEdge(bool playing) async {
    final traceStart = LyricsTrace.enabled ? LyricsTrace.nowUs() : 0;
    try {
      await _handlePlaybackEdgeInner(playing);
    } finally {
      if (LyricsTrace.enabled) {
        LyricsTrace.elapsed('playback_edge', traceStart, fields: {
          'playing': playing,
          'hide_when_paused': hideWhenPaused,
        });
      }
    }
  }

  Future<void> _handlePlaybackEdgeInner(bool playing) async {
    if (!playing) {
      // 暂停且「暂停时隐藏」生效：只需应用可见性，窗口已收起，不必再画。
      if (hideWhenPaused) {
        await _applyConfig();
        return;
      }
      // 窗口仍可见：补一帧，让播放/暂停图标立即切换。
      // （暂停后位置流停发，没有这一帧图标会一直停在旧状态。）
      if (_disposed || !_effectiveVisible) return;
      _lastFrame = null;
      await _push();
      return;
    }
    // 恢复播放：若窗口因「暂停时隐藏」被收起，需要 apply 才能重新 show。
    if (hideWhenPaused) await _applyConfig();
    if (_disposed) return;
    _lastFrame = null;
    await _push();
  }

  /// 暂停时是否隐藏（来自设置，随时可变）。
  ///
  /// `hideWhenPausedOverride` 仅用于测试注入；生产读设置（默认开）。
  bool get hideWhenPaused =>
      hideWhenPausedOverride ?? _settings?.desktopLyricsHideWhenPaused ?? true;

  /// 测试用：强制覆盖「暂停时隐藏」开关。
  @visibleForTesting
  bool? hideWhenPausedOverride;

  /// 高亮模式（来自设置，随时可变）。
  DesktopLyricHighlight get highlight =>
      _settings?.desktopLyricHighlight ?? DesktopLyricHighlight.line;

  /// 高亮模式对应的原生编号（0=整行，1=逐字）。
  int get _highlightModeInt =>
      highlight == DesktopLyricHighlight.karaoke ? 1 : 0;

  /// 上一帧与本帧相比，是否需要重绘。
  ///
  /// **整行高亮下进度不参与比较**：绘制器只在逐字模式按进度裁剪文字，
  /// 整行模式下进度改到画面上一像素都不会变。若仍按进度判重，
  /// 播放时会每跨 0.05 触发一次全量光栅化 + 几 MB 通道传输，CPU 持续拉满。
  ///
  /// 逐字时阈值按**字素**给（1/8 字）：与播放页 `_progressEpsilon` 同口径。
  /// 字级进度单位是「第几个字」，0.005 会让每个字都触发 200 次重绘。
  ///
  /// 单独抽成静态纯函数，便于单测锁住这条策略。
  @visibleForTesting
  static bool needsRepaint(
    LyricsFrame last,
    LyricsFrame next, {
    required bool karaoke,
    bool scrollActive = false,
  }) {
    // 超长句正在滚动：整行高亮也要跟进度，且滚动看的是 lineProgress，
    // 不能按逐字模式拿 charProgress 的 1/8 字阈值来去重。
    if (scrollActive && !karaoke) {
      return !last.sameAs(
            next,
            ignoreProgress: false,
            progressEpsilon: 0.005,
          ) ||
          (last.lineProgress - next.lineProgress).abs() >= 0.005;
    }
    final epsilon = next.perChar ? 0.125 : 0.005;
    return !last.sameAs(
      next,
      ignoreProgress: !karaoke,
      progressEpsilon: epsilon,
    );
  }

  /// 「自动交替」档的状态：上一句的文本 + 它当时的侧位。
  ///
  /// 原生层拿不到句子边界，所以翻转必须在这里做，再把结果放进帧里。
  String? _autoLastLine;
  bool _autoCurrentOnLeft = true;

  /// 本帧当前句应落在哪侧。`left`/`right` 固定，`auto` 每换一句翻转。
  bool _resolveCurrentOnLeft(String current) {
    switch (_settings?.desktopLyricsStyle.currentSide ?? _style.currentSide) {
      case LyricsCurrentSide.right:
        return false;
      case LyricsCurrentSide.auto:
        // 首句不翻转（保持左侧），之后每换一句才换边。否则刚开桌面歌词
        // 第一句就跳到右边，像是位置设置错了。
        if (_autoLastLine == null) {
          _autoLastLine = current;
          return _autoCurrentOnLeft;
        }
        if (current != _autoLastLine) {
          _autoLastLine = current;
          _autoCurrentOnLeft = !_autoCurrentOnLeft;
        }
        return _autoCurrentOnLeft;
      default:
        return true;
    }
  }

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
    unawaited(_push(pos: pos));
  }

  /// 单飞/合并的帧推送入口。
  ///
  /// 播放中位置流约每 16ms 触发一次（控制器按 33ms 节流）；若每次都独立跑完整的
  /// `renderFrame → 光栅化 → 通道传输`，平台线程会堆积大量在途请求，
  /// 工具栏点击只能排在后面（表现为「点了要等一会儿」）。
  /// 这里保证同一时刻只有一条推送链在跑，期间的新请求只保留最新参数。
  bool _pushInFlight = false;
  bool _hasPendingPush = false;
  Duration? _pendingPushPos;

  Future<void> _push({Duration? pos}) async {
    if (_pushInFlight) {
      _pendingPushPos = pos;
      _hasPendingPush = true;
      return;
    }
    _pushInFlight = true;
    try {
      await _pushNow(pos: pos);
    } finally {
      _pushInFlight = false;
      if (_hasPendingPush && !_disposed) {
        _hasPendingPush = false;
        final next = _pendingPushPos;
        _pendingPushPos = null;
        unawaited(_push(pos: next));
      }
    }
  }

  /// 计算并下发一帧。
  Future<void> _pushNow({Duration? pos}) async {
    if (_disposed) return;
    final player = _player;
    if (player == null) return;
    if (!_enabled) return;
    // 「暂停时隐藏」生效期间不推帧：渲染层收到帧会重新显示窗口
    // （`renderFrame` 走 show 语义），暂停时应该保持隐藏。
    if (!_effectiveVisible) return;

    await _pushNowInner(pos, () {});
  }

  Future<void> _pushNowInner(
      Duration? pos, void Function() markSubmitted) async {
    final player = _player!;
    final lines = player.lyricLines;
    final frame = _buildFrame(player, lines, pos ?? player.position);

    // 整行高亮模式下**进度不影响画面**（绘制器只在逐字时按进度裁剪），
    // 所以判重时完全不看进度：否则播放时每跨 0.05 就触发一次全量光栅化 +
    // 几 MB 通道传输，CPU 会持续被吃满。
    //
    // 逐字模式仍然要跟进度（有字级时间轴时按 1/8 字，无则每 0.005 行进度）。
    // `progressOnly` 不需要额外判断：needsRepaint 已是同口径的严格版本。
    final karaoke = highlight == DesktopLyricHighlight.karaoke;
    final last = _lastFrame;
    if (last != null &&
        !needsRepaint(
          last,
          frame,
          karaoke: karaoke,
          scrollActive: _scrollProgressActive,
        )) {
      return;
    }

    _lastFrame = frame;
    _lastPush = DateTime.now();
    markSubmitted();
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
        // 有字级时间轴就标上：显示原文（不套简繁转换），但一个字都不算唱过。
        perChar: first.hasTokens,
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
      charProgress: _charProgressOf(cur, next, pos),
      perChar: cur.hasTokens,
      playing: playing,
      highlight: highlight,
    );
  }

  /// 字级进度（单位：字素簇）。无 tokens 时返回 0，由 [lineProgress] 兜底。
  ///
  /// 直接复用 `lrc_parser` 里播放页同款的 `sungCharProgress`，保证两端
  /// 逐字效果一致（包括末字用下一行起点收尾的处理）。
  static double _charProgressOf(LyricLine cur, LyricLine? next, Duration pos) {
    if (!cur.hasTokens) return 0;
    return sungCharProgress(cur.tokens, pos, lineEnd: next?.time);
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

  LyricsFrame _buildFrame(
      PlayerProvider player, List<LyricLine> lines, Duration pos) {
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
    //
    // **逐字时不能转**：`tokens` 的字符索引按原文计算，转换后字数可能变，
    // 索引就全错位了。播放页同样是在 perChar 分支里直接传原文
    // （见 lyrics_view.dart 的 `text: perChar ? line.text : zhDisplay(...)`）。
    final converted = frame.copyWith(
      current: frame.perChar ? frame.current : zhDisplay(frame.current),
      translation:
          frame.translation == null ? null : zhDisplay(frame.translation!),
      next: frame.next == null ? null : zhDisplay(frame.next!),
      nextTranslation: frame.nextTranslation == null
          ? null
          : zhDisplay(frame.nextTranslation!),
    );
    // 「自动交替」必须在这里定侧：原生层拿不到句子边界，只能照帧里的值画。
    // 不注入的话 Windows/Linux 会把 auto 当成「永远在左」。
    return converted.copyWith(
      currentOnLeft: _resolveCurrentOnLeft(converted.current),
    );
  }

  /// 用户开关桌面歌词。
  Future<void> setEnabled(bool value) async {
    if (value == _enabled) {
      // 已启用但可见意图为 false（系统侧隐藏/旧版回声残留）时，用户再次
      // 主动开启仍要恢复可见，不能因总开关未变直接返回。
      if (value && !_visible) {
        _visible = true;
        _settings?.desktopLyricsVisible = true;
        _lastFrame = null;
        _lastIndex = -2;
        await _push();
        await _applyConfig();
        notifyListeners();
      }
      return;
    }
    _enabled = value;
    _settings?.desktopLyricsEnabled = value;
    if (value) {
      // 用户主动开启总是把可见意图恢复为 true：设备上可能残留被旧版回声
      // 逻辑写成 false 的 desktopLyricsVisible，不能让它继续挡住悬浮窗。
      _visible = true;
      _settings?.desktopLyricsVisible = true;
      _lastFrame = null;
      _lastIndex = -2;
      await _push();
    } else {
      _scrollProgressActive = false;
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

  /// 应用新样式并**立即重绘**。
  ///
  /// 只发配置是不够的：桌面端的画面由 [DesktopLyricsPlatform.renderFrame]
  /// 驱动（Dart 出图 → 原生贴图），不重推帧的话样式改了画面不动
  /// （曾表现为「字重/颜色改了没反应」）。
  Future<void> applyStyle(LyricsStyle style) async {
    _style = style;
    _settings?.desktopLyricsStyle = style;
    await _applyConfig();
    if (_enabled) {
      _lastFrame = null;
      await _push();
    }
    notifyListeners();
  }

  /// 请求悬浮权限（Android 需要；其余端直接 true）。
  Future<bool> ensurePermission() => _platform.requestPermission();

  /// 全局界面字体家族名（Flutter 侧名字）。
  ///
  /// 方案 B 后歌词由 Dart 绘制，所以直接用 `FontLoader` 注册的家族名即可
  /// ——不再需要「文件路径 + 文件内真实家族名」那条给原生用的链路。
  /// 由 main.dart 注入（平台层不直接依赖 CustomFontService）。
  String? Function()? fontFamilyReader;

  /// 字体变更后调用：把新字体重推给平台（桌面会整帧重绘）。
  Future<void> refreshFont() async {
    await _applyConfig();
    _lastFrame = null;
    await _push();
  }

  /// 当前生效的绘制字体家族名（null = Flutter 默认字体）。
  String? get _renderFontFamily => fontFamilyReader?.call();

  /// 全局强调色来源（用于「未手动设置颜色时跟随强调色」）。
  ///
  /// 由 main.dart 注入（平台层不依赖 ThemeProvider）。
  Color? Function()? accentReader;

  /// 把「跟随强调色」的默认色代入样式。
  LyricsStyle _withResolvedColors(LyricsStyle style) {
    final accent = accentReader?.call();
    return accent == null ? style : style.resolveColors(accent);
  }

  /// 全局强调色变化：只有「未手动指定颜色」的项会跟着变，需要重绘。
  ///
  /// 由 main.dart 挂到 ThemeProvider 上。
  void onAccentChanged() {
    if (!_enabled) return;
    unawaited(applyStyle(_style));
  }

  /// 实际下发给平台的样式：合并独立设置键、字体、强调色。
  ///
  /// 设置页可以把工具栏按钮/隐藏时长存进独立键（无需重写整个 JSON），
  /// 读取时以独立键为准。
  LyricsStyle _resolvedStyle() {
    final s = _settings;
    return _withResolvedColors(_style.copyWith(
      highlightMode: _highlightModeInt,
      toolbarActions: s?.desktopLyricsToolbarActions ?? _style.toolbarActions,
      toolbarAutoHideSec:
          s?.desktopLyricsToolbarAutoHideSec ?? _style.toolbarAutoHideSec,
      // 字体：桌面端不再交给原生解析，Dart 绘制直接用 Flutter 家族名；
      // 这里同步到 style 上是为了让桌面平台层取到同一个值。
      fontFamily: _renderFontFamily,
      // 单栏平台（Android）强制隐藏下一句：只是渲染期的覆盖，**不写回
      // 设置**——该值随多设备同步，写回会污染桌面端的偏好。
      showNextLine: capabilities.multiColumn ? _style.showNextLine : false,
    ));
  }

  /// 实际可见性：用户手动隐藏 或 「暂停时隐藏」生效，都算不可见。
  ///
  /// 两者语义不同，必须分开保存：暂停隐藏是临时状态，恢复播放后要自动
  /// 恢复，不能污染用户手动设的 [visible]。
  bool get _pausedHidden => hideWhenPaused && !(_player?.playing ?? false);

  bool get _effectiveVisible => _visible && !_pausedHidden;

  /// 配置下发串行链。
  ///
  /// 连点锁定/快速切换时，多次 apply 并发会把「锁定→解锁」的中间状态
  /// 乱序写进原生，最后可能留下与当前状态不符的按钮命中矩形（表现为
  /// 图标显示正常但点击无反应）。这里把 apply 串成一条队列，后一次
  /// 一定基于最新状态执行。
  Future<void> _applyChain = Future<void>.value();

  Future<void> _applyConfig() {
    final next = _applyChain.then((_) => _applyConfigNow());
    // apply 内部已吞异常；这里再做一层兜底，避免一次异常卡死后续队列。
    _applyChain = next.then<void>((_) {}, onError: (_, __) {});
    return next;
  }

  Future<void> _applyConfigNow() async {
    final startUs = LyricsTrace.enabled ? LyricsTrace.nowUs() : 0;
    try {
      await _platform.apply(
        enabled: _enabled,
        visible: _effectiveVisible,
        locked: _locked,
        style: _resolvedStyle(),
        // 用户意图层面的可见性：平台据此区分「彻底关掉」与「临时隐藏」。
        paused: _pausedHidden,
      );
    } catch (e) {
      debugPrint('[desktop-lyrics] 应用配置失败（忽略）: $e');
    } finally {
      if (LyricsTrace.enabled) {
        LyricsTrace.elapsed('apply_config', startUs, fields: {
          'enabled': _enabled,
          'visible': _effectiveVisible,
          'locked': _locked,
        });
      }
    }
  }

  /// 订阅平台事件（位置回传、系统侧开关变化、工具栏点击）。
  ///
  /// 在 [attach] 之后调用一次即可。位置回传落库为设备本地设置，
  /// 系统侧可见性变化同步回应用内 UI，工具栏动作转发给播放器/设置。
  void listenPlatformEvents() {
    _eventSub = _platform.events.listen((e) {
      if (e.resetPosition) {
        _settings?.desktopLyricsBounds = '';
      }
      if (e.x != null && e.y != null) {
        _settings?.desktopLyricsBounds = '${e.x},${e.y},${e.width ?? 0}';
      }
      if (e.scrollActive != null) {
        _scrollProgressActive = e.scrollActive!;
      }
      if (e.visible != null && e.visible != _visible) {
        final next = e.visible!;
        // 鸿蒙系统可见性回调（系统侧用户操作）：只把「已启用、播放中、
        // 此前确实可见」时收到的 false 当作用户隐藏；暂停隐藏/未启用/
        // 未绑定播放器期间的 false 是临时态或回声，不能污染持久化意图。
        final accept = next ||
            (_enabled && _player != null && !_pausedHidden && _visible);
        if (accept) {
          _visible = next;
          _settings?.desktopLyricsVisible = _visible;
          notifyListeners();
        }
      }
      if (e.locked != null && e.locked != _locked) {
        _locked = e.locked!;
        _settings?.desktopLyricsLocked = _locked;
        notifyListeners();
      }
      final action = e.action;
      if (action != null) {
        LyricsTrace.event('action_dispatch', fields: {
          'action': action.id,
          'native_us': e.nativeUs,
          'lag_us':
              e.nativeUs == null ? null : LyricsTrace.nowUs() - e.nativeUs!,
        });
        handleToolbarAction(action);
      }
    });
  }

  /// 打开「歌词设置」的回调（由 main.dart 注入，避免平台层依赖导航/托盘）。
  Future<void> Function()? settingsOpener;

  /// 整体平移当前歌词时间轴的回调（由 main.dart 注入）。
  ///
  /// 平台层不直接依赖 `DirectSourceManager`：平移要读写歌词缓存并登记
  /// 切歌写回，只能由业务层执行。delta 为正推迟、为负提前。
  Future<bool> Function(Duration delta)? lyricsShifter;

  /// 平移串行链：连点「提前/推迟」时逐次基于上一次结果执行，避免并发读
  /// 同一份旧文本导致漏加/覆盖。
  Future<void> _lyricShiftChain = Future<void>.value();

  /// 当前单次调整步长（设置 → 歌曲 → 元数据）。
  Duration get _lyricShiftStep => Duration(
      milliseconds:
          _settings?.lyricShiftStepMs ?? AppSettings.defaultLyricShiftStepMs);

  void _queueLyricShift(Duration delta) {
    final shifter = lyricsShifter;
    if (shifter == null) return;
    _lyricShiftChain = _lyricShiftChain.then((_) async {
      try {
        await shifter(delta);
      } catch (e) {
        debugPrint('[desktop-lyrics] 歌词时间轴平移失败（忽略）: $e');
      }
    });
  }

  /// 执行悬浮层工具栏上的动作。
  ///
  /// 原生层只回传「点了哪个」，业务全部在这里收口：
  /// 播控转发给 [PlayerProvider]，开关/锁定走本控制器，设置交给注入的回调。
  ///
  /// 任何一步失败都只记日志——歌词层的误操作不该影响播放。
  Future<void> handleToolbarAction(LyricsToolbarAction action) async {
    debugPrint('[desktop-lyrics] 执行工具栏动作: ${action.id}');
    final player = _player;
    final startUs = LyricsTrace.enabled ? LyricsTrace.nowUs() : 0;
    var failed = false;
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
          // 锁按钮是**切换**语义：未锁 → 锁定，已锁 → 解锁。
          // 已锁时工具栏仍显示在桌面端（穿透只收窄到工具栏以外），
          // 所以这个分支必须在锁定态也能被点到。
          await setLocked(!_locked);
        // 按钮是 <<（快退）/ >>（快进）：快进要让歌词往前赶，即时间变小；
        // 快退让它延后。id 名沿用历史命名（advance/delay），以 id 为准。
        case LyricsToolbarAction.lyricAdvance:
          _queueLyricShift(_lyricShiftStep);
        case LyricsToolbarAction.lyricDelay:
          _queueLyricShift(-_lyricShiftStep);
        case LyricsToolbarAction.position:
          await _withPositioning((p) => p.togglePositionMenu());
        case LyricsToolbarAction.alignTop:
          await _withPositioning((p) => p.align(LyricsWindowAlign.top));
        case LyricsToolbarAction.alignBottom:
          await _withPositioning((p) => p.align(LyricsWindowAlign.bottom));
        case LyricsToolbarAction.alignLeft:
          await _withPositioning((p) => p.align(LyricsWindowAlign.left));
        case LyricsToolbarAction.alignRight:
          await _withPositioning((p) => p.align(LyricsWindowAlign.right));
        case LyricsToolbarAction.alignCenterX:
          await _withPositioning((p) => p.align(LyricsWindowAlign.centerX));
        case LyricsToolbarAction.alignCenterY:
          await _withPositioning((p) => p.align(LyricsWindowAlign.centerY));
      }
    } catch (e) {
      failed = true;
      debugPrint('[desktop-lyrics] 工具栏动作 ${action.id} 失败（忽略）: $e');
    } finally {
      if (LyricsTrace.enabled) {
        LyricsTrace.elapsed('action_done', startUs, fields: {
          'action': action.id,
          'failed': failed,
          'playing': player?.playing,
          'locked': _locked,
        });
      }
    }
  }

  Future<void> _withPositioning(
    Future<void> Function(DesktopLyricsPositioning) action,
  ) async {
    final platform = _platform;
    if (platform is! DesktopLyricsPositioning) return;
    await action(platform as DesktopLyricsPositioning);
  }

  /// 收藏切换回调（由 main.dart 注入 `direct.setFavorite` 的包装）。
  ///
  /// 平台层不能直接依赖 `DirectSourceManager`（那会把业务层拖进平台层），
  /// 所以用回调注入。
  Future<void> Function(Song song)? favoriteToggler;

  @override
  void dispose() {
    _disposed = true;
    _player?.removeListener(_onPlayerChanged);
    _posSub?.cancel();
    _eventSub?.cancel();
    unawaited(_platform.dispose());
    super.dispose();
  }
}
