import 'package:flutter/material.dart';

import '../layout/screen_metrics.dart';
import '../services/haptics.dart';
import '../theme/app_spacing.dart';
import '../utils/duration_format.dart';
import '../utils/weight_curve.dart';
import 'app_dialog_actions.dart';
import 'settings_tile.dart';
import 'weight_curve_editor.dart';
import 'wheel_picker_dialog.dart';

/// 「时长增益」弹窗：开关与曲线为一组，选中节点的读数为另一组。
///
/// 布局自适应：宽屏（[isWideWindow]）左右并排（左图右读数），窄屏上下堆叠，
/// 窄屏时图上方额外给一行「横屏调整更佳」提示。窗口跨阈值即时重排。
Future<void> showWeightCurveDialog(
  BuildContext context, {
  required bool initialEnabled,
  required List<Map<String, Object?>> initialPoints,
  required void Function(bool enabled, List<Map<String, Object?>> points)
      onSaved,
}) {
  return showDialog<void>(
    context: context,
    builder: (c) => _WeightCurveDialog(
      initialEnabled: initialEnabled,
      initialPoints: initialPoints,
      onSaved: onSaved,
    ),
  );
}

class _WeightCurveDialog extends StatefulWidget {
  const _WeightCurveDialog({
    required this.initialEnabled,
    required this.initialPoints,
    required this.onSaved,
  });

  final bool initialEnabled;
  final List<Map<String, Object?>> initialPoints;
  final void Function(bool enabled, List<Map<String, Object?>> points) onSaved;

  @override
  State<_WeightCurveDialog> createState() => _WeightCurveDialogState();
}

class _WeightCurveDialogState extends State<_WeightCurveDialog> {
  late bool _enabled;
  late List<WeightCurvePoint> _points;
  int? _selected;

  /// 宽屏右栏（或窄屏读数块）宽度。
  static const double _sideWidth = 224;

  @override
  void initState() {
    super.initState();
    _enabled = widget.initialEnabled;
    _points = WeightCurve.fromSettings(true, widget.initialPoints).points;
    if (_points.isNotEmpty) _selected = 0;
  }

  void _setPoints(List<WeightCurvePoint> points) {
    final normalized = WeightCurve.normalizePoints(points);
    setState(() {
      _points = normalized;
      if (_selected != null && _selected! >= normalized.length) {
        _selected = normalized.isEmpty ? null : normalized.length - 1;
      }
    });
  }

  void _updateSelected({double? sec, double? factor}) {
    final i = _selected;
    if (i == null || i < 0 || i >= _points.length) return;
    final updated = [..._points];
    updated[i] = _points[i].copyWith(sec: sec, factor: factor);
    _setPoints(updated);
  }

  void _deleteSelected() {
    final i = _selected;
    if (i == null || _points.length <= 1) return;
    final updated = [..._points]..removeAt(i);
    _setPoints(updated);
    setState(() => _selected = null);
    Haptics.fire(HapticStrength.light);
  }

  void _reset() {
    // 重置回「中性曲线」：单个 ×1.0 点，等价于全程不削弱。
    setState(() {
      _points = const [
        WeightCurvePoint(
          sec: WeightCurve.minSec,
          factor: WeightCurve.neutralFactor,
        ),
      ];
      _selected = 0;
    });
    Haptics.fire(HapticStrength.light);
  }

  Future<void> _pickSec() async {
    final i = _selected;
    if (i == null || i >= _points.length) return;
    final current = _points[i].sec.round();
    final picked = await showNumberWheelDialog(
      context: context,
      title: '时长',
      value: current,
      values: wheelRange(
        WeightCurve.minSec.round(),
        WeightCurve.maxSec.round(),
        5,
      ),
      labelOf: (sec) => formatDuration(sec),
    );
    if (picked == null || !mounted) return;
    _updateSelected(sec: picked.toDouble());
  }

  Future<void> _pickFactor() async {
    final i = _selected;
    if (i == null || i >= _points.length) return;
    final current = (_points[i].factor * 100).round();
    final picked = await showNumberWheelDialog(
      context: context,
      title: '系数',
      value: current,
      values: wheelRange(50, 150, 5),
      labelOf: (v) => '×${(v / 100).toStringAsFixed(2)}',
    );
    if (picked == null || !mounted) return;
    _updateSelected(factor: picked / 100);
  }

