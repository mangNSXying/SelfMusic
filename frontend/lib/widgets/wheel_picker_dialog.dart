import 'package:flutter/cupertino.dart' show CupertinoPicker;
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/haptics.dart';
import 'app_dialog_actions.dart';
import '../theme/app_spacing.dart';

/// 滚轮的一列：只负责展示文案，值由 [showWheelPickerDialog] 的 resultOf 反算。
///
/// [title] 为列标题（如「最小」「最大」）；[input] 非空时，中央选中项会叠一个
/// 可编辑输入框，输入值吸附到最近档位（见 [WheelColumnInput]）。
class WheelColumn {
  const WheelColumn({required this.labels, this.title, this.input});

  final List<String> labels;
  final String? title;
  final WheelColumnInput? input;
}

/// 滚轮内联输入配置：中央选中项可直接键入数字，失焦/回车时吸附到最近档位。
class WheelColumnInput {
  const WheelColumnInput({
    required this.values,
    required this.format,
    this.decimals = 0,
    this.unit = '',
  });

  /// 与所属 [WheelColumn.labels] 一一对应的档位值。
  final List<num> values;

  /// 输入框/档位的显示文本。
  final String Function(num value) format;

  /// 输入允许的小数位（0–2）。
  final int decimals;

  /// 输入框右侧单位（空串不显示）。
  final String unit;
}

/// 通用滚轮选择弹窗：支持多列、校验、键盘操作与可选的内联数字输入。
///
/// 键盘：↑/↓ 逐项，PgUp/PgDn ±10，Home/End 首尾；多列时 ←/→ 切换列，
/// Enter 确认，Esc 取消。列内输入框获得焦点时，键盘交给输入框（方向键移动光标）。
///
/// [normalizeIndices] 在任一列档位变化后调用，用于联动修正其它列（例如范围
/// 筛选的最小值不得超过最大值）；返回修正后的完整下标列表。
Future<T?> showWheelPickerDialog<T>({
  required BuildContext context,
  required String title,
  required List<WheelColumn> columns,
  required List<int> initialIndices,
  required T Function(List<int> indices) resultOf,
  List<int> Function(int column, List<int> indices)? normalizeIndices,
  bool Function(T value)? valid,
  String? hint,
}) {
  assert(columns.isNotEmpty);
  assert(columns.length == initialIndices.length);
  for (final column in columns) {
    assert(column.labels.isNotEmpty);
    if (column.input != null) {
      assert(column.input!.values.length == column.labels.length);
    }
  }
  return showDialog<T>(
    context: context,
    builder: (c) => _WheelPickerDialog<T>(
      title: title,
      columns: columns,
      initialIndices: initialIndices,
      resultOf: resultOf,
      normalizeIndices: normalizeIndices,
      valid: valid,
      hint: hint,
    ),
  );
}

/// 单列整数滚轮。
///
/// 会自动把 [value] 并入候选列表，兼容旧数据中不在档位内的值；未改动直接
/// 确认时原值保留。
Future<int?> showNumberWheelDialog({
  required BuildContext context,
  required String title,
  required int value,
  required List<int> values,
  required String Function(int value) labelOf,
  String? hint,
}) {
  assert(values.isNotEmpty);
  final merged = <int>{...values, value}.toList()..sort();
  return showWheelPickerDialog<int>(
    context: context,
    title: title,
    columns: [
      WheelColumn(labels: [for (final v in merged) labelOf(v)]),
    ],
    initialIndices: [merged.indexOf(value)],
    resultOf: (indices) => merged[indices.first],
    hint: hint,
  );
}

/// [min, max] 闭区间、步进 [step] 的整数序列（含两端）。
List<int> wheelRange(int min, int max, int step) {
  assert(step > 0);
  return [for (var v = min; v <= max; v += step) v];
}

