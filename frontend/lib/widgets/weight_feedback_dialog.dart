import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../layout/screen_metrics.dart';
import '../services/haptics.dart';
import '../theme/app_spacing.dart';
import '../utils/weight_feedback.dart';
import 'app_dialog_actions.dart';
import 'app_toast.dart';
import 'settings_tile.dart';
import 'single_choice_group.dart';
import 'wheel_picker_dialog.dart';

/// 「跳过惩罚 / 完播增益 / 点播增益」通用弹窗：开关 + 预设 + 可编辑阶梯表。
Future<void> showWeightFeedbackDialog(
  BuildContext context, {
  required WeightFeedbackRule initialRule,
  required void Function(WeightFeedbackRule rule) onSaved,
}) {
  return showDialog<void>(
    context: context,
    builder: (c) => _WeightFeedbackDialog(
      initialRule: initialRule,
      onSaved: onSaved,
    ),
  );
}

class _WeightFeedbackDialog extends StatefulWidget {
  const _WeightFeedbackDialog({
    required this.initialRule,
    required this.onSaved,
  });

  final WeightFeedbackRule initialRule;
  final void Function(WeightFeedbackRule rule) onSaved;

  @override
  State<_WeightFeedbackDialog> createState() => _WeightFeedbackDialogState();
}

class _WeightFeedbackDialogState extends State<_WeightFeedbackDialog> {
  late bool _enabled;
  late List<WeightFeedbackStep> _steps;

  WeightFeedbackRuleKind get _kind => widget.initialRule.kind;

  @override
  void initState() {
    super.initState();
    final rule = WeightFeedback.normalizeRule(widget.initialRule);
    _enabled = rule.enabled;
    _steps = rule.steps;
  }

  void _setSteps(List<WeightFeedbackStep> steps) {
    setState(() {
      _steps = WeightFeedback.normalizeSteps(_kind, steps);
    });
  }

  void _updateStep(int index, WeightFeedbackStep step) {
    if (index < 0 || index >= _steps.length) return;
    final updated = [..._steps];
    updated[index] = step;
    _setSteps(updated);
  }

  void _pickPreset(WeightFeedbackTier tier) {
    _setSteps(WeightFeedback.presetSteps(_kind, tier));
  }

  void _reset() {
    _setSteps(WeightFeedback.presetSteps(_kind, WeightFeedbackTier.normal));
    Haptics.fire(HapticStrength.light);
  }

  void _addStep() {
    if (_steps.length >= WeightFeedback.maxSteps) {
      AppToast.show('最多 ${WeightFeedback.maxSteps} 档', isError: false);
      return;
    }
    final last = _steps.last;
    if (last.at >= 100) {
      AppToast.show('阈值已达 100%', isError: false);
      return;
    }
    final at = math.min(100, last.at + 10);
    final step = switch (_kind) {
      WeightFeedbackRuleKind.skip => WeightFeedbackStep(
          at: at,
          gain: last.gain,
          cap: last.cap ?? 1.0,
        ),
      WeightFeedbackRuleKind.complete => WeightFeedbackStep(
          at: at,
          net: math.min(100, (last.net ?? 0) + 10),
          gain: last.gain,
        ),
      WeightFeedbackRuleKind.point => WeightFeedbackStep(
          at: at,
          gain: last.gain,
        ),
    };
    _setSteps([..._steps, step]);
    Haptics.fire(HapticStrength.light);
  }

  void _deleteStep(int index) {
    if (_steps.length <= 1 || index < 0 || index >= _steps.length) return;
    final updated = [..._steps]..removeAt(index);
    _setSteps(updated);
    Haptics.fire(HapticStrength.light);
  }

  Future<void> _pickThreshold(int index) async {
    if (index < 0 || index >= _steps.length) return;
    final step = _steps[index];
    final title = switch (_kind) {
      WeightFeedbackRuleKind.skip => '跳过率',
      WeightFeedbackRuleKind.complete => '完播率',
      WeightFeedbackRuleKind.point => '点播率',
    };
    final picked = await showNumberWheelDialog(
      context: context,
      title: title,
      value: step.at,
      values: wheelRange(WeightFeedback.minThreshold,
          WeightFeedback.maxThreshold, WeightFeedback.thresholdStep),
      labelOf: (v) => '$v%',
    );
    if (picked == null || !mounted) return;
    _updateStep(
      index,
      WeightFeedbackStep(
        at: picked,
        net: step.net,
        gain: step.gain,
        cap: step.cap,
      ),
    );
  }

