import 'package:flutter/material.dart';

import '../layout/screen_metrics.dart';
import '../services/haptics.dart';
import '../theme/app_spacing.dart';
import '../utils/duration_format.dart';
import '../utils/weight_curve.dart';
import 'app_dialog_actions.dart';
import 'app_toast.dart';
import 'settings_tile.dart';
import 'single_choice_group.dart';
import 'weight_curve_editor.dart';
import 'wheel_picker_dialog.dart';

/// 「时长增益」弹窗：开关 + 曲线为一组，控制点列表为另一组。
///
/// 布局自适应：宽屏（[isWideWindow]）左右并排（左图右列表），窄屏上下堆叠。
/// 窄屏时打开弹窗给一次 toast「横屏调整更佳」，不占版面、不重复打扰。
Future<void> showWeightCurveDialog(
  BuildContext context, {
  required bool initialEnabled,
  required List<Map<String, Object?>> initialPoints,
  required double initialMaxSec,
  required void Function(
    bool enabled,
    List<Map<String, Object?>> points,
    double maxSec,
  ) onSaved,
}) {
  return showDialog<void>(
    context: context,
    builder: (c) => _WeightCurveDialog(
      initialEnabled: initialEnabled,
      initialPoints: initialPoints,
      initialMaxSec: initialMaxSec,
      onSaved: onSaved,
    ),
  );
}

class _WeightCurveDialog extends StatefulWidget {
  const _WeightCurveDialog({
    required this.initialEnabled,
    required this.initialPoints,
    required this.initialMaxSec,
    required this.onSaved,
  });

  final bool initialEnabled;
  final List<Map<String, Object?>> initialPoints;
  final double initialMaxSec;
  final void Function(
    bool enabled,
    List<Map<String, Object?>> points,
    double maxSec,
  ) onSaved;

  @override
  State<_WeightCurveDialog> createState() => _WeightCurveDialogState();
}

class _WeightCurveDialogState extends State<_WeightCurveDialog> {
  late bool _enabled;
  late List<WeightCurvePoint> _points;
  late double _maxSec;
  int? _selected;

  /// 宽屏右栏（或窄屏列表块）宽度。
  static const double _sideWidth = 232;

  @override
  void initState() {
    super.initState();
    _enabled = widget.initialEnabled;
    _maxSec = WeightCurve.clampMaxSec(widget.initialMaxSec);
    _points = WeightCurve.fromSettings(
      true,
      widget.initialPoints,
      maxSec: _maxSec,
    ).points;
    if (_points.isNotEmpty) _selected = 0;
  }