class _WheelPickerDialog<T> extends StatefulWidget {
  const _WheelPickerDialog({
    required this.title,
    required this.columns,
    required this.initialIndices,
    required this.resultOf,
    required this.normalizeIndices,
    required this.valid,
    required this.hint,
  });

  final String title;
  final List<WheelColumn> columns;
  final List<int> initialIndices;
  final T Function(List<int> indices) resultOf;
  final List<int> Function(int column, List<int> indices)? normalizeIndices;
  final bool Function(T value)? valid;
  final String? hint;

  @override
  State<_WheelPickerDialog<T>> createState() => _WheelPickerDialogState<T>();
}

class _WheelPickerDialogState<T> extends State<_WheelPickerDialog<T>> {
  late final List<int> _indices;
  late final List<FixedExtentScrollController> _controllers;
  late final List<TextEditingController?> _inputControllers;
  late final List<FocusNode?> _inputFocus;
  final FocusNode _focusNode = FocusNode(debugLabel: 'wheel-picker-dialog');
  int _activeColumn = 0;

  @override
  void initState() {
    super.initState();
    _indices = [
      for (var c = 0; c < widget.columns.length; c++)
        _clampIndex(widget.initialIndices[c], c),
    ];
    _controllers = [
      for (final index in _indices)
        FixedExtentScrollController(initialItem: index),
    ];
    _inputControllers = [
      for (var c = 0; c < widget.columns.length; c++)
        _initialInputController(c),
    ];
    _inputFocus = [
      for (var c = 0; c < widget.columns.length; c++)
        widget.columns[c].input == null
            ? null
            : FocusNode(debugLabel: 'wheel-input-$c'),
    ];
    for (var c = 0; c < widget.columns.length; c++) {
      final node = _inputFocus[c];
      if (node == null) continue;
      node.addListener(() {
        if (!mounted) return;
        if (node.hasFocus) {
          setState(() => _activeColumn = c);
          final controller = _inputControllers[c]!;
          controller.selection = TextSelection(
            baseOffset: 0,
            extentOffset: controller.text.length,
          );
        } else {
          _commitInput(c);
        }
      });
    }
  }

  TextEditingController? _initialInputController(int column) {
    final input = widget.columns[column].input;
    if (input == null) return null;
    return TextEditingController(
      text: input.format(input.values[_indices[column]]),
    );
  }

  int _clampIndex(int index, int column) {
    final max = widget.columns[column].labels.length - 1;
    if (index < 0) return 0;
    if (index > max) return max;
    return index;
  }

  @override
  void dispose() {
    for (final controller in _controllers) {
      controller.dispose();
    }
    for (final controller in _inputControllers) {
      controller?.dispose();
    }
    for (final node in _inputFocus) {
      node?.dispose();
    }
    _focusNode.dispose();
    super.dispose();
  }

  T get _value => widget.resultOf(_indices);

  bool get _valid => widget.valid?.call(_value) ?? true;

