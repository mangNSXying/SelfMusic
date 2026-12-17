import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/platform/windows_ime_guard.dart';

/// Windows 输入法隔离守卫：按焦点切换窗口 IME 关联。
///
/// 非文本输入 → 解绑（false），按键原样到达 Flutter，中文输入法下单键快捷键
/// 才能触发；文本输入聚焦 → 恢复默认上下文（true），中文输入照旧。
class _FakeFocus extends ChangeNotifier {
  bool textInputFocused = false;

  void setTextInputFocused(bool value) {
    textInputFocused = value;
    notifyListeners();
  }
}

void main() {
  test('焦点切换：非文本输入解绑、文本输入恢复，状态不变不重发', () {
    final focus = _FakeFocus();
    final sent = <bool>[];
    final guard = WindowsImeGuard(
      focusSource: focus,
      isTextInputFocused: () => focus.textInputFocused,
      setTextInputActive: (active) async => sent.add(active),
      enabled: true,
    );

    guard.attach();
    expect(sent, [false], reason: '启动时不在文本输入，应解绑 IME');

    focus.setTextInputFocused(false);
    expect(sent, [false], reason: '状态未变不重复下发');

    focus.setTextInputFocused(true);
    expect(sent, [false, true], reason: '文本输入聚焦应恢复默认 IME');

    focus.setTextInputFocused(true);
    expect(sent, [false, true], reason: '同一状态重复通知不重发');

    focus.setTextInputFocused(false);
    expect(sent, [false, true, false], reason: '离开文本输入重新解绑');

    guard.dispose();
    expect(sent, [false, true, false, true], reason: '销毁时恢复默认 IME 关联');

    focus.setTextInputFocused(true);
    expect(sent, [false, true, false, true], reason: '销毁后不再响应焦点变化');
  });

  test('force 同步：状态未变也重发（窗口重获焦点刷新陈旧关联）', () {
    final focus = _FakeFocus();
    final sent = <bool>[];
    final guard = WindowsImeGuard(
      focusSource: focus,
      isTextInputFocused: () => focus.textInputFocused,
      setTextInputActive: (active) async => sent.add(active),
      enabled: true,
    );
    guard.attach();
    guard.sync(force: true);
    expect(sent, [false, false]);

    focus.setTextInputFocused(true);
    expect(sent, [false, false, true]);
    guard.sync(force: true);
    expect(sent, [false, false, true, true]);
    guard.dispose();
  });

  test('未启用平台（非 Windows）：不监听也不下发', () {
    final focus = _FakeFocus();
    final sent = <bool>[];
    final guard = WindowsImeGuard(
      focusSource: focus,
      isTextInputFocused: () => focus.textInputFocused,
      setTextInputActive: (active) async => sent.add(active),
      enabled: false,
    );

    guard.attach();
    focus.setTextInputFocused(true);
    guard.sync(force: true);
    guard.dispose();

    expect(sent, isEmpty);
  });

  test('同步异常不影响后续焦点切换', () async {
    final focus = _FakeFocus();
    final sent = <bool>[];
    final guard = WindowsImeGuard(
      focusSource: focus,
      isTextInputFocused: () => focus.textInputFocused,
      setTextInputActive: (active) async {
        sent.add(active);
        if (!active) throw StateError('channel missing');
      },
      enabled: true,
    );

    guard.attach();
    focus.setTextInputFocused(true);
    await Future<void>.delayed(Duration.zero);
    expect(sent, [false, true]);
    guard.dispose();
    expect(sent, [false, true, true]);
  });
}