  /// 窄屏提示：不能在 [initState] 里读 `MediaQuery`（继承依赖尚未建立），
  /// 放到首帧后弹一次 toast——不占版面，也不随窗口变化重复打扰。
  bool _landscapeHintShown = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_landscapeHintShown) return;
    _landscapeHintShown = true;
    if (isWideWindow(MediaQuery.sizeOf(context))) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      AppToast.show('横屏调整更佳', isError: false, ms: 2000);
    });
  }

  void _setPoints(List<WeightCurvePoint> points) {
    final normalized =
        WeightCurve.normalizePoints(points, maxSec: _maxSec);
    setState(() {
      _points = normalized;
      if (_selected != null && _selected! >= normalized.length) {
        _selected = normalized.isEmpty ? null : normalized.length - 1;
      }
    });
  }

  void _updatePoint(int index, {double? sec, double? factor}) {
    if (index < 0 || index >= _points.length) return;
    final updated = [..._points];
    updated[index] = _points[index].copyWith(sec: sec, factor: factor);
    _setPoints(updated);
  }

  void _deletePoint(int index) {
    if (_points.length <= 1) return;
    final updated = [..._points]..removeAt(index);
    _setPoints(updated);
    setState(() => _selected = null);
    Haptics.fire(HapticStrength.light);
  }

  void _addPoint() {
    if (_points.length >= WeightCurve.maxPoints) {
      AppToast.show('最多 ${WeightCurve.maxPoints} 个控制点', isError: false);
      return;
    }
    // 新点落在曲线右侧空处，倍率取末点（无末点取中性 1.0）。
    final lastSec = _points.isEmpty ? 0.0 : _points.last.sec;
    final nextSec = (lastSec + _maxSec / 4).clamp(0.0, _maxSec).toDouble();
    final factor =
        _points.isEmpty ? WeightCurve.neutralFactor : _points.last.factor;
    _setPoints([..._points, WeightCurvePoint(sec: nextSec, factor: factor)]);
    setState(() => _selected = _points.length - 1);
    Haptics.fire(HapticStrength.light);
  }

  void _reset() {
    // 重置回「中性曲线」：单个 ×1.0 点，等价于全程不削弱。
    setState(() {
      _points = const [
        WeightCurvePoint(sec: 0, factor: WeightCurve.neutralFactor),
      ];
      _selected = 0;
    });
    Haptics.fire(HapticStrength.light);
  }

  void _applyPreset(WeightCurvePreset preset) {
    final lastSec = preset.points.isEmpty ? 0.0 : preset.points.last.sec;
    setState(() {
      if (lastSec > _maxSec) {
        _maxSec = WeightCurve.clampMaxSec(lastSec);
      }
      _points = WeightCurve.normalizePoints(preset.points, maxSec: _maxSec);
      _selected = _points.isEmpty ? null : 0;
    });
  }

  Future<void> _pickMaxSec() async {
    final current = _maxSec.round();
    final picked = await showNumberWheelDialog(
      context: context,
      title: '时间上限',
      value: current,
      values: wheelRange(
        WeightCurve.minMaxSec.round(),
        WeightCurve.maxMaxSec.round(),
        300,
      ),
      labelOf: (sec) => formatDuration(sec),
      hint: '曲线图横轴画到该时长；更长的歌取末点倍率',
    );
    if (picked == null || !mounted) return;
    setState(() {
      _maxSec = picked.toDouble();
      // 上限变小时，超出的控制点钳回右缘（normalize 会处理顺序与间隔）。
      _points = WeightCurve.normalizePoints(_points, maxSec: _maxSec);
      if (_selected != null && _selected! >= _points.length) {
        _selected = _points.isEmpty ? null : _points.length - 1;
      }
    });
  }

  Future<void> _pickPointSec(int index) async {
    if (index < 0 || index >= _points.length) return;
    final current = _points[index].sec.round().clamp(0, _maxSec.round());
    final picked = await showNumberWheelDialog(
      context: context,
      title: '时长',
      value: current,
      values: wheelRange(0, _maxSec.round(), 5),
      labelOf: (sec) => formatDuration(sec),
    );
    if (picked == null || !mounted) return;
    _updatePoint(index, sec: picked.toDouble());
  }

  Future<void> _pickPointFactor(int index) async {
    if (index < 0 || index >= _points.length) return;
    final current = (_points[index].factor * 100).round();
    final picked = await showNumberWheelDialog(
      context: context,
      title: '系数',
      value: current,
      values: wheelRange(50, 150, 5),
      labelOf: (v) => '×${(v / 100).toStringAsFixed(2)}',
    );
    if (picked == null || !mounted) return;
    _updatePoint(index, factor: picked / 100);
  }

  @override
  Widget build(BuildContext context) {
    final wide = isWideWindow(MediaQuery.sizeOf(context));
    final graph = _buildGraphGroup(context);
    final list = _buildPointListGroup(context);
    return AlertDialog(
      title: const Text('时长增益'),
      contentPadding: const EdgeInsets.fromLTRB(
          kSpace16, kSpace12, kSpace16, kSpace8),
      content: SizedBox(
        width: wide ? 680 : 320,
        child: SingleChildScrollView(
          child: wide
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: graph),
                    const SizedBox(width: kSpace16),
                    SizedBox(width: _sideWidth, child: list),
                  ],
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    graph,
                    const SizedBox(height: kSpace16),
                    list,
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
          ], _maxSec);
          Navigator.of(context).pop();
        },
      ),
    );
  }

  /// 第一组：曲线开关 + 预设 + 可编辑折线图 + 时间上限。
  Widget _buildGraphGroup(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final matched = WeightCurve.matchingPreset(_points);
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
        Opacity(
          opacity: _enabled ? 1 : 0.38,
          child: IgnorePointer(
            ignoring: !_enabled,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: kSpace16),
                  child: Row(
                    children: [
                      Text(
                        '预设',
                        style: Theme.of(context).textTheme.labelLarge?.copyWith(
                              color: cs.onSurface,
                              fontWeight: FontWeight.w600,
                            ),
                      ),
                      const SizedBox(width: kSpace8),
                      if (matched == null)
                        Text(
                          _points.isEmpty ? '未设置' : '自定义',
                          style: TextStyle(
                            fontSize: 12,
                            color: _points.isEmpty
                                ? cs.onSurfaceVariant
                                : cs.primary,
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: kSpace4),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: kSpace16),
                  child: SingleChoiceGroup<String>(
                    options: [
                      for (final p in WeightCurve.presets)
                        SingleChoiceOption(value: p.name, label: p.name),
                    ],
                    value: matched?.name,
                    onChanged: (name) {
                      final preset =
                          WeightCurve.presets.firstWhere((e) => e.name == name);
                      _applyPreset(preset);
                    },
                  ),
                ),
                const SizedBox(height: kSpace12),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: kSpace16),
                  child: WeightCurveEditor(
                    points: _points,
                    enabled: _enabled,
                    maxSec: _maxSec,
                    selectedIndex: _selected,
                    onSelect: (i) => setState(() => _selected = i),
                    onChanged: _setPoints,
                    onLimitReached: () => AppToast.show(
                      '最多 ${WeightCurve.maxPoints} 个控制点',
                      isError: false,
                    ),
                  ),
                ),
                // 时间上限：横轴画到该时长，放在图正下方（属于「图」的一部分）。
                SettingsTile.value(
                  title: '时间上限',
                  description: '曲线图横轴画到该时长',
                  value: formatDuration(_maxSec.round()),
                  onTap: _pickMaxSec,
                ),
                if (_points.isEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                        kSpace16, 0, kSpace16, 0),
                    child: Text(
                      '点图中任意位置添加控制点',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: cs.onSurface.withValues(alpha: 0.6),
                          ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// 第二组：**列出所有控制点**，一个点一行（时长 / 系数 / 删除）。
  Widget _buildPointListGroup(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Opacity(
      opacity: _enabled ? 1 : 0.38,
      child: IgnorePointer(
        ignoring: !_enabled,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '控制点',
                    style: Theme.of(context).textTheme.labelLarge?.copyWith(
                          color: cs.onSurface,
                          fontWeight: FontWeight.w600,
                        ),
                  ),
                ),
                Text(
                  '${_points.length}/${WeightCurve.maxPoints}',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                ),
              ],
            ),
            const SizedBox(height: kSpace4),
            if (_points.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: kSpace8),
                child: Text(
                  '尚未添加控制点，点图中空白处新增',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                ),
              )
            else
              ConstrainedBox(
                // 8 行 × 约 48 高；超出可滚，避免窄屏把弹窗撑爆。
                constraints: const BoxConstraints(maxHeight: 240),
                child: ListView.builder(
                  shrinkWrap: true,
                  padding: EdgeInsets.zero,
                  itemCount: _points.length,
                  itemBuilder: (context, i) => _PointRow(
                    index: i,
                    point: _points[i],
                    selected: _selected == i,
                    canDelete: _points.length > 1,
                    onTap: () {
                      setState(() => _selected = i);
                      Haptics.fire(HapticStrength.selection);
                    },
                    onEditSec: () => _pickPointSec(i),
                    onEditFactor: () => _pickPointFactor(i),
                    onDelete: () => _deletePoint(i),
                  ),
                ),
              ),
            const SizedBox(height: kSpace4),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: _addPoint,
                child: const Text('添加控制点'),
              ),
            ),
            Text(
              '拖动线上圆点调整曲线\n拖出图外松手删除该点',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 控制点列表的一行：序号 + 时长 + 系数 + 删除。
class _PointRow extends StatelessWidget {
  const _PointRow({
    required this.index,
    required this.point,
    required this.selected,
    required this.canDelete,
    required this.onTap,
    required this.onEditSec,
    required this.onEditFactor,
    required this.onDelete,
  });

  final int index;
  final WeightCurvePoint point;
  final bool selected;
  final bool canDelete;
  final VoidCallback onTap;
  final VoidCallback onEditSec;
  final VoidCallback onEditFactor;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: selected
          ? cs.primary.withValues(alpha: 0.10)
          : Colors.transparent,
      borderRadius: BorderRadius.circular(kRadius8),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(kRadius8),
        child: Padding(
          padding: const EdgeInsets.symmetric(
              horizontal: kSpace8, vertical: kSpace4),
          child: Row(
            children: [
              SizedBox(
                width: 18,
                child: Text(
                  '${index + 1}',
                  style: TextStyle(
                    fontSize: 12,
                    color: cs.onSurfaceVariant,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w400,
                  ),
                ),
              ),
              Expanded(
                child: InkWell(
                  onTap: onEditSec,
                  child: Text(
                    formatDuration(point.sec.round()),
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
              ),
              InkWell(
                onTap: onEditFactor,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: kSpace4),
                  child: Text(
                    '×${point.factor.toStringAsFixed(2)}',
                    style: TextStyle(fontSize: 13, color: cs.primary),
                  ),
                ),
              ),
              IconButton(
                tooltip: '删除此点',
                visualDensity: VisualDensity.compact,
                iconSize: 18,
                onPressed: canDelete ? onDelete : null,
                icon: const Icon(Icons.close),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