  Future<void> _pickNetThreshold(int index) async {
    if (_kind != WeightFeedbackRuleKind.complete ||
        index < 0 ||
        index >= _steps.length) {
      return;
    }
    final step = _steps[index];
    final picked = await showNumberWheelDialog(
      context: context,
      title: '净完播率',
      value: step.net ?? WeightFeedback.minThreshold,
      values: wheelRange(WeightFeedback.minThreshold,
          WeightFeedback.maxThreshold, WeightFeedback.thresholdStep),
      labelOf: (v) => '$v%',
    );
    if (picked == null || !mounted) return;
    _updateStep(
      index,
      WeightFeedbackStep(
        at: step.at,
        net: picked,
        gain: step.gain,
        cap: step.cap,
      ),
    );
  }

  Future<void> _pickGain(int index) async {
    if (index < 0 || index >= _steps.length) return;
    final step = _steps[index];
    final isSkip = _kind == WeightFeedbackRuleKind.skip;
    final minPercent = isSkip
        ? (WeightFeedback.minSkipGain * 100).round()
        : (WeightFeedback.minPositiveStepGain * 100).round();
    final maxPercent = isSkip
        ? (WeightFeedback.maxSkipGain * 100).round()
        : (WeightFeedback.maxPositiveStepGain * 100).round();
    final picked = await showNumberWheelDialog(
      context: context,
      title: isSkip ? '负增益' : '正增益',
      value: (step.gain * 100).round(),
      values: wheelRange(minPercent, maxPercent, WeightFeedback.gainStep),
      labelOf: (v) => '×${(v / 100).toStringAsFixed(2)}',
    );
    if (picked == null || !mounted) return;
    _updateStep(
      index,
      WeightFeedbackStep(
        at: step.at,
        net: step.net,
        gain: picked / 100,
        cap: step.cap,
      ),
    );
  }

  Future<void> _pickCap(int index) async {
    if (_kind != WeightFeedbackRuleKind.skip ||
        index < 0 ||
        index >= _steps.length) {
      return;
    }
    final step = _steps[index];
    final minPercent = (WeightFeedback.minCap * 100).round();
    final maxPercent = (WeightFeedback.maxCap * 100).round();
    final picked = await showNumberWheelDialog(
      context: context,
      title: '上限锁',
      value: ((step.cap ?? 1.0) * 100).round(),
      values: wheelRange(minPercent, maxPercent, WeightFeedback.gainStep),
      labelOf: (v) => '×${(v / 100).toStringAsFixed(2)}',
    );
    if (picked == null || !mounted) return;
    _updateStep(
      index,
      WeightFeedbackStep(
        at: step.at,
        net: step.net,
        gain: step.gain,
        cap: picked / 100,
      ),
    );
  }

  static String _fmtFactor(double v) => '×${v.toStringAsFixed(2)}';

  List<String> get _headers => switch (_kind) {
        WeightFeedbackRuleKind.skip => const ['跳过率', '负增益', '上限锁'],
        WeightFeedbackRuleKind.complete => const ['完播率', '净完播率', '正增益'],
        WeightFeedbackRuleKind.point => const ['点播率', '正增益'],
      };

  List<_StepCell> _cellsOf(int index) {
    final step = _steps[index];
    return switch (_kind) {
      WeightFeedbackRuleKind.skip => [
          _StepCell('${step.at}%', () => _pickThreshold(index)),
          _StepCell(_fmtFactor(step.gain), () => _pickGain(index)),
          _StepCell(_fmtFactor(step.cap ?? 1.0), () => _pickCap(index)),
        ],
      WeightFeedbackRuleKind.complete => [
          _StepCell('${step.at}%', () => _pickThreshold(index)),
          _StepCell('${step.net ?? 0}%', () => _pickNetThreshold(index)),
          _StepCell(_fmtFactor(step.gain), () => _pickGain(index)),
        ],
      WeightFeedbackRuleKind.point => [
          _StepCell('${step.at}%', () => _pickThreshold(index)),
          _StepCell(_fmtFactor(step.gain), () => _pickGain(index)),
        ],
    };
  }