  @override
  Widget build(BuildContext context) {
    final wide = isWideWindow(MediaQuery.sizeOf(context));
    final graph = _buildGraphGroup(context);
    final readout = _buildReadoutGroup(context);
    return AlertDialog(
      title: const Text('时长增益'),
      contentPadding: const EdgeInsets.fromLTRB(
          kSpace16, kSpace12, kSpace16, kSpace8),
      content: SizedBox(
        width: wide ? 640 : 320,
        child: SingleChildScrollView(
          child: wide
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: graph),
                    const SizedBox(width: kSpace16),
                    SizedBox(width: _sideWidth, child: readout),
                  ],
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const _LandscapeHint(),
                    graph,
                    const SizedBox(height: kSpace16),
                    readout,
                  ],
                ),
        ),
      ),
      actions: appDialogActions(
        context,
        leading: [
          TextButton(
            onPressed: _reset,
            child: const Text('重置'),
          ),
        ],
        confirmLabel: '保存',
        onCancel: () => Navigator.of(context).pop(),
        onConfirm: () {
          widget.onSaved(_enabled, [
            for (final p in _points)
              {'sec': p.sec, 'factor': p.factor},
          ]);
          Navigator.of(context).pop();
        },
      ),
    );
  }

  /// 第一组：曲线开关 + 可编辑折线图。
  Widget _buildGraphGroup(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        SettingsTile.toggle(
          title: '增益曲线',
          description: '按歌曲时长调整抽样权重',
          value: _enabled,
          onChanged: (v) => setState(() => _enabled = v),
        ),
        const SizedBox(height: kSpace8),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: kSpace16),
          child: WeightCurveEditor(
            points: _points,
            enabled: _enabled,
            selectedIndex: _selected,
            onSelect: (i) => setState(() => _selected = i),
            onChanged: _setPoints,
            onLimitReached: () {
              Haptics.fire(HapticStrength.light);
              setState(() {});
            },
            onCommit: () {},
          ),
        ),
        if (_points.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(
                kSpace16, kSpace4, kSpace16, 0),
            child: Text(
              '点图中任意位置添加控制点',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context)
                        .colorScheme
                        .onSurface
                        .withValues(alpha: 0.6),
                  ),
            ),
          ),
      ],
    );
  }

  /// 第二组：选中控制点的读数与操作。
  Widget _buildReadoutGroup(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final i = _selected;
    final point = (i != null && i < _points.length) ? _points[i] : null;
    final dim = _enabled ? 1.0 : 0.38;
    final disabledAlpha = (0.38 * dim).clamp(0.0, 1.0).toDouble();
    final titleColor = cs.onSurface.withValues(alpha: _enabled ? 1 : 0.38);

    return Opacity(
      opacity: _enabled ? 1 : 0.38,
      child: IgnorePointer(
        ignoring: !_enabled,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '控制点',
              style: Theme.of(context).textTheme.labelLarge?.copyWith(
                    color: titleColor,
                    fontWeight: FontWeight.w600,
                  ),
            ),
            const SizedBox(height: kSpace4),
            if (point == null)
              Text(
                _points.isEmpty ? '尚未添加控制点' : '点击图中的点以编辑',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant
                          .withValues(alpha: disabledAlpha),
                    ),
              )
            else ...[
              SettingsTile.value(
                title: '时长',
                value: formatDuration(point.sec.round()),
                onTap: _pickSec,
              ),
              SettingsTile.value(
                title: '系数',
                value: '×${point.factor.toStringAsFixed(2)}',
                onTap: _pickFactor,
              ),
              const SizedBox(height: kSpace4),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: _points.length > 1 ? _deleteSelected : null,
                  child: const Text('删除此点'),
                ),
              ),
            ],
            const SizedBox(height: kSpace8),
            Text(
              '拖动控制点调整曲线\n点空白处新增控制点',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant
                        .withValues(alpha: disabledAlpha),
                  ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 窄屏提示：不占开关位置，只在窄屏出现一次。
class _LandscapeHint extends StatelessWidget {
  const _LandscapeHint();

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: kSpace8),
      child: Row(
        children: [
          Icon(Icons.screen_rotation, size: 16, color: cs.primary),
          const SizedBox(width: kSpace8),
          Text(
            '横屏调整更佳',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}
