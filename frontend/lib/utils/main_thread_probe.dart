// 临时诊断埋点（主线程停滞定位，用完即删）：在 app 主 isolate 上跑一个
// `Timer.periodic(100ms)` 心跳，测量两次 tick 之间的真实间隔；当间隔
// >= 250ms 时说明事件循环被同步代码阻塞，打印当时的阶段标签。
//
// 为什么不直接读 `currentPhase`：同步长块跑完后代码往往已经推进到下一个
// `perfPhase(...)`，探针回调在解阻后才执行，直接读会报「阻塞之后」的阶段。
// 故这里记录阶段切换时间线，报「停滞窗口开始时」所处的那一阶段（owner）。
//
// 生命周期屏蔽（2026-12 真机日志取证）：切后台时系统冻结定时器，回前台后
// 会算出一个巨大的 gap（日志里 2.7s / 10.8s 两条都夹在
// PauseActivity→StopActivity→ResumeActivity 之间）。非 resumed 期间停止计
// 时并丢弃这一跳，避免把「后台冻结」误报成主线程卡顿。
//
// 纯 Dart，不依赖 foundation；与 perf_log 一样便于整体删除。

import 'dart:async';

import 'perf_log.dart';

/// 当前阶段标签（最近一次 [perfPhase] 的名字）。
String currentPhase = 'idle';

class _PhaseMark {
  final String name;
  final int atMs;
  const _PhaseMark(this.name, this.atMs);
}

int _phaseAtMs = DateTime.now().millisecondsSinceEpoch;
final List<_PhaseMark> _phaseMarks = <_PhaseMark>[
  _PhaseMark('idle', _phaseAtMs),
];

/// 标记「接下来这段同步代码属于哪个阶段」，供停滞探针归因。
void perfPhase(String name) {
  // 同名连续标记不重复入队：长阶段里的高频调用（如每帧）不会冲掉历史窗口。
  if (name == currentPhase) return;
  final now = DateTime.now().millisecondsSinceEpoch;
  currentPhase = name;
  _phaseAtMs = now;
  _phaseMarks.add(_PhaseMark(name, now));
  if (_phaseMarks.length > 256) _phaseMarks.removeAt(0);
}

Timer? _stallTimer;

/// 应用是否处于前台可交互状态。由 [setStallProbeForeground] 维护。
bool _stallProbeForeground = true;

/// 应用生命周期变化时调用：非前台期间定时器会被系统冻结，必须暂停计时。
void setStallProbeForeground(bool value) {
  if (_stallProbeForeground == value) return;
  _stallProbeForeground = value;
  // 重新回到前台时重置基线，否则第一跳会把「后台时长」算成一次停滞。
  _lastStallTickMs = DateTime.now().millisecondsSinceEpoch;
}

int _lastStallTickMs = DateTime.now().millisecondsSinceEpoch;

/// 启动停滞探针（幂等）。应在 `main()` 最前面调用。
void startMainThreadStallProbe() {
  if (_stallTimer != null) return;
  _lastStallTickMs = DateTime.now().millisecondsSinceEpoch;
  _stallTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final gap = now - _lastStallTickMs;
    _lastStallTickMs = now;
    // 后台冻结期间的心跳不算停滞：解冻后的第一跳必然巨大但与主线程无关。
    if (!_stallProbeForeground) return;
    if (gap < 250) return;
    // 停滞窗口起点：找到当时生效的阶段（最后一条 atMs <= stallStart）。
    final stallStart = now - gap;
    var owner = _phaseMarks.first.name;
    for (final m in _phaseMarks) {
      if (m.atMs <= stallStart) {
        owner = m.name;
      } else {
        break;
      }
    }
    perfLog('stall', 'gap=${gap}ms phase=$owner (now=$currentPhase)');
  });
}