  bool get _inputFocused => _inputFocus.any((node) => node?.hasFocus ?? false);

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    // 输入框拥有焦点时把键盘交给输入框（方向键编辑光标）；Esc 仍可关闭。
    if (_inputFocused) {
      if (key == LogicalKeyboardKey.escape) {
        Navigator.of(context).pop();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      _move(-1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      _move(1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.pageUp) {
      _move(-10);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.pageDown) {
      _move(10);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.home) {
      _jump(0);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.end) {
      _jump(widget.columns[_activeColumn].labels.length - 1);
      return KeyEventResult.handled;
    }
    if (widget.columns.length > 1) {
      if (key == LogicalKeyboardKey.arrowLeft) {
        _switchColumn(-1);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowRight) {
        _switchColumn(1);
        return KeyEventResult.handled;
      }
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      if (_valid) _confirm();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      Navigator.of(context).pop();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _move(int delta) {
    final current = _indices[_activeColumn];
    _select(_clampIndex(current + delta, _activeColumn));
  }

  void _jump(int index) => _select(_clampIndex(index, _activeColumn));

  void _select(int next) => _applyIndex(_activeColumn, next);

  /// 应用某列的新档位，并让 [WheelColumnInput] 输入框同步；[normalizeIndices]
  /// 可联动修正其它列（如范围的最小/最大顺序）。
  void _applyIndex(int column, int index) {
    final clamped = _clampIndex(index, column);
    final next = List<int>.of(_indices)..[column] = clamped;
    final adjusted =
        widget.normalizeIndices?.call(column, next) ?? next;
    final normalized = [
      for (var c = 0; c < adjusted.length; c++) _clampIndex(adjusted[c], c),
    ];
    var changed = false;
    for (var c = 0; c < normalized.length; c++) {
      if (normalized[c] != _indices[c]) {
        changed = true;
        break;
      }
    }
    if (!changed) {
      _syncInputText(column);
      return;
    }
    Haptics.fire(HapticStrength.selection);
    setState(() {
      _indices.setAll(0, normalized);
      _activeColumn = column;
    });
    for (var c = 0; c < normalized.length; c++) {
      final controller = _controllers[c];
      if (controller.hasClients && controller.selectedItem != normalized[c]) {
        controller.animateToItem(
          normalized[c],
          duration: const Duration(milliseconds: 100),
          curve: Curves.easeOut,
        );
      }
      _syncInputText(c);
    }
  }

  /// 把输入框文本解析为最近的滚轮档位；非法输入回退当前档位。
  void _commitInput(int column) {
    final input = widget.columns[column].input;
    final controller = _inputControllers[column];
    if (input == null || controller == null) return;
    final parsed = double.tryParse(controller.text.trim().replaceAll(',', '.'));
    if (parsed == null) {
      _syncInputText(column);
      return;
    }
    var value =
        parsed.clamp(input.values.first, input.values.last).toDouble();
    var factor = 1;
    for (var i = 0; i < input.decimals; i++) {
      factor *= 10;
    }
    value = (value * factor).round() / factor;
    var best = 0;
    var bestDiff = (input.values[0] - value).abs();
    for (var i = 1; i < input.values.length; i++) {
      final diff = (input.values[i] - value).abs();
      if (diff < bestDiff) {
        best = i;
        bestDiff = diff;
      }
    }
    _applyIndex(column, best);
    _syncInputText(column);
  }

  void _commitAllInputs() {
    for (var c = 0; c < widget.columns.length; c++) {
      if (widget.columns[c].input != null) _commitInput(c);
    }
  }

  void _syncInputText(int column) {
    final input = widget.columns[column].input;
    final controller = _inputControllers[column];
    if (input == null || controller == null) return;
    final text = input.format(input.values[_indices[column]]);
    if (controller.text == text) return;
    controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  void _switchColumn(int delta) {
    final count = widget.columns.length;
    setState(() => _activeColumn = (_activeColumn + delta + count) % count);
  }

  void _confirm() {
    _commitAllInputs();
    if (!_valid) return;
    Navigator.of(context).pop(_value);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDesktop = defaultTargetPlatform == TargetPlatform.linux ||
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.macOS;
    final keyHint = widget.columns.length > 1 ? '↑↓ 选择 · ←→ 切换列' : '↑↓ 选择';
    final hint = widget.hint ?? (isDesktop ? keyHint : null);
    final hasTitles = widget.columns.any((column) => column.title != null);
    return AlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: widget.columns.length > 1 ? 360 : 320,
        height: 236,
        child: Focus(
          focusNode: _focusNode,
          autofocus: true,
          onKeyEvent: _onKeyEvent,
          child: Column(
            children: [
              if (hasTitles) ...[
                Row(
                  children: [
                    for (final column in widget.columns)
                      Expanded(
                        child: Center(
                          child: Text(
                            column.title ?? '',
                            style: TextStyle(
                              fontSize: 12,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: kSpace4),
              ],
              Expanded(
                child: Row(
                  children: [
                    for (var c = 0; c < widget.columns.length; c++)
                      Expanded(
                        child: Stack(
                          alignment: Alignment.center,
                          children: [
                            SizedBox.expand(
                              child: Listener(
                                onPointerDown: (_) {
                                  if (_activeColumn != c) {
                                    setState(() => _activeColumn = c);
                                  }
                                  _focusNode.requestFocus();
                                },
                                child: CupertinoPicker(
                                  scrollController: _controllers[c],
                                  itemExtent: 40,
                                  magnification: 1.15,
                                  onSelectedItemChanged: (i) {
                                    if (_indices[c] != i) {
                                      _applyIndex(c, i);
                                    }
                                  },
                                  children: [
                                    for (var i = 0;
                                        i < widget.columns[c].labels.length;
                                        i++)
                                      Center(
                                        child: Text(
                                          widget.columns[c].labels[i],
                                          style: TextStyle(
                                            fontSize: 17,
                                            color: widget.columns[c].input !=
                                                        null &&
                                                    i == _indices[c]
                                                ? Colors.transparent
                                                : _activeColumn == c
                                                    ? cs.onSurface
                                                    : cs.onSurfaceVariant,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                            if (widget.columns[c].input != null)
                              _buildInlineInput(c),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: kSpace4),
              if (hint != null)
                Text(
                  hint,
                  style: TextStyle(
                    fontSize: 11,
                    color: cs.onSurface.withValues(alpha: 0.5),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: appDialogActions(
        context,
        confirmLabel: '确定',
        confirmEnabled: _valid,
        onCancel: () => Navigator.of(context).pop(),
        onConfirm: _confirm,
      ),
    );
  }

  Widget _buildInlineInput(int column) {
    final input = widget.columns[column].input!;
    final cs = Theme.of(context).colorScheme;
    final unitStyle = TextStyle(fontSize: 11, color: cs.onSurfaceVariant);
    final hasUnit = input.unit.isNotEmpty;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (hasUnit) ...[
          // 单位是右侧后缀，不能把数字挤偏：左侧放一个等宽不可见占位，
          // 让中间输入框本身对齐列中心（数字才是视觉主体）。
          ExcludeSemantics(
            child: Opacity(
              opacity: 0,
              child: Text(input.unit, style: unitStyle),
            ),
          ),
          const SizedBox(width: kSpace4),
        ],
        SizedBox(
          width: 92,
          height: 40,
          child: TextField(
            controller: _inputControllers[column],
            focusNode: _inputFocus[column],
            textAlign: TextAlign.center,
            textAlignVertical: TextAlignVertical.center,
            style: TextStyle(
              fontSize: 17,
              fontWeight: FontWeight.w600,
              color: cs.onSurface,
            ),
            keyboardType: TextInputType.numberWithOptions(
                decimal: input.decimals > 0),
            textInputAction: TextInputAction.done,
            inputFormatters: [
              FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
            ],
            decoration: InputDecoration(
              isDense: true,
              // 全站输入框默认 filled（surface 白底）；内联滚轮输入要透出
              // 选中档位的底色，这里显式关掉填充。
              filled: false,
              fillColor: Colors.transparent,
              contentPadding: EdgeInsets.zero,
              border: InputBorder.none,
              enabledBorder: const UnderlineInputBorder(
                borderSide: BorderSide(color: Colors.transparent, width: 2),
              ),
              focusedBorder: UnderlineInputBorder(
                borderSide: BorderSide(color: cs.primary, width: 2),
              ),
            ),
            onSubmitted: (_) {
              _commitInput(column);
              _confirm();
            },
          ),
        ),
        if (hasUnit) ...[
          const SizedBox(width: kSpace4),
          Text(input.unit, style: unitStyle),
        ],
      ],
    );
  }
}
