import 'dart:async';

import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:provider/provider.dart';

import '../providers/direct_source_manager.dart';
import '../providers/player_provider.dart';
import '../services/haptics.dart';
import '../utils/lrc_parser.dart';
import '../utils/lyric_scale.dart';
import '../utils/zh_variant.dart';
import '../theme/app_spacing.dart';
import 'app_icons.dart';

/// 歌词视图的数据源：本机由 [PlayerProvider] 提供，遥控/齐播控制端
/// 由会话展示歌曲对应的歌词与时间线位置提供，二者共用同一套渲染/跟焦逻辑。
class LyricsViewSource {
  final List<LyricLine> lines;
  final String? plainLyrics;
  final List<String> header;
  final bool loading;
  final String? contentKey;
  final Duration Function() currentPosition;
  final void Function(Duration) onSeek;
  final bool hasTranslation;
  final bool hasRomaji;

  const LyricsViewSource({
    required this.lines,
    required this.plainLyrics,
    required this.header,
    required this.loading,
    required this.contentKey,
    required this.currentPosition,
    required this.onSeek,
    required this.hasTranslation,
    required this.hasRomaji,
  });

  factory LyricsViewSource.fromPlayer(PlayerProvider player) =>
      LyricsViewSource(
        lines: player.lyricLines,
        plainLyrics: player.plainLyrics,
        header: player.lyricHeader,
        loading: player.lyricsLoading,
        contentKey: '${player.current?.sourceKey}|${player.current?.sourceRef}',
        currentPosition: () => player.lastLyricPosition,
        onSeek: (d) {
          player.seek(d);
        },
        hasTranslation: player.lyricHasTranslation,
        hasRomaji: player.lyricHasRomaji,
      );
}

/// 歌词视图：LRC 时间轴同步滚动 + 当前行高亮（点击行跳转播放位置）；
/// 纯文本歌词居中滚动展示；无歌词时显示空态。
class LyricsView extends StatefulWidget {
  final PlayerProvider player;

  /// 可选的歌词数据源覆盖（遥控/齐播展示会话歌曲歌词时使用）；
  /// 为空时读取 [player] 的本机当前歌曲歌词与位置流。
  final LyricsViewSource? source;

  /// 字号/行距/内边距缩放：默认 1.0，供 4K 等大屏播放页按视口放大。
  final double scale;

  /// 高亮行在视口中的垂直对齐位（0~1，与列表上下留白一致）：
  /// 0.5 = 居中（横屏两页布局的内嵌歌词列）；小于 0.5 = 偏上
  /// （竖屏三页布局的整页歌词页，给下方未唱行留更多空间）。
  final double align;

  const LyricsView({
    super.key,
    required this.player,
    this.source,
    this.scale = 1.0,
    this.align = 0.47,
  });

  @override
  State<LyricsView> createState() => _LyricsViewState();
}

class _LyricsViewState extends State<LyricsView> {
  final ScrollController _scroll = ScrollController();
  final Map<int, GlobalKey> _keys = {};

  /// 歌词内容标识：变化时重建行 key（切歌/重新加载）。
  String? _contentKey;

  /// 译文/罗马音开关快照：变化时补一次跟焦复核（行高已变）。
  String? _subRowsKey;

  /// 当前高亮行（-1 = 尚无高亮行，如播放位置早于第一句歌词）。
  int _current = -1;

  /// 当前行已唱到的**字符进度**（可含小数：正在唱的那个字走了多少）。
  ///
  /// 位置流每秒数十次（真机实测手机 68 次/秒），不能每个事件都重建整表。
  /// 与 [_current] 同理：只有这个值变了才 setState。字内进度变化远小于
  /// 一个字的量级，用 [progressEpsilon] 过滤掉亚像素级抖动。
  double _sungProgress = 0;

  /// 字内进度的重绘阈值：约 1/8 个字。低于它视觉上看不出差别，却会因
  /// 位置流的高频推送导致整表频繁重建。
  static const double _progressEpsilon = 0.125;

  /// 本段内容的首次归位用瞬时跳转（进歌词页 / 切歌），之后换行才用动画，
  /// 避免从顶部一路滑到很后面。
  bool _firstAlign = true;

  /// 目标行还没被 ListView 构建出来时临时加宽 cacheExtent（见 [_followCurrent]）。
  bool _wideCache = false;

  /// 目标行未构建时的补滚重试次数上限。
  int _retry = 0;

  /// 一帧内只安排一次跟焦（位置事件比帧频快）。
  bool _followScheduled = false;

  /// 正在飞向的目标偏移：动画途中位置事件不再重复发起同目标的滚动。
  double? _flying;

  /// 跟焦动画代次：被换行/跳转/拖动取代的旧动画，其完成回调不得再改写飞行状态。
  int _animGen = 0;

