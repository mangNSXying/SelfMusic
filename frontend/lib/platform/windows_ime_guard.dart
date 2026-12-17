import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../utils/focus_utils.dart';

/// Windows 窗口的输入法（IME）关联守卫：按焦点给窗口切换「有没有输入法」。
///
/// 背景（flutter/flutter#181313）：Flutter Windows 引擎在没有任何 TextField
/// 聚焦时仍保持窗口的 IME 上下文关联，中文输入法处于中文模式时字母键会先被
/// IME 转成 WM_IME_* 组合消息吞掉，Dart 收不到 KeyDownEvent——窗口内单键
/// 快捷键（Q/P/R/L/T/Space 等）失效，只有手动切到英文输入法才能用。
///
/// Windows 的 IME 绑在 HWND 的 HIMC 上，Flutter 只有一个 view 窗口，无法给
/// 主窗口和输入框各挂独立 IME；这里按焦点切换这一个窗口的 IME 关联，得到
/// 用户视角的两套输入环境：
/// - 非文本输入：解绑（ImmAssociateContextEx(hwnd, NULL, 0)），按键原样到达
///   Flutter，任何中文/日文/韩文输入法下快捷键都直接生效；
/// - 文本输入：恢复默认上下文（IACE_DEFAULT），用户当前输入法与中英文模式、
///   候选窗全部照旧。
///
/// 原生侧通道实现在 `windows/runner/flutter_window.cpp`；非 Windows 平台
/// 默认 no-op。
class WindowsImeGuard {
  WindowsImeGuard({
    Listenable? focusSource,
    bool Function()? isTextInputFocused,
    Future<void> Function(bool active)? setTextInputActive,
    bool? enabled,
  })  : _focusSource = focusSource ?? FocusManager.instance,
        _isTextInputFocused = isTextInputFocused ?? primaryFocusIsTextInput,
        _setTextInputActive = setTextInputActive ?? _defaultSetTextInputActive,
        _enabled = enabled ?? _isWindows;

  static const MethodChannel _channel =
      MethodChannel('com.shamiko.selfmusic/ime');

  static bool get _isWindows => !kIsWeb && Platform.isWindows;

  final Listenable _focusSource;
  final bool Function() _isTextInputFocused;
  final Future<void> Function(bool active) _setTextInputActive;
  final bool _enabled;

  bool _attached = false;
  bool _disposed = false;

  /// 最近一次下发的目标态；null 表示还没下发过。用于跳过重复状态。
  bool? _lastActive;

  static Future<void> _defaultSetTextInputActive(bool active) async {
    try {
      final ok =
          await _channel.invokeMethod<bool>('setTextInputActive', active);
      debugPrint('[ime] setTextInputActive($active) ok=$ok');
    } catch (e) {
      // 平台通道缺失（测试/非 Windows 构建）或原生侧异常：不影响功能。
      debugPrint('[ime] setTextInputActive($active) 失败: $e');
    }
  }

  /// 开始监听焦点变化并同步一次当前状态（幂等）。
  void attach() {
    if (!_enabled || _attached || _disposed) return;
    _attached = true;
    _focusSource.addListener(_onFocusChanged);
    _sync();
  }

  /// 手动同步一次。[force] 为 true 时即使状态没变也重发——窗口重新获得系统
  /// 焦点时用（输入框仍聚焦但 TSF/IMM 关联可能已陈旧，重发 IACE_DEFAULT
  /// 刷新，规避 flutter/flutter#190042）。
  void sync({bool force = false}) => _sync(force: force);

  void _onFocusChanged() => _sync();

  void _sync({bool force = false}) {
    if (!_attached || _disposed) return;
    final active = _isTextInputFocused();
    if (!force && active == _lastActive) return;
    _lastActive = active;
    _setTextInputActive(active).catchError((Object e) {
      debugPrint('[ime] 切换输入法关联失败: $e');
    });
  }

  /// 停止监听并恢复窗口默认 IME 关联（退出时不能把窗口留在解绑态）。
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (!_attached) return;
    _attached = false;
    _focusSource.removeListener(_onFocusChanged);
    _setTextInputActive(true).catchError((Object _) {});
  }
}
