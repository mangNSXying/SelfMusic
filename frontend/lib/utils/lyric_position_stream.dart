import 'dart:async';

import 'lrc_parser.dart';

/// 在下一次换句边界主动补发一次位置 tick。
///
/// 位置流是周期采样（现为 16ms），换句最多会晚一个采样周期；这里在距离
/// 下一句起点进入 [armWindow] 时挂一次性 [Timer]，到点调用 [onDue]，
/// 让播放页歌词 / 桌面歌词在换句时刻立即切换，而不必等下一个采样 tick。
///
/// 定时器只依赖 [positionOf] 提供的当前播放位置做校验：若定时器略早触发
/// （系统计时误差 / 播放速度变化 / seek），会按剩余时长补排；若触发时
/// 实际位置已越过句首，则把真实位置交给调用方。
class LyricBoundaryTicker {
  LyricBoundaryTicker({
    required List<LyricLine> Function() linesOf,
    required Duration Function() positionOf,
    required bool Function() isPlaying,
    required void Function(Duration pos) onDue,
  })  : _linesOf = linesOf,
        _positionOf = positionOf,
        _isPlaying = isPlaying,
        _onDue = onDue;

  final List<LyricLine> Function() _linesOf;
  final Duration Function() _positionOf;
  final bool Function() _isPlaying;
  final void Function(Duration pos) _onDue;

  /// 只在临近边界时挂 Timer：更早的位置 tick 只会不断被下一次采样取代，
  /// 没必要提前几十秒排定时器。
  static const Duration armWindow = Duration(milliseconds: 40);

  Timer? _timer;
  Duration? _target;

  /// 当前播放位置（歌词时间轴口径），供重排边界前读取。
  Duration get currentPosition => _positionOf();

  /// 每次收到位置采样时调用。
  ///
  /// 每次先取消旧定时器再按最新位置重排，保证 seek / 暂停后不会残留
  /// 旧目标的定时器（否则可能提前或延后换句）。
  void onPosition(Duration pos) {
    cancel();
    if (!_isPlaying()) return;
    final lines = _linesOf();
    if (lines.isEmpty) return;
    final idx = lyricIndexAt(lines, pos);
    final next = idx + 1;
    if (next >= lines.length) return;
    final boundary = lines[next].time;
    final remaining = boundary - pos;
    if (remaining <= Duration.zero || remaining > armWindow) return;
    _arm(boundary, remaining);
  }

  void _arm(Duration boundary, Duration remaining) {
    _timer?.cancel();
    _target = boundary;
    _timer = Timer(remaining, _fire);
  }

  void _fire() {
    _timer = null;
    final target = _target;
    _target = null;
    if (target == null || !_isPlaying()) return;
    final pos = _positionOf();
    if (pos < target) {
      // 定时器略早触发：仍在窗口内就按剩余时长补排，否则等下一帧位置采样。
      final remaining = target - pos;
      if (remaining > Duration.zero && remaining <= armWindow) {
        _arm(target, remaining);
      }
      return;
    }
    _onDue(pos);
    // 连续短句：立刻尝试为下一句继续排程，避免再等下一个采样 tick。
    onPosition(pos);
  }

  /// 取消当前排程（暂停 / seek / 歌词重载 / 无监听者时调用）。
  void cancel() {
    _timer?.cancel();
    _timer = null;
    _target = null;
  }

  void dispose() => cancel();
}

/// 歌词位置流枢纽。
///
/// - 多条监听（播放页歌词 + 桌面悬浮歌词）共享一条广播流，底层源只订阅一次；
/// - 原位置流经 [convert] 换算成歌词时间轴位置（直播转码偏移）；
/// - 每次位置事件同步交给 [LyricBoundaryTicker]；临近下一句起点时到点
///   **主动补发**一条位置事件，换句不再依赖下一次周期采样；
/// - 仅在存在监听者时订阅底层流与排定时器，无监听自动停掉。
class LyricPositionStream {
  LyricPositionStream({
    required Stream<Duration> Function() sourceFactory,
    required Duration Function(Duration raw) convert,
    required List<LyricLine> Function() linesOf,
    required Duration Function() positionOf,
    required bool Function() isPlaying,
    required bool Function() activeTicksEnabled,
    required void Function(Duration pos) onTick,
  })  : _sourceFactory = sourceFactory,
        _convert = convert,
        _activeTicksEnabled = activeTicksEnabled,
        _onTick = onTick {
    _ticker = LyricBoundaryTicker(
      linesOf: linesOf,
      positionOf: positionOf,
      isPlaying: isPlaying,
      onDue: _handleDue,
    );
    _controller = StreamController<Duration>.broadcast(
      onListen: _handleListen,
      onCancel: _handleCancel,
    );
  }

  final Stream<Duration> Function() _sourceFactory;
  final Duration Function(Duration raw) _convert;
  final bool Function() _activeTicksEnabled;
  final void Function(Duration pos) _onTick;

  late final LyricBoundaryTicker _ticker;
  late final StreamController<Duration> _controller;
  StreamSubscription<Duration>? _rawSub;
  Stream<Duration>? _boundSource;
  Duration _last = Duration.zero;
  bool _active = false;
  bool _disposed = false;

  /// 歌词口径的最近一次位置（含主动补发的 tick）。
  Duration get lastPosition => _last;

  /// 广播流。有监听时若底层源变了（测试注入 / 播放器重建）会重订阅。
  Stream<Duration> get stream {
    bind();
    return _controller.stream;
  }

  /// 底层位置源变化后重新绑定（仅在已有监听者时生效）。
  void bind() {
    if (_disposed || !_active) return;
    final source = _sourceFactory();
    if (identical(source, _boundSource) && _rawSub != null) return;
    _rawSub?.cancel();
    _rawSub = null;
    _ticker.cancel();
    _boundSource = source;
    _rawSub = source.listen(
      _handleRaw,
      onError: _handleError,
    );
  }

  void _handleListen() {
    if (_disposed) return;
    _active = true;
    bind();
  }

  void _handleCancel() {
    _active = false;
    _rawSub?.cancel();
    _rawSub = null;
    _boundSource = null;
    _ticker.cancel();
  }

  void _handleRaw(Duration raw) {
    if (_disposed) return;
    final out = _convert(raw);
    _emit(out);
    if (_activeTicksEnabled()) _ticker.onPosition(out);
  }

  void _handleDue(Duration pos) {
    if (_disposed) return;
    _emit(pos);
  }

  void _emit(Duration pos) {
    _last = pos;
    _onTick(pos);
    if (!_controller.isClosed) _controller.add(pos);
  }

  void _handleError(Object error, StackTrace stackTrace) {
    if (_disposed || _controller.isClosed) return;
    if (_controller.hasListener) _controller.addError(error, stackTrace);
  }

  /// 歌词内容/时间轴/播放状态变化后，按当前进度重排边界定时器。
  void refreshBoundary() {
    _ticker.cancel();
    if (_disposed || !_active || !_activeTicksEnabled()) return;
    _ticker.onPosition(_ticker.currentPosition);
  }

  /// 暂停 / seek / 退出流程中丢弃当前排程，等下一次位置事件重新排。
  void cancelBoundary() => _ticker.cancel();

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _active = false;
    _rawSub?.cancel();
    _rawSub = null;
    _boundSource = null;
    _ticker.dispose();
    if (!_controller.isClosed) unawaited(_controller.close());
  }
}