  /// 是否有跟焦动画在飞（与 [_flying] 同生共死；只用 [_animating] 判定）。
  bool _animating = false;

  /// 在飞动画瞄准的行号（判断「换行了才重定目标」）。
  int _flightIdx = -1;

  /// 动画途中目标偏移漂移的容忍值（px）。
  ///
  /// 字号/字重已改「换行帧同帧定稿」（见 [_LyricRowText]），正常情况下动画期间
  /// 目标不再漂；这里只兜两类真实布局变化：
  /// - **折行数变化**（长句 / 长译文）：一行高度的量级（≥24px），远大于 4px，
  ///   照旧重定目标——否则长行一直要被二次校正；
  /// - 亚像素级抖动/取整：小到不值得打断动画（重开动画等于丢一帧位移，密集重开
  ///   就是爬行卡顿，见 [_followCurrent]）。
  static const double _retargetTolerance = 4;

  /// 用户拖动歌词后到空闲计时结束前暂停自动跟随，避免与手指抢滚动；
  /// 计时时长由「播放」设置里的歌词追焦等待决定。
  bool _followSuppressed = false;
  Timer? _idleTimer;
  int _idleSec = 5;

  /// 当前行二次校正（等放大/折行样式动画结束后回中）。
  Timer? _recenter;

  /// 歌词位置订阅：改为「订阅流 + 仅在行号变化时 setState」，避免每个位置事件
  /// （每秒数十次）都触发整表 ListView 重建（R-1/T017）。
  StreamSubscription<Duration>? _posSub;

  /// 控制端歌词使用会话时间线位置，无本机位置流可订阅，用定时采样驱动高亮。
  Timer? _posPoll;

  LyricsViewSource _source() =>
      widget.source ?? LyricsViewSource.fromPlayer(widget.player);

  void _bindPosition() {
    _unbindPosition();
    if (widget.source != null) {
      _posPoll = Timer.periodic(const Duration(milliseconds: 80), (_) {
        if (!mounted) return;
        _onPosition(_source().currentPosition());
      });
    } else {
      _posSub = widget.player.lyricPositionStream.listen(_onPosition);
    }
  }

  void _unbindPosition() {
    _posSub?.cancel();
    _posSub = null;
    _posPoll?.cancel();
    _posPoll = null;
  }

  /// 最近一次已同步的歌词列表（对象身份变化即视为歌词变了）。
  List<LyricLine>? _syncedLines;

  /// 按「最近一次歌词位置」重算高亮行与逐字进度。
  ///
  /// 重新加载歌词会临时把歌词页换成加载态，[LyricsView] 因此被销毁重建；
  /// 新实例若只等位置事件，暂停状态下会一直停在「无高亮行」（表现为
  /// 「时间轴改了但进度没变」）。这里直接写字段、不 setState，可在
  /// initState 与 build 中安全调用。
  void _syncToLastPosition() {
    final src = _source();
    final lines = src.lines;
    _syncedLines = lines;
    if (lines.isEmpty) return;
    final pos = src.currentPosition();
    final idx = lyricIndexAt(lines, pos);
    _current = idx;
    if (idx >= 0 && lines[idx].hasTokens) {
      final end = idx + 1 < lines.length ? lines[idx + 1].time : null;
      _sungProgress = sungCharProgress(lines[idx].tokens, pos, lineEnd: end);
    }
    _scheduleFollow();
  }

  @override
  void initState() {
    super.initState();
    _bindPosition();
    _syncToLastPosition();
  }

  @override
  void didUpdateWidget(covariant LyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final modeChanged = (oldWidget.source == null) != (widget.source == null);
    if (modeChanged) {
      _bindPosition();
      _syncedLines = null;
      _syncToLastPosition();
    } else if (widget.source != null &&
        !identical(oldWidget.source, widget.source)) {
      _syncToLastPosition();
    }
  }