  String get _note => switch (_kind) {
        WeightFeedbackRuleKind.skip =>
          '按跳过率命中最高一档；开播不足 ${WeightFeedback.minStarts} 次不生效，收藏歌曲豁免。',
        WeightFeedbackRuleKind.complete =>
          '完播率与净完播率需同时达标，取命中最高一档；开播不足 ${WeightFeedback.minStarts} 次不生效。\n完播与点播正增益合计封顶 ×${WeightFeedback.maxPositiveGain.toStringAsFixed(2)}。',
        WeightFeedbackRuleKind.point =>
          '按点播率命中最高一档；开播不足 ${WeightFeedback.minStarts} 次时按开播次数/${WeightFeedback.minStarts} 折算增益，不设硬门槛。\n完播与点播正增益合计封顶 ×${WeightFeedback.maxPositiveGain.toStringAsFixed(2)}。',
      };

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final wide = isWideWindow(MediaQuery.sizeOf(context));
    final matched = WeightFeedback.matchingPresetTier(_kind, _steps);
    return AlertDialog(
      title: Text(_kind.title),
      contentPadding:
          const EdgeInsets.fromLTRB(kSpace16, kSpace12, kSpace16, kSpace8),
      content: SizedBox(
        width: wide ? 460 : 320,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SettingsTile.toggle(
                title: '启用',
                description: _kind.description,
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
                    children: [
                      Padding(
                        padding:
                            const EdgeInsets.symmetric(horizontal: kSpace16),
                        child: Row(
                          children: [
                            Text(
                              '预设',
                              style: Theme.of(context)
                                  .textTheme
                                  .labelLarge
                                  ?.copyWith(
                                    color: cs.onSurface,
                                    fontWeight: FontWeight.w600,
                                  ),
                            ),
                            const SizedBox(width: kSpace8),
                            if (matched == null)
                              Text(
                                '自定义',
                                style:
                                    TextStyle(fontSize: 12, color: cs.primary),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(height: kSpace4),
                      Padding(
                        padding:
                            const EdgeInsets.symmetric(horizontal: kSpace16),
                        child: SingleChoiceGroup<String>(
                          options: [
                            for (final tier in WeightFeedback.presetTiers)
                              SingleChoiceOption(
                                value: tier.name,
                                label: tier.label,
                              ),
                          ],
                          value: matched?.name,
                          onChanged: (name) => _pickPreset(
                              WeightFeedbackTier.values.byName(name)),
                        ),
                      ),
                      const SizedBox(height: kSpace12),
                      Padding(
                        padding:
                            const EdgeInsets.symmetric(horizontal: kSpace16),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                '档位',
                                style: Theme.of(context)
                                    .textTheme
                                    .labelLarge
                                    ?.copyWith(
                                      color: cs.onSurface,
                                      fontWeight: FontWeight.w600,
                                    ),
                              ),
                            ),
                            Text(
                              '${_steps.length}/${WeightFeedback.maxSteps}',
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(color: cs.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: kSpace4),
                      Padding(
                        padding:
                            const EdgeInsets.symmetric(horizontal: kSpace8),
                        child: _StepHeader(labels: _headers),
                      ),
                      for (var i = 0; i < _steps.length; i++)
                        Padding(
                          padding:
                              const EdgeInsets.symmetric(horizontal: kSpace8),
                          child: _StepRow(
                            index: i,
                            cells: _cellsOf(i),
                            canDelete: _steps.length > 1,
                            onDelete: () => _deleteStep(i),
                          ),
                        ),
                      Padding(
                        padding:
                            const EdgeInsets.symmetric(horizontal: kSpace8),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton(
                            onPressed: _addStep,
                            child: const Text('添加档位'),
                          ),
                        ),
                      ),
                      Padding(
                        padding:
                            const EdgeInsets.symmetric(horizontal: kSpace16),
                        child: Text(
                          _note,
                          style:
                              Theme.of(context).textTheme.bodySmall?.copyWith(
                                    color: cs.onSurfaceVariant,
                                  ),
                        ),
                      ),
                      const SizedBox(height: kSpace8),
                    ],
                  ),
                ),
              ),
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
          widget.onSaved(WeightFeedbackRule(
            kind: _kind,
            enabled: _enabled,
            steps: _steps,
          ));
          Navigator.of(context).pop();
        },
      ),
    );
  }
}

class _StepCell {
  final String text;
  final VoidCallback onTap;

  const _StepCell(this.text, this.onTap);
}

class _StepHeader extends StatelessWidget {
  const _StepHeader({required this.labels});

  final List<String> labels;

  static const double _deleteWidth = 32;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      children: [
        const SizedBox(width: 20),
        for (final label in labels)
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: kSpace4),
              child: Text(
                label,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
              ),
            ),
          ),
        const SizedBox(width: _deleteWidth),
      ],
    );
  }
}

class _StepRow extends StatelessWidget {
  const _StepRow({
    required this.index,
    required this.cells,
    required this.canDelete,
    required this.onDelete,
  });

  final int index;
  final List<_StepCell> cells;
  final bool canDelete;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(kRadius8),
      child: Row(
        children: [
          SizedBox(
            width: 20,
            child: Text(
              '${index + 1}',
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          ),
          for (final cell in cells)
            Expanded(
              child: InkWell(
                borderRadius: BorderRadius.circular(kRadius8),
                onTap: cell.onTap,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                      horizontal: kSpace4, vertical: kSpace8),
                  child: Text(
                    cell.text,
                    style: TextStyle(fontSize: 13, color: cs.primary),
                  ),
                ),
              ),
            ),
          SizedBox(
            width: _StepHeader._deleteWidth,
            child: IconButton(
              tooltip: '删除此档',
              padding: EdgeInsets.zero,
              visualDensity: VisualDensity.compact,
              iconSize: 18,
              onPressed: canDelete ? onDelete : null,
              icon: const Icon(Icons.close),
            ),
          ),
        ],
      ),
    );
  }
}
