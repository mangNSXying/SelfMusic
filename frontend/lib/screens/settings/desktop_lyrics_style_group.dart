import 'package:flutter/material.dart';

import 'package:provider/provider.dart';

import '../../data/local/app_settings.dart';
import '../../platform/desktop_lyrics/lyrics_controller.dart';
import '../../platform/desktop_lyrics/lyrics_style.dart';
import '../../providers/direct_source_manager.dart';
import '../../widgets/settings_layout.dart';
import '../../widgets/settings_section_header.dart';
import '../../widgets/settings_tile.dart';
import '../../widgets/single_choice_dialog.dart';
import '../../widgets/wheel_picker_dialog.dart';
import 'color_picker.dart';

/// 「桌面歌词」设置分区（设置 → 界面 → 桌面歌词）。
///
/// 独立成一级分区（而不是塞在「显示」里的子分组）：项目内已有十余项
/// 悬浮层设置，混在「显示」下会把那一屏拉得很长，且与窗口/歌词页设置
/// 语义上并不相邻。
///
/// 只影响悬浮层的观感，与播放页歌词互不干扰（播放页有自己的自适应
/// `lyricScale`，两边共用一套参数会互相打架）。
///
/// 每项改完立即 `applyStyle`：控制器内部会重发 `updateConfig` 并重推一帧，
/// 用户能边看悬浮层边调，不需要关掉重开。
class DesktopLyricsStyleGroup extends StatefulWidget {
  const DesktopLyricsStyleGroup({super.key, required this.anchor});

  /// 锚点构造器（与其它分区保持同一 `settingsAnchorId` 口径）。
  final Widget Function(String label, Widget child) anchor;

  @override
  State<DesktopLyricsStyleGroup> createState() =>
      _DesktopLyricsStyleGroupState();
}