  @override
  void dispose() {
    _unbindPosition();
    _idleTimer?.cancel();
    _recenter?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  /// 位置事件：仅在「当前高亮行号」或「字内进度」变化时重建；无论是否变化
  /// 都安排一次跟焦（自愈式复核，行号没变也可能因懒构建/页面刚可见而滚丢）。
  void _onPosition(Duration pos) {
    if (!mounted) return;
    final lines = _source().lines;
    if (lines.isEmpty) return;
    final idx = lyricIndexAt(lines, pos);
    // 逐字进度：只在这一行有 tokens 时计算，否则恒 0（不参与渲染）。
    // 行尾传下一行起点——末字没有后继 token，缺了它会在起点处直接满进度
    // （观感上是「闪现完成」）。
    var sung = 0.0;
    if (idx >= 0 && lines[idx].hasTokens) {
      final end = idx + 1 < lines.length ? lines[idx + 1].time : null;
      sung = sungCharProgress(lines[idx].tokens, pos, lineEnd: end);
    }
    if (idx != _current) {
      setState(() {
        _current = idx;
        _sungProgress = sung;
      });
    } else if ((sung - _sungProgress).abs() >= _progressEpsilon) {
      // 同一行内逐字推进：按 1/8 字粒度重建，视觉平滑且不跟位置流同频。
      setState(() => _sungProgress = sung);
    }
    _scheduleFollow();
  }

  /// 目标行未构建时临时把缓存范围提到这个值（约 300 行歌词），
  /// 正常状态用 ListView 默认的 250。
  static const ScrollCacheExtent _wideCacheExtent =
      ScrollCacheExtent.pixels(12000);

  @override
  Widget build(BuildContext context) {
    final src = _source();
    // 歌词列表换了对象（重新加载/平移后重新解析）就按当前位置重算：
    // 重建出的新实例也能在首帧对齐，不依赖位置事件（暂停时不会再有事件）。
    if (!identical(src.lines, _syncedLines)) {
      _syncToLastPosition();
    }
    final cs = Theme.of(context).colorScheme;
    final baseScale = widget.scale;
    final direct = context.watch<DirectSourceManager>();
    // 歌词追焦等待时长（用户拖动后多久恢复自动跟随），设置改动即时生效。
    _idleSec = direct.settings.lyricFocusIdleSec;
    final maxLines = direct.settings.lyricMaxLines;

    // 只在「还没有任何歌词可显示」时转圈：同曲重载（调时间轴）保留旧列表
    // 顶着，避免整表拆掉重建导致闪烁与滚动丢失。
    if (src.loading && src.lines.isEmpty) {
      return Center(
        child: SizedBox(
          width: 26 * baseScale,
          height: 26 * baseScale,
          child: CircularProgressIndicator(strokeWidth: 2.5 * baseScale),
        ),
      );
    }

    final lines = src.lines;
    if (lines.isEmpty) {
      final plain = src.plainLyrics;
      if (plain != null) {
        return ScrollConfiguration(
          // 桌面端默认 ScrollBehavior 会给垂直滚动视图自动挂 Scrollbar；
          // 歌词页按设计是无边框的沉浸式滚动，这里关掉。
          behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
                24 * baseScale, 8 * baseScale, 24 * baseScale, 32 * baseScale),
            child: Text(
              // 歌词与元数据一样：存储原文，仅展示时按简繁设置转换。
              zhDisplay(plain),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 16 * baseScale,
                height: 1.7,
                color: cs.onSurface.withValues(alpha: 0.85),
              ),
            ),
          ),
        );
      }
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AppIcon(
                icon: AppIconData.lyrics,
                size: 56 * baseScale,
                color: cs.primary.withValues(alpha: 0.5)),
            SizedBox(height: 14 * baseScale),
            Text('暂无歌词',
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontSize:
                          (Theme.of(context).textTheme.titleMedium?.fontSize ??
                                  16) *
                              baseScale,
                    )),
            SizedBox(height: 6 * baseScale),
            Text(
              '歌曲内嵌歌词或同目录 .lrc 会自动同步显示',
              style: TextStyle(
                fontSize: 14 * baseScale,
                color: cs.onSurface.withValues(alpha: 0.5),
              ),
            ),
          ],
        ),
      );
    }

    final key = '${src.contentKey ?? ''}'
        '|${lines.length}|${lines.first.time.inMilliseconds}'
        '|${src.header.length}';
    if (key != _contentKey) {
      _contentKey = key;
      _current = -1;
      _firstAlign = true;
      _flying = null;
      _keys
        ..clear()
        ..addEntries(
            List.generate(lines.length, (i) => MapEntry(i, GlobalKey())));
      // 切歌/重载不预跳顶部：本次内容的第一帧会瞬时归位到当前行；
      // 位置早于第一句（LRC 首句不在 0 秒）时没有行可归位，由
      // [_followCurrent] 强制回到列表开头。
    }

    // 首个时间标签之前的无时间轴块（作词/作曲等）：占列表第 0 项，不参与
    // 高亮与 seek。用独立布尔而不是把 header 塞进 lines，避免索引偏移
    // 波及 _keys / _current / lyricIndexAt 的整套映射。
    final header = src.header;
    final hasHeader = header.isNotEmpty;
    final showTranslation = direct.settings.lyricShowTranslation;
    final showRomaji = direct.settings.lyricShowRomaji;
    final showPerChar = direct.settings.lyricShowPerChar;

    // 译文/罗马音开关会增删行内子行，行高随之变化——切换后必须复核一次
    // 跟焦，否则当前行会因高度变化偏离对齐位（与字号缩放同类的漂移）。
    final contentToggles = '$showTranslation|$showRomaji';
    if (contentToggles != _subRowsKey) {
      final first = _subRowsKey == null;
      _subRowsKey = contentToggles;
      if (!first) _scheduleFollow();
    }

    return Listener(
      // 鼠标滚轮/触控板滚动不是拖拽：ScrollStartNotification.dragDetails 为
      // null，走不到下面的拖动抑制，滚一下就会被跟焦拽回当前行。指针信号在
      // 滚动发生前到达，这里显式进入「抑制 + 空闲计时」，与手指拖动同口径。
      onPointerSignal: (event) {
        if (event is PointerScrollEvent) _suppressFollow();
      },
      onPointerPanZoomStart: (_) => _suppressFollow(),
      child: NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (n is ScrollStartNotification) {
            if (n.dragDetails != null) _suppressFollow();
          } else if (_followSuppressed &&
              (n is ScrollUpdateNotification || n is ScrollEndNotification)) {
            // 拖动/惯性期间不断续期：即使手势被中断（没有 ScrollEnd）也能恢复。
            _armIdleTimer();
          } else if (n is ScrollEndNotification) {
            // 普通滚动结束：复核当前行是否在位（自愈）。不再依赖每次 build 触发。
            _scheduleFollow();
          } else if (n is ScrollMetricsNotification) {
            // 视口尺寸变化（转屏、歌词页刚可见）：重新核对当前行位置。
            _scheduleFollow();
          }
          return false;
        },
        // 不再用 StreamBuilder：位置流在 [_onPosition] 里订阅，仅在行号变化时
        // setState 重建（避免每个位置事件整表重建），此处直接渲染当前行状态。
        child: LayoutBuilder(
          builder: (context, c) {
            // 大屏可按设置放大字号（只放大不缩小），使可见行数不超过上限。
            final scale = lyricScaleForMaxLines(
              baseScale: baseScale,
              maxLines: maxLines,
              viewportHeight: c.maxHeight,
            );
            // 上下留白按对齐位对称分配，首/末句也能滚到对齐位。
            final pad = c.maxHeight * widget.align;
            return ScrollConfiguration(
              // 桌面端默认 ScrollBehavior 会为垂直滚动视图自动挂 Scrollbar；
              // 歌词页是无边框沉浸式滚动，这里关掉滚动条。
              behavior:
                  ScrollConfiguration.of(context).copyWith(scrollbars: false),
              child: ListView.builder(
                controller: _scroll,
                padding: EdgeInsets.symmetric(vertical: pad),
                scrollCacheExtent: _wideCache ? _wideCacheExtent : null,
                itemCount: lines.length + (hasHeader ? 1 : 0),
                itemBuilder: (context, i) {
                  if (hasHeader && i == 0) {
                    // 首块（作词/作曲等）：非高亮、不可点击，与歌词行同口径
                    // 缩进，但整体压暗，避免与正文抢注意力。
                    return Padding(
                      key: const ValueKey('lyrics-header'),
                      padding: EdgeInsets.symmetric(
                          horizontal: kSpace24 * scale,
                          vertical: kLyricRowVerticalPadding * scale),
                      child: Text(
                        zhDisplay(header.join('\n')),
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 13 * scale,
                          height: kLyricLineHeight,
                          color: cs.onSurface.withValues(alpha: 0.45),
                        ),
                      ),
                    );
                  }
                  final li = hasHeader ? i - 1 : i;
                  final line = lines[li];
                  final active = li == _current;
                  final near = (li - _current).abs() <= 1;
                  final translation = line.translation;
                  final romaji = line.romaji;
                  // 逐字着色：仅当前行 + 有 tokens + 开关开。字内进度由
                  // _sungProgress 驱动（位置流不直接触发重建，见 _onPosition），
                  // 这里只读已算好的值。
                  final perChar = active && showPerChar && line.hasTokens;
                  return InkWell(
                    key: _keys[li],
                    borderRadius: BorderRadius.circular(kSpace12 * scale),
                    onTap: () {
                      Haptics.fire(HapticStrength.light);
                      src.onSeek(line.time);
                    },
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                          horizontal: kSpace24 * scale,
                          vertical: kLyricRowVerticalPadding * scale),
                      child: _LyricRowText(
                        // 逐字时传原文：tokens 的字符索引按原文计算，简繁
                        // 转换必须放到切分之后逐段做，否则索引会错位。
                        text: perChar ? line.text : zhDisplay(line.text),
                        sungProgress: perChar ? _sungProgress : null,
                        translation: (showTranslation && translation != null)
                            ? zhDisplay(translation)
                            : null,
                        romaji: (showRomaji && romaji != null)
                            ? zhDisplay(romaji)
                            : null,
                        scale: scale,
                        mainStyle: TextStyle(
                          fontSize: (active
                                  ? kLyricActiveFontSize
                                  : kLyricInactiveFontSize) *
                              scale,
                          height: kLyricLineHeight,
                          fontWeight:
                              active ? FontWeight.w700 : FontWeight.w400,
                          color: active
                              ? cs.primary
                              : cs.onSurface
                                  .withValues(alpha: near ? 0.72 : 0.38),
                        ),
                        subStyle: (showTranslation && translation != null)
                            ? _LyricSubStyle.of(
                                active: active,
                                near: near,
                                scale: scale,
                                primary: cs.primary,
                                onSurface: cs.onSurface)
                            : null,
                        romajiStyle: (showRomaji && romaji != null)
                            ? _LyricSubStyle.of(
                                active: active,
                                near: near,
                                scale: scale,
                                primary: cs.primary,
                                onSurface: cs.onSurface)
                            : null,
                      ),
                    ),
                  );
                },
              ),
            );
          },
        ),
      ),
    );
  }

  /// 把跟焦安排到本帧末执行（build 期间不能直接动滚动/ setState）。
  void _scheduleFollow() {
    if (_followScheduled) return;
    _followScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _followScheduled = false;
      _followCurrent();
    });
  }

  /// 自愈式跟焦：核对当前行是否已在 [LyricsView.align] 对齐位，不在就滚过去。
  ///
  /// 不再以「行号是否变化」为触发条件——行号已经记住但滚动失败时（如 ListView
  /// 懒构建导致目标行尚未构建、从播放页滑入时该页才刚创建）会永久卡住，
  /// 必须每次都按真实布局状态复核。
  ///
  /// 但「每次复核」不等于「每次都重开动画」：位置事件可能比帧频还快。just_audio
  /// 的 positionStream = 播放事件 + `Timer.periodic(duration/800)`（夹在
  /// [16ms, 200ms]），实际频率取决于后端播放事件频率——真机 2026-10-15 实测：
  /// 同一首歌手机 68 次/秒（≈帧率、旧 fvp 后端媒体状态事件按帧触发；现 AVPlayer
  /// timeUpdate 为 100ms）、平板 10 次/秒，
  /// 这正是「手机卡、平板不复现」的根因。对进行中的动画逐次重开时，每段新动画的
  /// 第一次 tick 位移恒为 0（ticker 起始时间在首帧才记），滚动退化成「逐帧微移的
  /// 爬行」——现象就是追焦一卡一卡、高亮正常、手指一碰即停（拖动抑制跟焦）。
  /// 因此动画进行中只做「目标是否真的变了」的裁决（换行/布局大幅变化才重定目标）。
  void _followCurrent({bool quick = false}) {
    if (!mounted || _followSuppressed) return;
    final idx = _current;
    // 必须先确认已挂载：切到加载/纯文本/空态时 ListView 已被移除，此时读取
    // `position` 会抛 "ScrollController not attached to any scroll views"。
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    // 视口/内容尺寸未就绪时算出的目标偏移不可信，等下一次触发。
    if (!pos.hasViewportDimension || !pos.hasContentDimensions) return;

    final double target;
    if (idx < 0) {
      // 播放位置早于第一句（LRC 首句不在 0 秒）：没有行可对齐，当前定位就是
      // 列表开头。切歌后列表还保留着上一首的滚动偏移（内容变短时会被夹到
      // 末尾），不能因为「无行可追」就放任它停在那里——强制回开头，
      // 等第一句唱到再自然往下跟。
      target = pos.minScrollExtent;
      _retry = 0;
    } else {
      final ro = _keys[idx]?.currentContext?.findRenderObject();
      if (ro == null) {
        // 目标行不在已构建范围内：先加宽 cacheExtent 让它被构建出来再滚。
        if (!_wideCache) {
          setState(() => _wideCache = true);
          _scheduleFollow();
        } else if (_retry < 3) {
          _retry++;
          _scheduleFollow();
        }
        return;
      }
      final vp = RenderAbstractViewport.maybeOf(ro);
      if (vp == null) return;
      target = vp
          .getOffsetToReveal(ro, widget.align)
          .offset
          .clamp(pos.minScrollExtent, pos.maxScrollExtent);
      _retry = 0;
    }

    if (_animating) {
      // 动画进行中：同一行且目标基本一致 → 交给动画自己走完（**不重开**）。
      // 换行（含折行数变化）或布局大幅变化才打断旧动画、按新目标重开：
      // 折行/译文行高度变化是一整行的量级，超出容忍值必须重定目标。
      if (_flightIdx == idx &&
          (_flying! - target).abs() <= _retargetTolerance) {
        return;
      }
    } else if ((target - pos.pixels).abs() <= 0.5) {
      // 静止复核：已在位，无需动作（自愈通过）。
      // 目标行已构建，把临时加宽的 cacheExtent 收回去。
      if (_wideCache) setState(() => _wideCache = false);
      return;
    }

    if (_firstAlign) {
      // 首次归位（进页面/切歌）：瞬时到位，避免长距离滑行。
      _firstAlign = false;
      _invalidateFlight(); // 作废可能的在飞动画（切歌/重载竞态）
      pos.jumpTo(target);
      if (_wideCache) setState(() => _wideCache = false);
      return;
    }
    // 剩余距离短时用短动画：否则「只差几像素」也要磨 320ms，看着发滞。
    final dist = (target - pos.pixels).abs();
    final shortHop = quick || dist < 24;
    final gen = ++_animGen;
    _animating = true;
    _flying = target;
    _flightIdx = idx;
    unawaited(pos
        .animateTo(
      target,
      duration: shortHop
          ? const Duration(milliseconds: 140)
          : const Duration(milliseconds: 320),
      curve: shortHop ? Curves.easeOut : Curves.easeOutCubic,
    )
        .then<void>((_) {
      // 只有「当前这一段」动画的完成才能改写飞行状态：被换行/跳转取代的旧动画
      // 完成回调不能把新动画的 _flying 清成 null（否则下一次复核会误判为
      // 「没在飞」而重开，退化成逐帧爬行——旧实现的隐式 bug）。
      if (gen == _animGen) {
        _animating = false;
        _flying = null;
        _flightIdx = -1;
      }
    }, onError: (Object e, StackTrace s) {
      if (gen == _animGen) {
        _animating = false;
        _flying = null;
        _flightIdx = -1;
      }
      debugPrint('[lyrics] 跟焦滚动失败: $e');
    }));
    if (_wideCache) setState(() => _wideCache = false);
    // 当前行放大/长句折行的样式动画（200ms）结束后行高才稳定；
    // 二次校正一次，避免「行高变化导致居中像素偏掉」。
    _recenter?.cancel();
    _recenter = Timer(const Duration(milliseconds: 300), () {
      if (!mounted || _followSuppressed || _current != idx) return;
      _followCurrent(quick: true);
    });
  }

  /// 作废在飞动画的记账（不主动打断滚动，交给新的滚动/手势接管）。
  void _invalidateFlight() {
    _animGen++;
    _animating = false;
    _flying = null;
    _flightIdx = -1;
  }

  /// 用户开始拖动：暂停跟焦并开始空闲计时。
  void _suppressFollow() {
    _followSuppressed = true;
    // 拖动会接管滚动（在飞动画被 Scrollable 的 hold 顶掉），清理飞行记账，
    // 让空闲超时恢复跟焦时从干净状态重新起一段动画。
    _invalidateFlight();
    _recenter?.cancel();
    _armIdleTimer();
  }

  /// 空闲计时（续期式）：拖动/惯性期间反复重置，超时后恢复跟焦并立即回中当前行。
  /// 计时在 ScrollStart 就启动，因此手势被中断（收不到 ScrollEnd）时也不会卡住。
  void _armIdleTimer() {
    _idleTimer?.cancel();
    _idleTimer = Timer(Duration(seconds: _idleSec), () {
      _idleTimer = null;
      _followSuppressed = false;
      _followCurrent();
    });
  }
}

