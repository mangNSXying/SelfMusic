import 'dart:async';

import 'package:media_kit/media_kit.dart';

/// 组合均衡器链与可选的延迟探针尾过滤器。
String composeMpvAfChain({
  required String eqChain,
  required bool probeEnabled,
}) {
  final parts = <String>[];
  if (eqChain.isNotEmpty) parts.add(eqChain);
  if (probeEnabled) parts.add(MpvAfChainCoordinator.probeTailFilter);
  return parts.join(',');
}

/// 桌面 mpv `af` 链协调器：均衡器与输出延迟探针共用同一条滤镜链。
///
/// 任一方更新自己的片段时都基于双方最新状态重新拼链并串行下发，
/// 避免探针尾过滤器覆盖均衡器链（或反之）。按 Player 实例隔离，
/// 播放器重建后各自重新挂接。
class MpvAfChainCoordinator {
  MpvAfChainCoordinator._();

  /// 延迟探针尾过滤器：只读打印每帧音频 PTS/采样数，原样透传音频数据。
  static const String probeTailFilter = 'lavfi=[ashowinfo]';

  static final Expando<_MpvAfChainState> _states =
      Expando<_MpvAfChainState>('mpv-af-chain');

  static _MpvAfChainState _state(Player player) {
    final existing = _states[player];
    if (existing != null) return existing;
    final state = _MpvAfChainState(player);
    _states[player] = state;
    return state;
  }

  static Future<void> setEqChain(Player player, String chain) =>
      _state(player).setEqChain(chain);

  static Future<void> setProbeTail(Player player, bool enabled) =>
      _state(player).setProbeTail(enabled);

  static Future<void> command(Player player, List<String> args) =>
      _state(player).command(args);
}

class _MpvAfChainState {
  _MpvAfChainState(this.player);

  final Player player;
  String _eqChain = '';
  bool _probe = false;
  bool _hasApplied = false;
  Future<void> _op = Future<void>.value();

  Future<T> _serialize<T>(Future<T> Function() body) {
    final completer = Completer<T>();
    _op = _op.then((_) async {
      try {
        completer.complete(await body());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    }).catchError((Object _) {});
    return completer.future;
  }

  Future<void> _push() async {
    final native = player.platform;
    if (native is! NativePlayer) return;
    await native.command(<String>[
      'af',
      'set',
      composeMpvAfChain(eqChain: _eqChain, probeEnabled: _probe),
    ]);
  }

  Future<void> setEqChain(String chain) {
    return _serialize(() async {
      _eqChain = chain;
      await _push();
      _hasApplied = true;
    });
  }

  Future<void> setProbeTail(bool enabled) {
    return _serialize(() async {
      if (_probe == enabled && _hasApplied) return;
      _probe = enabled;
      await _push();
      _hasApplied = true;
    });
  }

  Future<void> command(List<String> args) {
    return _serialize(() async {
      final native = player.platform;
      if (native is! NativePlayer) return;
      await native.command(args);
    });
  }
}