class _DesktopLyricsStyleGroupState extends State<DesktopLyricsStyleGroup> {
  late AppSettings _settings;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _settings = context.read<DirectSourceManager>().settings;
  }

  LyricsStyle get _style => _settings.desktopLyricsStyle;

  /// 写回样式并让悬浮层立即重绘。
  void _apply(LyricsStyle next) {
    _settings.desktopLyricsStyle = next;
    DesktopLyricsController.instance.applyStyle(next);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final lyrics = DesktopLyricsController.instance;
    // 鸿蒙走系统组件：样式/工具栏都由系统决定，整组不显示。
    if (!lyrics.supportsHighlightSetting) return const SizedBox.shrink();

    final style = _style;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SettingsSectionHeader('桌面歌词'),
        const SettingsGroupNote('仅影响桌面悬浮歌词，不影响播放页歌词'),

        widget.anchor(
          '桌面歌词字号',
          SettingsTile.value(
            title: '字号',
            description: '主句字号，译文与下一句按比例缩小',
            value: '${style.fontSize.round()}',
            onTap: _pickFontSize,
          ),
        ),
        widget.anchor(
          '桌面歌词字重',
          SettingsTile.value(
            title: '字重',
            description: '主句粗细；译文与下一句保持常规',
            value: _fontWeightLabel(style.fontWeight),
            onTap: _pickFontWeight,
          ),
        ),
        // 高亮方式归入本分区（原本在「动效」下，与其它悬浮层设置分散）。
        if (DesktopLyricsController.instance.supportsHighlightSetting)
          widget.anchor(
            '桌面歌词高亮',
            SettingsTile.value(
              title: '高亮方式',
              description:
                  _settings.desktopLyricHighlight == DesktopLyricHighlight.karaoke
                      ? '已唱部分随进度点亮，未唱部分淡化'
                      : '当前句整行点亮',
              value: _settings.desktopLyricHighlight.label,
              onTap: _pickHighlight,
            ),
          ),
        widget.anchor(
          '桌面歌词颜色',
          _colorTile(
            title: '主句颜色',
            description: '当前句已唱部分的颜色',
            color: Color(style.textColor),
            onPick: _pickTextColor,
          ),
        ),
        widget.anchor(
          '桌面歌词未唱颜色',
          _colorTile(
            title: '未唱颜色',
            description: '伪逐字模式下未唱部分，也是译文的基色',
            color: Color(style.inactiveColor),
            onPick: _pickInactiveColor,
          ),
        ),
        widget.anchor(
          '桌面歌词背景色',
          _colorTile(
            title: '背景色',
            description: '歌词面板底色',
            color: Color(style.backgroundColor),
            onPick: _pickBackgroundColor,
          ),
        ),
        widget.anchor(
          '桌面歌词背景透明度',
          SettingsTile.value(
            title: '背景透明度',
            description: '0% 为完全透明（只剩文字）',
            value: '${(style.opacity * 100).round()}%',
            onTap: _pickOpacity,
          ),
        ),
        widget.anchor(
          '桌面歌词宽度',
          SettingsTile.value(
            title: '宽度',
            description: '悬浮歌词窗口宽度（像素）',
            value: '${style.overlayWidth?.round() ?? 980}',
            onTap: _pickWidth,
          ),
        ),
        widget.anchor(
          '桌面歌词显示译文',
          SettingsTile.toggle(
            title: '显示译文',
            description: '在当前句下方显示译文行',
            value: style.showTranslation,
            onChanged: (v) => _apply(style.copyWith(showTranslation: v)),
          ),
        ),
        widget.anchor(
          '桌面歌词显示下一句',
          SettingsTile.toggle(
            title: '显示下一句',
            description: '在当前句下方淡化显示下一句',
            value: style.showNextLine,
            onChanged: (v) => _apply(style.copyWith(showNextLine: v)),
          ),
        ),
        widget.anchor(
          '桌面歌词描边',
          SettingsTile.value(
            title: '描边',
            description: '文字描边能让浅色壁纸下更清晰',
            value: style.strokeWidth <= 0
                ? '关闭'
                : style.strokeWidth.toStringAsFixed(1),
            onTap: _pickStroke,
          ),
        ),

        // ---- 工具栏 ----
        const SettingsGroupNote('工具栏：鼠标移入或单击歌词时出现'),
        widget.anchor(
          '桌面歌词工具栏按钮',
          SettingsTile.value(
            title: '工具栏按钮',
            description: '选择悬浮层工具栏显示哪些按钮',
            value: _toolbarSummary(),
            onTap: _pickToolbarActions,
          ),
        ),
        widget.anchor(
          '桌面歌词工具栏隐藏',
          SettingsTile.value(
            title: '工具栏隐藏',
            description: '停止操作后多久自动收起',
            value: _toolbarAutoHideLabel(),
            onTap: _pickToolbarAutoHide,
          ),
        ),

        SettingsControlBlock(
          child: Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              icon: const Icon(Icons.restart_alt, size: 18),
              label: const Text('恢复默认样式'),
              onPressed: _resetStyle,
            ),
          ),
        ),
      ],
    );
  }

  /// 颜色行：左侧标题，右侧色点（点击取色）。
  Widget _colorTile({
    required String title,
    required String description,
    required Color color,
    required VoidCallback onPick,
  }) {
    return SettingsTile(
      title: title,
      description: description,
      trailing: GestureDetector(
        onTap: onPick,
        child: Container(
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            color: color,
            shape: BoxShape.circle,
            border: Border.all(
              color: Theme.of(context)
                  .colorScheme
                  .onSurface
                  .withValues(alpha: 0.24),
            ),
          ),
        ),
      ),
      onTap: onPick,
    );
  }

  String _toolbarSummary() {
    final actions = _settings.desktopLyricsToolbarActions;
    if (actions.isEmpty) return '不显示';
    return '${actions.length} 个';
  }

  String _toolbarAutoHideLabel() {
    final sec = _settings.desktopLyricsToolbarAutoHideSec;
    return sec == 0 ? '不自动隐藏' : '$sec 秒';
  }

  // ---------------- 各项选择器 ----------------

  Future<void> _pickFontSize() async {
    final current = _style.fontSize.round();
    final picked = await showNumberWheelDialog(
      context: context,
      title: '桌面歌词字号',
      value: current.clamp(20, 72),
      values: wheelRange(20, 72, 2),
      labelOf: (n) => '$n',
    );
    if (picked == null || picked == current || !mounted) return;
    _apply(_style.copyWith(fontSize: picked.toDouble()));
  }

  /// 字重档位（与 CSS / Flutter FontWeight 常规档一致）。
  ///
  /// 不用 100–900 连续滚轮：字体本身通常只提供几档，中间值会被系统
  /// 就近取整，给用户「选了没变化」的错觉。
  static const List<(int, String)> _fontWeights = [
    (300, '细体 300'),
    (400, '常规 400'),
    (500, '中等 500'),
    (600, '半粗 600'),
    (700, '粗体 700'),
    (800, '特粗 800'),
  ];

  String _fontWeightLabel(int value) {
    for (final (w, label) in _fontWeights) {
      if (w == value) return label;
    }
    return '$value';
  }

  Future<void> _pickFontWeight() async {
    final current = _style.fontWeight;
    final picked = await showSingleChoiceDialog<int>(
      context: context,
      title: '字重',
      values: [for (final (w, _) in _fontWeights) w],
      current: current,
      labelOf: _fontWeightLabel,
      asRadio: true,
    );
    if (picked == null || picked == current || !mounted) return;
    _apply(_style.copyWith(fontWeight: picked));
  }

  /// 高亮方式（整行 / 伪逐字）。切换后立即重推一帧，无需重开悬浮层。
  Future<void> _pickHighlight() async {
    final current = _settings.desktopLyricHighlight;
    final picked = await showSingleChoiceDialog<DesktopLyricHighlight>(
      context: context,
      title: '桌面歌词高亮',
      values: DesktopLyricHighlight.values,
      current: current,
      labelOf: (v) => v.label,
      asRadio: true,
    );
    if (picked == null || picked == current || !mounted) return;
    _settings.desktopLyricHighlight = picked;
    await DesktopLyricsController.instance.refreshFrame();
    setState(() {});
  }

  Future<void> _pickOpacity() async {
    final current = (_style.opacity * 100).round();
    final picked = await showNumberWheelDialog(
      context: context,
      title: '背景透明度',
      value: current.clamp(0, 100),
      values: wheelRange(0, 100, 5),
      labelOf: (n) => '$n%',
    );
    if (picked == null || picked == current || !mounted) return;
    _apply(_style.copyWith(opacity: picked / 100));
  }

  Future<void> _pickWidth() async {
    final current = (_style.overlayWidth ?? 980).round();
    final picked = await showNumberWheelDialog(
      context: context,
      title: '悬浮歌词宽度',
      value: current.clamp(480, 2600),
      values: wheelRange(480, 2600, 20),
      labelOf: (n) => '$n',
    );
    if (picked == null || picked == current || !mounted) return;
    _apply(_style.copyWith(overlayWidth: picked.toDouble()));
  }

  Future<void> _pickStroke() async {
    final current = _style.strokeWidth;
    final picked = await showNumberWheelDialog(
      context: context,
      title: '文字描边',
      value: current.round().clamp(0, 6),
      values: wheelRange(0, 6, 1),
      labelOf: (n) => n == 0 ? '关闭' : '$n',
    );
    if (picked == null || !mounted) return;
    final width = picked.toDouble();
    if (width == current) return;
    // 开启描边时若描边色仍是全透明，给一个默认深色，否则看不见。
    final strokeColor = width > 0 && (_style.strokeColor >> 24) == 0
        ? 0xFF000000
        : _style.strokeColor;
    _apply(_style.copyWith(strokeWidth: width, strokeColor: strokeColor));
  }

  Future<void> _pickTextColor() async {
    final picked = await showDialog<Color>(
      context: context,
      builder: (c) => ColorPickerDialog(
        title: '主句颜色',
        onPicked: (col) => Navigator.of(c).pop(col),
      ),
    );
    if (picked == null || !mounted) return;
    _apply(_style.copyWith(textColor: picked.toARGB32()));
  }

  Future<void> _pickInactiveColor() async {
    final picked = await showDialog<Color>(
      context: context,
      builder: (c) => ColorPickerDialog(
        title: '未唱颜色',
        onPicked: (col) => Navigator.of(c).pop(col),
      ),
    );
    if (picked == null || !mounted) return;
    _apply(_style.copyWith(inactiveColor: picked.toARGB32()));
  }

  Future<void> _pickBackgroundColor() async {
    final picked = await showDialog<Color>(
      context: context,
      builder: (c) => ColorPickerDialog(
        title: '背景色',
        onPicked: (col) => Navigator.of(c).pop(col),
      ),
    );
    if (picked == null || !mounted) return;
    _apply(_style.copyWith(backgroundColor: picked.toARGB32()));
  }

  /// 工具栏按钮多选：单选弹窗一次只能选一个，这里用带勾选的对话框。
  Future<void> _pickToolbarActions() async {
    final current = _settings.desktopLyricsToolbarActions;
    final picked = await showDialog<List<LyricsToolbarAction>>(
      context: context,
      builder: (c) => _ToolbarActionsDialog(selected: current),
    );
    if (picked == null || !mounted) return;
    _settings.desktopLyricsToolbarActions = picked;
    // 工具栏配置走独立设置键，重发一次配置让原生层按新列表画。
    DesktopLyricsController.instance.applyStyle(_style);
    setState(() {});
  }

  Future<void> _pickToolbarAutoHide() async {
    final current = _settings.desktopLyricsToolbarAutoHideSec;
    final picked = await showNumberWheelDialog(
      context: context,
      title: '工具栏隐藏',
      value: current.clamp(0, 30),
      values: wheelRange(0, 30, 1),
      labelOf: (n) => n == 0 ? '不自动隐藏' : '$n 秒',
    );
    if (picked == null || picked == current || !mounted) return;
    _settings.desktopLyricsToolbarAutoHideSec = picked;
    DesktopLyricsController.instance.applyStyle(_style);
    setState(() {});
  }

  void _resetStyle() {
    // 工具栏配置也属「样式」范畴，一并回默认（独立设置键需显式清）。
    _settings.desktopLyricsToolbarActions =
        LyricsToolbarAction.defaultActions;
    _settings.desktopLyricsToolbarAutoHideSec = 3;
    _apply(const LyricsStyle());
  }
}

/// 工具栏按钮多选对话框。
class _ToolbarActionsDialog extends StatefulWidget {
  const _ToolbarActionsDialog({required this.selected});

  final List<LyricsToolbarAction> selected;

  @override
  State<_ToolbarActionsDialog> createState() => _ToolbarActionsDialogState();
}

class _ToolbarActionsDialogState extends State<_ToolbarActionsDialog> {
  late final Set<LyricsToolbarAction> _picked = {...widget.selected};

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('工具栏按钮'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final a in LyricsToolbarAction.values)
              CheckboxListTile(
                value: _picked.contains(a),
                title: Text(a.label),
                onChanged: (v) => setState(() {
                  if (v == true) {
                    _picked.add(a);
                  } else {
                    _picked.remove(a);
                  }
                }),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () {
            // 按枚举顺序输出，保证配置串稳定（不随勾选顺序变）。
            final ordered = [
              for (final a in LyricsToolbarAction.values)
                if (_picked.contains(a)) a,
            ];
            Navigator.of(context).pop(ordered);
          },
          child: const Text('确定'),
        ),
      ],
    );
  }
}