/// 译文与罗马音共用的次级行样式：比原文小一号，颜色跟当前行状态走。
class _LyricSubStyle {
  static TextStyle of({
    required bool active,
    required bool near,
    required double scale,
    required Color primary,
    required Color onSurface,
  }) =>
      TextStyle(
        fontSize: (active ? 16 : 14) * scale,
        height: 1.4,
        fontWeight: FontWeight.w400,
        color: active
            ? primary.withValues(alpha: 0.85)
            : onSurface.withValues(alpha: near ? 0.62 : 0.32),
      );
}

/// 歌词行文本：**布局属性（字号/字重）同帧切换，只有颜色补间**（200ms）。
///
/// 为什么不让字号参与补间：字号/字重一变，该行的折行与行高就变（当前行变高
/// ~4.5px、带译文行再多 ~3px，上一行同步变矮），补间意味着这些变化在 200ms 里
/// 持续发生——跟焦目标随之漂移，动画落点必然差几像素，收尾还得再挪一次
/// （2026-10-15 真机反馈的「每次换行都补一下 4px」就是这么来的）。
/// 改成同帧定稿后：换行那一帧排版即最终值，跟焦一次动画到位、复核即 noop。
/// 颜色不影响排版，照旧补间，保留高亮渐变观感。
class _LyricRowText extends StatelessWidget {
  final String text;
  final String? translation;
  final String? romaji;

  /// 已唱到的字符进度（null = 不启用逐字，整行同色）。
  ///
  /// 含小数：整数部分表示已唱满几个字素簇，小数部分表示当前那个字
  /// 在本段时长里走了多少。启用时 [text] 是**原文**（未经简繁转换）。
  final double? sungProgress;

  /// 主文本样式（含当前状态的字号/字重/颜色）。
  final TextStyle mainStyle;

  /// 译文样式（无译文为 null）。
  final TextStyle? subStyle;

  /// 罗马音样式（无罗马音为 null）。与 [subStyle] 同字号，排在译文之后。
  final TextStyle? romajiStyle;

  /// 行间距缩放（与 [LyricsView.scale] 一致）。
  final double scale;

  const _LyricRowText({
    required this.text,
    required this.translation,
    required this.mainStyle,
    required this.subStyle,
    this.romaji,
    this.romajiStyle,
    this.sungProgress,
    this.scale = 1.0,
  });

  static const Duration _fade = Duration(milliseconds: 200);

  /// 未唱部分的颜色：对齐桌面歌词「当前句未唱」那一档。
  ///
  /// 桌面歌词有三档：已唱（[LyricsStyle.textColor] 全亮）、当前句未唱
  /// （[LyricsStyle.inactiveColor]，默认 alpha `0x88`）、下一句（在未唱色上
  /// 再乘 `nextLineOpacity` 0.45）。此前这里用 0.38，观感相当于「下一句」
  /// 那档，当前句内部明暗差过大；改成 0x88 后三档层级与桌面歌词一致。
  Color _unsungColor(Color base) {
    // 用 alpha 而非混合，保证在任意背景下都能看出「未唱」是暗的。
    return base.withValues(alpha: base.a * kLyricUnsungAlpha);
  }

  @override
  Widget build(BuildContext context) {
    final sung = sungProgress;
    final main = (sung == null)
        ? _FadingText(text: text, style: mainStyle)
        : _PerCharText(
            text: text,
            sungProgress: sung,
            style: mainStyle,
            unsungColor: _unsungColor(mainStyle.color ?? Colors.white),
          );
    final sub = subStyle;
    final romajiSub = romajiStyle;
    final showSub = translation != null && sub != null;
    final showRomaji = romaji != null && romajiSub != null;
    if (!showSub && !showRomaji) return main;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        main,
        if (showSub) ...[
          SizedBox(height: kSpace4 * scale),
          _FadingText(text: translation!, style: sub),
        ],
        if (showRomaji) ...[
          SizedBox(height: kSpace4 * scale),
          _FadingText(text: romaji!, style: romajiSub),
        ],
      ],
    );
  }
}

/// 逐字着色的主文本：已唱部分用主色，未唱部分用淡色。
///
/// 与「整行切换」的区别：已唱边界按 [sungProgress] 的小数部分在当前字内部
/// 按比例推进（字内也有进度），而不是等一个字唱完才整体点亮。
///
/// 实现：同一份文本排两次版（只差颜色），下层铺淡色、上层主色裁到「已唱
/// 区域」再画。裁剪区域由 `getBoxesForSelection` 得出——它按**行**返回盒子，
/// 正好匹配「已唱前缀」这种连续区间，折行也不会错（单行时只返回 1 个整行
/// 盒子，所以不能拿它当逐字盒子用）。
///
/// 布局尺寸完全由同一份 [style] 决定，因此行高与折行不会因逐字而漂移
/// （跟焦计算依赖这一点）。
class _PerCharText extends StatefulWidget {
  final String text;

  /// 已唱字符数（可含小数，表示当前字唱了多少比例）。
  final double sungProgress;
  final TextStyle style;
  final Color unsungColor;

  const _PerCharText({
    required this.text,
    required this.sungProgress,
    required this.style,
    required this.unsungColor,
  });

  @override
  State<_PerCharText> createState() => _PerCharTextState();
}

class _PerCharTextState extends State<_PerCharText> {
  TextPainter? _sung;
  TextPainter? _unsung;

  /// 每个字素簇的结束偏移（UTF-16），用于把「第几个字」换算成选区。
  List<int> _ends = const [];
  String? _layoutKey;
  double _maxWidth = 0;

  /// 排版只在文本/样式/可用宽度变化时重算——进度每帧都变，排版不能跟着做。
  void _ensureLayout(double maxWidth) {
    final key = '${widget.text}\u0000${widget.style.hashCode}'
        '\u0000${widget.unsungColor.toARGB32()}\u0000$maxWidth';
    if (_layoutKey == key && _sung != null) return;
    _layoutKey = key;
    _maxWidth = maxWidth;

    final display = zhDisplay(widget.text);
    TextPainter build(Color color) => TextPainter(
          text: TextSpan(
              text: display, style: widget.style.copyWith(color: color)),
          textDirection: TextDirection.ltr,
          textAlign: TextAlign.center,
          // 必须撑满可用宽度：否则段落宽度 = 文字自身宽度，TextAlign.center
          // 无处可中，文字会从 x=0 开始画（表现为左对齐）。
          // 裁剪矩形与原图共用这套坐标，所以两边会一起居中。
        )..layout(minWidth: maxWidth, maxWidth: maxWidth);
    _sung = build(widget.style.color ?? Colors.white);
    _unsung = build(widget.unsungColor);

    final ends = <int>[];
    var acc = 0;
    for (final c in display.characters) {
      acc += c.length;
      ends.add(acc);
    }
    _ends = ends;
  }

  /// 已唱区域（多行时为多个矩形，按行分布）。
  Path _fillPath(double progress) {
    final painter = _sung!;
    return perCharFillPath(
        painter, _ends, progress, Size(_maxWidth, painter.height));
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.maxWidth;
        _ensureLayout(maxWidth);
        // 简繁转换后字数可能变化；进度按**原文**字素簇算，比例换算到显示串。
        final srcCount = widget.text.characters.length;
        final shownCount = _ends.length;
        final ratio = srcCount == 0 ? 0.0 : shownCount / srcCount;
        final progress = (widget.sungProgress * ratio)
            .clamp(0.0, shownCount.toDouble());

        return SizedBox(
          width: maxWidth,
          height: _sung!.height,
          child: CustomPaint(
            painter: _PerCharPainter(
              sung: _sung!,
              unsung: _unsung!,
              fill: _fillPath(progress),
            ),
          ),
        );
      },
    );
  }
}

/// 逐字已唱区域（裁剪路径）。
///
/// [ends] 是每个字素簇在文本中的**结束偏移**（UTF-16），[progress] 为已唱字
/// 数（可含小数）。结果按行分段：已唱满的字取连续前缀，当前字取按比例截断
/// 的自身盒子。
///
/// 关键：`getBoxesForSelection` 是按**行**返回盒子的（单行时只有一个整行
/// 盒子），所以必须用「选区」来表达前缀，不能拿盒子下标当字素下标——那样
/// 会让整行在第一个字的时长内就填满。
@visibleForTesting
Path perCharFillPath(
  TextPainter painter,
  List<int> ends,
  double progress,
  Size size,
) {
  final path = Path();
  final n = ends.length;
  if (n == 0 || progress <= 0) return path;
  if (progress >= n) {
    path.addRect(Offset.zero & size);
    return path;
  }

  final full = progress.floor();
  final frac = (progress - full).clamp(0.0, 1.0);

  if (full > 0) {
    final boxes = painter.getBoxesForSelection(
        TextSelection(baseOffset: 0, extentOffset: ends[full - 1]));
    for (final b in boxes) {
      path.addRect(Rect.fromLTRB(b.left, b.top, b.right, b.bottom));
    }
  }
  if (frac > 0) {
    final start = full == 0 ? 0 : ends[full - 1];
    final boxes = painter.getBoxesForSelection(
        TextSelection(baseOffset: start, extentOffset: ends[full]));
    for (final b in boxes) {
      path.addRect(Rect.fromLTRB(
          b.left, b.top, b.left + (b.right - b.left) * frac, b.bottom));
    }
  }
  return path;
}

/// 下层淡色 + 上层主色（裁到 [fill]）。
class _PerCharPainter extends CustomPainter {
  final TextPainter sung;
  final TextPainter unsung;
  final Path fill;

  const _PerCharPainter({
    required this.sung,
    required this.unsung,
    required this.fill,
  });

  @override
  void paint(Canvas canvas, Size size) {
    unsung.paint(canvas, Offset.zero);
    if (fill.getBounds().isEmpty) return;
    canvas.save();
    canvas.clipPath(fill);
    sung.paint(canvas, Offset.zero);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_PerCharPainter old) =>
      old.sung != sung || old.unsung != unsung || old.fill != fill;
}

/// 单行文本：颜色从当前值补间到目标值（布局属性不参与补间）。
class _FadingText extends StatelessWidget {
  final String text;
  final TextStyle style;
  const _FadingText({required this.text, required this.style});

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<Color?>(
      tween: ColorTween(end: style.color),
      duration: _LyricRowText._fade,
      builder: (context, color, _) => Text(
        text,
        textAlign: TextAlign.center,
        style: style.copyWith(color: color ?? style.color),
      ),
    );
  }
}
